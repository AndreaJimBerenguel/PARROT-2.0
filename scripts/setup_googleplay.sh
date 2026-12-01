#!/usr/bin/env bash
set -euo pipefail

################################
# One-time setup to download apps directly from Google Play.
#
#   1. Downloads the apkeep binary (EFF) into ./tools/apkeep
#   2. Exchanges a one-time Google OAuth token for a reusable AAS token
#      and stores the credentials in ./googleplay.conf (git-ignored)
#
# Usage:
#   ./scripts/setup_googleplay.sh                       # only install apkeep
#   ./scripts/setup_googleplay.sh <email> <oauth_token> # install + get AAS token
#
# How to obtain the oauth_token (it can only be used ONCE):
#   - Open https://accounts.google.com/EmbeddedSetup in a browser
#   - Open the developer tools, "Network" tab, and log in
#   - Accept the Terms of Service if asked
#   - Select the last request to accounts.google.com -> "Cookies" tab
#   - Copy the value of the "oauth_token" cookie (starts with "oauth2_4/")
#
# Use a dedicated Google account for the captures, not a personal one.
################################

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TOOLS_DIR="${ROOT_DIR}/tools"
APKEEP_BIN="${TOOLS_DIR}/apkeep"
CONF_FILE="${ROOT_DIR}/googleplay.conf"
APKEEP_URL="https://github.com/EFForg/apkeep/releases/latest/download/apkeep-x86_64-unknown-linux-gnu"

mkdir -p "$TOOLS_DIR"

if [ -x "$APKEEP_BIN" ]; then
    echo "✓ apkeep already installed: $APKEEP_BIN"
else
    echo "Downloading apkeep..."
    curl -fL "$APKEEP_URL" -o "$APKEEP_BIN"
    chmod +x "$APKEEP_BIN"
    echo "✓ apkeep installed: $APKEEP_BIN"
fi
"$APKEEP_BIN" --version || true

if [ "$#" -lt 2 ]; then
    echo ""
    echo "To configure the Google account run:"
    echo "  $0 <email> <oauth_token>"
    exit 0
fi

GP_EMAIL="$1"
OAUTH_TOKEN="$2"

echo ""
echo "Requesting AAS token for ${GP_EMAIL}..."
AAS_OUTPUT=$("$APKEEP_BIN" -e "$GP_EMAIL" --oauth-token "$OAUTH_TOKEN" 2>&1)
GP_AAS_TOKEN=$(echo "$AAS_OUTPUT" | grep -oE 'aas_et/[A-Za-z0-9_=./+-]+' | head -1)

if [ -z "$GP_AAS_TOKEN" ]; then
    echo "ERROR: Could not obtain AAS token. apkeep output:"
    echo "$AAS_OUTPUT"
    exit 1
fi

cat > "$CONF_FILE" <<EOF
# Google Play credentials for apkeep (do NOT commit this file)
GP_EMAIL="${GP_EMAIL}"
GP_AAS_TOKEN="${GP_AAS_TOKEN}"
# Optional apkeep device profile / locale (see apkeep USAGE-google-play.md)
GP_DEVICE=""
GP_LOCALE=""
EOF
chmod 600 "$CONF_FILE"

echo "✓ Credentials saved to $CONF_FILE"
