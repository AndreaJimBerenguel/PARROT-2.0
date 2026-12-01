#!/usr/bin/env bash
set -uo pipefail

################################
# Save a clean emulator snapshot ("clean") used to reset the emulator
# before every app capture in the batch.
#
# Run it ONCE after deploying, when the emulator is fully configured:
#   ./deploy-with-dns.sh
#   ./setup-traffic-redirect.sh
#   ./force-private-dns.sh
#   ./scripts/create_clean_snapshot.sh
#
# The snapshot lives inside the traffic_capture container: it must be
# created again whenever the container is recreated.
# Container-level routing (setup-traffic-redirect.sh) is NOT part of the
# snapshot and is checked separately before every capture.
################################

CONTAINER_NAME="traffic_capture"
DNS_CONTAINER="dns_server"
ADB="/opt/android-sdk/platform-tools/adb"
SNAPSHOT_NAME="${1:-clean}"

adb_cmd() {
    docker exec "$CONTAINER_NAME" "$ADB" "$@"
}

if ! docker ps --format '{{.Names}}' | grep -qx "$CONTAINER_NAME"; then
    echo "ERROR: Emulator container '$CONTAINER_NAME' is not running. Run: ./deploy-with-dns.sh"
    exit 1
fi

if [ "$(adb_cmd shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" != "1" ]; then
    echo "ERROR: Emulator is not fully booted yet"
    exit 1
fi

adb_cmd root > /dev/null 2>&1
sleep 3

echo "Checking emulator configuration..."
DNS_IP=$(docker inspect -f '{{range.NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$DNS_CONTAINER")
PRIVATE_DNS_MODE=$(adb_cmd shell settings get global private_dns_mode | tr -d '\r')
PRIVATE_DNS_SPEC=$(adb_cmd shell settings get global private_dns_specifier | tr -d '\r')
echo "  Private DNS: mode=${PRIVATE_DNS_MODE} specifier=${PRIVATE_DNS_SPEC} (CoreDNS: ${DNS_IP})"
if [ "$PRIVATE_DNS_SPEC" != "$DNS_IP" ]; then
    echo "WARNING: Private DNS does not point to CoreDNS. Run ./force-private-dns.sh first."
    read -r -p "Save the snapshot anyway? [y/N] " answer
    [ "$answer" = "y" ] || exit 1
fi

THIRD_PARTY=$(adb_cmd shell pm list packages -3 | tr -d '\r' | sed 's/^package://')
if [ -n "$THIRD_PARTY" ]; then
    echo "WARNING: Third-party apps installed (they will be part of the snapshot):"
    echo "$THIRD_PARTY" | sed 's/^/    /'
    read -r -p "Save the snapshot anyway? [y/N] " answer
    [ "$answer" = "y" ] || exit 1
fi

echo "Preparing the emulator for automated interaction..."
# No animations: faster and more deterministic UI for the monkey
adb_cmd shell settings put global window_animation_scale 0
adb_cmd shell settings put global transition_animation_scale 0
adb_cmd shell settings put global animator_duration_scale 0
# Keep the screen on and unlocked during the captures
adb_cmd shell settings put system screen_off_timeout 2147483647
adb_cmd shell svc power stayon true
adb_cmd shell locksettings set-disabled true > /dev/null 2>&1
adb_cmd shell input keyevent KEYCODE_WAKEUP
adb_cmd shell input keyevent KEYCODE_HOME
sleep 2

echo "Saving snapshot '${SNAPSHOT_NAME}'..."
OUTPUT=$(adb_cmd emu avd snapshot save "$SNAPSHOT_NAME" 2>&1 | tr -d '\r')
echo "$OUTPUT"
if echo "$OUTPUT" | grep -qi "KO"; then
    echo "ERROR: Snapshot could not be saved"
    exit 1
fi

if adb_cmd emu avd snapshot list 2>/dev/null | tr -d '\r' | grep -qw "$SNAPSHOT_NAME"; then
    echo "✓ Snapshot '${SNAPSHOT_NAME}' saved"
else
    echo "ERROR: Snapshot '${SNAPSHOT_NAME}' not found after saving"
    exit 1
fi
