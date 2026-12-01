#!/bin/bash

################################
# This script deploy the docker container with the AVD and the mitmproxy.
# Input parameters: 
#   * the package name of the APP (or its Google Play URL).
#   * optional flag: The path to the APK you want to install. Without it,
#     the app is downloaded and installed directly from Google Play
#     (skipped if the app is already installed in the emulator).
#   * optional flag: uninstall the app.
#
# Output files:
#   * PCAP from emulator container (all traffic from the emulator)
#   * PCAP from DNS server container (all traffic seen by the DNS server)
#   * DNS query logs (decrypted DNS queries)
#   * SSL keylog file (for decrypting TLS traffic in Wireshark)
################################

# Check if at least one argument is provided
if [ "$#" -lt 1 ]; then
    echo "Usage: $0 <app_package_name|play_store_url> [-p <apk_path>] [-u]"
    echo "  -p <apk_path>  Path to APK file to install (default: install from Google Play)"
    echo "  -u             Uninstall the app after capture"
    echo ""
    echo "Example: $0 com.example.app -u"
    echo "Example: $0 com.example.app -p APK/app.apk"
    exit 1
fi

CONTAINER_NAME="traffic_capture"
DNS_CONTAINER="dns_server"

NAME_APK="$1"
# Accept Google Play URLs (https://play.google.com/store/apps/details?id=<package>)
if [[ "$NAME_APK" == *"id="* ]]; then
    NAME_APK=$(echo "$NAME_APK" | sed -E 's/.*[?&]id=([^&]+).*/\1/')
fi
PATH_APK=""
UNINSTALL="no"

# APK argument out of the way
shift

while [ "$#" -gt 0 ]; do
    case "$1" in
        -p)
            shift
            PATH_APK="$1"
            ;;
        -u)
            UNINSTALL="yes"
            ;;
        *)
            echo "Unknown option: $1"
            exit 1
            ;;
    esac
    shift
done

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  Traffic Capture Setup"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""
echo "  App: $NAME_APK"
echo "  Source: ${PATH_APK:-Google Play}"
echo "  Uninstall after: $UNINSTALL"
echo ""

# Verify containers are running
if ! docker ps | grep -q "$CONTAINER_NAME"; then
    echo "ERROR: Emulator container '$CONTAINER_NAME' is not running"
    echo "Please run: ./deploy-with-dns.sh"
    exit 1
fi

if ! docker ps | grep -q "$DNS_CONTAINER"; then
    echo "ERROR: DNS server container '$DNS_CONTAINER' is not running"
    echo "Please run: ./deploy-with-dns.sh"
    exit 1
fi

echo "docker-compose finished"

if [ -n "$PATH_APK" ]; then
    echo "Copying APK to container..."
    docker cp "$PATH_APK" "${CONTAINER_NAME}:/tmp/${NAME_APK}.apk"
fi

WAITING_AVD=$(cat <<EOF
cd /opt/android-sdk/platform-tools
while [ "\$(./adb shell getprop sys.boot_completed | tr -d '\r')" != "1" ]; do
    echo "Waiting for emulator to boot..."
    sleep 30
done
echo "dentro del contenedor, emulador fully booted"

./adb shell pm clear com.android.chrome
./adb shell pm clear com.google.android.youtube

echo "clear cache from com.google.android.youtube and com.android.chrome"
EOF
)

echo "Waiting for emulator to be fully booted..."
docker exec ${CONTAINER_NAME} /bin/bash -c "$WAITING_AVD"

INSTALL=$(cat <<EOF
cd /opt/android-sdk/platform-tools
EMULATOR_ID=\$(./adb devices | grep 'emulator' | awk '{print \$1}')
./adb -s "\$EMULATOR_ID" install "/tmp/${NAME_APK}.apk"
EOF
)

if [ -n "$PATH_APK" ]; then
    echo "Installing APK..."
    docker exec ${CONTAINER_NAME} /bin/bash -c "$INSTALL"
    APP_SOURCE="apk:${PATH_APK}"
