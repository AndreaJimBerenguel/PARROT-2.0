#!/bin/bash

################################
# Force the emulator to send its DNS queries encrypted with DoH3 (DNS-over-HTTPS
# over HTTP/3) to the local CoreDNS server, which forwards them to dns.google
# over DoH3 as well.
#
# Android only speaks DoH3 to known providers (dns.google, cloudflare-dns.com...)
# and falls back to DoT (port 853) otherwise. So:
#   1. Private DNS (strict mode) is set to "dns.google".
#   2. CoreDNS answers dns.google with 8.8.8.8 / 8.8.4.4 (see Corefile).
#   3. iptables in the emulator container redirects those IPs on UDP 443 (DoH3)
#      and TCP 853 (DoT fallback) to CoreDNS.
#   4. CoreDNS's certificate (with dns.google SAN) is added to the system CA store
#      that Android's DNS resolver trusts (/system/etc/security/cacerts). This is a
#      tmpfs mount, so it is lost on reboot: re-run this script after rebooting.
#
# Safe to run several times. Every run reconnects Private DNS, so a capture
# started before running it sees the DoH3 handshake (needed for decryption).
################################

CONTAINER_NAME="traffic_capture"
DNS_CONTAINER="dns_server"
ADB="/opt/android-sdk/platform-tools/adb"
CERT="$(cd "$(dirname "$0")" && pwd)/cert.pem"
PRIVATE_DNS_HOST="dns.google"
DOH_IPS="8.8.8.8 8.8.4.4"

adb_shell() {
    docker exec "$CONTAINER_NAME" "$ADB" shell "$@" | tr -d '\r'
}

echo "=== Configuring Private DNS (DoH3 to local CoreDNS) ==="
echo ""

if ! docker exec "$CONTAINER_NAME" "$ADB" devices | grep -q "emulator"; then
    echo "ERROR: Android emulator is not running"
    exit 1
fi

DNS_IP=$(docker inspect -f '{{range.NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$DNS_CONTAINER")
if [ -z "$DNS_IP" ]; then
    echo "ERROR: DNS server container '$DNS_CONTAINER' is not running"
    exit 1
fi
echo "CoreDNS IP: $DNS_IP"

if ! openssl x509 -in "$CERT" -noout -ext subjectAltName 2>/dev/null | grep -q "DNS:${PRIVATE_DNS_HOST}"; then
    echo "ERROR: ${CERT} has no ${PRIVATE_DNS_HOST} SAN. Run ./generate-certs.sh and rebuild/restart CoreDNS"
    exit 1
fi

echo "Step 1: Gaining root access..."
docker exec "$CONTAINER_NAME" "$ADB" root > /dev/null
sleep 2
docker exec "$CONTAINER_NAME" "$ADB" wait-for-device

echo "Step 2: Redirecting ${PRIVATE_DNS_HOST} (${DOH_IPS}) to CoreDNS in the emulator container..."
for ip in $DOH_IPS; do
    for rule in "udp 443" "tcp 853"; do
        set -- $rule
        RULE=(OUTPUT -d "$ip" -p "$1" --dport "$2" -j DNAT --to-destination "$DNS_IP")
        docker exec "$CONTAINER_NAME" iptables -t nat -C "${RULE[@]}" 2>/dev/null \
            || docker exec "$CONTAINER_NAME" iptables -t nat -A "${RULE[@]}"
    done
done
docker exec "$CONTAINER_NAME" iptables -t nat -S OUTPUT | grep DNAT | sed 's/^/    /'

echo "Step 3: Installing CoreDNS certificate in the system CA store..."
CERT_HASH=$(openssl x509 -inform PEM -subject_hash_old -in "$CERT" -noout)
docker cp "$CERT" "${CONTAINER_NAME}:/tmp/coredns-cert.pem"
docker exec "$CONTAINER_NAME" "$ADB" push /tmp/coredns-cert.pem /data/local/tmp/coredns-cert.pem > /dev/null
INSTALL_CERT=$(cat <<EOF
CA=/system/etc/security/cacerts
NEW=/data/local/tmp/coredns-cert.pem
if cmp -s \$NEW \$CA/${CERT_HASH}.0; then
    echo "    already installed (\$CA/${CERT_HASH}.0)"
    exit 0
fi
LABEL=\$(ls -dZ \$CA | awk '{print \$1}')
rm -rf /data/local/tmp/cacerts && mkdir /data/local/tmp/cacerts
cp \$CA/* /data/local/tmp/cacerts/
cp \$NEW /data/local/tmp/cacerts/${CERT_HASH}.0
grep -q " \$CA tmpfs " /proc/mounts || mount -t tmpfs tmpfs \$CA
rm -f \$CA/*
cp /data/local/tmp/cacerts/* \$CA/
chown -R root:root \$CA
chmod 755 \$CA
chmod 644 \$CA/*
chcon -R \$LABEL \$CA
rm -rf /data/local/tmp/cacerts
cmp -s \$NEW \$CA/${CERT_HASH}.0 && echo "    installed \$CA/${CERT_HASH}.0" || echo "    ERROR: certificate not installed"
EOF
)
adb_shell "$INSTALL_CERT"

echo "Step 4: Enabling DoH in the DNS resolver..."
adb_shell device_config set_sync_disabled_for_tests persistent
adb_shell device_config put netd_native doh 1

echo "Step 5: Setting Private DNS to ${PRIVATE_DNS_HOST} (reconnecting)..."
adb_shell settings put global private_dns_mode off
sleep 2
adb_shell settings put global private_dns_specifier "$PRIVATE_DNS_HOST"
adb_shell settings put global private_dns_mode hostname

echo "Step 6: Waiting for the resolver to validate DoH3..."
DOH_OK="no"
for _ in $(seq 1 15); do
    sleep 2
    # Trigger a lookup so the resolver probes the server
    adb_shell "ping -c 1 -W 1 example.com > /dev/null 2>&1"
    # Queries answered over DoH show up as "8.8.8.8:443 (<count>, ..." under "over DOH"
    if adb_shell dumpsys dnsresolver | awk '/over DOH/{f=1; next} /over /{f=0} f' | grep -qE ':443 \([1-9]'; then
        DOH_OK="yes"
        break
    fi
done

PRIVATE_DNS_MODE=$(adb_shell settings get global private_dns_mode)
PRIVATE_DNS_SERVER=$(adb_shell settings get global private_dns_specifier)
echo ""
echo "Current configuration:"
echo "  Mode:   $PRIVATE_DNS_MODE"
echo "  Server: $PRIVATE_DNS_SERVER"
echo ""
echo "Resolver status (dumpsys dnsresolver):"
adb_shell dumpsys dnsresolver | grep -E -A4 "Private DNS mode|over DOH|over TLS" | sed 's/^/    /' | head -30
echo ""

if [ "$DOH_OK" = "yes" ]; then
    echo "✓ DoH3 to ${PRIVATE_DNS_HOST} -> CoreDNS (${DNS_IP}) validated"
    exit 0
fi
echo "✗ DoH3 was not validated. Check the resolver status above and 'docker logs ${DNS_CONTAINER}'"
exit 1
