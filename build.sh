#!/usr/bin/env bash
set -euo pipefail

# Build libkeyhole.dylib on macOS with Xcode command line tools.
#
#   ./build.sh
#
# Optional:
#   OUT=/path/to/output          default: ./build/Keyhole
#   CONFIG=Debug                 default: Release (-O2)
#   CODESIGN_IDENTITY="..."      sign the dylib after building
#   MIN_IOS=15.0                 deployment target for the dylib
#
# The output is for injected / sideloaded builds. A sideload signer must
# re-sign the whole IPA (app + dylib) with the same identity.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="${OUT:-$ROOT/build/Keyhole}"
CONFIG="${CONFIG:-Release}"
MIN_IOS="${MIN_IOS:-15.0}"
ARCH="${ARCH:-arm64}"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "error: build.sh needs macOS with Xcode (xcrun/clang + iphoneos SDK)." >&2
  exit 1
fi

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
if [[ -z "$SDK" || ! -d "$SDK" ]]; then
  echo "error: iphoneos SDK not found. Install Xcode and accept its license." >&2
  exit 1
fi

mkdir -p "$OUT"

SOURCES=(
  "$ROOT/Sources/Keyhole/Keyhole.m"
  "$ROOT/Sources/Keyhole/KeyholeHook.m"
  "$ROOT/Sources/Keyhole/KeyholeProbe.m"
  "$ROOT/Sources/Keyhole/KeyholeUI.m"
  "$ROOT/Sources/ThirdParty/fishhook/fishhook.c"
)

for src in "${SOURCES[@]}"; do
  [[ -f "$src" ]] || { echo "error: missing source $src" >&2; exit 1; }
done

if [[ "$CONFIG" == "Debug" ]]; then
  OPT_FLAGS=(-O0 -g -DDEBUG)
else
  OPT_FLAGS=(-O2 -DNDEBUG)
fi

DYLIB="$OUT/libkeyhole.dylib"
rm -f "$DYLIB"

echo "Building Keyhole ($CONFIG, $ARCH, iOS >= $MIN_IOS)"
echo "SDK: $SDK"

xcrun --sdk iphoneos clang \
  -arch "$ARCH" \
  -miphoneos-version-min="$MIN_IOS" \
  -isysroot "$SDK" \
  -dynamiclib \
  -fobjc-arc \
  -fblocks \
  "${OPT_FLAGS[@]}" \
  -I "$ROOT/Sources/Keyhole" \
  -I "$ROOT/Sources/ThirdParty/fishhook" \
  -framework Foundation \
  -framework UIKit \
  -framework CoreGraphics \
  -framework QuartzCore \
  -install_name @rpath/libkeyhole.dylib \
  -compatibility_version 0.1.0 \
  -current_version 0.1.0 \
  -Wl,-dead_strip \
  -o "$DYLIB" \
  "${SOURCES[@]}"

if [[ -n "${CODESIGN_IDENTITY:-}" ]]; then
  codesign --force --sign "$CODESIGN_IDENTITY" --timestamp=none "$DYLIB"
fi

file "$DYLIB"
lipo -archs "$DYLIB"
shasum -a 256 "$DYLIB" | tee "$OUT/libkeyhole.dylib.sha256"

cp "$ROOT/README.md" "$OUT/README.md"
cp "$ROOT/LICENSE" "$OUT/LICENSE"
cp "$ROOT/NOTICE" "$OUT/NOTICE"

echo
echo "Built: $DYLIB"
echo "Inject this dylib into the target IPA with Sideloadly / ESign / Feather,"
echo "add NSLocalNetworkUsageDescription to the target app, and re-sign the IPA."
