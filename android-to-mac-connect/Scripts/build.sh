#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
configuration="${1:-Release}"
if [[ "$configuration" != 'Debug' && "$configuration" != 'Release' ]]; then
    printf 'Usage: %s [Debug|Release]\n' "$0" >&2
    exit 2
fi
if [[ "$configuration" == 'Release' ]]; then
    output="$root/dist"
else
    output="$root/.build/Debug"
fi

derived="$root/.build/xcode"
mkdir -p "$derived"
cd "$derived"
xcodebuild -project "$root/USB Transfer.xcodeproj" -scheme 'USB Transfer' \
    -configuration "$configuration" -destination 'platform=macOS,arch=arm64' \
    -derivedDataPath "$derived" CONFIGURATION_BUILD_DIR="$output" build
printf '\nApp: %s/CordBeam.app\n' "$output"
