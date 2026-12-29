#!/bin/bash
# Build a device IPA without provisioning, a signing identity or Apple credentials.
set -euo pipefail
cd "$(dirname "$0")/.."
if ! command -v xcodebuild >/dev/null || ! xcrun --sdk iphoneos --show-sdk-version >/dev/null 2>&1; then
    echo "Select Xcode 26 or later with the iOS platform installed." >&2
    exit 1
fi
xcodebuild -version
root="$PWD/build"
mkdir -p "$root"
stage="$(mktemp -d "$root/package.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT

xcodebuild -project Search.xcodeproj -scheme Search -configuration Release \
    -destination 'generic/platform=iOS' -sdk iphoneos \
    -derivedDataPath "$root/DerivedData" \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY= \
    CODE_SIGN_ENTITLEMENTS= DEVELOPMENT_TEAM= \
    ARCHS=arm64 ONLY_ACTIVE_ARCH=NO -quiet build

app="$root/DerivedData/Build/Products/Release-iphoneos/Search.app"
plist="$app/Info.plist"
expect() {
    local actual
    actual="$(/usr/libexec/PlistBuddy -c "Print :$1" "$plist")"
    if [[ "$actual" != "$2" ]]; then
        echo "Unexpected $1 in built app ($actual)" >&2
        exit 1
    fi
}
expect CFBundleIdentifier com.jjuzzi.search
expect CFBundleExecutable Search
expect CFBundleSupportedPlatforms:0 iPhoneOS
test -x "$app/Search"
test -s "$app/Assets.car"
test -s "$app/PrivacyInfo.xcprivacy"
test ! -e "$app/embedded.mobileprovision"
test ! -d "$app/_CodeSignature"
xcrun lipo "$app/Search" -verify_arch arm64

mkdir "$stage/Payload"
ditto "$app" "$stage/Payload/Search.app"
cp LICENSE "$stage/Payload/Search.app/LICENSE.txt"
(
    cd "$stage"
    /usr/bin/zip -qry Search.ipa Payload
    /usr/bin/unzip -tq Search.ipa
)
mv -f "$stage/Search.ipa" "$root/Search.ipa"
echo "Unsigned device app built successfully."
shasum -a 256 "$root/Search.ipa"
