#!/bin/bash
# Archive each Apple platform independently. Never replace a good artifact after a failed build.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p dist
scratch=$(mktemp -d "$PWD/dist/.archive.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
name=ARM64Interpreter
inputs=()
archive() {
    local key=$1 platform=$2
    local bundle="$scratch/$key.xcarchive"
    xcodebuild -quiet -project Pinecone64.xcodeproj -scheme Pinecone64 \
        -configuration Release -destination "generic/platform=$platform" \
        -derivedDataPath "$scratch/build" -archivePath "$bundle" \
        CODE_SIGNING_ALLOWED=NO archive
    local framework="$bundle/Products/Library/Frameworks/$name.framework"
    test -s "$framework/$name"
    inputs+=(-framework "$framework")
    if [[ -d "$bundle/dSYMs/$name.framework.dSYM" ]]; then
        inputs+=(-debug-symbols "$bundle/dSYMs/$name.framework.dSYM")
    fi
}
archive mac macOS
archive ios iOS
archive sim 'iOS Simulator'
xcodebuild -create-xcframework "${inputs[@]}" -output "$scratch/$name.xcframework"
if [[ -d "dist/$name.xcframework" ]]; then
    mv "dist/$name.xcframework" "$scratch/previous"
fi
mv "$scratch/$name.xcframework" dist/
echo "Created $PWD/dist/$name.xcframework"