else
    echo "Installing app from Google Play..."
    if ! "$(dirname "$0")/scripts/googleplay_install.sh" "$NAME_APK"; then
        echo "ERROR: Could not install ${NAME_APK} from Google Play"
        exit 1
    fi
    APP_SOURCE="google-play"
fi

# Record the installed version for reproducibility
APP_VERSION_INFO=$(docker exec ${CONTAINER_NAME} /opt/android-sdk/platform-tools/adb shell dumpsys package "${NAME_APK}" 2>/dev/null \
    | tr -d '\r' | grep -m2 -oE '(versionCode|versionName)=[^ ]+')
if [ -z "$APP_VERSION_INFO" ]; then
    echo "ERROR: ${NAME_APK} is not installed in the emulator"
    exit 1
fi

# Get the emulator container IP address for filtering
EMULATOR_IP=$(docker inspect -f '{{range.NetworkSettings.Networks}}{{.IPAddress}}{{end}}' ${CONTAINER_NAME})
echo "Emulator container IP: $EMULATOR_IP"

# The device must send its DNS queries with DoH3 to CoreDNS (Private DNS "dns.google")
echo ""
if ! "$(dirname "$0")/force-private-dns.sh"; then
    echo "ERROR: Encrypted DNS (DoH3) is not working in the emulator, not capturing"
    exit 1
fi

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  READY TO CAPTURE"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""
echo "  DNS path: device --DoH3--> CoreDNS (${DNS_CONTAINER}) --DoH3--> dns.google"
echo ""
echo "  Traffic will be captured from:"
echo "    • Emulator container (${CONTAINER_NAME}) - all network traffic"
echo "    • DNS server container (${DNS_CONTAINER}) - emulator traffic + upstream to dns.google"
echo "    • DNS query logs from CoreDNS"
echo "    • SSL keylog file (for TLS decryption)"
echo ""
echo "  Press any key to START capturing traffic..."
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
read -n 1

DAY_OF_CAPTURE=$(date +"%Y-%m-%d-%H%M")
TEST_NAME="${NAME_APK}_${DAY_OF_CAPTURE}"

# Define keylog file paths
KEYLOG_FILE="/var/log/coredns/tls-keylog.txt"
LOCAL_KEYLOG="./PCAPs/${TEST_NAME}_keylog.txt"

# Initialize SSL keylog file in DNS container (CoreDNS appends to it, so it can be emptied while it runs)
echo ""
echo "Initializing SSL keylog file..."
docker exec ${DNS_CONTAINER} sh -c "
    > ${KEYLOG_FILE}
    echo '# TLS Key Log File - ${TEST_NAME}' >> ${KEYLOG_FILE}
    echo '# Generated: $(date)' >> ${KEYLOG_FILE}
    echo '' >> ${KEYLOG_FILE}
"
echo "SSL keylog file initialized"

# Verify SSLKEYLOGFILE environment variable
SSLKEYLOG_ENV=$(docker exec ${DNS_CONTAINER} printenv SSLKEYLOGFILE 2>/dev/null || echo "NOT_SET")
if [ "$SSLKEYLOG_ENV" = "/var/log/coredns/tls-keylog.txt" ]; then
    echo "✓ SSLKEYLOGFILE environment variable correctly set"
else
    echo "✗ SSLKEYLOGFILE not set correctly: $SSLKEYLOG_ENV"
    echo "  Attempting to fix..."
fi

# Stop tcpdumps left running by an interrupted capture (they keep writing to their old PCAPs).
# The ones in the DNS server container also stop with the restart below.
docker exec ${CONTAINER_NAME} pkill -x tcpdump 2>/dev/null

# Restart CoreDNS so the capture starts with fresh encrypted sessions (device -> CoreDNS and
# CoreDNS -> dns.google): Wireshark only decrypts sessions whose handshake is in the PCAPs.
# A restart, not a reload (SIGUSR1): on a reload the DoH3 server hands its UDP socket over to the
# new instance and the old one breaks it while shutting down, so after a couple of reloads
# CoreDNS silently stops answering DoH3. tcpdump runs inside the container, so it is started
# right after the restart.
echo ""
echo "Restarting DNS server to start the capture with fresh encrypted sessions..."
LOG_SINCE=$(date +%s)
docker restart ${DNS_CONTAINER} > /dev/null
for _ in $(seq 1 30); do
    docker logs --since "$LOG_SINCE" ${DNS_CONTAINER} 2>&1 | grep -q "CoreDNS-" && break
    sleep 1
