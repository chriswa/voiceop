#!/bin/bash
# Build the Voice Operator phone app, and hand it to the phone the way that
# never interrupts the user:
#
#   mobile/app/install.sh [device identifier]        build and stage it: the app
#       shows "Update ready", and installs when the user taps Install (the Mac
#       runs the install then, `PhoneUpdate` in Voice Operator), so nothing is
#       replaced mid-dictation (December 7: twice).
#   mobile/app/install.sh --now [device identifier]  build and install at once:
#       the first install, or an app too old to offer updates.
#
# Needs Local.xcconfig beside this (DEVELOPMENT_TEAM, PRODUCT_BUNDLE_IDENTIFIER)
# and xcodegen (brew install xcodegen).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
cd "$here"
now=false
if [ "${1:-}" = "--now" ]; then now=true; shift; fi
[ -f Local.xcconfig ] || { echo "Local.xcconfig is missing: see the comment in install.sh"; exit 1; }
bundle_id="$(sed -n 's/^[[:space:]]*PRODUCT_BUNDLE_IDENTIFIER[[:space:]]*=[[:space:]]*\([^[:space:]]*\).*/\1/p' Local.xcconfig)"
# Every build its own version, so the app can tell a staged update from itself.
version="$(date +%Y%m%d%H%M%S)"
# The app's own tailnet node is libtailscale, built from Go once and kept in build/libtailscale
# until its pinned commit changes.
"$here/libtailscale.sh"
xcodegen generate --quiet
rm -rf build/Release-iphoneos
xcodebuild -project VoiceOperatorMobile.xcodeproj -target VoiceOperatorMobile -sdk iphoneos -configuration Release \
  -allowProvisioningUpdates -allowProvisioningDeviceRegistration SYMROOT="$here/build" CURRENT_PROJECT_VERSION="$version" build \
  | grep -E "error:|BUILD (SUCCEEDED|FAILED)" || true
app="$here/build/Release-iphoneos/Voice Operator.app"
codesign --verify "$app" 2>/dev/null || { echo "Build or signing failed; see the errors above."; exit 1; }

# Never guessed among several devices (an iPad, a spare phone): the one phone with
# Spaceterm's app on it, or the one named.
device="${1:-}"
if [ -z "$device" ]; then
  matches=()
  for id in $(xcrun devicectl list devices 2>/dev/null | awk '/physical/ && /iPhone/ && /connected|available/ {for (i = 1; i <= NF; i++) if ($i ~ /^[0-9A-F]{8}-[0-9A-F]+$/) print $i}'); do
    if xcrun devicectl device info apps --device "$id" 2>/dev/null | grep -q "spaceterm"; then matches+=("$id"); fi
  done
  if [ "${#matches[@]}" -ne 1 ]; then
    echo "Built $app. Found ${#matches[@]} reachable iPhones with Spaceterm on them; name the one to use:"
    echo "  $0 [--now] <device identifier>   (xcrun devicectl list devices)"
    exit 2
  fi
  device="${matches[0]}"
fi

if $now; then
  xcrun devicectl device install app --device "$device" "$app" >/dev/null
  xcrun devicectl device process launch --device "$device" --terminate-existing "$bundle_id" >/dev/null 2>&1 || true
  echo "Installed on $device (version $version)."
  exit 0
fi

# Staged where Voice Operator looks (`PhoneUpdate`): the app, and what to install it on.
stage="$HOME/Library/Application Support/VoiceOperator/phone-update"
mkdir -p "$stage"
rm -f "$stage/update.json"
rm -rf "$stage/Voice Operator.app"
cp -R "$app" "$stage/"
printf '{"version":"%s","device":"%s","bundle":"%s"}\n' "$version" "$device" "$bundle_id" > "$stage/update.tmp"
mv "$stage/update.tmp" "$stage/update.json"
echo "Staged version $version for $device: the app shows Update ready, and installs when you tap Install."
