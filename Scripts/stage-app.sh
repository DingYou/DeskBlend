#!/bin/sh
# Shared desktop build for the app ZIP and the Developer ID installer.
set -eu
config="${CONFIGURATION:-release}"
swift build -c "$config" --product DeskBlend
products="$(swift build -c "$config" --show-bin-path)"
plutil -lint Resources/Info.plist
version="$(plutil -extract CFBundleShortVersionString raw -o - Resources/Info.plist)"
minimum="$(plutil -extract LSMinimumSystemVersion raw -o - Resources/Info.plist)"
check_minimum() {
    actual="$(xcrun vtool -show-build "$1" | awk '$1 == "minos" {print $2}' | sort -u)"
    if [ "$minimum" != "$actual" ]; then
        echo "Minimum macOS mismatch for $1: Info.plist $minimum, executable $actual" >&2
        exit 1
    fi
}
check_minimum "$products/DeskBlend"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources" "$PWD/dist"
install -m 644 Resources/Info.plist "$bundle/Contents/Info.plist"
install -m 755 "$products/DeskBlend" "$bundle/Contents/MacOS/DeskBlend"
install -m 755 Resources/AuthorizedRestart.command "$bundle/Contents/Resources/AuthorizedRestart.command"
install -m 644 Resources/TrueTone-LICENSE.txt "$bundle/Contents/Resources/TrueTone-LICENSE.txt"
swift Scripts/Icon.swift "$stage/AppIcon.iconset"
iconutil -c icns -o "$bundle/Contents/Resources/AppIcon.icns" "$stage/AppIcon.iconset"
