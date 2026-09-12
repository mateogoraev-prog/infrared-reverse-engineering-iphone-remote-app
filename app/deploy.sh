#!/bin/zsh
# deploy.sh — paranoid build + install + launch of IRDongleLab over the network.
# Run from the project directory (the folder containing IRDongleLab.xcodeproj).
#
#   ./deploy.sh
#
# Override any of these on the command line if needed:
#   SCHEME=IRDongleLab BUNDLE_ID=productninja.IRDongleLab ./deploy.sh
#   DEVICE_UUID=REPLACE-WITH-YOUR-DEVICE-UUID... ./deploy.sh
#
# It stops at the first failure and tells you exactly what broke.

set -e
set -u
set -o pipefail

# ---- config (overridable via env) -------------------------------------------
SCHEME="${SCHEME:-IRDongleLab}"
CONFIG="${CONFIG:-Debug}"
BUNDLE_ID="${BUNDLE_ID:-productninja.IRDongleLab}"
SRC="${SRC:-IRDongleLab/ContentView.swift}"
BUILD_DIR="${BUILD_DIR:-./build}"
# Prefer an explicit env var; fall back to the known 17 Pro Max UUID.
DEVICE_UUID="${DEVICE_UUID:-${IPHONE_PRO_MAX17_DEVICE_UUID:-REPLACE-WITH-YOUR-DEVICE-UUID}}"

# ---- pretty logging ---------------------------------------------------------
autoload -U colors && colors 2>/dev/null || true
step() { print -P "%F{cyan}==>%f $*"; }
ok()   { print -P "%F{green}OK%f  $*"; }
die()  { print -P "%F{red}FAIL%f $*"; exit 1; }

# ---- 0. sanity checks -------------------------------------------------------
step "Preflight"
command -v xcodebuild >/dev/null || die "xcodebuild not found (is Xcode installed / xcode-select set?)"
command -v xcrun >/dev/null      || die "xcrun not found"
[[ -e "${SCHEME}.xcodeproj" || -e "${SCHEME}.xcworkspace" ]] || \
  ls *.xcodeproj >/dev/null 2>&1 || die "no .xcodeproj here — cd into the project directory first"
[[ -f "$SRC" ]] || die "source file not found: $SRC (set SRC=path/to/ContentView.swift)"
ok "tools present, project and source found"

# ---- 1. guarantee 'import Combine' ------------------------------------------
step "Ensuring 'import Combine' is present in $SRC"
if grep -q '^import Combine' "$SRC"; then
  ok "import Combine already there"
else
  if grep -q '^import ExternalAccessory' "$SRC"; then
    sed -i '' '/^import ExternalAccessory/a\
import Combine
' "$SRC"
  else
    sed -i '' '/^import SwiftUI/a\
import Combine
' "$SRC"
  fi
  grep -q '^import Combine' "$SRC" || die "failed to insert import Combine"
  ok "inserted import Combine"
fi

# ---- 2. confirm this is the Raw-button build --------------------------------
step "Verifying the Raw-replay code is in the source"
if grep -q 'buildTransmitChunksRaw' IRDongleLab/*.swift; then
  ok "buildTransmitChunksRaw found (Raw path present)"
else
  print -P "%F{yellow}WARN%f buildTransmitChunksRaw not found — this looks like an older file."
  print -P "     Continuing anyway, but the purple Raw button may be missing."
fi

# ---- 3. device reachability -------------------------------------------------
step "Checking device $DEVICE_UUID is reachable"
DEV_STATE=$(xcrun devicectl list devices 2>/dev/null | grep "$DEVICE_UUID" || true)
if [[ -z "$DEV_STATE" ]]; then
  die "device $DEVICE_UUID not listed. Wake+unlock the phone, same Wi-Fi as this Mac, then retry."
fi
print "     $DEV_STATE"
if print "$DEV_STATE" | grep -qi 'unavailable'; then
  print -P "%F{yellow}WARN%f device shows 'unavailable'. Trying to wake the tunnel..."
  xcrun devicectl device info details --device "$DEVICE_UUID" >/dev/null 2>&1 || true
  sleep 3
  DEV_STATE=$(xcrun devicectl list devices 2>/dev/null | grep "$DEVICE_UUID" || true)
  print "     $DEV_STATE"
  print "$DEV_STATE" | grep -qi 'unavailable' && \
    die "device still unavailable. Unlock it, keep screen on, confirm Wi-Fi, then rerun."
fi
ok "device reachable"

# ---- 4. build (generic iOS, no device-lookup hang) --------------------------
step "Building ($SCHEME / $CONFIG) — log at $BUILD_DIR/last_build.log"
mkdir -p "$BUILD_DIR"
set +e
xcodebuild \
  -scheme "$SCHEME" \
  -configuration "$CONFIG" \
  -sdk iphoneos \
  -destination "generic/platform=iOS" \
  -allowProvisioningUpdates \
  -derivedDataPath "$BUILD_DIR" \
  build 2>&1 | tee "$BUILD_DIR/last_build.log" | \
  grep -E 'error:|warning:|BUILD (SUCCEEDED|FAILED)|Compiling|CodeSign' 
BUILD_RC=${pipestatus[1]}
set -e
if [[ $BUILD_RC -ne 0 ]]; then
  print -P "%F{red}--- build errors ---%f"
  grep -E 'error:' "$BUILD_DIR/last_build.log" | head -30
  die "build failed (rc=$BUILD_RC). Full log: $BUILD_DIR/last_build.log"
fi
ok "build succeeded"

# ---- 5. locate the .app -----------------------------------------------------
step "Locating built .app"
APP=$(ls -d "$BUILD_DIR"/Build/Products/${CONFIG}-iphoneos/*.app 2>/dev/null | head -1)
[[ -n "$APP" && -d "$APP" ]] || die "could not find built .app under $BUILD_DIR"
ok "app: $APP"

# ---- 6. install -------------------------------------------------------------
step "Installing to device"
xcrun devicectl device install app --device "$DEVICE_UUID" "$APP" || \
  die "install failed. If it mentions trust/signing, open the app once on the phone and Trust the developer."
ok "installed"

# ---- 7. launch --------------------------------------------------------------
step "Launching $BUNDLE_ID"
if xcrun devicectl device process launch --device "$DEVICE_UUID" "$BUNDLE_ID" >/dev/null 2>&1; then
  ok "launched — pick up the phone, plug in the dongle, and test the purple Raw button"
else
  print -P "%F{yellow}WARN%f auto-launch failed (harmless). Tap the app on the phone to open it."
fi

print -P "%F{green}DONE.%f"
