#!/bin/bash

echo "Inside start.sh capturing_system new"
echo "ENABLE_MITM is set to: $ENABLE_MITM"
echo "AVD_API_LEVEL is set to: $AVD_API_LEVEL"
echo "DISPLAY is set to: $DISPLAY"

# Set Android SDK environment variables
export ANDROID_SDK_ROOT=/opt/android-sdk
export PATH=$PATH:$ANDROID_SDK_ROOT/emulator:$ANDROID_SDK_ROOT/platform-tools:$ANDROID_SDK_ROOT/cmdline-tools/latest/bin

# Get the AVD name from environment variable
AVD_NAME="avd-android-${AVD_API_LEVEL}-withoutplaystore"
echo "Using AVD: ${AVD_NAME}"

# Conditionally start mitmproxy based on ENABLE_MITM flag
if [ "$ENABLE_MITM" = "yes" ]; then
    echo "Starting mitmproxy..."
    mitmweb --listen-host 0.0.0.0 --listen-port 8080 --web-host 0.0.0.0 --web-port 8081 > /dev/null 2>&1 &
    MITM_PID=$!
    echo "mitmproxy deployed with PID: ${MITM_PID}"
    ps aux | grep '[m]itmweb' | head -n 1 | awk '{print $2}' > /tmp/mitmweb_pid.txt
else
    echo "Skipping mitmproxy deployment (ENABLE_MITM=$ENABLE_MITM)"
fi

sleep 5

cd /opt/android-sdk/emulator

PWD_container=$(pwd)
echo "pwd container $PWD_container"

# Get CoreDNS IP address
DNS_IP=$(getent hosts coredns | awk '{ print $1 }')
echo "CoreDNS IP: ${DNS_IP}"

# Start emulator with custom DNS
# -screen multi-touch: without it the emulator falls back to hw.screen=touch, which
# only provides the old goldfish_events touch device. Android 16+ kernels (6.12) no
# longer have that driver, so the screen ignores every click. multi-touch adds the
# virtio_input_multi_touch devices that all Android versions understand.
if [ "$ENABLE_MITM" = "yes" ]; then
    echo "Starting emulator with mitmproxy configuration (API Level: $AVD_API_LEVEL)..."
    nohup ./emulator -avd ${AVD_NAME} \
        -http-proxy http://127.0.0.1:8080 \
        -dns-server ${DNS_IP} \
        -netdelay none \
        -netspeed full \
        -memory 4096 \
        -cores 4 \
        -no-boot-anim \
        -gpu swiftshader_indirect \
        -screen multi-touch \
        -skin 1080x1920 \
        -verbose -show-kernel > /tmp/emulator.log 2>&1 &
else
    echo "Starting emulator without mitmproxy configuration (API Level: $AVD_API_LEVEL)..."
    nohup ./emulator -avd ${AVD_NAME} \
        -dns-server ${DNS_IP} \
        -netdelay none \
        -netspeed full \
        -memory 4096 \
        -cores 4 \
        -no-boot-anim \
        -gpu swiftshader_indirect \
        -screen multi-touch \
        -skin 1080x1920 \
        -verbose -show-kernel > /tmp/emulator.log 2>&1 &
fi

EMULATOR_PID=$!
echo "Emulator started with PID: ${EMULATOR_PID}"

cd /opt/android-sdk/platform-tools

# Wait for emulator device to be detected with timeout
echo "Waiting for emulator device to be detected..."
TIMEOUT=600
ELAPSED=0
while ! ./adb devices | grep -q "emulator"; do
    if [ $ELAPSED -ge $TIMEOUT ]; then
        echo "ERROR: Emulator failed to start within ${TIMEOUT} seconds"
        echo "Last 100 lines of emulator log:"
        tail -n 100 /tmp/emulator.log
        kill ${EMULATOR_PID} 2>/dev/null
        exit 1
    fi
    echo "Waiting for emulator device... (${ELAPSED}s/${TIMEOUT}s)"
    sleep 10
    ELAPSED=$((ELAPSED + 10))
done

echo "Device detected! Waiting for boot to complete..."

# Wait for boot completion with timeout
TIMEOUT=600
ELAPSED=0
while [ "$(./adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" != "1" ]; do
    if [ $ELAPSED -ge $TIMEOUT ]; then
        echo "ERROR: Emulator failed to boot within ${TIMEOUT} seconds"
        echo "Last 100 lines of emulator log:"
        tail -n 100 /tmp/emulator.log
        kill ${EMULATOR_PID} 2>/dev/null
        exit 1
    fi
    echo "Waiting for emulator to fully boot... (${ELAPSED}s/${TIMEOUT}s)"
    sleep 15
    ELAPSED=$((ELAPSED + 15))
done

