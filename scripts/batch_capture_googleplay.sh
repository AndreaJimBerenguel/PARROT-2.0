#!/usr/bin/env bash
set -u

# Batch capture for a list of apps installed directly from Google Play.
# Each app gets its own capture (separate PCAPs, keylog and DNS log),
# produced by installation_and_traffic_capture.sh.
#
# Usage: ./scripts/batch_capture_googleplay.sh <apps.txt> [-a <android_version>] [-u] [-r]
#   <apps.txt>  One app per line: package name or Google Play URL.
#               Empty lines and lines starting with '#' are ignored.
#   -a <ver>    Android version the captures must run on (15, 16 or 17).
#               The batch stops before the first app if the running emulator
#               was deployed with another version, and prints how to deploy it.
#               An app counts as already captured only if it was captured on
#               this version.
#   -u          Uninstall each app after its capture
#   -r          Recapture apps that already have a capture in ./output
#
# The Android version of the emulator (android_version, api_level) is appended
# to the _app-info.txt of every successful capture, with or without -a.

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CAPTURE_SCRIPT="${SCRIPT_DIR}/installation_and_traffic_capture.sh"
OUTPUT_DIR="${SCRIPT_DIR}/output"
CONTAINER_NAME="traffic_capture"
ADB="/opt/android-sdk/platform-tools/adb"

# Android version -> AVD_API_LEVEL used by the Dockerfile / docker-compose.yml.
# Android 17 is published as android-37.0 (there is no plain android-37 image).
declare -A API_LEVELS=( [15]=35 [16]=36 [17]=37.0 )

usage() {
  echo "Usage: $0 <apps.txt> [-a <android_version>] [-u] [-r]"
  echo "  -a <ver>  Android version to capture on: ${!API_LEVELS[*]}"
  echo "  -u        Uninstall each app after its capture"
  echo "  -r        Recapture apps that were already captured"
}

if [ "$#" -lt 1 ] || [ ! -f "$1" ]; then
  usage
  exit 1
fi

LIST_FILE="$1"
shift
UNINSTALL_FLAG=()
RECAPTURE="no"
ANDROID_VERSION=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -u) UNINSTALL_FLAG=(-u) ;;
    -r) RECAPTURE="yes" ;;
    -a)
      shift
      ANDROID_VERSION="${1:-}"
      if [ -z "$ANDROID_VERSION" ] || [ -z "${API_LEVELS[$ANDROID_VERSION]+x}" ]; then
        echo "ERROR: -a needs one of these Android versions: ${!API_LEVELS[*]}"
        exit 1
      fi
      ;;
    *) echo "Unknown option: $1"; usage; exit 1 ;;
  esac
  shift
done

# Check if capture script exists
if [ ! -x "$CAPTURE_SCRIPT" ]; then
  echo "ERROR: Capture script not found or not executable: $CAPTURE_SCRIPT"
  exit 1
fi

# The Android version is fixed when the emulator container is built, so it
# cannot be switched per app: check that the running emulator matches -a.
print_deploy_steps() {
  echo "Deploy the emulator with Android ${ANDROID_VERSION} (API ${API_LEVELS[$ANDROID_VERSION]}) first:"
  echo "  AVD_API_LEVEL=${API_LEVELS[$ANDROID_VERSION]} ./deploy-with-dns.sh"
  echo "  ./setup-traffic-redirect.sh"
  echo "  ./force-private-dns.sh"
  echo "  ./scripts/create_clean_snapshot.sh"
}

if [ -n "$ANDROID_VERSION" ]; then
  EXPECTED_API="${API_LEVELS[$ANDROID_VERSION]}"
  if ! docker ps --format '{{.Names}}' | grep -qx "$CONTAINER_NAME"; then
    echo "ERROR: Emulator container '${CONTAINER_NAME}' is not running."
    print_deploy_steps
    exit 1
  fi
  RUNNING_API=$(docker exec "$CONTAINER_NAME" printenv AVD_API_LEVEL 2>/dev/null | tr -d '\r')
  if [ "$RUNNING_API" != "$EXPECTED_API" ]; then
    echo "ERROR: The running emulator was deployed with AVD_API_LEVEL=${RUNNING_API:-unknown}," \
         "but -a ${ANDROID_VERSION} needs AVD_API_LEVEL=${EXPECTED_API}."
    print_deploy_steps
    exit 1
  fi
  # When the emulator has already booted, also check the version it reports
  DEVICE_VERSION=$(docker exec "$CONTAINER_NAME" "$ADB" shell getprop ro.build.version.release 2>/dev/null | tr -d '\r')
  if [ -n "$DEVICE_VERSION" ] && [ "${DEVICE_VERSION%%.*}" != "$ANDROID_VERSION" ]; then
    echo "ERROR: The emulator reports Android ${DEVICE_VERSION}, not ${ANDROID_VERSION}."
    print_deploy_steps
    exit 1
  fi
fi

