#!/bin/sh
# Default to an offline payload check. Only the explicit signed release path submits to Apple.
set -eu
cd "$(dirname "$0")/.."
action="${1:---verify}"
prepare_github=no
case "$action" in
    --app|--personal|--adhoc|--prepare-github)
        # All four components use one certificate, distinct identifiers and
        # exact build pins. The GitHub prebuild has no access to the key.
        if [ "${SIGN_IDENTITY:--}" != "-" ]; then
            echo "Do not set SIGN_IDENTITY for ZIPs. Developer ID signing is for package-login.sh --release only." >&2
            exit 64
        fi
        controller_signer=""
        if [ "$action" = --prepare-github ]; then
            controller_signer="$(printf '%s' "${2:-}" | tr 'A-F' 'a-f')"
            case "$controller_signer" in
                *[!0-9a-f]*) echo "Invalid SHA-256 certificate fingerprint." >&2; exit 64 ;;
            esac
            [ "${#controller_signer}" = 64 ] || { echo "Expected 64 hex digits for CERT_SHA256." >&2; exit 64; }
            CONFIGURATION=release
            prepare_github=yes
        elif [ "$action" != --adhoc ]; then
            controller_keychain="$HOME/Library/Keychains/login.keychain-db"
            label="DeskBlend Local Code Signing"
            fingerprints="$(/usr/bin/security find-certificate -a -c "$label" -Z "$controller_keychain" 2>/dev/null |
                awk '/^SHA-(1|256) hash:/ {print $1, tolower($NF)}')"
            controller_identity="$(printf '%s\n' "$fingerprints" | awk '$1=="SHA-1" {print $2}')"
            controller_signer="$(printf '%s\n' "$fingerprints" | awk '$1=="SHA-256" {print $2}')"
            if [ "${#controller_identity}" != 40 ] || [ "${#controller_signer}" != 64 ]; then
                echo "Expected one $label certificate in the login keychain. For first use, run swift Scripts/LocalSigning.swift --create. Use --adhoc only for temporary builds." >&2
                exit 1
            fi
            /usr/bin/security find-certificate -p -c "$label" "$controller_keychain" |
                /usr/bin/openssl x509 -noout -checkend 0 || { echo "Invalid or expired $label certificate." >&2; exit 1; }
        fi
        action=--app
        identity="-"
        timestamp="--timestamp=none"
        ;;
    --verify) identity="-"; timestamp="--timestamp=none" ;;
    --release)
        : "${SIGN_IDENTITY:?Developer ID Application identity required}"
        : "${INSTALLER_IDENTITY:?Developer ID Installer identity required}"
        : "${NOTARY_PROFILE:?Keychain profile for notarytool required}"
        case "$SIGN_IDENTITY" in "Developer ID Application: "*) ;; *) exit 64 ;; esac
        case "$INSTALLER_IDENTITY" in "Developer ID Installer: "*) ;; *) exit 64 ;; esac
        identity="$SIGN_IDENTITY"
        timestamp="--timestamp"
        ;;
    *) echo "Usage: sh Scripts/package.sh or sh Scripts/package-login.sh [--verify|--release]" >&2; exit 64 ;;