done

# Start traffic capture on DNS SERVER container (input interface - ALL traffic from emulator)
echo "Starting traffic capture on DNS server container..."
echo "  Capturing ALL traffic to/from: $EMULATOR_IP and the DoH3 upstream (dns.google)"
START_CAPTURE_DNS=$(cat <<EOF
echo "starting traffic capture on DNS server - ALL traffic from emulator + upstream"
# Capture ALL traffic to/from the emulator container IP (not just DNS) and to dns.google
tcpdump -i eth0 host ${EMULATOR_IP} or host 8.8.8.8 or host 8.8.4.4 -w "/captures/${NAME_APK}_dnsserver_${DAY_OF_CAPTURE}.pcap" &
echo \$! > /tmp/tcpdump_dns_pid.txt
EOF
)
docker exec ${DNS_CONTAINER} /bin/sh -c "$START_CAPTURE_DNS"

# Start traffic capture on EMULATOR container
echo ""
echo "Starting traffic capture on emulator container..."
START_CAPTURE_EMULATOR=$(cat <<EOF
echo "starting traffic capture on emulator"
# Capture only on eth0 (container's network interface) excluding mitmproxy traffic
tcpdump -i eth0 not port 8080 and not port 8081 and not port 5037 -w "/PCAPs/${NAME_APK}_emulator_${DAY_OF_CAPTURE}.pcap" &
echo \$! > /tmp/tcpdump_pid.txt
EOF
)
docker exec ${CONTAINER_NAME} /bin/bash -c "$START_CAPTURE_EMULATOR"

# NAT rule of the DNS server acting as gateway (setup-traffic-redirect.sh), lost with the restart
docker exec ${DNS_CONTAINER} sh -c "iptables -t nat -C POSTROUTING -o eth0 -j MASQUERADE 2>/dev/null || iptables -t nat -A POSTROUTING -o eth0 -j MASQUERADE"
# As a gateway it forwards back out of the same interface (to 172.20.0.1), so the kernel would
# send ICMP redirects to the emulator, adding packets to the captures
docker exec ${DNS_CONTAINER} sh -c "sysctl -qw net.ipv4.conf.all.send_redirects=0 && sysctl -qw net.ipv4.conf.eth0.send_redirects=0"

# Start DNS log capture in the background (-t: timestamp on every line)
echo ""
echo "Starting DNS log capture..."
docker logs -f -t --since "$LOG_SINCE" ${DNS_CONTAINER} > "./output/dns-queries_${NAME_APK}_${DAY_OF_CAPTURE}.log" 2>&1 &
DNS_LOG_PID=$!
echo "DNS log capture started with PID: $DNS_LOG_PID"

# Reconnect Private DNS now that tcpdump runs, so the device's DoH3 handshake is captured
sleep 1
echo "Reconnecting Private DNS (DoH3) in the emulator..."
ADB_SETTINGS="docker exec ${CONTAINER_NAME} /opt/android-sdk/platform-tools/adb shell settings put global"
${ADB_SETTINGS} private_dns_mode off
sleep 1
${ADB_SETTINGS} private_dns_mode hostname

START_TIME=$(date +%s)

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  CAPTURING TRAFFIC"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""
echo "  Capturing from:"
echo "    • Emulator container (${CONTAINER_NAME})"
echo "    • DNS server container (${DNS_CONTAINER})"
echo "    • DNS query logs"
echo "    • SSL keylog (TLS and QUIC keys: DoT, DoH, DoH3)"
echo ""
echo "  Press any key to STOP capturing..."
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
read -n 1

END_TIME=$(date +%s)
DURATION=$((END_TIME - START_TIME))

echo ""
echo "Stopping traffic capture..."

# Stop DNS log capture
echo "Stopping DNS log capture..."
kill $DNS_LOG_PID 2>/dev/null
wait $DNS_LOG_PID 2>/dev/null
echo "DNS log capture stopped"

