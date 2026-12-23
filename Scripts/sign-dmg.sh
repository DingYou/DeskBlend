#!/bin/bash
# Sign a trusted, precompiled build without executing code from the archive.
set -euo pipefail
export -n DESKBLEND_P12_BASE64 DESKBLEND_P12_PASSWORD
cd "$(dirname "$0")/.."
fail() { echo "$*" >&2; exit 1; }
archive=${1:?Expected prebuilt ZIP}
digest=${2:?Expected ZIP SHA-256}
pin=${DESKBLEND_CERT_SHA256:?Missing certificate fingerprint}
[[ $digest =~ ^[0-9a-f]{64}$ && $pin =~ ^[0-9a-f]{64}$ ]] || fail "Expected lowercase SHA-256 values."
[[ $(shasum -a 256 "$archive" | cut -d' ' -f1) == "$digest" ]] || fail "Archive checksum mismatch."

scratch=$(mktemp -d "${RUNNER_TEMP:-$TMPDIR}/deskblend.XXXXXXXX")
keychain="$scratch/signing.keychain-db"
keychain_list=()
while IFS= read -r listed_keychain; do
    [[ -n $listed_keychain ]] && keychain_list+=("$listed_keychain")
done < <(security list-keychains -d user | sed -E 's/^[[:space:]]*"//; s/"[[:space:]]*$//')
mountpoint="$scratch/mount"
mounted=no
cleanup() {
    if [[ -f "$keychain" ]]; then
        if ((${#keychain_list[@]})); then
            security list-keychains -d user -s "${keychain_list[@]}" >/dev/null || true
        fi
        security delete-keychain "$keychain"
    fi
    if [[ $mounted == yes ]]; then hdiutil detach "$mountpoint" || return 1; fi
    rm -rf "$scratch"
}
trap cleanup EXIT
volume="$scratch/volume"
app="$volume/DeskBlend.app"
contents="$app/Contents"
# Extract only the expected files to fixed paths, ignoring archive permissions and links.
mkdir -p "$contents"/{Helpers,MacOS,Resources,_CodeSignature}
for entry in Info.plist Helpers/DeskBlendSetup MacOS/DeskBlend _CodeSignature/CodeResources \
             Resources/{AppIcon.icns,TrueTone-LICENSE.txt,AuthorizedRestart.command}; do
    unzip -p "$archive" "Contents/$entry" > "$contents/$entry"
done
helper="$contents/Helpers/DeskBlendSetup"
chmod 755 "$helper" "$contents/MacOS/DeskBlend" "$contents/Resources/AuthorizedRestart.command"
codesign --verify --deep --strict "$app"
read_plist() { plutil -extract "$2" raw -o - "$1"; }
info="$contents/Info.plist"
for key in CFBundleIdentifier CFBundleExecutable CFBundleVersion CFBundleShortVersionString LSMinimumSystemVersion; do
    [[ $(read_plist "$info" "$key") == "$(read_plist Resources/Info.plist "$key")" ]] || fail "Mismatched $key."
done
[[ $(read_plist "$info" DeskBlendControllerSigner) == "$pin" ]] || fail "Unexpected controller certificate."
# The installation helper pins the same certificate in its Mach-O payload.
read -r size offset < <(xcrun otool -l "$helper" | awk '
    $1=="sectname" { payload=($2=="__dblogin") }
    payload && $1=="size" { size=$2 }
    payload && $1=="offset" { print size, $2 }')
[[ $size =~ ^0x[0-9a-fA-F]+$ && $offset =~ ^[0-9]+$ ]] || fail "Invalid payload section."
(( size > 0 && size <= 32 * 1024 * 1024 )) || fail "Invalid payload size."
/usr/bin/perl -e 'seek(STDIN, $ARGV[0], 0) or die; read(STDIN, $data, $ARGV[1]) == $ARGV[1] or die; print $data' \
    "$offset" "$((size))" < "$helper" > "$scratch/payload.plist"
[[ $(read_plist "$scratch/payload.plist" controllerSigner) == "$pin" ]] || fail "Unexpected embedded certificate."

umask 077
[[ -n ${DESKBLEND_P12_BASE64:-} && -n ${DESKBLEND_P12_PASSWORD:-} ]] || fail "Missing signing secrets."
password=$(/usr/bin/openssl rand -hex 32)
printf '%s' "$DESKBLEND_P12_BASE64" | /usr/bin/base64 -D > "$scratch/signer.p12"
unset DESKBLEND_P12_BASE64
security create-keychain -p "$password" "$keychain"
security set-keychain-settings -lut 21600 "$keychain"
security unlock-keychain -p "$password" "$keychain"
security import "$scratch/signer.p12" -k "$keychain" -f pkcs12 -T /usr/bin/codesign -T /usr/bin/security \
    -P "$DESKBLEND_P12_PASSWORD"
unset DESKBLEND_P12_PASSWORD
rm "$scratch/signer.p12"
security set-key-partition-list -S apple-tool:,apple: -s -k "$password" "$keychain" >/dev/null
security list-keychains -d user -s "$keychain" "${keychain_list[@]}"
unset password
security find-certificate -c 'DeskBlend Local Code Signing' -p "$keychain" > "$scratch/cert.pem"
/usr/bin/openssl x509 -in "$scratch/cert.pem" -checkend 0 -noout
subject=$(/usr/bin/openssl x509 -in "$scratch/cert.pem" -noout -subject -nameopt RFC2253)
[[ $subject =~ ^subject=[[:space:]]*CN=DeskBlend\ Local\ Code\ Signing$ ]] || fail "Unexpected signing certificate name."
/usr/bin/openssl x509 -in "$scratch/cert.pem" -outform der > "$scratch/cert.der"
[[ $(shasum -a 256 "$scratch/cert.der" | cut -d' ' -f1) == "$pin" ]] || fail "Signing key does not match the pinned certificate."
certificate_identity=$(shasum -a 1 "$scratch/cert.der" | cut -d' ' -f1)
requirement="certificate leaf = H\"$certificate_identity\""
# macOS 26 can fail to resolve a self-signed certificate by its SHA-1 hash
# even when the imported key is usable. The exact subject is unique in this
# temporary keychain, while the pinned hash remains the verification contract.
identity='DeskBlend Local Code Signing'
sign() { codesign --force --timestamp=none --keychain "$keychain" --sign "$identity" "$@"; }
umask 022
sign --options runtime --identifier local.deskblend.DeskBlend "$app"
expected="identifier \"local.deskblend.DeskBlend\" and $requirement"
actual=$(codesign -dr - "$app" 2>&1 | sed -n 's/^designated => //p')
[[ "$actual" == "$expected" ]] || fail "Unexpected designated requirement."
codesign --verify --deep --strict -R="$expected" "$app"
install -m 644 README.md "$volume/使用说明.md"
ln -s /Applications "$volume/Applications"

name="DeskBlend-$(read_plist "$info" CFBundleShortVersionString)-macOS-$(read_plist "$info" LSMinimumSystemVersion).dmg"
# Creating directly from a folder can fail to mount the temporary volume.
mkdir "$mountpoint"
hdiutil create -size 128m -volname DeskBlend -fs HFS+ "$scratch/blank.dmg"
hdiutil attach -nobrowse -mountpoint "$mountpoint" "$scratch/blank.dmg"
mounted=yes
ditto "$volume" "$mountpoint"
codesign --verify --deep --strict -R="$requirement" "$mountpoint/DeskBlend.app"
hdiutil detach "$mountpoint"
mounted=no
hdiutil convert "$scratch/blank.dmg" -format UDZO -o "$scratch/$name"
sign --identifier local.deskblend.DeskBlend.dmg "$scratch/$name"
codesign --verify --strict -R="$requirement" "$scratch/$name"
hdiutil verify "$scratch/$name"
mkdir -p dist
mv "$scratch/$name" dist/
(cd dist && shasum -a 256 "$name" | tee "$name.sha256")