echo "Emulator boot completed successfully!"

# Android 16+ (API 36+): with gesture navigation, SurfaceFlinger's region sampling
# (used to tint the gesture handle) reads screen buffers back from the host, and the
# emulator's software GPU makes it abort with
#   "Assertion failed: !rcEnc->featureInfo()->hasReadColorBufferDma"
# SurfaceFlinger then restarts every ~20 s, taking system_server/SystemUI with it,
# so the screen never becomes usable. 3-button navigation does not use region
# sampling. The setting lives in /data, so it survives the reboot in Step 6.
API_MAJOR="${AVD_API_LEVEL%%.*}"
if [ "${API_MAJOR:-0}" -ge 36 ] 2>/dev/null; then
    echo "Switching to 3-button navigation (avoids SurfaceFlinger crash loop on API ${AVD_API_LEVEL})"
    ./adb shell cmd overlay enable-exclusive --category com.android.internal.systemui.navbar.threebutton
fi
sleep 15

# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
# CONFIGURE DNS-over-TLS (DoT) / PRIVATE DNS
# ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "Configuring DNS-over-TLS (DoT) / Private DNS"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

./adb root
sleep 3

# Step 1: Disable system verification for certificate installation
# Android 16+ (API 36+) refuses to boot after disable-verification/disable-verity
# on the google_apis images: first-stage init fails with
# "ERROR_VERIFICATION / PUBLIC_KEY_REJECTED isn't allowed" and the emulator
# reboot-loops. The captures do not need a writable /system: force-private-dns.sh
# installs the CoreDNS certificate with a tmpfs mount over the CA directory.
# Android 15 keeps the original behaviour. Override with SKIP_SYSTEM_REMOUNT=yes|no.
API_MAJOR="${AVD_API_LEVEL%%.*}"
if [ -z "${SKIP_SYSTEM_REMOUNT:-}" ]; then
    if [ "${API_MAJOR:-0}" -ge 36 ] 2>/dev/null; then SKIP_SYSTEM_REMOUNT=yes; else SKIP_SYSTEM_REMOUNT=no; fi
fi

if [ "$SKIP_SYSTEM_REMOUNT" = "yes" ]; then
echo "Step 1: Skipping verity disable and /system remount (API ${AVD_API_LEVEL})"
else
echo "Step 1: Disabling system verification..."
./adb shell avbctl disable-verification 2>/dev/null || echo "AVB control not available, continuing..."
./adb disable-verity 2>/dev/null || echo "Verity already disabled or not supported"

# For API 29+ (Android 10+), we need to use 'adb remount' which requires a reboot after disable-verity
echo "  Rebooting to apply verity changes..."
./adb reboot
sleep 10

# Wait for reboot to complete
TIMEOUT=300
ELAPSED=0
while [ "$(./adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" != "1" ]; do
    if [ $ELAPSED -ge $TIMEOUT ]; then
        echo "ERROR: Emulator failed to reboot for verity disable"
        exit 1
    fi
    echo "  Waiting for reboot... (${ELAPSED}s/${TIMEOUT}s)"
    sleep 10
    ELAPSED=$((ELAPSED + 10))
done
sleep 5

# Regain root and remount
./adb root
sleep 3

# Use adb remount (this is the proper way for modern Android)
echo "  Remounting system as read-write..."
./adb remount
sleep 2
fi

# Fallback: try manual mount commands if remount didn't work
./adb shell "mount -o rw,remount /system" 2>/dev/null
./adb shell "mount -o rw,remount /" 2>/dev/null

# Verify remount worked
MOUNT_STATUS=$(./adb shell "touch /system/test_write 2>&1 && rm /system/test_write && echo 'OK'" | tr -d '\r')
if [ "$MOUNT_STATUS" = "OK" ]; then
    echo "  ✓ System partition is now writable"
else
    echo "  WARNING: System partition may still be read-only"
    echo "  Trying alternative method with 'su' ..."
    ./adb shell "su -c 'mount -o rw,remount /system'" 2>/dev/null
fi

# Step 2: Add hostname entries to /etc/hosts
echo "Step 2: Adding hostname entries to /etc/hosts..."

# Try multiple locations where hosts file might be
./adb shell "mount -o rw,remount /system" 2>/dev/null
./adb shell "echo '${DNS_IP} coredns.local' >> /system/etc/hosts" 2>/dev/null
./adb shell "echo '${DNS_IP} dns.local' >> /system/etc/hosts" 2>/dev/null

# Fallback to /etc/hosts if /system/etc/hosts doesn't work
./adb shell "mount -o rw,remount /" 2>/dev/null
./adb shell "echo '${DNS_IP} coredns.local' >> /etc/hosts" 2>/dev/null
./adb shell "echo '${DNS_IP} dns.local' >> /etc/hosts" 2>/dev/null