# Stop traffic capture on EMULATOR container
echo "Stopping emulator traffic capture..."
STOP_CAPTURE_EMULATOR=$(cat <<EOF
if [ -f /tmp/tcpdump_pid.txt ]; then
    TCPDUMP_PID=\$(cat /tmp/tcpdump_pid.txt)
    kill \$TCPDUMP_PID 2>/dev/null
    rm /tmp/tcpdump_pid.txt
    echo "Emulator tcpdump stopped (PID: \$TCPDUMP_PID)"
else
    pkill -f tcpdump 2>/dev/null
    echo "Emulator tcpdump stopped (via pkill)"
fi
EOF
)
docker exec ${CONTAINER_NAME} /bin/bash -c "$STOP_CAPTURE_EMULATOR"

# Stop traffic capture on DNS SERVER container
echo "Stopping DNS server traffic capture..."
STOP_CAPTURE_DNS=$(cat <<EOF
if [ -f /tmp/tcpdump_dns_pid.txt ]; then
    TCPDUMP_PID=\$(cat /tmp/tcpdump_dns_pid.txt)
    kill \$TCPDUMP_PID 2>/dev/null
    rm /tmp/tcpdump_dns_pid.txt
    echo "DNS server tcpdump stopped (PID: \$TCPDUMP_PID)"
else
    pkill -f tcpdump 2>/dev/null
    echo "DNS server tcpdump stopped (via pkill)"
fi
EOF
)
docker exec ${DNS_CONTAINER} /bin/sh -c "$STOP_CAPTURE_DNS"

# Wait for files to be written
sleep 2

# Rename files with duration
FINAL_TEST_NAME="${NAME_APK}_${DAY_OF_CAPTURE}_${DURATION}s"
FINAL_EMULATOR_PCAP="${FINAL_TEST_NAME}_emulator.pcap"
FINAL_DNSSERVER_PCAP="${FINAL_TEST_NAME}_dnsserver.pcap"
FINAL_DNS_LOG="${FINAL_TEST_NAME}_dns-queries.log"
FINAL_LOCAL_KEYLOG="./PCAPs/${FINAL_TEST_NAME}_keylog.txt"
FINAL_APP_INFO="./output/${FINAL_TEST_NAME}_app-info.txt"

{
    echo "package=${NAME_APK}"
    echo "source=${APP_SOURCE}"
    echo "${APP_VERSION_INFO}"
    echo "capture_start=${DAY_OF_CAPTURE}"
    echo "duration_s=${DURATION}"
} > "${FINAL_APP_INFO}"

echo ""
echo "Renaming output files with duration..."

# Rename emulator PCAP
if [ -f "./PCAPs/${NAME_APK}_emulator_${DAY_OF_CAPTURE}.pcap" ]; then
    mv "./PCAPs/${NAME_APK}_emulator_${DAY_OF_CAPTURE}.pcap" "./PCAPs/${FINAL_EMULATOR_PCAP}"
    echo "  ✓ Emulator PCAP: ./PCAPs/${FINAL_EMULATOR_PCAP}"
else
    echo "  ✗ Emulator PCAP not found"
fi

# Rename DNS server PCAP (from shared PCAPs volume)
if [ -f "./PCAPs/${NAME_APK}_dnsserver_${DAY_OF_CAPTURE}.pcap" ]; then
    mv "./PCAPs/${NAME_APK}_dnsserver_${DAY_OF_CAPTURE}.pcap" "./PCAPs/${FINAL_DNSSERVER_PCAP}"
    echo "  ✓ DNS server PCAP: ./PCAPs/${FINAL_DNSSERVER_PCAP}"
else
    echo "  ✗ DNS server PCAP not found"
fi

# Rename DNS log
if [ -f "./output/dns-queries_${NAME_APK}_${DAY_OF_CAPTURE}.log" ]; then
    mv "./output/dns-queries_${NAME_APK}_${DAY_OF_CAPTURE}.log" "./output/${FINAL_DNS_LOG}"
    echo "  ✓ DNS log: ./output/${FINAL_DNS_LOG}"
