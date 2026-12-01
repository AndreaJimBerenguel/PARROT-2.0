#!/usr/bin/env bash
set -uo pipefail

################################
# Download an app directly from Google Play (apkeep) and install it
# in the emulator running in the traffic_capture container.
#
# Input parameters:
#   * package name (com.example.app) or Google Play URL
#     (https://play.google.com/store/apps/details?id=com.example.app)
#   * optional flag -f: download and reinstall even if already installed
#
# The APKs (base + splits) are stored in ./APK/googleplay/<package>/,
# which is mounted in the emulator container as /APK/googleplay/<package>/.
#
# Credentials are read from ./googleplay.conf (see setup_googleplay.sh)
# or from the GP_EMAIL / GP_AAS_TOKEN environment variables.
#
# Exit codes: 0 installed (or already installed), 1 error
################################

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CONTAINER_NAME="traffic_capture"
ADB="/opt/android-sdk/platform-tools/adb"
CONF_FILE="${ROOT_DIR}/googleplay.conf"
APKEEP_BIN="${APKEEP_BIN:-${ROOT_DIR}/tools/apkeep}"

if [ "$#" -lt 1 ]; then
    echo "Usage: $0 <package_name|play_store_url> [-f]"
    exit 1
fi

# Accept both package names and Play Store URLs
APP_ARG="$1"
if [[ "$APP_ARG" == *"id="* ]]; then
    PKG=$(echo "$APP_ARG" | sed -E 's/.*[?&]id=([^&]+).*/\1/')
else
    PKG="$APP_ARG"
fi
FORCE="no"
[ "${2:-}" = "-f" ] && FORCE="yes"

if ! [[ "$PKG" =~ ^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)+$ ]]; then
    echo "ERROR: '$PKG' is not a valid package name"
    exit 1
fi

# Load credentials (environment variables take precedence)
ENV_EMAIL="${GP_EMAIL:-}"
ENV_TOKEN="${GP_AAS_TOKEN:-}"
[ -f "$CONF_FILE" ] && source "$CONF_FILE"
GP_EMAIL="${ENV_EMAIL:-${GP_EMAIL:-}}"
GP_AAS_TOKEN="${ENV_TOKEN:-${GP_AAS_TOKEN:-}}"

if [ ! -x "$APKEEP_BIN" ]; then
    APKEEP_BIN=$(command -v apkeep || true)
fi
if [ -z "$APKEEP_BIN" ]; then
    echo "ERROR: apkeep not found. Run: ./scripts/setup_googleplay.sh"
    exit 1
fi
if [ -z "$GP_EMAIL" ] || [ -z "$GP_AAS_TOKEN" ]; then
    echo "ERROR: Google Play credentials not configured."
    echo "Run: ./scripts/setup_googleplay.sh <email> <oauth_token>"
    exit 1
fi

is_installed() {
    docker exec "$CONTAINER_NAME" "$ADB" shell pm list packages "$PKG" 2>/dev/null \
        | tr -d '\r' | grep -Fxq "package:${PKG}"
}

if [ "$FORCE" = "no" ] && is_installed; then
    echo "✓ ${PKG} is already installed in the emulator, skipping Google Play download"
    exit 0
fi

# Download from Google Play
HOST_DIR="${ROOT_DIR}/APK/googleplay/${PKG}"
CONTAINER_DIR="/APK/googleplay/${PKG}"
rm -rf "$HOST_DIR"
mkdir -p "$HOST_DIR"

APKEEP_OPTS="split_apk=true"
[ -n "${GP_DEVICE:-}" ] && APKEEP_OPTS="${APKEEP_OPTS},device=${GP_DEVICE}"
[ -n "${GP_LOCALE:-}" ] && APKEEP_OPTS="${APKEEP_OPTS},locale=${GP_LOCALE}"

echo "Downloading ${PKG} from Google Play..."
if ! "$APKEEP_BIN" -a "$PKG" -d google-play -o "$APKEEP_OPTS" \
        -e "$GP_EMAIL" -t "$GP_AAS_TOKEN" "$HOST_DIR"; then
    echo "ERROR: apkeep failed to download ${PKG}"
    exit 1
fi

# apkeep stores split APKs in a subfolder, so collect every APK it produced
mapfile -t APK_FILES < <(cd "$HOST_DIR" && find . -type f -name '*.apk' | sed 's|^\./||' | sort)
if [ "${#APK_FILES[@]}" -eq 0 ]; then
    echo "ERROR: No APK downloaded for ${PKG} (paid, region-locked or not available for this device profile?)"
    exit 1
fi

echo "Downloaded ${#APK_FILES[@]} APK file(s):"
CONTAINER_APKS=()
for f in "${APK_FILES[@]}"; do
    echo "  - $f"
    CONTAINER_APKS+=("${CONTAINER_DIR}/${f}")
done

echo "Installing ${PKG} in the emulator..."
if [ "${#CONTAINER_APKS[@]}" -eq 1 ]; then
    docker exec "$CONTAINER_NAME" "$ADB" install -r "${CONTAINER_APKS[0]}"
else
    docker exec "$CONTAINER_NAME" "$ADB" install-multiple -r "${CONTAINER_APKS[@]}"
fi

if ! is_installed; then
    echo "ERROR: ${PKG} was not installed"
    exit 1
fi

VERSION=$(docker exec "$CONTAINER_NAME" "$ADB" shell dumpsys package "$PKG" 2>/dev/null \
    | tr -d '\r' | grep -m1 -E 'versionName=' | sed 's/^ *//')
echo "✓ ${PKG} installed from Google Play (${VERSION:-version unknown})"