# Helper: check if app has already been captured (log file exists in output folder).
# With -a, only captures whose _app-info.txt records that Android version count.
is_already_captured() {
  local log info
  for log in "${OUTPUT_DIR}/${1}"_*_dns-queries.log; do
    [ -e "$log" ] || continue
    [ -z "$ANDROID_VERSION" ] && return 0
    info="${log%_dns-queries.log}_app-info.txt"
    grep -qx "android_version=${ANDROID_VERSION}" "$info" 2>/dev/null && return 0
  done
  return 1
}

# Append the emulator's Android version to the _app-info.txt written by this capture
record_android_version() {
  local pkg="$1" marker="$2" info release sdk
  release=$(docker exec "$CONTAINER_NAME" "$ADB" shell getprop ro.build.version.release 2>/dev/null | tr -d '\r')
  sdk=$(docker exec "$CONTAINER_NAME" "$ADB" shell getprop ro.build.version.sdk 2>/dev/null | tr -d '\r')
  while IFS= read -r info; do
    grep -q '^android_version=' "$info" && continue
    { echo "android_version=${release:-unknown}"; echo "api_level=${sdk:-unknown}"; } >> "$info"
    echo "  Recorded android_version=${release:-unknown} api_level=${sdk:-unknown} in $(basename "$info")"
  done < <(find "$OUTPUT_DIR" -maxdepth 1 -name "${pkg}_*_app-info.txt" -newer "$marker" 2>/dev/null)
}

# Read the whole list first: the capture script reads keys from stdin,
# so the loop must not consume the list file through stdin
mapfile -t RAW_LINES < "$LIST_FILE"
APPS=()
for line in "${RAW_LINES[@]}"; do
  line="${line%%#*}"
  line="$(echo "$line" | tr -d '\r' | xargs)"
  [ -z "$line" ] && continue
  if [[ "$line" == *"id="* ]]; then
    line=$(echo "$line" | sed -E 's/.*[?&]id=([^&]+).*/\1/')
  fi
  APPS+=("$line")
done

if [ ${#APPS[@]} -eq 0 ]; then
  echo "No apps found in ${LIST_FILE}"
  exit 0
fi

BATCH_ID=$(date +"%Y-%m-%d-%H%M")
FAILED_FILE="${OUTPUT_DIR}/batch_${BATCH_ID}_failed.txt"
mkdir -p "$OUTPUT_DIR"
MARKER=$(mktemp)
trap 'rm -f "$MARKER"' EXIT

echo "============================================================"
echo "        BATCH TRAFFIC CAPTURE (GOOGLE PLAY)"
echo "============================================================"
echo "App list:         ${LIST_FILE}"
echo "Total apps:       ${#APPS[@]}"
echo "Android version:  ${ANDROID_VERSION:-not checked (no -a)}$([ -n "$ANDROID_VERSION" ] && echo " (API ${API_LEVELS[$ANDROID_VERSION]})")"
echo "Uninstall after:  $([ ${#UNINSTALL_FLAG[@]} -gt 0 ] && echo yes || echo no)"
echo "Recapture:        ${RECAPTURE}"
echo "Capture Script:   ${CAPTURE_SCRIPT}"
echo "============================================================"
echo ""

# Counters
PROCESSED=0
SKIPPED_CAPTURED=0
SUCCESS=0
FAILED=0
INDEX=0

for pkg_name in "${APPS[@]}"; do
  INDEX=$((INDEX + 1))

  # Skip if already captured (log file exists in output folder)
  if [ "$RECAPTURE" = "no" ] && is_already_captured "$pkg_name"; then
    echo "[SKIP] $pkg_name (already captured${ANDROID_VERSION:+ on Android ${ANDROID_VERSION}})"
    SKIPPED_CAPTURED=$((SKIPPED_CAPTURED + 1))
    continue
  fi

  echo ""
  echo "============================================================"
  echo "[${INDEX}/${#APPS[@]}] Processing: $pkg_name"
  echo "============================================================"

  PROCESSED=$((PROCESSED + 1))
  touch "$MARKER"

  if "$CAPTURE_SCRIPT" "$pkg_name" "${UNINSTALL_FLAG[@]}"; then
    echo "[SUCCESS] Completed capture for $pkg_name"
    record_android_version "$pkg_name" "$MARKER"
    SUCCESS=$((SUCCESS + 1))
  else
    echo "[FAILED] Capture failed for $pkg_name"
    echo "$pkg_name" >> "$FAILED_FILE"
    FAILED=$((FAILED + 1))
  fi

  if [ "$INDEX" -lt "${#APPS[@]}" ]; then
    echo ""
    echo "Press Enter to continue to next app, or Ctrl+C to stop..."
    read -r
  fi
done

echo ""
echo "============================================================"
echo "                    BATCH SUMMARY"
echo "============================================================"
echo "Total apps:        ${#APPS[@]}"
echo "Android version:   ${ANDROID_VERSION:-not checked}"
echo "Already captured:  ${SKIPPED_CAPTURED}"
echo "Processed:         ${PROCESSED}"
echo "  Success:         ${SUCCESS}"
echo "  Failed:          ${FAILED}"
[ "$FAILED" -gt 0 ] && echo "Failed apps list:  ${FAILED_FILE}"
echo "============================================================"
