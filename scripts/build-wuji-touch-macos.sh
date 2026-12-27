#!/bin/bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
# Build ad-hoc signed WujiTouch.app (on-screen keyboard for desktop + LoginWindow) on macOS CI runner.
# Usage: build-wuji-touch-macos.sh <OUT_DIR>
set -euo pipefail

OUT=${1:?"usage: build-wuji-touch-macos.sh <OUT_DIR>"}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
WT="$ROOT/userland/WujiTouch"
SDK=$(xcrun --sdk macosx --show-sdk-path)
TARGET=arm64-apple-macos26.0

rm -rf "$OUT"
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)
BUILD="$OUT/build"
APP="$OUT/WujiTouch.app"
mkdir -p "$BUILD" "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp "$WT/Info.plist" "$APP/Contents/"
cp "$WT/LICENSE" "$APP/Contents/Resources/"

clang -isysroot "$SDK" -target "$TARGET" -O2 -Wall -Wextra   -c "$WT/WujiTouchScreen.c" -o "$BUILD/WujiTouchScreen.o"

clang++ -isysroot "$SDK" -target "$TARGET" -std=c++17 -fobjc-arc -O2 -Wall -Wextra   -I"$ROOT/userland/OPDInputMethod"   -c "$ROOT/userland/OPDInputMethod/OPDRimeBridge.mm" -o "$BUILD/OPDRimeBridge.o"

swiftc -O -target "$TARGET" -parse-as-library   -import-objc-header "$WT/WujiHid.h"   -framework IOKit   "$WT"/*.swift "$WT"/Keyboard/*.swift   "$BUILD/WujiTouchScreen.o" "$BUILD/OPDRimeBridge.o"   -lc++ -o "$APP/Contents/MacOS/WujiTouch"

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

CDHASH=$(codesign -dvvv "$APP/Contents/MacOS/WujiTouch" 2>&1 | sed -n 's/^CDHash=//p')
if ! printf '%s\n' "$CDHASH" | grep -Eqx '[0-9a-f]{40}'; then
  echo "ERROR: invalid CDHash: '$CDHASH'" >&2
  exit 1
fi
printf '%s\n' "$CDHASH" > "$OUT/cdhash.txt"
echo "PASS: built WujiTouch.app CDHash=$CDHASH"
