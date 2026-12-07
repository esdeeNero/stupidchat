#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
release_dir="${1:?Usage: scripts/release.sh /absolute/output/directory}"
mkdir -p "$release_dir"
release_dir="$(cd "$release_dir" && pwd)"
build_dir="$(mktemp -d)"
trap 'rm -rf "$build_dir"' EXIT
version=0.6.0
for platform in ios mac; do
    destination='generic/platform=iOS'
    if [ "$platform" = mac ]; then destination='generic/platform=macOS,variant=Mac Catalyst'; fi
    xcodebuild -quiet -project iOS/StupidChat.xcodeproj -scheme StupidChat -configuration Release \
        -destination "$destination" -derivedDataPath "$build_dir/$platform" \
        PUBLIC_DISTRIBUTION=YES CODE_SIGNING_ALLOWED=NO build
done
mac_app="$build_dir/mac/Build/Products/Release-maccatalyst/StupidChat.app"
ios_app="$build_dir/ios/Build/Products/Release-iphoneos/StupidChat.app"
if find "$mac_app" "$ios_app" -name Connection.local.plist | read -r private_file; then
    echo 'Private configuration found. Refusing to package.' >&2
    exit 1
fi
codesign --force --deep --sign - "$mac_app"
ditto -c -k --keepParent "$mac_app" "$release_dir/stupidchat-$version-macos-universal.zip"
mkdir "$build_dir/Payload"
ditto "$ios_app" "$build_dir/Payload/StupidChat.app"
(cd "$build_dir" && /usr/bin/zip -qr "$release_dir/stupidchat-$version-ios-unsigned.ipa" Payload)
