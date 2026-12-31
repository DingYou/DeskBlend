#!/bin/bash
# Local: bash Scripts/package-dmg.sh /path/to/DeskBlend.app
# The release signer passes its temporary signing keychain as the second argument.
set -euo pipefail
source_app=${1:?Expected a fixed-signature DeskBlend.app}
keychain=${2:-"$HOME/Library/Keychains/login.keychain-db"}
project=$(cd "$(dirname "$0")/.." && pwd)
fail() { echo "$*" >&2; exit 1; }
read_plist() { plutil -extract "$2" raw -o - "$1"; }
scratch=$(mktemp -d "${RUNNER_TEMP:-$TMPDIR}/deskblend-dmg.XXXXXXXX")
mountpoint=""
cleanup() {
    if [[ -n "$mountpoint" ]]; then hdiutil detach "$mountpoint" || return 1; fi
    rm -r "$scratch"
}
trap cleanup EXIT

label="DeskBlend Local Code Signing"
fingerprints=$(security find-certificate -a -c "$label" -Z "$keychain" | awk '/^SHA-(1|256) hash:/ {print $1, tolower($NF)}')
identity=$(echo "$fingerprints" | awk '$1=="SHA-1" {print $2}')
pin=$(echo "$fingerprints" | awk '$1=="SHA-256" {print $2}')
[[ $identity =~ ^[0-9a-f]{40}$ && $pin =~ ^[0-9a-f]{64}$ ]] || fail "Expected one local DeskBlend certificate."
# macOS 26 sometimes requires the name rather than SHA-1 when using a temporary keychain.
sign() { codesign --force --timestamp=none --keychain "$keychain" --sign "$label" "$@"; }
certificate="certificate leaf = H\"$identity\""
expected="identifier \"local.deskblend.DeskBlend\" and $certificate"
[[ -d "$source_app" && ! -L "$source_app" ]] || fail "Expected an application bundle."
source_app=$(cd "$source_app" && pwd -P)
codesign --verify --deep --strict -R="$expected" "$source_app"
info="$source_app/Contents/Info.plist"
for component in Controller Daemon Agent Setup; do
    [[ $(read_plist "$info" "DeskBlend${component}Signer") == "$pin" ]] || fail "Unexpected $component certificate."
done
setup_hash=$(read_plist "$info" DeskBlendSetupPin)
[[ $setup_hash =~ ^[0-9a-f]{40}$ ]] || fail "Missing installer pin."
codesign --verify --strict -R="identifier \"local.deskblend.DeskBlend.Setup\" and $certificate and cdhash H\"$setup_hash\"" \
    "$source_app/Contents/Helpers/DeskBlendSetup"
for key in CFBundleIdentifier CFBundleExecutable CFBundleVersion CFBundleShortVersionString LSMinimumSystemVersion; do
    [[ $(read_plist "$info" "$key") == "$(read_plist "$project/Resources/Info.plist" "$key")" ]] || fail "Mismatched $key."
done
hash=$(codesign -dvvv "$source_app" 2>&1 | sed -n 's/^CDHash=//p')
[[ $hash =~ ^[0-9a-f]{40}$ ]] || fail "No signed build hash."
rule="$expected and cdhash H\"$hash\""
minimum=$(read_plist "$info" LSMinimumSystemVersion)
version=$(read_plist "$info" CFBundleShortVersionString)
name="DeskBlend-$version-macOS-$minimum.dmg"
# Generate only the background and Finder metadata from the trusted checkout.
# Neither the local build nor the CI signing job runs the packaged app.
cd "$project"
swift Scripts/DMGArtwork.swift "$scratch"
xcrun clang -fobjc-arc -framework Foundation -framework CoreServices \
    Scripts/DMGLayout.m -o "$scratch/layout"

# Distinguish the two Finder windows if a previous release is still mounted.
hdiutil create -size 128m -volname "DeskBlend $version" -fs HFS+ "$scratch/blank.dmg"
mkdir "$scratch/mount"
hdiutil attach -nobrowse -noautoopen -mountpoint "$scratch/mount" "$scratch/blank.dmg"
mountpoint="$scratch/mount"
ditto "$source_app" "$mountpoint/DeskBlend.app"
ln -s /Applications "$mountpoint/Applications"
install -m 644 README.md "$mountpoint/.使用说明.md"
tiffutil -cathidpicheck "$scratch/window.tiff" "$scratch/window@2x.tiff" -out "$mountpoint/.background.tiff"
"$scratch/layout" "$mountpoint"
codesign --verify --deep --strict -R="$rule" "$mountpoint/DeskBlend.app"
[[ -L "$mountpoint/Applications" && "$mountpoint/Applications" -ef /Applications ]] || fail "Invalid Applications link."
hdiutil detach "$mountpoint"
mountpoint=""
hdiutil convert "$scratch/blank.dmg" -format UDZO -o "$scratch/$name"
sign --identifier local.deskblend.DeskBlend.dmg "$scratch/$name"
codesign --verify --strict -R="$certificate" "$scratch/$name"
hdiutil verify "$scratch/$name"
mkdir -p dist
mv "$scratch/$name" dist/
(cd dist && shasum -a 256 "$name" | tee "$name.sha256")
