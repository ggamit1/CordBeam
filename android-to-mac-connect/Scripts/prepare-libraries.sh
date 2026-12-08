#!/bin/bash
set -euo pipefail

build_deps="${USB_TRANSFER_DEPS_DIR:-$SRCROOT/.build/dependencies}"
library_dir="$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH"
license_dir="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/ThirdParty"
header_dir="$TARGET_TEMP_DIR/USBHeaders"

resolve_dependency() {
    local name="$1"
    if [[ -d "$build_deps/$name/include" ]]; then
        printf '%s\n' "$build_deps/$name"
        return
    fi
    if [[ -d "/opt/homebrew/opt/$name/include" ]]; then
        printf '%s\n' "/opt/homebrew/opt/$name"
        return
    fi
    printf 'error: Missing %s. Install the build dependencies with brew install libmtp libusb.\n' "$name" >&2
    return 1
}

mtp="$(resolve_dependency libmtp)"
usb="$(resolve_dependency libusb)"
mkdir -p "$library_dir" "$license_dir" "$header_dir"
install -m 644 "$mtp/include/libmtp.h" "$header_dir/libmtp.h"
install -m 644 "$usb/include/libusb-1.0/libusb.h" "$header_dir/libusb.h"
install -m 755 "$mtp/lib/libmtp.9.dylib" "$library_dir/libmtp.9.dylib"
install -m 755 "$usb/lib/libusb-1.0.0.dylib" "$library_dir/libusb-1.0.0.dylib"
install -m 644 "$mtp/COPYING" "$license_dir/libmtp-LICENSE.txt"
install -m 644 "$usb/COPYING" "$license_dir/libusb-LICENSE.txt"
install -m 644 "$SRCROOT/Scripts/ThirdParty.txt" "$license_dir/ThirdParty.txt"

mtp_binary="$library_dir/libmtp.9.dylib"
usb_binary="$library_dir/libusb-1.0.0.dylib"
original_usb_path="$(/usr/bin/otool -L "$mtp_binary" | awk 'NR > 2 && $1 ~ /\/libusb-1\.0\.0\.dylib$/ { print $1 }')"
if [[ -z "$original_usb_path" ]]; then
    printf 'error: libmtp does not reference the expected libusb library.\n' >&2
    exit 1
fi

/usr/bin/install_name_tool -id '@rpath/libusb-1.0.0.dylib' "$usb_binary"
/usr/bin/install_name_tool -id '@rpath/libmtp.9.dylib' "$mtp_binary"
if [[ "$original_usb_path" != '@loader_path/libusb-1.0.0.dylib' ]]; then
    /usr/bin/install_name_tool -change "$original_usb_path" '@loader_path/libusb-1.0.0.dylib' "$mtp_binary"
fi
/usr/bin/codesign --force --sign - "$usb_binary" "$mtp_binary"
