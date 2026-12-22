#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/dist/DeepseekWebAPI.app"
SOURCE="$ROOT/macos/DeepseekWebAPIApp/main.swift"
NODE="$(command -v node || true)"
if [[ -z "$NODE" || ! -x "$NODE" ]]; then echo "Node.js not found. Install Node.js 18+ and retry." >&2; exit 1; fi
mkdir -p "$APP/Contents/MacOS"
swiftc -O -parse-as-library "$SOURCE" -o "$APP/Contents/MacOS/DeepseekWebAPI" -framework SwiftUI -framework AppKit
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>DeepseekWebAPI</string>
<key>CFBundleIdentifier</key><string>com.freedeepseek.api</string>
<key>CFBundleName</key><string>DeepseekWebAPI</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.2.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSUIElement</key><true/>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>ProjectRoot</key><string>$ROOT</string>
<key>NodePath</key><string>$NODE</string>
</dict></plist>
PLIST
echo "Built: $APP"
echo "Project root: $ROOT"
echo "Node: $NODE"