esac
mkdir -p .build
stage="$(mktemp -d "$PWD/.build/login.XXXXXXXX")"
root="$stage/root"
bundle="$root/Applications/DeskBlend.app"
agent="$root/Library/Application Support/DeskBlend/DeskBlendLogin.app"
daemon="$bundle/Contents/Helpers/DeskBlendService"
if [ "$action" != --app ]; then CONFIGURATION=release; fi
. Scripts/stage-app.sh
swift build -c "$config" --product DeskBlendService
swift build -c "$config" --product DeskBlendLogin
check_minimum "$products/DeskBlendService"
check_minimum "$products/DeskBlendLogin"
plutil -lint Resources/Login/*.plist
mkdir -p "$agent/Contents/MacOS"
if [ "$action" = --app ]; then
    daemon="$stage/DeskBlendService"
    # Mark the ZIP controller before signing it and binding the embedded components.
    plutil -insert DeskBlendPersonal -bool YES "$bundle/Contents/Info.plist"
else
    mkdir -p "$bundle/Contents/Library/LaunchDaemons" "$bundle/Contents/Helpers" "$root/Library/LaunchAgents"
    install -m 644 Resources/Login/local.deskblend.DeskBlend.Service.plist "$bundle/Contents/Library/LaunchDaemons/"
    install -m 644 Resources/Login/local.deskblend.DeskBlend.Login.plist "$root/Library/LaunchAgents/"
fi
install -m 755 "$products/DeskBlendService" "$daemon"
install -m 755 "$products/DeskBlendLogin" "$agent/Contents/MacOS/DeskBlendLogin"
install -m 644 Resources/Login/AgentInfo.plist "$agent/Contents/Info.plist"
for key in LSMinimumSystemVersion CFBundleShortVersionString CFBundleVersion; do
    plutil -insert "$key" -string "$(plutil -extract "$key" raw -o - Resources/Info.plist)" "$agent/Contents/Info.plist"
done
sign_component() {
    if [ "$prepare_github" = yes ]; then
        # Remove local paths from the debug map before signing or embedding.
        executable="$2"
        if [ -d "$2" ]; then
            executable="$2/Contents/MacOS/$(plutil -extract CFBundleExecutable raw -o - "$2/Contents/Info.plist")"
        fi
        xcrun strip -S "$executable"
    fi
    component_id="$1"
    component_path="$2"
    set -- --force --options runtime "$timestamp" --identifier "$component_id"
    if [ "$component_id" = local.deskblend.DeskBlend ]; then
        set -- "$@" --entitlements Resources/DeskBlend.entitlements
    fi
    if [ "$action" = --app ] && [ -n "$controller_signer" ] && [ "$prepare_github" = no ]; then
        codesign "$@" --keychain "$controller_keychain" --sign "$controller_identity" "$component_path"
        expected="identifier \"$component_id\" and certificate leaf = H\"$controller_identity\""
        actual="$(codesign -dr - "$component_path" 2>&1 | sed -n 's/^designated => //p')"
        [ "$actual" = "$expected" ] || { echo "Unexpected $component_id requirement: $actual" >&2; exit 1; }
        codesign --verify --strict -R="$expected" "$component_path"
    else
        codesign "$@" --sign "$identity" "$component_path"
        codesign --verify --strict --verbose=2 "$component_path"
    fi
    if [ "$action" = --release ]; then
        team="$(codesign -dv --verbose=4 "$component_path" 2>&1 | sed -n 's/^TeamIdentifier=//p')"
        test -n "$team"
        case "$INSTALLER_IDENTITY" in *"($team)") ;; *) echo "Installer team mismatch" >&2; exit 1 ;; esac
    fi
}
sign_component local.deskblend.DeskBlend.Service "$daemon"
sign_component local.deskblend.DeskBlend.Login "$agent"
if [ "$action" = --app ]; then
    . Scripts/package-app.sh
    exit 0
fi
sign_component local.deskblend.DeskBlend "$bundle"
codesign --verify --deep --strict "$bundle"
pkgbuild --analyze --root "$root" "$stage/components.plist"
i=0
while plutil -extract "$i.RootRelativeBundlePath" raw -o - "$stage/components.plist" >/dev/null 2>&1; do
    plutil -replace "$i.BundleIsRelocatable" -bool false "$stage/components.plist"
    plutil -replace "$i.BundleOverwriteAction" -string upgrade "$stage/components.plist"
    i=$((i+1))
done
test "$i" -eq 2
plutil -lint "$stage/components.plist"
if [ "$action" = --verify ]; then
    echo "Payload verified at $root. No installer was generated or registered."
    exit 0
fi
package="DeskBlend-$version-Login-macOS-$minimum.pkg"
pkgbuild --root "$root" --install-location / --ownership recommended --component-plist "$stage/components.plist" \
    --identifier local.deskblend.DeskBlend.Installer --version "$version" --sign "$INSTALLER_IDENTITY" \
    --timestamp "$stage/$package"
pkgutil --check-signature "$stage/$package"
xcrun notarytool submit "$stage/$package" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$stage/$package"
xcrun stapler validate "$stage/$package"
spctl --assess --type install --verbose=2 "$stage/$package"
mv "$stage/$package" dist/
shasum -a 256 "dist/$package" > "dist/$package.sha256"
cat "dist/$package.sha256"