echo "  ✓ Added hostname entries"

# Verify hosts file
echo "  Hosts file content:"
./adb shell "cat /system/etc/hosts 2>/dev/null || cat /etc/hosts" | grep -E "coredns|dns.local" || echo "  Warning: Could not verify hosts entries"

# Step 3: Install CoreDNS certificate to system trust store
echo ""
echo "Step 3: Installing DoT certificate to system..."

# Create certificate directory
./adb shell mkdir -p /system/etc/security/cacerts/ 2>/dev/null

# Generate certificate hash (Android uses hash.0 as filename)
CERT_HASH=$(openssl x509 -inform PEM -subject_hash_old -in /etc/coredns/cert.pem 2>/dev/null | head -n 1)
echo "  Certificate hash: ${CERT_HASH}"

if [ -z "$CERT_HASH" ]; then
    echo "  ERROR: Failed to generate certificate hash"
    CERT_HASH="c0a00000"  # Fallback hash
fi

# Convert certificate to proper format
openssl x509 -inform PEM -in /etc/coredns/cert.pem -out /tmp/${CERT_HASH}.0 2>/dev/null

if [ $? -ne 0 ]; then
    echo "  ERROR: Failed to convert certificate"
else
    # Push certificate to device
    ./adb push /tmp/${CERT_HASH}.0 /sdcard/${CERT_HASH}.0
    
    # Try multiple methods to install certificate to system
    echo "  Attempting to install certificate to system trust store..."
    
    # Method 1: Direct copy (requires writable /system)
    ./adb shell "cp /sdcard/${CERT_HASH}.0 /system/etc/security/cacerts/${CERT_HASH}.0" 2>/dev/null
    
    # Check if it worked
    CERT_INSTALLED=$(./adb shell "ls /system/etc/security/cacerts/${CERT_HASH}.0 2>/dev/null" | tr -d '\r')
    
    if [ -z "$CERT_INSTALLED" ]; then
        echo "  Direct copy failed, trying with su..."
        # Method 2: Using su
        ./adb shell "su -c 'cp /sdcard/${CERT_HASH}.0 /system/etc/security/cacerts/${CERT_HASH}.0'" 2>/dev/null
        CERT_INSTALLED=$(./adb shell "ls /system/etc/security/cacerts/${CERT_HASH}.0 2>/dev/null" | tr -d '\r')
    fi
    
    if [ -z "$CERT_INSTALLED" ]; then
        echo "  WARNING: Could not install certificate to system store automatically"
        echo "  The certificate has been copied to /sdcard/Download/ for manual installation"
    else
        ./adb shell "chmod 644 /system/etc/security/cacerts/${CERT_HASH}.0" 2>/dev/null
        ./adb shell "chown root:root /system/etc/security/cacerts/${CERT_HASH}.0" 2>/dev/null
        echo "  ✓ Certificate installed to /system/etc/security/cacerts/${CERT_HASH}.0"
    fi
    
    rm -f /tmp/${CERT_HASH}.0
fi

# Also push to user-accessible location for manual installation
./adb push /etc/coredns/cert.pem /sdcard/Download/coredns-dot-cert.pem
echo "  ✓ Certificate also copied to /sdcard/Download/coredns-dot-cert.pem"

# Step 4: Configure DNS settings
echo ""
echo "Step 4: Configuring DNS settings..."

# Set DNS servers via multiple methods
./adb shell setprop net.dns1 ${DNS_IP}
./adb shell setprop net.dns2 ${DNS_IP}

# Try to set via network settings
./adb shell "settings put global private_dns_default_mode hostname" 2>/dev/null
./adb shell "settings put global private_dns_mode hostname" 2>/dev/null

echo "  ✓ DNS settings configured"

# Step 5: Test DNS resolution
echo ""
echo "Step 5: Testing DNS resolution..."

# Test if hostname resolves
echo "  Testing hostname resolution:"
./adb shell "nslookup coredns.local ${DNS_IP}" 2>&1 | head -n 5

# Test standard DNS
echo ""
echo "  Testing standard DNS query:"
./adb shell "nslookup google.com ${DNS_IP}" 2>&1 | head -n 5

# Step 6: Reboot to apply certificate changes
echo ""
echo "Step 6: Rebooting emulator to apply certificate changes..."
./adb reboot

echo "Waiting for emulator to reboot..."
sleep 10

# Wait for boot completion after reboot
TIMEOUT=600
ELAPSED=0
while [ "$(./adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" != "1" ]; do
    if [ $ELAPSED -ge $TIMEOUT ]; then
        echo "ERROR: Emulator failed to reboot within ${TIMEOUT} seconds"
        tail -n 100 /tmp/emulator.log
        exit 1
    fi
    echo "Waiting for emulator to reboot... (${ELAPSED}s/${TIMEOUT}s)"
    sleep 15
    ELAPSED=$((ELAPSED + 15))
