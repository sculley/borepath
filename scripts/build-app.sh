#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ $(uname -s) != Darwin ]]; then
    echo "Building Borepath.app requires macOS and the Xcode Command Line Tools." >&2
    exit 1
fi

plutil -lint Resources/Info.plist
version=${BOREPATH_VERSION:-$(plutil -extract CFBundleShortVersionString raw -o - Resources/Info.plist)}
if [[ ! $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "Borepath versions must have three numeric components, e.g. 1.2.3." >&2
    exit 1
fi

# Build for this Mac by default. CI packages both architectures.
architectures=("$(uname -m)")
if [[ ${1:-} == --universal ]]; then
    architectures=(arm64 x86_64)
fi

mkdir -p dist
stage=$(mktemp -d dist/.build.XXXXXX)
trap 'rm -rf "$stage"' EXIT
app="$stage/Borepath.app"
iconset="$stage/AppIcon.iconset"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$iconset"
cp Resources/Info.plist "$app/Contents/"
# Stamp only the staged bundle, before applying its ad hoc signature.
plutil -replace CFBundleShortVersionString -string "$version" "$app/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$version" "$app/Contents/Info.plist"
cp Sources/Borepath/Art/*.png "$app/Contents/Resources/"
install -m 755 Sources/BorepathCore/host-key-askpass "$app/Contents/Resources/"

binaries=()
for arch in "${architectures[@]}"; do
    swift build -c release --arch "$arch" --product Borepath
    bin=$(swift build -c release --arch "$arch" --show-bin-path)
    binaries+=("$bin/Borepath")
done
executable="$app/Contents/MacOS/Borepath"
if [[ ${#binaries[@]} == 1 ]]; then
    cp "${binaries[0]}" "$executable"
else
    lipo -create "${binaries[@]}" -output "$executable"
fi

for size in 16 32 128 256 512; do
    base="$iconset/icon_${size}x${size}"
    sips -z "$size" "$size" Artwork/AppIcon.png --out "$base.png" >/dev/null
    sips -z "$((size * 2))" "$((size * 2))" Artwork/AppIcon.png --out "$base@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"

codesign --force --sign - "$app"
codesign --verify --strict "$app"
if [[ -e dist/Borepath.app ]]; then
    mv dist/Borepath.app "$stage/previous.app"
fi
mv "$app" dist/Borepath.app
echo "Built dist/Borepath.app"
