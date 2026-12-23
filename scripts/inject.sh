#!/usr/bin/env bash
set -euo pipefail

# Inject libkeyhole.dylib into an IPA on macOS.
#
# Usage:
#   ./scripts/inject.sh --ipa input.ipa --dylib build/Keyhole/libkeyhole.dylib \
#       --out Keyhole-injected.ipa [--identity "Apple Development: Name (TEAMID)"] \
#       [--provisioning-profile path.mobileprovision]
#
# Required tools: unzip, zip, /usr/libexec/PlistBuddy, otool, insert_dylib
# Optional:       codesign (only when --identity is provided)
#
# If no --identity is given, the output IPA is unsigned. Import it into
# Sideloadly / ESign / Feather and let that tool sign it with its own
# provisioning profile and entitlements.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IPA=""
DYLIB="$ROOT/build/Keyhole/libkeyhole.dylib"
OUT="Keyhole-injected.ipa"
IDENTITY=""
PROFILE=""

usage() {
  sed -n '5,20p' "$0" | sed 's/^# \{0,1\}//'
  exit "${1:-0}"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --ipa) IPA="${2:-}"; shift 2 ;;
    --dylib) DYLIB="${2:-}"; shift 2 ;;
    --out) OUT="${2:-}"; shift 2 ;;
    --identity) IDENTITY="${2:-}"; shift 2 ;;
    --provisioning-profile) PROFILE="${2:-}"; shift 2 ;;
    -h|--help) usage 0 ;;
    *) echo "error: unknown argument $1" >&2; usage 1 ;;
  esac
done

[[ -n "$IPA" ]] || { echo "error: --ipa is required" >&2; exit 1; }
[[ -f "$IPA" ]] || { echo "error: IPA not found: $IPA" >&2; exit 1; }
[[ -f "$DYLIB" ]] || { echo "error: dylib not found: $DYLIB (run ./build.sh first)" >&2; exit 1; }
[[ "$(uname -s)" == "Darwin" ]] || { echo "error: inject.sh needs macOS tools (PlistBuddy/otool/codesign)." >&2; exit 1; }
command -v insert_dylib >/dev/null 2>&1 || {
  echo "error: insert_dylib not found. Install it (e.g. build Tyilo/insert_dylib) or inject with Sideloadly/ESign/Feather instead." >&2
  exit 1
}

IPA_ABS="$(cd "$(dirname "$IPA")" && pwd)/$(basename "$IPA")"
OUT_DIR="$(cd "$(dirname "$OUT")" 2>/dev/null && pwd || true)"
if [[ -z "$OUT_DIR" ]]; then
  mkdir -p "$(dirname "$OUT")"
  OUT_DIR="$(cd "$(dirname "$OUT")" && pwd)"
fi
OUT_ABS="$OUT_DIR/$(basename "$OUT")"
if [[ "$IPA_ABS" == "$OUT_ABS" ]]; then
  echo "error: --out must differ from --ipa" >&2
  exit 1
fi
DYLIB_ABS="$(cd "$(dirname "$DYLIB")" && pwd)/$(basename "$DYLIB")"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
echo "Unpacking $(basename "$IPA")..."
unzip -q "$IPA_ABS" -d "$WORK"

shopt -s nullglob
APPS=("$WORK"/Payload/*.app)
if [[ ${#APPS[@]} -ne 1 ]]; then
  echo "error: expected exactly one Payload/*.app, found ${#APPS[@]}" >&2
  exit 1
fi
APP="${APPS[0]}"
EXEC_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP/Info.plist")"
EXEC="$APP/$EXEC_NAME"
[[ -f "$EXEC" ]] || { echo "error: executable not found: $EXEC" >&2; exit 1; }

DYLIB_NAME="$(basename "$DYLIB_ABS")"
cp "$DYLIB_ABS" "$APP/$DYLIB_NAME"

if ! /usr/libexec/PlistBuddy -c 'Print :NSLocalNetworkUsageDescription' "$APP/Info.plist" >/dev/null 2>&1; then
  echo "Adding NSLocalNetworkUsageDescription to target Info.plist"
  /usr/libexec/PlistBuddy -c 'Add :NSLocalNetworkUsageDescription string Keyhole checks whether this app can reach the local lockdownd service without a VPN.' "$APP/Info.plist"
fi

if ! otool -L "$EXEC" | grep -q '@executable_path/libkeyhole.dylib'; then
  echo "Inserting LC_LOAD_WEAK_DYLIB -> @executable_path/libkeyhole.dylib"
  insert_dylib --weak --inplace '@executable_path/libkeyhole.dylib' "$EXEC" >/dev/null
fi

if [[ -n "$IDENTITY" ]]; then
  if [[ -n "$PROFILE" ]]; then
    cp "$PROFILE" "$APP/embedded.mobileprovision"
  fi
  echo "Signing with: $IDENTITY"
  codesign --force --sign "$IDENTITY" --timestamp=none "$APP/$DYLIB_NAME"
  # --deep is deprecated but is the simplest way to re-sign nested frameworks
  # in an already-built IPA; Sideloadly/ESign use the same order.
  codesign --force --deep --sign "$IDENTITY" --timestamp=none "$APP"
else
  echo "No --identity given: output will be unsigned; let your sideload tool re-sign it."
fi

rm -f "$OUT_ABS"
( cd "$WORK" && zip -qry "$OUT_ABS" Payload )
echo "Wrote: $OUT_ABS"
if [[ -z "$IDENTITY" ]]; then
  echo "Next: import $OUT_ABS into Sideloadly / ESign / Feather and sign it there."
fi
