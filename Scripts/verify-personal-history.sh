#!/bin/sh
# Optional release regression. Supply the trusted *source* snapshots in
# order. Build only the libraries and this isolated driver, never old setup apps.
set -eu
if { [ "$#" -lt 4 ] || [ "$#" -gt 6 ]; } || [ "$(id -u)" = 0 ]; then
    echo "Usage as a normal user: sh Scripts/verify-personal-history.sh source-121 source-122 source-123 source-124 [source-125 [source-126]]" >&2
    exit 64
fi
project="$(cd "$(dirname "$0")/.." && pwd -P)"
archives="${DESKBLEND_PERSONAL_ARCHIVES:-$project/dist}"
legacy_archives="${DESKBLEND_LEGACY_ARCHIVES:-$project/dist}"
current="$(plutil -extract CFBundleShortVersionString raw -o - "$project/Resources/Info.plist")"
build="$(plutil -extract CFBundleVersion raw -o - "$project/Resources/Info.plist")"
mkdir -p "$project/.build"
work="$(mktemp -d "$project/.build/personal-history.XXXXXXXX")"
fixtures="$project/Tests/DeskBlendTests/Fixtures/PersonalJobs-121-124"
swift_compile() {
    swiftc -swift-version 6 -target arm64-apple-macos27.0 -package-name "$package_name" \
        -parse-as-library -whole-module-optimization "$@"
}
prepare_history() {
    version="$1"; source_root="$2"; flags="$3"
    test "$(plutil -extract CFBundleShortVersionString raw -o - "$source_root/Resources/Info.plist")" = "$version"
    if [ "$flags" = CURRENT ]; then
        product=DeskBlend; package_name=deskblend; section=__dblogin; folder="$archives"; suffix=""
    else
        product=MyContinuo; package_name=mycontinuo; section=__mclogin; folder="$legacy_archives"; suffix="-Personal"
        if [ "$version" = 1.2.6 ]; then suffix=""; fi
    fi
    output="$work/$product-$version"
    mkdir "$output"
    name="$product-$version$suffix-macOS-27.0"
    zip="$folder/$name.zip"
    test "$(shasum -a 256 "$zip" | awk '{print $1}')" = "$(awk 'NR==1{print $1}' "$zip.sha256")"
    ditto -x -k "$zip" "$output"
    app="$output/$name/$product.app"
    tool="$app/Contents/Helpers/${product}Setup"
    if [ "$flags" = LEGACY ]; then tool="$output/$name/Support/MyContinuoSetup"; fi
    codesign --verify --deep --strict "$app"
    codesign --verify --strict "$tool"
    xcrun otool -l "$tool" | awk -v section="$section" '
        $1 == "sectname" { selected = $2 == section }
        selected && $1 == "size" { n = $2 }
        selected && $1 == "offset" { print $2, n; exit }
    ' > "$output/section"
    read -r offset size < "$output/section"
    printf '%s\n' "$app" "$tool" "$offset" "$size" > "$output/input"
    for module in LoginKit PersonalSetupKit; do
        swift_compile -module-name "$module" -emit-module -emit-object -I "$output" \
            -emit-module-path "$output/$module.swiftmodule" -o "$output/$module.o" \
            "$source_root/Sources/$module/"*.swift
    done
    swift_compile -I "$output" "$output/LoginKit.o" "$output/PersonalSetupKit.o" \
        -D "$flags" "$project/Scripts/PersonalHistory.swift" -o "$output/probe"
}

prepare_history "$current" "$project" CURRENT
deskblend="$output"
for previous in 1.2.1 1.2.2 1.2.3 1.2.4 1.2.5 1.2.6; do
    if [ "$#" -eq 0 ]; then break; fi
    case "$previous" in
        1.2.1|1.2.2) generation=LEGACY ;;
        *) generation=EMBEDDED ;;
    esac
    prepare_history "$previous" "$1" "$generation"
    shift
    root="$output/isolated"
    mkdir -m 700 "$root"
    "$deskblend/probe" "$root" "$deskblend/input" "$fixtures" "$build"
    "$output/probe" "$root" "$output/input" "$fixtures" "$build"
    "$deskblend/probe" "$root" "$deskblend/input" "$fixtures" "$build" verify
done
