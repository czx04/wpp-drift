#!/bin/sh
set -eu

cd "$(dirname "$0")"
app="${1:-$PWD/Video Wallpaper.app}"
staging="$(mktemp -d)"
trap 'rm -rf "$staging"' EXIT
bundle="$staging/Video Wallpaper.app"

mkdir -p "$bundle/Contents/MacOS"
cp Info.plist "$bundle/Contents/Info.plist"
xcrun swiftc -parse-as-library -Osize -target "$(uname -m)-apple-macosx14.0" main.swift \
    -o "$bundle/Contents/MacOS/VideoWallpaper"
codesign --force --sign - "$bundle"
codesign --verify --strict "$bundle"
mkdir -p "$app/Contents/MacOS"
ditto "$bundle" "$app"
codesign --verify --strict "$app"
printf '%s\n' "$app"
