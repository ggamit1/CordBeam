import Darwin
import Foundation

final class FileTransfer {
    private let phone: any PhoneBackend
    private let control: TransferControl
    private let onProgress: @Sendable (TransferProgress) -> Void
    private let files = FileManager.default
    private var completed = 0
    private var total = 0
    private var currentName = ""
    private var lastUpdate: ContinuousClock.Instant?
    private var createdPhoneFolder = false
    private var sendingFile = false
    private var copiedBytes: UInt64 = 0
    private var activeFile: (size: UInt64, transferred: UInt64, started: ContinuousClock.Instant)?

    init(phone: any PhoneBackend, control: TransferControl,
         onProgress: @escaping @Sendable (TransferProgress) -> Void) {
        self.phone = phone
        self.control = control
        self.onProgress = onProgress
    }

    func upload(_ urls: [URL], to folder: PhoneFolder) -> TransferResult {
        var usedNames = Set<String>()
        return transfer(urls, name: \.lastPathComponent, prepare: {
            usedNames = try self.phoneNames(in: folder)
        }) { url in
            let entry = try self.uploadItem(url, to: folder, reserving: &usedNames)
            return TransferHistoryEntry(direction: .sent, name: entry.name, size: self.copiedBytes,
                                        isFolder: entry.isFolder)
        }
    }

    func download(_ entries: [PhoneEntry], storageID: UInt32, to destination: URL) -> TransferResult {
        transfer(entries, name: \.name) { entry in
            let savedURL = try self.downloadItem(entry, storageID: storageID, to: destination)
            return TransferHistoryEntry(direction: .received, name: savedURL.lastPathComponent,
                                        size: self.copiedBytes, isFolder: entry.isFolder, localURL: savedURL)
        }
    }

    func deleteFiles(_ entries: [PhoneEntry], from folder: PhoneFolder) -> TransferResult {
        transfer(entries, name: \.name, prepare: {
            let listed = try self.phone.entries(in: folder)
            let current = Dictionary(listed.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            guard Set(entries.map(\.id)).count == entries.count,
                  entries.allSatisfy({ !$0.isFolder && current[$0.id] == $0 }) else {
                throw PhoneError.operation("The selection has changed. Refresh the folder and select the files again.")
            }
        }) { entry in
            try self.phone.deleteFile(entry)
            return nil
        }
    }

    func downloadPromised(_ entry: PhoneEntry, storageID: UInt32, to destination: URL) -> TransferResult {
        transfer([entry], name: \.name) { item in
            guard destination.isFileURL, Self.isSafeName(destination.lastPathComponent) else {
                throw PhoneError.unsafeName(item.name)
            }
            let savedURL = try self.downloadItem(item, storageID: storageID, to: destination.deletingLastPathComponent(),
                                                 exactDestination: destination)
            return TransferHistoryEntry(direction: .received, name: savedURL.lastPathComponent,
                                        size: self.copiedBytes, isFolder: item.isFolder, localURL: savedURL)
        }
    }

    private func transfer<Item>(_ items: [Item], name: KeyPath<Item, String>,
                                prepare: () throws -> Void = {},
                                copy: (Item) throws -> TransferHistoryEntry?) -> TransferResult {
        total = items.count
        var history: [TransferHistoryEntry] = []
        do {
            try control.check()
            try prepare()
            for item in items {
                try control.check()
                currentName = item[keyPath: name]
                createdPhoneFolder = false
                sendingFile = false
                copiedBytes = 0
                activeFile = nil
                report()
                if let record = try copy(item) { history.append(record) }
                completed += 1
                report(fraction: 1, force: completed == total)
            }
            return TransferResult(completed: completed, total: total, history: history)
        } catch {
            let partial = createdPhoneFolder || sendingFile || (error as? PhoneError)?.partialUpload == true
            return TransferResult(completed: completed, total: total,
                                  failure: control.isCancelled ? nil : error.localizedDescription,
                                  cancelled: control.isCancelled, partialUpload: partial, history: history)
        }
    }

    private func phoneNames(in folder: PhoneFolder) throws -> Set<String> {
        Set(try phone.entries(in: folder).map { nameKey($0.name) })
    }

    @discardableResult
    private func uploadItem(_ source: URL, to parent: PhoneFolder, reserving names: inout Set<String>) throws
        -> (name: String, isFolder: Bool) {
        try control.check()
        let properties = try source.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey,
                                                              .isRegularFileKey])
        let originalName = source.lastPathComponent
        guard properties.isSymbolicLink != true,
              properties.isDirectory == true || properties.isRegularFile == true else {
            throw PhoneError.unsupportedFile(originalName)
        }
        let name = try availableName(originalName, isFolder: properties.isDirectory == true, excluding: names)
        names.insert(nameKey(name))
        try control.check()
        if properties.isDirectory == true {
            let children = try files.contentsOfDirectory(at: source, includingPropertiesForKeys: nil,
                                                         options: []).sorted {
                $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
            }
            currentName = originalName
            report()
            let id = try phone.createFolder(named: name, in: parent)
            createdPhoneFolder = true
            let folder = PhoneFolder(storageID: parent.storageID, objectID: id)
            var childNames = Set<String>()
            for child in children {
                try uploadItem(child, to: folder, reserving: &childNames)
            }
            return (name, true)
        }

