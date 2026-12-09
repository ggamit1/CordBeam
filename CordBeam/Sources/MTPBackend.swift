import Darwin
import Foundation
import os

final class MTPBackend: PhoneBackend {
    private let logger = Logger(subsystem: "app.usbtransfer.mac", category: "MTP")
    private var device: UnsafeMutablePointer<LIBMTP_mtpdevice_t>?
    private var initialized = false

    deinit {
        close()
    }

    func candidates() throws -> [PhoneCandidate] {
        try detect().map { PhoneCandidate(id: key(for: $0), name: deviceName(for: $0)) }
    }

    func connect(to key: PhoneKey) throws -> PhoneSession {
        close()
        guard var raw = try detect().first(where: { self.key(for: $0) == key }) else {
            throw PhoneError.connection("The phone disconnected. Reconnect the USB cable and select File transfer.")
        }
        guard let opened = LIBMTP_Open_Raw_Device_Uncached(&raw) else {
            throw PhoneError.connection(
                "Unlock your phone and select File transfer. If another Mac app is using the phone, quit it and try again."
            )
        }

        guard LIBMTP_Get_Storage(opened, LIBMTP_STORAGE_SORTBY_NOTSORTED) >= 0,
              opened.pointee.storage != nil else {
            LIBMTP_Release_Device(opened)
            throw PhoneError.connection("The phone hasn’t shared its storage. Unlock it, then select File transfer in USB settings.")
        }

        var storages: [PhoneStorage] = []
        var storage = opened.pointee.storage
        while let current = storage {
            let value = current.pointee
            let fallback = storages.isEmpty ? "Internal storage" : "Storage \(storages.count + 1)"
            storages.append(PhoneStorage(id: value.id, name: text(value.StorageDescription) ?? fallback,
                                         isReadOnly: value.AccessCapability != 0))
            storage = value.next
        }

        let name = ownedText(LIBMTP_Get_Friendlyname(opened))
            ?? ownedText(LIBMTP_Get_Modelname(opened))
            ?? deviceName(for: raw)
        LIBMTP_Clear_Errorstack(opened)
        device = opened
        return PhoneSession(key: key, name: name, storages: storages)
    }

    func close() {
        if let device {
            LIBMTP_Release_Device(device)
            self.device = nil
        }
    }

    func entries(in folder: PhoneFolder) throws -> [PhoneEntry] {
        let device = try activeDevice()
        var entry = LIBMTP_Get_Files_And_Folders(device, folder.storageID, folder.mtpParent)
        var entries = [PhoneEntry]()
        while let current = entry {
            let value = current.pointee
            entry = value.next
            let name = text(value.filename, trimmed: false)
            let modifiedAt = value.modificationdate > 0 ? Date(timeIntervalSince1970: TimeInterval(value.modificationdate)) : nil
            entries.append(PhoneEntry(id: value.item_id, name: name ?? "",
                                      isFolder: value.filetype == LIBMTP_FILETYPE_FOLDER, size: value.filesize,
                                      modifiedAt: modifiedAt))
            LIBMTP_destroy_file_t(current)
        }
        if LIBMTP_Get_Errorstack(device) != nil {
            throw operationError(device, "Couldn’t open this folder.")
        }
        return entries
    }

    func createFolder(named name: String, in folder: PhoneFolder) throws -> UInt32 {
        let device = try activeDevice()
        var bytes = Array(name.utf8CString)
        let id = bytes.withUnsafeMutableBufferPointer {
            LIBMTP_Create_Folder(device, $0.baseAddress, folder.mtpParent, folder.storageID)
        }
        guard id != 0 else { throw operationError(device, "Couldn’t create “\(name)” on the phone.") }
        return id
    }

    func deleteFile(_ entry: PhoneEntry) throws {
        guard !entry.isFolder else { throw PhoneError.operation("Choose a file to delete.") }
        let device = try activeDevice()
        guard LIBMTP_Delete_Object(device, entry.id) == 0 else {
            throw operationError(device, "Couldn’t delete “\(entry.name)” from the phone.")
        }
    }

    func embeddedThumbnail(for entry: PhoneEntry) throws -> Data? {
        let device = try activeDevice()
        var buffer: UnsafeMutablePointer<UInt8>?
        var length: UInt32 = 0
        let result = LIBMTP_Get_Thumbnail(device, entry.id, &buffer, &length)
        defer { LIBMTP_FreeMemory(buffer) }
        guard result == 0, let buffer, length > 0, length <= 4 * 1024 * 1024 else { return nil }
        return Data(bytes: buffer, count: Int(length))
    }

