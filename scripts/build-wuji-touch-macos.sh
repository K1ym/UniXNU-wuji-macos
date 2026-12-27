#!/bin/bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Build ad-hoc signed WujiTouch.app + opd-unlockd + OPDUnlockPlugin.bundle on macOS CI runner.
# Usage: build-wuji-touch-macos.sh <OUT_DIR>
set -euo pipefail

OUT=${1:?"usage: build-wuji-touch-macos.sh <OUT_DIR>"}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
WT="$ROOT/userland/WujiTouch"
OPD="$ROOT/userland/OPDUnlock"
SDK=$(xcrun --sdk macosx --show-sdk-path)
TARGET=arm64-apple-macos26.0

rm -rf "$OUT"
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)
BUILD="$OUT/build"
APP="$OUT/WujiTouch.app"
BUNDLE="$OUT/OPDUnlockPlugin.bundle"
mkdir -p "$BUILD" "$APP/Contents/MacOS" "$APP/Contents/Resources" "$BUNDLE/Contents/MacOS"

cp "$WT/Info.plist" "$APP/Contents/"
cp "$WT/LICENSE" "$APP/Contents/Resources/"

echo "==> WujiTouch.app"
clang -isysroot "$SDK" -target "$TARGET" -O2 -Wall -Wextra \
  -c "$WT/WujiTouchScreen.c" -o "$BUILD/WujiTouchScreen.o"

clang++ -isysroot "$SDK" -target "$TARGET" -std=c++17 -fobjc-arc -O2 -Wall -Wextra \
  -I"$ROOT/userland/OPDInputMethod" \
  -c "$ROOT/userland/OPDInputMethod/OPDRimeBridge.mm" -o "$BUILD/OPDRimeBridge.o"

swiftc -O -target "$TARGET" -parse-as-library \
  -import-objc-header "$WT/WujiHid.h" \
  -framework IOKit \
  "$WT"/*.swift "$WT"/Keyboard/*.swift \
  "$BUILD/WujiTouchScreen.o" "$BUILD/OPDRimeBridge.o" \
  -lc++ -o "$APP/Contents/MacOS/WujiTouch"

if otool -L "$APP/Contents/MacOS/WujiTouch" | grep -Eq 'rime|@'; then
  echo "ERROR: unexpected rime/@ dependency in WujiTouch" >&2
  otool -L "$APP/Contents/MacOS/WujiTouch" >&2
  exit 1
fi
if otool -l "$APP/Contents/MacOS/WujiTouch" | grep -q 'LC_RPATH'; then
  echo "ERROR: unexpected LC_RPATH in WujiTouch" >&2
  exit 1
fi

codesign -s - --force --entitlements "$WT/WujiTouch.entitlements" "$APP"
codesign --verify --strict "$APP"

# SwiftUI macros (@State, etc.) may need the plug-in server named explicitly on Xcode 26+.
TOOLCHAIN=$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain
PLUGINS=$(cd "$SDK/../../usr/lib/swift/host/plugins" 2>/dev/null && pwd || true)
MACROS=()
if [ -n "$PLUGINS" ] && [ -x "$TOOLCHAIN/usr/bin/swift-plugin-server" ]; then
  MACROS=(-external-plugin-path "$PLUGINS#$TOOLCHAIN/usr/bin/swift-plugin-server")
fi

OPD_FLAGS=(-arch arm64 -mmacosx-version-min=26.0 -isysroot "$SDK" -std=c++17 -fobjc-arc -O2
           -Wall -Wextra -Werror -I"$OPD" -I"$OPD/Plugin")

echo "==> opd-unlockd"
clang++ "${OPD_FLAGS[@]}" "$OPD/opd-unlockd.mm" \
  -framework Foundation -framework OpenDirectory -framework Security \
  -framework IOKit -framework SystemConfiguration -lbsm \
  -o "$OUT/opd-unlockd"

echo "==> OPDUnlockPlugin.bundle"
clang++ "${OPD_FLAGS[@]}" -c "$OPD/Plugin/OPDUnlockMechanism.mm" -o "$BUILD/mechanism.o"
swiftc -parse-as-library -whole-module-optimization -target "$TARGET" -sdk "$SDK" \
  ${MACROS[@]+"${MACROS[@]}"} -O \
  -module-name OPDUnlockPlugin -emit-object \
  "$OPD/Plugin/OPDPatternGridView.swift" "$OPD/Plugin/OPDPinPadView.swift" \
  -o "$BUILD/view.o"
swiftc -target "$TARGET" -sdk "$SDK" -Xlinker -bundle \
  "$BUILD/mechanism.o" "$BUILD/view.o" \
  -framework Cocoa -framework CoreGraphics -framework SwiftUI -framework Combine \
  -framework ImageIO -framework Security -framework OpenDirectory -framework CoreFoundation \
  -Xlinker -lc++ -o "$BUNDLE/Contents/MacOS/OPDUnlockPlugin"
cp "$OPD/Plugin/Info.plist" "$BUNDLE/Contents/"

codesign --force --sign - -i org.unixnu.opd-unlockd "$OUT/opd-unlockd"
codesign --force --sign - "$BUNDLE"
codesign --verify --strict "$OUT/opd-unlockd"
codesign --verify --strict "$BUNDLE"

# Copy guard/restore helpers + LaunchDaemons alongside built binaries
cp "$OPD/opd-unlock-guard.sh" "$OPD/restore_authdb.sh" \
   "$OPD/org.unixnu.opd-unlockd.plist" "$OPD/org.unixnu.opd-unlock-guard.plist" "$OUT/"

: > "$OUT/cdhashes.txt"
for f in "$APP" "$OUT/opd-unlockd" "$BUNDLE"; do
  h=$(codesign -dvvv "$f" 2>&1 | sed -n 's/^CDHash=//p')
  if ! printf '%s\n' "$h" | grep -Eqx '[0-9a-f]{40}'; then
    echo "ERROR: invalid CDHash for $f: '$h'" >&2
    exit 1
  fi
  printf '%s %s\n' "$h" "$(basename "$f")" >> "$OUT/cdhashes.txt"
done
# Backward-compatible single CDHash file for WujiTouch
awk '$2=="WujiTouch.app"{print $1}' "$OUT/cdhashes.txt" > "$OUT/cdhash.txt"
echo "PASS: built WujiTouch + OPDUnlock:"
cat "$OUT/cdhashes.txt"
