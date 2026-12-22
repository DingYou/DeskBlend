#!/bin/sh
# Check the app and its embedded installer without authorizing or registering jobs.
set -eu
app="${1:?Pass the path of DeskBlend.app}"
tool="$app/Contents/Helpers/DeskBlendSetup"
[ -x "$tool" ] || { echo "Missing embedded DeskBlendSetup" >&2; exit 1; }
[ ! -e "$app/Contents/Library/LaunchDaemons" ]
[ ! -e "$app/Contents/Resources/Personal.command" ]
codesign --verify --strict --deep "$app"
codesign --verify --strict "$tool"
"$tool" verify
