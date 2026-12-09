#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
release_dir="${1:?Usage: scripts/release.sh /absolute/output/directory}"
mkdir -p "$release_dir"
release_dir="$(cd "$release_dir" && pwd)"
build_dir="$(mktemp -d)"
trap 'rm -rf "$build_dir"' EXIT
version=0.11.0
: "${MAC_SIGNING_IDENTITY:?Set a Developer ID Application signing identity for public Mac releases}"
: "${DEVELOPMENT_TEAM:?Set the signing team}"
for platform in ios mac; do
    destination='generic/platform=iOS'
    if [ "$platform" = mac ]; then destination='generic/platform=macOS,variant=Mac Catalyst'; fi
    signing=(CODE_SIGNING_ALLOWED=NO)
    if [ "$platform" = mac ]; then
        signing=(CODE_SIGNING_ALLOWED=YES "CODE_SIGN_IDENTITY=$MAC_SIGNING_IDENTITY" "DEVELOPMENT_TEAM=$DEVELOPMENT_TEAM")
    fi
    xcodebuild -quiet -project iOS/StupidChat.xcodeproj -scheme StupidChat -configuration Release \
        -destination "$destination" -derivedDataPath "$build_dir/$platform" \
        PUBLIC_DISTRIBUTION=YES "${signing[@]}" build
done
mac_app="$build_dir/mac/Build/Products/Release-maccatalyst/StupidChat.app"
ios_app="$build_dir/ios/Build/Products/Release-iphoneos/StupidChat.app"
if find "$mac_app" "$ios_app" -name Connection.local.plist | read -r private_file; then
    echo 'Private configuration found. Refusing to package.' >&2
    exit 1
fi
codesign --verify --deep --strict "$mac_app"
# A development profile can contain private device identifiers. Never publish it.
python3 - "$mac_app" <<'PYPROFILE'
import pathlib, plistlib, subprocess, sys
profile=pathlib.Path(sys.argv[1]) / "Contents/embedded.provisionprofile"
if profile.exists():
    data=plistlib.loads(subprocess.check_output(["security","cms","-D","-i",str(profile)]))
    if data.get("ProvisionedDevices"):
        raise SystemExit("Device-specific profile. Use Developer ID for public releases.")
PYPROFILE
ditto -c -k --keepParent "$mac_app" "$release_dir/stupidchat-$version-macos-universal.zip"
mkdir "$build_dir/Payload"
ditto "$ios_app" "$build_dir/Payload/StupidChat.app"
(cd "$build_dir" && /usr/bin/zip -qr "$release_dir/stupidchat-$version-ios-unsigned.ipa" Payload)
