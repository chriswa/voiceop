#!/bin/bash
# Build libtailscale for the iPhone, for the app's own tailnet node
# (VoiceOperator/TailnetNode.swift): a tailnet the phone joins by itself,
# beside whatever the Tailscale app is connected to.
#
#   mobile/app/libtailscale.sh      # install.sh runs it before each build
#
# Leaves build/libtailscale/ holding libtailscale_ios.a, tailscale.h and a
# module map, which the project finds by its SWIFT_INCLUDE_PATHS and
# LIBRARY_SEARCH_PATHS. It is Go: the first build fetches the toolchain the
# library asks for and its modules, a minute or so; after that, nothing is
# done until the pinned commit below changes.
set -euo pipefail

# The libtailscale commit built. Change it to update the library.
COMMIT=da5e102031f151a30e3534766ac23a903cc6f79d

here="$(cd "$(dirname "$0")" && pwd)"
out="$here/build/libtailscale"
src="$here/build/libtailscale-src"

if [ -f "$out/libtailscale_ios.a" ] && [ "$(cat "$out/commit" 2>/dev/null)" = "$COMMIT" ]; then
  exit 0
fi
command -v go >/dev/null || { echo "Building the app's tailnet node needs Go: brew install go"; exit 1; }

if [ ! -d "$src/.git" ]; then
  rm -rf "$src"
  git clone --quiet https://github.com/tailscale/libtailscale "$src"
fi
if ! git -C "$src" cat-file -e "$COMMIT^{commit}" 2>/dev/null; then
  git -C "$src" fetch --quiet origin
fi
git -C "$src" checkout --quiet --detach "$COMMIT"

echo "Building libtailscale for the iPhone…"
rm -f "$src/libtailscale_ios.a"
(cd "$src" && make c-archive-ios >/dev/null)

rm -rf "$out"
mkdir -p "$out"
cp "$src/libtailscale_ios.a" "$src/tailscale.h" "$out/"
cat > "$out/module.modulemap" <<'MAP'
module Libtailscale {
  header "tailscale.h"
  link "tailscale_ios"
  link "resolv"
  export *
}
MAP
echo "$COMMIT" > "$out/commit"
