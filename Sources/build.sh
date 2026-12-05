#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
build_directory="$1"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
mkdir -p "$build_directory/Resources/NullSignal"
for frame in {0..6}; do
  cp "Assets/NullSignal/null-$frame.png" "$build_directory/Resources/NullSignal/"
done
cat > "$scratch/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>se.richardtran.megamind.touchbar</string>
<key>CFBundleName</key><string>Megamind Touch Bar</string>
<key>CFBundleShortVersionString</key><string>1.4.9</string>
</dict></plist>
PLIST
cache="${MEGAMIND_MODULE_CACHE:-$scratch/modules}"
swiftc -swift-version 5 -O -module-cache-path "$cache" \
  -framework AppKit -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist \
  -Xlinker "$scratch/Info.plist" main.swift SMC.swift FanControl.swift -o "$build_directory/megamind-touchbar"
swiftc -swift-version 5 -O -module-cache-path "$cache" \
  SMC.swift FanControl.swift FanDaemon.swift -o "$build_directory/megamind-fan"
codesign --force --sign - --identifier se.richardtran.megamind.touchbar "$build_directory/megamind-touchbar"
codesign --force --sign - --identifier se.richardtran.megamind.touchbar.fan "$build_directory/megamind-fan"
codesign --verify --strict "$build_directory/megamind-touchbar"
codesign --verify --strict "$build_directory/megamind-fan"