    func download(_ entry: PhoneEntry, to descriptor: Int32, progress: @escaping ByteProgress) throws {
        let device = try activeDevice()
        let callback = MTPProgress(progress)
        let status = withExtendedLifetime(callback) {
            LIBMTP_Get_File_To_File_Descriptor(device, entry.id, descriptor, MTPProgress.callback,
                                               Unmanaged.passUnretained(callback).toOpaque())
        }
        guard status == 0 else { throw operationError(device, "Couldn’t download “\(entry.name)”.") }
    }

    func upload(name: String, size: UInt64, from descriptor: Int32, to folder: PhoneFolder,
                progress: @escaping ByteProgress) throws {
        let device = try activeDevice()
        guard let metadata = LIBMTP_new_file_t() else {
            throw PhoneError.operation("Couldn’t prepare “\(name)” for upload.")
        }
        defer { LIBMTP_destroy_file_t(metadata) }

        guard let copiedName = strdup(name) else {
            throw PhoneError.operation("Couldn’t prepare “\(name)” for upload.")
        }
        metadata.pointee.filename = copiedName
        metadata.pointee.filesize = size
        metadata.pointee.parent_id = folder.mtpParent
        metadata.pointee.storage_id = folder.storageID
        metadata.pointee.filetype = fileType(for: name)

        let callback = MTPProgress(progress)
        let status = withExtendedLifetime(callback) {
            LIBMTP_Send_File_From_File_Descriptor(device, descriptor, metadata, MTPProgress.callback,
                                                 Unmanaged.passUnretained(callback).toOpaque())
        }
        if status != 0 {
            let message = "Couldn’t upload “\(name)”."
            let detail = takeErrorDetail(from: device)
            let id = metadata.pointee.item_id
            let mayRemain = id != 0 && !removeIncompleteUpload(id, named: name, size: size, folder: folder,
                                                               dataSent: callback.finished, device: device)
            throw PhoneError.operation(message, detail: detail, partialUpload: mayRemain)
        }
    }

    private func detect() throws -> [LIBMTP_raw_device_t] {
        if !initialized {
            LIBMTP_Init()
            initialized = true
        }
        var devices: UnsafeMutablePointer<LIBMTP_raw_device_t>?
        var count: Int32 = 0
        let status = LIBMTP_Detect_Raw_Devices(&devices, &count)
        defer { LIBMTP_FreeMemory(devices) }
        if status == LIBMTP_ERROR_NO_DEVICE_ATTACHED { return [] }
        guard status == LIBMTP_ERROR_NONE else {
            throw PhoneError.connection("Couldn’t look for phones over USB. Reconnect your phone and try again.")
        }
        guard let devices, count > 0 else { return [] }
        return Array(UnsafeBufferPointer(start: devices, count: Int(count)))
    }

    private func key(for raw: LIBMTP_raw_device_t) -> PhoneKey {
        PhoneKey(bus: raw.bus_location, address: raw.devnum,
                 vendor: raw.device_entry.vendor_id, product: raw.device_entry.product_id)
    }

    private func deviceName(for raw: LIBMTP_raw_device_t) -> String {
        let label = [text(raw.device_entry.vendor), text(raw.device_entry.product)]
            .compactMap { $0 }.joined(separator: " ")
        return label.isEmpty ? "Android phone" : label
    }

    private func activeDevice() throws -> UnsafeMutablePointer<LIBMTP_mtpdevice_t> {
        guard let device else { throw PhoneError.connection("Reconnect your phone to continue.") }
        LIBMTP_Clear_Errorstack(device)
        return device
    }

    private func operationError(_ device: UnsafeMutablePointer<LIBMTP_mtpdevice_t>,
                                _ message: String) -> PhoneError {
        .operation(message, detail: takeErrorDetail(from: device))
    }

