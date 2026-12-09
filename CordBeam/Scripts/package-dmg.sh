#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
identity="${USB_TRANSFER_SIGNING_IDENTITY:-}"
notary_profile="${USB_TRANSFER_NOTARY_PROFILE:-}"
disk_icon="$root/Resources/USBTransferDiskImage.icns"

if [[ -n "$notary_profile" && -z "$identity" ]]; then
    printf 'Set USB_TRANSFER_SIGNING_IDENTITY to a Developer ID Application identity before notarizing.\n' >&2
    exit 2
fi
if [[ -n "$identity" && "$identity" != 'Developer ID Application: '* ]]; then
    printf 'USB_TRANSFER_SIGNING_IDENTITY must name a Developer ID Application identity.\n' >&2
    exit 2
fi
if [[ ! -f "$disk_icon" ]]; then
    printf 'Missing disk image icon: %s\n' "$disk_icon" >&2
    exit 1
fi

"$root/Scripts/build.sh" Release
original="$root/dist/CordBeam.app"
plist="$original/Contents/Info.plist"
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")
icon=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIconFile' "$plist")
if [[ ! -f "$original/Contents/Resources/$icon" ]]; then
    printf 'App icon %s is missing from the app bundle.\n' "$icon" >&2
    exit 1
fi
stage="$(mktemp -d "$root/.build/dmg.XXXXXX")"
mount_point="$stage/mount"
mounted=false
cleanup() {
    if [[ "$mounted" == true ]]; then
        /usr/bin/hdiutil detach -quiet "$mount_point" ||
            /usr/bin/hdiutil detach -quiet -force "$mount_point" || return
    fi
    rm -rf -- "$stage"
}
trap cleanup EXIT
mkdir "$stage/content" "$mount_point"

app="$stage/content/CordBeam.app"
/usr/bin/ditto "$original" "$app"
/bin/ln -s /Applications "$stage/content/Applications"
/bin/cp "$disk_icon" "$stage/content/.VolumeIcon.icns"

if [[ -n "$identity" ]]; then
    /usr/bin/codesign --force --timestamp --sign "$identity" "$app/Contents/Frameworks/"*.dylib
    /usr/bin/codesign --force --options runtime --timestamp --sign "$identity" "$app"
fi
/usr/bin/codesign --verify --deep --strict "$app"

name="CordBeam-${version}.dmg"
image="$stage/$name"
working_image="$stage/CordBeam-writable.dmg"
/usr/bin/hdiutil create -quiet -srcfolder "$stage/content" -volname 'CordBeam' -fs HFS+ -format UDRW "$working_image"
/usr/bin/hdiutil attach -quiet -readwrite -nobrowse -noautoopen -mountpoint "$mount_point" "$working_image"
mounted=true
# Finder reads the custom icon flag from the mounted volume's root.
/usr/bin/xcrun SetFile -a C "$mount_point"
/usr/bin/hdiutil detach -quiet "$mount_point"
mounted=false
/usr/bin/hdiutil convert -quiet "$working_image" -format UDZO -o "$image"

if [[ -n "$identity" ]]; then
    /usr/bin/codesign --timestamp --identifier app.usbtransfer.mac.dmg --sign "$identity" "$image"
    /usr/bin/codesign --verify --strict "$image"
fi
if [[ -n "$notary_profile" ]]; then
    /usr/bin/xcrun notarytool submit "$image" --keychain-profile "$notary_profile" --wait
    /usr/bin/xcrun stapler staple "$image"
    /usr/bin/xcrun stapler validate "$image"
fi

/usr/bin/xcrun swift -module-cache-path "$root/.build/dmg-swift-modules" - "$disk_icon" "$image" <<'SWIFT'
import AppKit

guard let icon = NSImage(contentsOfFile: CommandLine.arguments[1]),
      NSWorkspace.shared.setIcon(icon, forFile: CommandLine.arguments[2],
                                 options: .excludeQuickDrawElementsIconCreationOption) else {
    FileHandle.standardError.write(Data("Could not set the disk image file icon.\n".utf8))
    exit(EXIT_FAILURE)
}
SWIFT

/usr/bin/hdiutil verify -quiet "$image"
if [[ -n "$identity" ]]; then
    /usr/bin/codesign --verify --strict "$image"
fi
/bin/mv -f "$image" "$root/dist/$name"
printf '\nDisk image: %s/dist/%s\n' "$root" "$name"
