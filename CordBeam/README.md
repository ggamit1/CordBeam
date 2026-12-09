# CordBeam

A native Mac app for copying files and folders to and from Android over USB. Runs on Apple silicon with macOS 26 or later.

[Online user guide](https://ggamit1.github.io/CordBeam/) · [Download CordBeam 1.0](docs/downloads/CordBeam-1.0.dmg)

## Use the app

1. Open `dist/CordBeam.app` in Finder.
2. Plug in your Android phone with a USB data cable and unlock it. If the Mac asks whether to allow the accessory, click **Allow**.
3. Open the phone’s USB notification and select **File transfer**.
4. Drag files or folders from Finder into the app to upload them. Select Android items and drag them to Finder or the Desktop to download them. **Upload** and **Download** also open file pickers.

Use **Select All**, or hold Command or Shift to select multiple items. Switch to **Thumbnails** to see previews of photos and folders that contain photos. To remove phone files, select them, click **Delete**, and confirm the permanent deletion.

Use **Sort** to order files by **Name**, **Size**, or **Date Modified** in either view. In the list, click a column heading to sort or reverse the order. Thumbnails show the modified date below the filename when the phone supplies it.

CordBeam detects the phone automatically while the app is running, including when its window is closed. If the phone was locked, unlock it and give the app a few seconds to reconnect.

The progress bar shows the current file’s size, speed in MB/s, and estimated time left, along with the number of completed items in the batch. Click **Cancel** to stop. **Retry** copies the unfinished items while the same phone session is connected. If the cable disconnects, reconnect the phone and choose **File transfer** again.

Open **History** to see completed uploads and downloads with their sizes and dates, even after restarting the app. Use **Sort by Date** to switch between newest and oldest transfers, or click a column heading to sort. **Open** opens a received item from its saved location on your Mac. A completed folder copy appears as one history entry with its total size.

The transfer buttons and uploads keep both copies of duplicate names. When dragging to Finder, use the **Download** button if Finder’s chosen destination already exists.

If the app cannot open a phone you’ve unlocked, close any other Mac app using the phone’s USB connection and click **Try Again**.

## Build and check

Use Xcode 26 or later. Install the USB libraries for building, then run the build script.

```sh
brew install libmtp libusb
Scripts/build.sh
Scripts/test.sh
```

The release app is locally signed and includes its runtime USB libraries. `Scripts/build.sh Debug` creates a debug build in `.build/Debug`. The tests use simulated Android storage and run independently of the USB libraries.

## Disk image

Run `Scripts/package-dmg.sh` to build `dist/CordBeam-1.0.dmg`. Open the disk image and drag **CordBeam** onto **Applications**.

The default disk image is for local installation and testing. For public distribution, provide a **Developer ID Application** identity and a configured `notarytool` Keychain profile. The packaging script signs the app, its libraries, and the disk image, then notarizes and staples the image.

```sh
USB_TRANSFER_SIGNING_IDENTITY='Developer ID Application: Your Name (TEAMID)' \
USB_TRANSFER_NOTARY_PROFILE='usb-transfer-notary' \
Scripts/package-dmg.sh
```

The editable app and disk image icons are in `Scripts/draw-app-icon.swift`. Regenerate them with these commands.

```sh
xcrun swift Scripts/draw-app-icon.swift .build/USBTransfer.iconset
iconutil --convert icns --output Resources/USBTransfer.icns .build/USBTransfer.iconset
xcrun swift Scripts/draw-app-icon.swift .build/USBTransferDiskImage.iconset --disk-image
iconutil --convert icns --output Resources/USBTransferDiskImage.icns .build/USBTransferDiskImage.iconset
```
