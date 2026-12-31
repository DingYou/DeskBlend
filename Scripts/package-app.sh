# Sourced by package-login.sh after signing the optional service and receiver.
name="DeskBlend-$version-macOS-$minimum"
if [ "$config" != "release" ]; then name="$name-$config"; fi
folder="$stage/$name"
mkdir -p "$folder" "$bundle/Contents/Helpers"
tool="$bundle/Contents/Helpers/DeskBlendSetup"
swift build -c "$config" --product DeskBlendSetup
if [ "$prepare_github" = yes ]; then
    # CI signs without compiling or executing anything from the archive.
    # Reserve space for both embedded signatures in the existing plist section.
    "$products/DeskBlendSetup" prepare "$daemon" "$agent" "$stage/payload.plist"
    plutil -insert controllerSigner -string "$controller_signer" "$stage/payload.plist"
    plutil -convert xml1 "$stage/payload.plist"
    /usr/bin/perl -e 'print " " x 65536' >> "$stage/payload.plist"
else
    "$products/DeskBlendSetup" prepare "$daemon" "$agent" "$stage/payload.plist" ${controller_signer:+"$controller_signer"}
fi
swift build -c "$config" --product DeskBlendSetup \
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __dblogin -Xlinker "$stage/payload.plist"
check_minimum "$products/DeskBlendSetup"
install -m 755 "$products/DeskBlendSetup" "$tool"
sign_component local.deskblend.DeskBlend.Setup "$tool"
seal_personal_component() {
    hash="$(codesign -dvvv "$2" 2>&1 | sed -n 's/^CDHash=//p')"
    test "${#hash}" = 40
    plutil -insert "$1" -string "$hash" "$bundle/Contents/Info.plist"
}
seal_personal_component DeskBlendSetupPin "$tool"
seal_personal_component DeskBlendDaemonPin "$daemon"
seal_personal_component DeskBlendAgentPin "$agent"
if [ -n "$controller_signer" ]; then
    for component in Controller Daemon Agent Setup; do
        plutil -insert "DeskBlend${component}Signer" -string "$controller_signer" "$bundle/Contents/Info.plist"
    done
    if [ "${prepare_github:-no}" = yes ]; then
        # Bind the future signing certificate inside the sealed helper. This
        # intermediate app cannot pass the controller check until CI signs it.
        sign_component local.deskblend.DeskBlend "$bundle"
        archive="dist/$name-prebuilt.zip"
        (cd "$bundle" && /usr/bin/zip -q -X -r "$stage/prebuilt.zip" Contents)
        mv "$stage/prebuilt.zip" "$archive"
        shasum -a 256 "$archive" > "$archive.sha256"
        cat "$archive.sha256"
        exit 0
    fi
fi
sign_component local.deskblend.DeskBlend "$bundle"
mv "$bundle" "$folder/DeskBlend.app"
install -m 644 README.md "$folder/使用说明.md"
sh Scripts/verify-personal.sh "$folder/DeskBlend.app"
ditto -c -k --sequesterRsrc --keepParent "$folder" "$stage/package.zip"
unzip -tq "$stage/package.zip"
ditto -x -k "$stage/package.zip" "$stage/unpacked"
copy="$stage/unpacked/$name"
test "$(find "$copy" -mindepth 1 -maxdepth 1 | wc -l)" -eq 2
cmp README.md "$copy/使用说明.md"
sh Scripts/verify-personal.sh "$copy/DeskBlend.app"
archive="dist/$name.zip"
if [ -e .build/DeskBlend.app ]; then mv .build/DeskBlend.app "$stage/previous.app"; fi
mv "$copy/DeskBlend.app" .build/DeskBlend.app
mv "$stage/package.zip" "$archive"
shasum -a 256 "$archive" > "$archive.sha256"
cat "$archive.sha256"
