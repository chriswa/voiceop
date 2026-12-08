#!/bin/bash
# Build the two-app audio spike and install it on the paired iPhone.
#   mobile/spike/install.sh [device name or identifier]
# Needs Local.xcconfig beside this (DEVELOPMENT_TEAM, PRODUCT_BUNDLE_IDENTIFIER)
# and xcodegen (brew install xcodegen).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
cd "$here"
[ -f Local.xcconfig ] || { echo "Local.xcconfig is missing: see the comment in install.sh"; exit 1; }
bundle_id="$(sed -n 's/^[[:space:]]*PRODUCT_BUNDLE_IDENTIFIER[[:space:]]*=[[:space:]]*\([^[:space:]]*\).*/\1/p' Local.xcconfig)"
xcodegen generate --quiet
rm -rf build/Release-iphoneos
xcodebuild -project VoiceOperatorSpike.xcodeproj -target VoiceOperatorSpike -sdk iphoneos -configuration Release \
  -allowProvisioningUpdates -allowProvisioningDeviceRegistration SYMROOT="$here/build" build \
  | grep -E "error:|BUILD (SUCCEEDED|FAILED)" || true
app="$here/build/Release-iphoneos/VoiceOperatorSpike.app"
codesign --verify "$app" 2>/dev/null || { echo "Build or signing failed; see the errors above."; exit 1; }
# Never guessed among several devices (an iPad, a spare phone): the one phone with
# Spaceterm's app on it, as the spike runs beside it, or the one named.
device="${1:-}"
if [ -z "$device" ]; then
  matches=()
  for id in $(xcrun devicectl list devices 2>/dev/null | awk '/physical/ && /iPhone/ && /connected|available/ {for (i = 1; i <= NF; i++) if ($i ~ /^[0-9A-F]{8}-[0-9A-F]+$/) print $i}'); do
    if xcrun devicectl device info apps --device "$id" 2>/dev/null | grep -q "spaceterm"; then matches+=("$id"); fi
  done
  if [ "${#matches[@]}" -ne 1 ]; then
    echo "Built $app. Found ${#matches[@]} reachable iPhones with Spaceterm on them; name the one to use:"
    echo "  $0 <device identifier>   (xcrun devicectl list devices)"
    exit 2
  fi
  device="${matches[0]}"
fi
xcrun devicectl device install app --device "$device" "$app" >/dev/null
xcrun devicectl device process launch --device "$device" --terminate-existing "$bundle_id" >/dev/null 2>&1 || true
echo "Installed on $device."