else
    echo "  ✗ DNS log not found"
fi

# Copy SSL keylog from DNS server (with duration in filename)
echo "Copying SSL keylog file from DNS server..."
if docker exec ${DNS_CONTAINER} test -f "${KEYLOG_FILE}" 2>/dev/null; then
    docker cp "${DNS_CONTAINER}:${KEYLOG_FILE}" "${FINAL_LOCAL_KEYLOG}"
    if [ -f "${FINAL_LOCAL_KEYLOG}" ]; then
        KEYLOG_LINES=$(grep -v "^#" "${FINAL_LOCAL_KEYLOG}" | grep -v "^$" | wc -l)
        echo "  ✓ SSL keylog: ${FINAL_LOCAL_KEYLOG} (${KEYLOG_LINES} TLS keys)"
    else
        echo "  ✗ SSL keylog copy failed"
    fi
else
    echo "  ✗ SSL keylog not found in container (no TLS connections captured?)"
fi

# Uninstall app if requested
if [ "$UNINSTALL" = "yes" ]; then
    echo ""
    echo "Uninstalling app..."
    UNINSTALL_CMD=$(cat <<EOF
cd /opt/android-sdk/platform-tools
./adb uninstall "${NAME_APK}"
EOF
)
    docker exec ${CONTAINER_NAME} /bin/bash -c "$UNINSTALL_CMD"
fi

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  Capture Complete!"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""
echo "  Duration: ${DURATION} seconds"
echo ""
echo "  Output files:"
echo "  ─────────────────────────────────────────────────────────────────"

# Display file info
if [ -f "./PCAPs/${FINAL_EMULATOR_PCAP}" ]; then
    EMU_SIZE=$(du -h "./PCAPs/${FINAL_EMULATOR_PCAP}" | cut -f1)
    echo "  ✓ Emulator traffic:   ./PCAPs/${FINAL_EMULATOR_PCAP} (${EMU_SIZE})"
fi

if [ -f "./PCAPs/${FINAL_DNSSERVER_PCAP}" ]; then
    DNS_SIZE=$(du -h "./PCAPs/${FINAL_DNSSERVER_PCAP}" | cut -f1)
    echo "  ✓ DNS server traffic: ./PCAPs/${FINAL_DNSSERVER_PCAP} (${DNS_SIZE})"
fi

if [ -f "${FINAL_LOCAL_KEYLOG}" ]; then
    KEYLOG_SIZE=$(du -h "${FINAL_LOCAL_KEYLOG}" | cut -f1)
    KEYLOG_KEYS=$(grep -v "^#" "${FINAL_LOCAL_KEYLOG}" | grep -v "^$" | wc -l)
    echo "  ✓ SSL keylog:         ${FINAL_LOCAL_KEYLOG} (${KEYLOG_SIZE}, ${KEYLOG_KEYS} TLS keys)"
fi

echo "  ✓ App info:           ${FINAL_APP_INFO}"

if [ -f "./output/${FINAL_DNS_LOG}" ]; then
    LOG_LINES=$(wc -l < "./output/${FINAL_DNS_LOG}")
    echo "  ✓ DNS query logs:     ./output/${FINAL_DNS_LOG} (${LOG_LINES} lines)"
fi

echo ""
echo "  ─────────────────────────────────────────────────────────────────"
echo ""
echo "  To analyze the captures with TLS decryption:"
echo ""
echo "  1. Open Wireshark"
echo "  2. Go to: Edit > Preferences > Protocols > TLS"
echo "  3. Set '(Pre)-Master-Secret log filename' to:"
echo "     $(pwd)/${FINAL_LOCAL_KEYLOG#./}"
echo "  4. Open the PCAP file:"
echo "     wireshark ./PCAPs/${FINAL_DNSSERVER_PCAP}"
echo ""
echo "  Or use tshark directly:"
echo "    tshark -r ./PCAPs/${FINAL_DNSSERVER_PCAP} \\"
echo "           -o tls.keylog_file:${FINAL_LOCAL_KEYLOG}"
echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"