        currentName = originalName
        try withOpenFile(source, flags: O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) { descriptor in
            let info = try fileInfo(descriptor)
            guard info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else {
                throw PhoneError.unsupportedFile(originalName)
            }
            try control.check()
            let size = UInt64(info.st_size)
            startFile(size: size)
            sendingFile = true
            do {
                try phone.upload(name: name, size: size, from: descriptor, to: parent, progress: bytesTransferred)
                activeFile?.transferred = size
                copiedBytes += size
                sendingFile = false
            } catch {
                // The backend indicates whether a new phone object could be left behind.
                if error is PhoneError { sendingFile = false }
                throw error
            }
        }
        return (name, false)
    }

    private func downloadItem(_ entry: PhoneEntry, storageID: UInt32, to parent: URL,
                              exactDestination: URL? = nil) throws -> URL {
        try control.check()
        try validate(entry.name)
        let stagingName = ".usb-transfer-\(UUID().uuidString)"
        let staging = parent.appending(path: stagingName, directoryHint: entry.isFolder ? .isDirectory : .notDirectory)

        if entry.isFolder {
            try files.createDirectory(at: staging, withIntermediateDirectories: false)
        } else {
            try withOpenFile(staging, flags: O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC) { _ in }
        }
        defer { try? files.removeItem(at: staging) }

        try downloadContents(entry, storageID: storageID, to: staging, ancestors: [])
        try control.check()
        if let exactDestination {
            do {
                try move(staging, to: exactDestination)
                return exactDestination
            } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == EEXIST {
                throw PhoneError.operation("An item with that name already exists. Use Download to keep both copies.")
            }
        } else {
            return try publish(staging, as: entry.name, isFolder: entry.isFolder, in: parent)
        }
    }

    private func downloadContents(_ entry: PhoneEntry, storageID: UInt32, to target: URL,
                                  ancestors: Set<UInt32>) throws {
        currentName = entry.name
        if entry.isFolder {
            activeFile = nil
            report()
            guard !ancestors.contains(entry.id) else { throw PhoneError.invalidFolder }
            let folder = PhoneFolder(storageID: storageID, objectID: entry.id)
            let children = try phone.entries(in: folder)
            var reservedNames = Set<String>()
            for child in children {
                try control.check()
                let name = try availableName(child.name, isFolder: child.isFolder, excluding: reservedNames)
                let output = target.appending(path: name, directoryHint: child.isFolder ? .isDirectory : .notDirectory)
                if child.isFolder {
                    try files.createDirectory(at: output, withIntermediateDirectories: false)
                } else {
                    try withOpenFile(output, flags: O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC) { _ in }
                }
                reservedNames.insert(nameKey(name))
                try downloadContents(child, storageID: storageID, to: output,
                                     ancestors: ancestors.union([entry.id]))
            }
            return
        }

        startFile(size: entry.size)
        try withOpenFile(target, flags: O_WRONLY | O_NOFOLLOW | O_CLOEXEC) { descriptor in
            try phone.download(entry, to: descriptor, progress: bytesTransferred)
            let info = try fileInfo(descriptor)
            guard info.st_size >= 0, UInt64(info.st_size) == entry.size else {
                throw PhoneError.incompleteDownload(entry.name)
            }
            activeFile?.transferred = entry.size
            copiedBytes += entry.size
        }
    }

    private func publish(_ staging: URL, as originalName: String, isFolder: Bool, in parent: URL) throws -> URL {
        var siblings = Set(try files.contentsOfDirectory(atPath: parent.path(percentEncoded: false)).map(nameKey))
        while true {
            try control.check()
            let name = try availableName(originalName, isFolder: isFolder, excluding: siblings)
            let destination = parent.appending(path: name, directoryHint: .notDirectory)
            do {
                try move(staging, to: destination)
                return destination
            } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == EEXIST {
                siblings.insert(nameKey(name))
            }
        }
    }

    private func move(_ source: URL, to destination: URL) throws {
        try source.withUnsafeFileSystemRepresentation { sourcePath in
            try destination.withUnsafeFileSystemRepresentation { destinationPath in
                guard let sourcePath, let destinationPath else { throw fileError(EINVAL) }
                guard renamex_np(sourcePath, destinationPath, UInt32(RENAME_EXCL)) == 0 else {
                    throw fileError(errno)
                }
            }
        }
    }

    private func nameKey(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: nil)
    }

    private func availableName(_ original: String, isFolder: Bool, excluding names: Set<String>) throws -> String {
        try validate(original)
        guard names.contains(nameKey(original)) else { return original }

        let fileName = original as NSString
        let ext = isFolder ? "" : fileName.pathExtension
        var index = 2
        while true {
            let suffix = " (\(index))"
            let keepExtension = !ext.isEmpty && suffix.utf8.count + 1 + ext.utf8.count < 255
            let ending = keepExtension ? suffix + "." + ext : suffix
            var stem = keepExtension ? fileName.deletingPathExtension : original
            // Leave room for the suffix on filesystems with 255-byte components.
            while stem.utf8.count + ending.utf8.count > 255, !stem.isEmpty { stem.removeLast() }
            let candidate = stem + ending
            if !names.contains(nameKey(candidate)) { return candidate }
            index += 1
        }
    }

    private func validate(_ name: String) throws {
        guard Self.isSafeName(name) else {
            throw PhoneError.unsafeName(name)
        }
    }

    static func isSafeName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.utf8.contains(0)
    }

    private func withOpenFile<Result>(_ url: URL, flags: Int32,
                                      use: (Int32) throws -> Result) throws -> Result {
        let descriptor = try url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { throw fileError(EINVAL) }
            let descriptor = Darwin.open(path, flags, mode_t(0o666))
            guard descriptor >= 0 else { throw fileError(errno) }
            return descriptor
        }
        defer { close(descriptor) }
        return try use(descriptor)
    }

    private func fileInfo(_ descriptor: Int32) throws -> stat {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw fileError(errno) }
        return info
    }

    private func fileError(_ code: Int32) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code),
                userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(code))])
    }

    private func startFile(size: UInt64) {
        activeFile = (size, 0, .now)
        report(fraction: 0)
    }

    private func bytesTransferred(_ sent: UInt64, _: UInt64) -> Bool {
        if control.isCancelled { return false }
        if var file = activeFile {
            file.transferred = max(file.transferred, min(sent, file.size))
            activeFile = file
            report(fraction: file.size > 0 ? Double(file.transferred) / Double(file.size) : 0)
        }
        return true
    }

    private func report(fraction: Double? = nil, force: Bool = false) {
        let now = ContinuousClock.now
        if !force, let lastUpdate, lastUpdate.duration(to: now) < .milliseconds(100) { return }
        lastUpdate = now
        var progress = TransferProgress(name: currentName, completed: completed, total: total, fraction: fraction)
        if let file = activeFile {
            progress.fileBytes = file.transferred
            progress.fileSize = file.size
            let elapsed = file.started.duration(to: now).components
            let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            if seconds >= 0.12, file.transferred > 0 {
                let speed = Double(file.transferred) / seconds
                progress.bytesPerSecond = speed
                progress.secondsRemaining = Double(file.size - file.transferred) / speed
            }
        }
        onProgress(progress)
    }
}