    private func takeErrorDetail(from device: UnsafeMutablePointer<LIBMTP_mtpdevice_t>) -> String? {
        defer { LIBMTP_Clear_Errorstack(device) }
        var error = LIBMTP_Get_Errorstack(device)
        var detail: String?
        while let current = error {
            let info = current.pointee
            if let message = text(info.error_text) {
                logger.debug("\(message, privacy: .private)")
                if message.localizedCaseInsensitiveContains("access denied") {
                    detail = detail ?? "Check that the phone is unlocked and the folder allows access."
                }
            }
            if info.errornumber == LIBMTP_ERROR_STORAGE_FULL {
                detail = "There isn’t enough free space on the phone."
            }
            error = info.next
        }
        return detail
    }

    private func removeIncompleteUpload(_ id: UInt32, named name: String, size: UInt64, folder: PhoneFolder,
                                        dataSent: Bool, device: UnsafeMutablePointer<LIBMTP_mtpdevice_t>) -> Bool {
        guard let metadata = LIBMTP_Get_Filemetadata(device, id) else { return false }
        defer { LIBMTP_destroy_file_t(metadata) }
        let value = metadata.pointee
        let parentMatches = value.parent_id == folder.mtpParent
            || (folder.objectID == nil && value.parent_id == 0)
        guard value.item_id == id, value.storage_id == folder.storageID, parentMatches,
              text(value.filename, trimmed: false) == name,
              value.filesize < size || !dataSent else { return false }
        return LIBMTP_Delete_Object(device, id) == 0
    }

    private func ownedText(_ value: UnsafeMutablePointer<CChar>?) -> String? {
        defer { LIBMTP_FreeMemory(value) }
        return text(value)
    }

    private func text(_ value: UnsafeMutablePointer<CChar>?, trimmed: Bool = true) -> String? {
        guard let value, let string = String(validatingCString: value) else { return nil }
        let result = trimmed ? string.trimmingCharacters(in: .whitespacesAndNewlines) : string
        return result.isEmpty ? nil : result
    }

    private func fileType(for name: String) -> LIBMTP_filetype_t {
        switch (name as NSString).pathExtension.lowercased() {
        case "jpg", "jpeg": LIBMTP_FILETYPE_JPEG
        case "png": LIBMTP_FILETYPE_PNG
        case "gif": LIBMTP_FILETYPE_GIF
        case "mp4": LIBMTP_FILETYPE_MP4
        case "mp3": LIBMTP_FILETYPE_MP3
        case "m4a": LIBMTP_FILETYPE_M4A
        case "wav": LIBMTP_FILETYPE_WAV
        case "flac": LIBMTP_FILETYPE_FLAC
        case "ogg": LIBMTP_FILETYPE_OGG
        case "txt": LIBMTP_FILETYPE_TEXT
        case "html", "htm": LIBMTP_FILETYPE_HTML
        default: LIBMTP_FILETYPE_UNKNOWN
        }
    }
}

private final class MTPProgress {
    private let report: ByteProgress
    private(set) var finished = false

    init(_ report: @escaping ByteProgress) {
        self.report = report
    }

    static let callback: LIBMTP_progressfunc_t = { bytes, total, context in
        guard let context else { return 0 }
        let progress = Unmanaged<MTPProgress>.fromOpaque(context).takeUnretainedValue()
        progress.finished = total > 0 && bytes >= total
        return progress.report(bytes, total) ? 0 : 1
    }
}

// libusb enumeration never opens an interface. It can check for removal during a busy MTP transfer.
final class USBPresenceMonitor: @unchecked Sendable {
    private let queue = DispatchQueue(label: "CordBeam presence", qos: .utility)
    private var context: OpaquePointer?

    deinit {
        if let context { libusb_exit(context) }
    }

    func contains(_ key: PhoneKey) async -> Bool? {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.check(key)) }
        }
    }

    private func check(_ key: PhoneKey) -> Bool? {
        if context == nil, libusb_init(&context) != 0 { return nil }
        guard let context else { return nil }
        var devices: UnsafeMutablePointer<OpaquePointer?>?
        let count = libusb_get_device_list(context, &devices)
        guard count >= 0, let devices else { return nil }
        defer { libusb_free_device_list(devices, 1) }

        for index in 0..<count {
            guard let device = devices[index],
                  UInt32(libusb_get_bus_number(device)) == key.bus,
                  libusb_get_device_address(device) == key.address else { continue }
            var descriptor = libusb_device_descriptor()
            if libusb_get_device_descriptor(device, &descriptor) == 0,
               descriptor.idVendor == key.vendor, descriptor.idProduct == key.product {
                return true
            }
        }
        return false
    }
}
