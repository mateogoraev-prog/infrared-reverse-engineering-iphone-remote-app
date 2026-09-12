#!/bin/zsh
# Copy IRDongleLab's persistent diagnostic log from the connected iPhone into
# the repository root. Safe to run while the app is open after finishing a test.

set -e
set -u
set -o pipefail

SCRIPT_DIR="${0:A:h}"
REPO_DIR="${SCRIPT_DIR:h}"
BUNDLE_ID="${BUNDLE_ID:-productninja.IRDongleLab}"
DEVICE_UUID="${DEVICE_UUID:-${IPHONE_PRO_MAX17_DEVICE_UUID:-REPLACE-WITH-YOUR-DEVICE-UUID}}"
DESTINATION="${1:-${REPO_DIR}/irdongle_diagnostics.log}"

command -v xcrun >/dev/null || { print -u2 "xcrun not found"; exit 1; }

xcrun devicectl device copy from \
  --device "$DEVICE_UUID" \
  --domain-type appDataContainer \
  --domain-identifier "$BUNDLE_ID" \
  --source "Documents/irdongle_diagnostics.log" \
  --destination "$DESTINATION"

print "Diagnostics copied to: $DESTINATION"