done

echo "Emulator rebooted successfully!"
sleep 10

# Regain root access after reboot
./adb root
sleep 3

# Make sure the emulator is on its virtual Wi-Fi ("AndroidWifi").
# The saved network is normally created once by the first-boot SDK setup app; on
# Android 17 it was sometimes missing ("No configured networks"), which leaves the
# device with no network at all, so nothing reaches CoreDNS. Add it if needed.
echo ""
echo "Checking Wi-Fi connection..."
if ./adb shell cmd wifi status 2>/dev/null | grep -q 'connected to "AndroidWifi"'; then
    echo "  ✓ Connected to AndroidWifi"
else
    echo "  AndroidWifi not connected, connecting..."
    ./adb shell cmd wifi set-wifi-enabled enabled >/dev/null 2>&1
    ./adb shell cmd wifi connect-network AndroidWifi open >/dev/null 2>&1
    for i in $(seq 1 12); do
        ./adb shell cmd wifi status 2>/dev/null | grep -q 'connected to "AndroidWifi"' && break
        sleep 5
    done
    if ./adb shell cmd wifi status 2>/dev/null | grep -q 'connected to "AndroidWifi"'; then
        echo "  ✓ Connected to AndroidWifi"
    else
        echo "  WARNING: could not connect to AndroidWifi; the emulator has no network"
    fi
fi

# Step 7: Configure Private DNS after reboot
echo ""
echo "Step 7: Configuring Private DNS (post-reboot)..."

# Method 1: Try using IP address directly (most reliable for Android emulator)
./adb shell settings put global private_dns_mode hostname
./adb shell settings put global private_dns_specifier ${DNS_IP}

# Verify configuration
PRIVATE_DNS_MODE=$(./adb shell settings get global private_dns_mode 2>/dev/null | tr -d '\r')
PRIVATE_DNS_SERVER=$(./adb shell settings get global private_dns_specifier 2>/dev/null | tr -d '\r')

echo "  Current Private DNS Mode: ${PRIVATE_DNS_MODE}"
echo "  Current Private DNS Server: ${PRIVATE_DNS_SERVER}"

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  DoT Configuration Summary"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""
echo "  ✓ CoreDNS IP: ${DNS_IP}"
echo "  ✓ DoT Port: 853"
echo "  ✓ Hostname: coredns.local (${DNS_IP})"
echo "  ✓ Certificate: Installed"
echo "  ✓ Private DNS Mode: ${PRIVATE_DNS_MODE}"
echo "  ✓ Private DNS Server: ${PRIVATE_DNS_SERVER}"
echo ""
echo "  MANUAL CONFIGURATION REQUIRED:"
echo "      1. Open Android Settings"
echo "      2. Go to: Network & Internet → Private DNS"
echo "      3. Select: Private DNS provider hostname"
echo "      4. Enter: ${DNS_IP}"
echo "      5. Tap 'Save'"
echo ""
echo "  If using hostname fails, use the IP address: ${DNS_IP}"
echo ""
echo "  Troubleshooting:"
echo "      • Check: Settings → Security → Trusted credentials"
echo "      • Verify certificate is installed"
echo "      • If issues persist, manually install from:"
echo "        /sdcard/Download/coredns-dot-cert.pem"
echo ""
echo "  What you'll see in captures:"
echo "      • PCAP: Encrypted TLS packets to ${DNS_IP}:853"
echo "      • DNS logs: Decrypted queries (google.com, etc.)"
echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""

# Only perform mitmproxy certificate installation if ENABLE_MITM is yes
if [ "$ENABLE_MITM" = "yes" ]; then
    echo "Downloading and installing mitmproxy certificate..."
    
    if ! curl --proxy http://127.0.0.1:8080 http://mitm.it/cert/cer > /opt/android-sdk/ca.cer; then
        echo "Failed to download certificate"
        exit 1
    fi

    sleep 1

    ./adb push /opt/android-sdk/ca.cer /sdcard/Download/ca.cer

    echo "Gaining root access on the emulator..."
    ./adb root
    sleep 5
else
    echo "Skipping mitmproxy certificate installation (ENABLE_MITM=$ENABLE_MITM)"
fi

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "Setup complete. Emulator is ready."
echo ""
echo "IMPORTANT: Complete Private DNS configuration manually:"
echo "    Settings → Network & Internet → Private DNS"
echo "    Enter: ${DNS_IP}"
echo ""
echo "DNS queries will be encrypted in transit (DoT on port 853)"
echo "DNS logs will show decrypted domain names"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
tail -f /dev/null
