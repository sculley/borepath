#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

./scripts/build-app.sh --universal
version=$(plutil -extract CFBundleShortVersionString raw -o - dist/Borepath.app/Contents/Info.plist)
stage=$(mktemp -d "$PWD/dist/.dmg.XXXXXX")
mounted=false

cleanup() {
    if [[ $mounted == true ]]; then
        hdiutil detach "$mountpoint" || return 1
    fi
    rm -rf "$stage"
}
trap cleanup EXIT

for variant in universal arm64 x86_64; do
    filename="Borepath-$version-$variant.dmg"
    root="$stage/$variant"
    mountpoint="$stage/mount-$variant"
    mkdir "$root" "$mountpoint"
    ditto dist/Borepath.app "$root/Borepath.app"
    ln -s /Applications "$root/Applications"

    # Extract each slice from the same build. Keep dist/Borepath.app universal for the ZIP.
    if [[ $variant != universal ]]; then
        lipo dist/Borepath.app/Contents/MacOS/Borepath -thin "$variant" \
            -output "$root/Borepath.app/Contents/MacOS/Borepath"
        codesign --force --sign - "$root/Borepath.app"
    fi

    hdiutil create -volname Borepath -fs HFS+ -format UDZO \
        -srcfolder "$root" -o "$stage/$filename"
    hdiutil verify "$stage/$filename"

    # Verify the exact architecture set inside the mounted image.
    hdiutil attach -readonly -nobrowse -mountpoint "$mountpoint" "$stage/$filename"
    mounted=true
    app="$mountpoint/Borepath.app"
    [[ $(readlink "$mountpoint/Applications") == /Applications ]]
    [[ -x "$app/Contents/MacOS/Borepath" ]]
    [[ -x "$app/Contents/Resources/host-key-askpass" ]]
    codesign --verify --strict "$app"
    architectures=$(lipo "$app/Contents/MacOS/Borepath" -archs)
    case "$variant:$architectures" in
        "universal:arm64 x86_64"|"universal:x86_64 arm64"|arm64:arm64|x86_64:x86_64) ;;
        *)
            echo "Unexpected architectures in $filename: $architectures" >&2
            exit 1
            ;;
    esac
    hdiutil detach "$mountpoint"
    mounted=false

    # A relative name lets users check the download in any directory.
    (cd "$stage" && shasum -a 256 "$filename" > "$filename.sha256")
    echo "Verified $filename ($architectures)"
done

# Leave existing images intact if any variant fails verification.
mv "$stage"/*.dmg "$stage"/*.dmg.sha256 dist/
