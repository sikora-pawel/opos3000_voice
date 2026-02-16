#!/bin/bash
set -euo pipefail

APP="OposVoice"
DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD="$DIR/$APP.app"

echo "Building $APP..."

# Clean previous build
rm -rf "$BUILD"

# Create .app bundle structure
mkdir -p "$BUILD/Contents/MacOS"
mkdir -p "$BUILD/Contents/Resources"

# Compile Swift (single file, Swift 5 mode to avoid strict concurrency issues)
swiftc "$DIR/Sources/main.swift" \
    -parse-as-library \
    -swift-version 5 \
    -o "$BUILD/Contents/MacOS/$APP" \
    -framework WebKit \
    -Osize

# Copy resources
cp "$DIR/Resources/webrtc-client.html" "$BUILD/Contents/Resources/"
cp "$DIR/Resources/Info.plist" "$BUILD/Contents/"

# Ad-hoc code sign
codesign --force --deep --sign - "$BUILD"

echo ""
echo "Built: $BUILD"
echo "Run:   open $BUILD"
