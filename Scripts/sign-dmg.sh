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
cleanup() {
    if [[ -f "$keychain" ]]; then
        if ((${#keychain_list[@]})); then
            security list-keychains -d user -s "${keychain_list[@]}" >/dev/null || true
        fi
        security delete-keychain "$keychain"
    fi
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
for component in Controller Daemon Agent Setup; do
    [[ $(read_plist "$info" "DeskBlend${component}Signer") == "$pin" ]] || fail "Unexpected $component certificate."
done
# The installation helper pins the same certificate in its Mach-O payload.
read -r size offset < <(xcrun otool -l "$helper" | awk '
    $1=="sectname" { payload=($2=="__dblogin") }
    payload && $1=="size" { size=$2 }
    payload && $1=="offset" { print size, $2 }')
[[ $size =~ ^0x[0-9a-fA-F]+$ && $offset =~ ^[0-9]+$ ]] || fail "Invalid payload section."
(( size > 0 && size <= 32 * 1024 * 1024 )) || fail "Invalid payload size."
/usr/bin/perl -e 'seek(STDIN, $ARGV[0], 0) or die; read(STDIN, $data, $ARGV[1]) == $ARGV[1] or die; print $data' \
    "$offset" "$((size))" < "$helper" > "$scratch/payload.plist"
payload="$scratch/payload.plist"
[[ $(read_plist "$payload" controllerSigner) == "$pin" ]] || fail "Unexpected embedded certificate."
daemon="$scratch/DeskBlendService"
agent="$scratch/DeskBlendLogin.app"
agent_contents="$agent/Contents"
mkdir -p "$agent_contents"/{MacOS,_CodeSignature}
extract_component() { plutil -extract "$1" raw -o - "$payload" | /usr/bin/base64 -D > "$2"; }
extract_component service "$daemon"
extract_component agent "$agent_contents/MacOS/DeskBlendLogin"
extract_component metadata "$agent_contents/Info.plist"
extract_component seal "$agent_contents/_CodeSignature/CodeResources"
chmod 755 "$daemon" "$agent_contents/MacOS/DeskBlendLogin"
daemon_id=local.deskblend.DeskBlend.Service
agent_id=local.deskblend.DeskBlend.Login
helper_id=local.deskblend.DeskBlend.Setup
[[ $(read_plist "$agent_contents/Info.plist" CFBundleExecutable) == DeskBlendLogin ]] || fail "Unexpected login executable."
[[ $(read_plist "$agent_contents/Info.plist" CFBundleIdentifier) == "$agent_id" ]] || fail "Unexpected login identifier."
for key in CFBundleVersion CFBundleShortVersionString LSMinimumSystemVersion; do
    [[ $(read_plist "$agent_contents/Info.plist" "$key") == "$(read_plist "$info" "$key")" ]] || fail "Mismatched login $key."
done
verify_prebuilt() {
    local hash
    hash=$(read_plist "$info" "DeskBlend${1}Pin")
    [[ $hash =~ ^[0-9a-f]{40}$ ]] || fail "Invalid $1 pin."
    if [[ -n ${4:-} ]]; then
        [[ $hash == "$(read_plist "$payload" "$4")" ]] || fail "Mismatched embedded $1 pin."
    fi
    codesign --verify --strict -R="identifier \"$2\" and cdhash H\"$hash\"" "$3"
}
verify_prebuilt Daemon "$daemon_id" "$daemon" daemonPin
verify_prebuilt Agent "$agent_id" "$agent" agentPin
verify_prebuilt Setup "$helper_id" "$helper"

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
sign_component() {
    local expected="identifier \"$2\" and $requirement" hash
    sign --options runtime --identifier "$2" "$3"
    [[ $(codesign -dr - "$3" 2>&1 | sed -n 's/^designated => //p') == "$expected" ]] || fail "Unexpected $1 requirement."
    codesign --verify --strict -R="$expected" "$3"
    hash=$(codesign -dvvv "$3" 2>&1 | sed -n 's/^CDHash=//p')
    [[ $hash =~ ^[0-9a-f]{40}$ ]] || fail "Invalid $1 pin."
    plutil -replace "DeskBlend${1}Pin" -string "$hash" "$info"
}
sign_component Daemon "$daemon_id" "$daemon"
sign_component Agent "$agent_id" "$agent"
swift Scripts/SealLoginService.swift "$helper" "$offset" "$((size))" \
    "$daemon" "$(read_plist "$info" DeskBlendDaemonPin)" "$agent" "$(read_plist "$info" DeskBlendAgentPin)"
sign_component Setup "$helper_id" "$helper"
sign --options runtime --identifier local.deskblend.DeskBlend --entitlements Resources/DeskBlend.entitlements "$app"
expected="identifier \"local.deskblend.DeskBlend\" and $requirement"
actual=$(codesign -dr - "$app" 2>&1 | sed -n 's/^designated => //p')
[[ "$actual" == "$expected" ]] || fail "Unexpected designated requirement."
codesign --verify --deep --strict -R="$expected" "$app"
bash Scripts/package-dmg.sh "$app" "$keychain"
