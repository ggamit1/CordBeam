import AppKit
import Combine
import Darwin
import Foundation
import os

@main
struct TransferChecks {
    @MainActor
    static func main() async throws {
        let scratch = FileManager.default.temporaryDirectory
            .appending(path: "USBTransferTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try makeDirectory(scratch)
        defer { try? FileManager.default.removeItem(at: scratch) }

        try roundTrip(in: scratch)
        try leavesExistingFilesAlone(in: scratch)
        try await browseAndReconnect()
        try await sortPhoneFiles()
        try await retriesAfterUnlock()
        try await unplugDuringTransfer(in: scratch)
        try await filePromises(in: scratch)
        try await confirmedDeletion()
        try await thumbnails()
        try await retryAndHistory(in: scratch)
        try liveMetrics(in: scratch)
        print("PASS: recursive and empty folders, matching contents, duplicate names, live byte progress/speed/ETA, cancellation, transfer retry, persisted history, unsafe names, navigation, file sorting, disconnect and reconnect, Finder promises, deletion, and thumbnails")
    }

    private static func roundTrip(in scratch: URL) throws {
        let phone = SimulatedPhone()
        let source = scratch.appending(path: "source")
        let destination = scratch.appending(path: "round-trip")
        let photos = source.appending(path: "Photos")
        let nested = photos.appending(path: "旅行")
        try makeDirectory(nested)
        try makeDirectory(photos.appending(path: "Empty"))
        try makeDirectory(destination.appending(path: "Photos (2)"))
        let data = Data([0, 13, 42, 128, 255])
        try data.write(to: nested.appending(path: "image.png"))
        let empty = source.appending(path: "notes.txt")
        try Data().write(to: empty)

        _ = phone.add(named: "Photos", to: phone.root)
        _ = phone.add(named: "NOTES.txt", data: Data([77]), to: phone.root)
        _ = phone.add(named: "notes (2).txt", data: Data([88]), to: phone.root)

        let observations = OSAllocatedUnfairLock(initialState: [TransferProgress]())
        let upload = FileTransfer(phone: phone, control: TransferControl()) { progress in
            observations.withLock { $0.append(progress) }
        }.upload([photos, empty], to: phone.root)
        try expect(upload.completed == 2 && upload.failure == nil, "upload finished")
        try expect(observations.withLock { $0.last?.completed == 2 && $0.last?.total == 2 }, "progress reported")
        let remote = try phone.entries(in: phone.root)
        let folder = try require(remote.first { $0.name == "Photos (2)" }, "numbered phone folder")
        let notes = try require(remote.first { $0.name == "notes (3).txt" }, "numbered phone file")
        try expect(notes.size == 0, "empty file uploaded")

        let download = FileTransfer(phone: phone, control: TransferControl()) { _ in }
            .download([folder, notes], storageID: phone.root.storageID, to: destination)
        try expect(download.completed == 2 && download.failure == nil, "download finished")
        let copied = destination.appending(path: "Photos (2) (2)")
        try expect(try Data(contentsOf: copied.appending(path: "旅行/image.png")) == data, "file bytes match")
        try expect(FileManager.default.fileExists(atPath: copied.appending(path: "Empty").path), "empty folder copied")
        try expect(try Data(contentsOf: destination.appending(path: notes.name)).isEmpty, "empty file downloaded")
    }

    private static func leavesExistingFilesAlone(in scratch: URL) throws {
        let phone = SimulatedPhone()
        let destination = scratch.appending(path: "cleanup")
        try makeDirectory(destination)
        let sentinel = Data([55, 7, 99])
        try sentinel.write(to: destination.appending(path: "existing.bin"))
        let first = phone.add(named: "existing.bin", data: Data([11]), to: phone.root)
        let second = phone.add(named: "interrupt.bin", data: Data([1, 2]), to: phone.root)
        phone.sampleDownloadProgress = true
        let control = TransferControl()
        let result = FileTransfer(phone: phone, control: control) { progress in
            if progress.name == second.name, (progress.fileBytes ?? 0) > 0 { control.cancel() }
        }.download([first, second], storageID: phone.root.storageID, to: destination)
        try expect(result.completed == 1 && result.cancelled, "cancel stops the batch")
        try expect(try Data(contentsOf: destination.appending(path: "existing.bin")) == sentinel, "original kept")
        try expect(try Data(contentsOf: destination.appending(path: "existing (2).bin")) == Data([11]), "completed copy kept")

        let unsafe = phone.add(named: "../outside", data: Data([1]), to: phone.root)
        let unsafeResult = FileTransfer(phone: phone, control: TransferControl()) { _ in }
            .download([unsafe], storageID: phone.root.storageID, to: destination)
        try expect(unsafeResult.completed == 0 && unsafeResult.failure != nil, "unsafe name refused")

        phone.truncateDownloads = true
        let truncated = FileTransfer(phone: phone, control: TransferControl()) { _ in }
            .download([second], storageID: phone.root.storageID, to: destination)
        try expect(truncated.completed == 0 && truncated.failure != nil, "short copy detected")
        let names = try FileManager.default.contentsOfDirectory(atPath: destination.path)
        try expect(Set(names) == ["existing.bin", "existing (2).bin"], "staging removed after both failures")
    }

    @MainActor
    private static func browseAndReconnect() async throws {
        let usb = SimulatedUSB()
        let phone = SimulatedPhone(usb: usb)
        let album = phone.add(named: "DCIM", to: phone.root)
        let photo = phone.add(named: "IMG.jpg", data: Data([1]),
                              to: PhoneFolder(storageID: phone.root.storageID, objectID: album.id))
        phone.showSecondPhone = true
        let browser = PhoneBrowser(worker: PhoneWorker(phone), phoneIsPresent: { _ in usb.isConnected })
        await browser.poll()
        try expect(browser.session == nil && browser.candidates.count == 2, "two phones require an explicit pick")
        await browser.connect(to: try require(browser.candidates.first, "simulated phone listed"))
        let original = try require(browser.sessionID, "connected")
        try expect(browser.entries == [album], "storage root read")
        await browser.openFolder(album)
        try expect(browser.entries == [photo] && browser.path.last?.name == "DCIM", "folder navigation")
        browser.selection = [photo.id]
        await browser.openPath(depth: 0)
        try expect(browser.path.isEmpty && browser.selection.isEmpty, "root navigation clears selection")
        let card = try require(browser.session?.storages.last, "card detected")
        await browser.openStorage(card)
        try expect(browser.storage == card && browser.entries.isEmpty && !browser.canUpload, "read-only storage respected")

        usb.isConnected = false
        await browser.poll()
        try expect(browser.session == nil && browser.entries.isEmpty, "removal clears session")
        usb.isConnected = true
        await browser.poll()
        await browser.connect(to: try require(browser.candidates.first, "phone detected again"))
        try expect(browser.sessionID != nil && browser.sessionID != original, "reconnect creates a new session")
    }

    @MainActor
    private static func sortPhoneFiles() async throws {
        let phone = SimulatedPhone()
        let older = Date(timeIntervalSince1970: 1_700_000_000)
        let newer = older.addingTimeInterval(60)
        let large = phone.add(named: "Image 10.jpg", data: Data([1, 2, 3]), modifiedAt: newer, to: phone.root)
        let unknown = phone.add(named: "Notes.txt", data: Data([1, 2]), to: phone.root)
        let folder = phone.add(named: "Older folder", modifiedAt: older, to: phone.root)
        let small = phone.add(named: "Image 2.jpg", data: Data([1]), modifiedAt: newer, to: phone.root)
        let browser = PhoneBrowser(worker: PhoneWorker(phone), phoneIsPresent: { _ in true })

        await browser.poll()
        try expect(browser.entries == [folder, small, large, unknown], "name sorting keeps folders first and orders numbers naturally")
        browser.selection = [large.id]
        browser.setSortOrder(PhoneSortOrder(field: .modifiedDate))
        try expect(browser.entries == [small, large, folder, unknown], "newest dates come first, ties use names, and unknown dates come last")
        try expect(browser.selectedEntries == [large], "changing the sort keeps the selected file")

        browser.setSortOrder(PhoneSortOrder(field: .modifiedDate, ascending: true))
        await browser.refresh()
        try expect(browser.entries == [folder, small, large, unknown], "refresh keeps oldest-first sorting and unknown dates last")
        try expect(browser.selectedEntries == [large], "refresh preserves selection after sorting")

        browser.setSortOrder(PhoneSortOrder(field: .size))
        try expect(browser.entries == [folder, large, unknown, small], "size sorts by bytes with folders first")
    }

    @MainActor
    private static func retriesAfterUnlock() async throws {
        let usb = SimulatedUSB()
        let phone = SimulatedPhone(usb: usb)
        phone.unavailableConnections = 1
        var time = ContinuousClock.now
        let browser = PhoneBrowser(worker: PhoneWorker(phone), phoneIsPresent: { _ in usb.isConnected },
                                   now: { time })
        await browser.poll()
        try expect(browser.session == nil && browser.connectionProblem != nil, "the locked phone is found")

        time = time.advanced(by: .seconds(2))
        await browser.poll()
        try expect(browser.session == nil, "the same phone is given time to unlock")

        time = time.advanced(by: .seconds(2))
        await browser.poll()
        try expect(browser.session != nil && browser.connectionProblem == nil, "the same phone connects automatically")
    }

    @MainActor
    private static func unplugDuringTransfer(in scratch: URL) async throws {
        let usb = SimulatedUSB()
        let phone = SimulatedPhone(usb: usb)
        let destination = scratch.appending(path: "interruption")
        try makeDirectory(destination)
        let fast = phone.add(named: "small.bin", data: Data([9]), to: phone.root)
        let slow = phone.add(named: "slow.bin", data: Data([1, 3, 5, 7]), to: phone.root)
        phone.slowItem = slow.id
        let browser = PhoneBrowser(worker: PhoneWorker(phone), phoneIsPresent: { _ in usb.isConnected })
        await browser.poll()
        let session = try require(browser.sessionID, "single phone connects automatically")
        let transfer = Task {
            await browser.download([fast, slow], storageID: 1, to: destination, in: session)
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !usb.isTransferring && .now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        usb.isConnected = false
        await browser.poll()
        await transfer.value

        try expect(usb.isTransferring, "interrupted an active transfer")
        try expect(browser.session == nil && browser.notice?.title == "Phone disconnected", "disconnect reported")
        try expect(try FileManager.default.contentsOfDirectory(atPath: destination.path) == ["small.bin"],
                   "only completed items remain after unplugging")
    }

    @MainActor
    private static func filePromises(in scratch: URL) async throws {
        let destination = scratch.appending(path: "finder", directoryHint: .isDirectory)
        try makeDirectory(destination)
        let usb = SimulatedUSB()
        let phone = SimulatedPhone(usb: usb)
        let payload = Data([0, 20, 255])
        let file = phone.add(named: "Finder copy.txt", data: payload, to: phone.root)
        let folder = phone.add(named: "Finder folder", to: phone.root)
        let child = PhoneFolder(storageID: phone.root.storageID, objectID: folder.id)
        _ = phone.add(named: "Child.bin", data: payload, to: child)
        _ = phone.add(named: "Empty folder", to: child)
        let browser = PhoneBrowser(worker: PhoneWorker(phone), phoneIsPresent: { _ in usb.isConnected })
        await browser.poll()
        let session = try require(browser.sessionID, "phone ready for drag")
        let batch = PhoneDragBatch(browser: browser, sessionID: session, storageID: phone.root.storageID)
        let filePromise = batch.promise(for: file)
        let folderPromise = batch.promise(for: folder)
        let fileDelegate = try require(filePromise.delegate, "file promise retains its delegate")
        try expect(fileDelegate.filePromiseProvider(filePromise, fileNameForType: filePromise.fileType) == file.name,
                   "Finder gets a plain filename")
        try expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty,
                   "starting a drag writes nothing")

        let exact = destination.appending(path: "Renamed by Finder.bin")
        let exactFolder = destination.appending(path: folder.name, directoryHint: .isDirectory)
        let first = Task { @MainActor in try await write(filePromise, to: exact) }
        let second = Task { @MainActor in try await write(folderPromise, to: exactFolder) }
        try await first.value
        try await second.value
        try expect(try Data(contentsOf: exact) == payload, "copy uses the exact URL provided by Finder")
        try expect(try Data(contentsOf: exactFolder.appending(path: "Child.bin")) == payload, "folder promise is recursive")
        try expect(FileManager.default.fileExists(atPath: exactFolder.appending(path: "Empty folder").path),
                   "folder promise preserves empty folders")

        let existing = Data([44])
        try existing.write(to: exact)
        do {
            try await write(filePromise, to: exact)
            throw CheckFailure(message: "existing file was replaced")
        } catch let error as PhoneError {
            try expect(error.localizedDescription.contains("already exists"), "destination collision is explained")
        }
        try expect(try Data(contentsOf: exact) == existing, "promise does not replace an existing file")

        usb.isConnected = false
        await browser.poll()
        do {
            try await write(filePromise, to: destination.appending(path: "disconnected.bin"))
            throw CheckFailure(message: "a promise from a disconnected phone was accepted")
        } catch let error as PhoneError {
            try expect(error.localizedDescription.contains("disconnected"), "stale promise is rejected")
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: destination.path)
        try expect(Set(names) == [exact.lastPathComponent, folder.name], "failed promises leave no partial files")
    }

    @MainActor
    private static func write(_ promise: NSFilePromiseProvider, to url: URL) async throws {
        let delegate = try require(promise.delegate, "promise delegate available")
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            delegate.filePromiseProvider(promise, writePromiseTo: url) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    @MainActor
    private static func confirmedDeletion() async throws {
        let phone = SimulatedPhone()
        let first = phone.add(named: "Selected.txt", data: Data([7]), to: phone.root)
        let second = phone.add(named: "Also selected.txt", data: Data([19]), to: phone.root)
        let folder = phone.add(named: "Keep this folder", to: phone.root)
        let browser = PhoneBrowser(worker: PhoneWorker(phone), phoneIsPresent: { _ in true })
        await browser.poll()
        let session = try require(browser.sessionID, "fake phone connected for deletion")
        browser.selection = Set([first.id, second.id, folder.id])

        await browser.deleteFiles([first], in: phone.root, session: UUID())
        try expect(browser.entries.contains(first), "an old confirmation cannot delete files")
        let stale = PhoneEntry(id: first.id, name: "Different.txt", isFolder: false, size: first.size)
        await browser.deleteFiles([second, stale], in: phone.root, session: session)
        try expect(browser.entries.contains(second), "all selections are checked before a batch starts")
        await browser.deleteFiles([folder], in: phone.root, session: session)
        try expect(browser.entries.contains(folder), "folder deletion cannot be requested through the file command")
        await browser.deleteFiles([first, second], in: phone.root, session: session)
        try expect(browser.entries == [folder], "both confirmed files are deleted")
        try expect(browser.selection == [folder.id] && browser.notice?.title == "2 items deleted", "selection and status update")
    }

    @MainActor
    private static func thumbnails() async throws {
        let png = try require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAADCAIAAAA2iEnWAAAAEklEQVR4nGMQ69j7e6EHAwoFAGQRCb4opTLuAAAAAElFTkSuQmCC"),
                              "synthetic PNG")
        let phone = SimulatedPhone()
        let folder = phone.add(named: "Gallery", to: phone.root)
        let photo = phone.add(named: "cover.png", data: png,
                              to: PhoneFolder(storageID: phone.root.storageID, objectID: folder.id))
        let browser = PhoneBrowser(worker: PhoneWorker(phone), phoneIsPresent: { _ in true })
        await browser.poll()
        let remote = await browser.thumbnail(for: folder)
        try expect(remote?.height == 3, "the phone folder preview falls back to the first photo")
        await browser.openFolder(folder)
        let individual = await browser.thumbnail(for: photo)
        try expect(individual?.width == 2, "an individual phone photo has a preview")
    }

    @MainActor
    private static func retryAndHistory(in scratch: URL) async throws {
        let destination = scratch.appending(path: "history-downloads", directoryHint: .isDirectory)
        let store = TransferHistoryStore(url: scratch.appending(path: "history-test/entries.json"))
        try makeDirectory(destination)
        let phone = SimulatedPhone()
        let first = phone.add(named: "Already copied.txt", data: Data([0, 4]), to: phone.root)
        let second = phone.add(named: "Retry me.txt", data: Data([3, 8, 9]), to: phone.root)
        phone.failDownloadOnce = second.id
        phone.sampleDownloadProgress = true
        let browser = PhoneBrowser(worker: PhoneWorker(phone), phoneIsPresent: { _ in true }, historyStore: store)
        await browser.poll()
        let session = try require(browser.sessionID, "phone ready for a transfer retry")

        await browser.download([first, second], storageID: 1, to: destination, in: session)
        try expect(browser.canRetry, "retry offered for a failed transfer")
        try expect(browser.history.map(\.name) == [first.name], "only completed items enter history")
        var transferEvents = 0
        var progressEvents = 0
        var progressObservation: AnyCancellable?
        let transferObservation = browser.$transfer.dropFirst().sink { transfer in
            transferEvents += 1
            if let transfer {
                progressObservation = transfer.$progress.dropFirst().sink { _ in progressEvents += 1 }
            }
        }
        await browser.retryLastTransfer()
        try expect(progressEvents > 0 && transferEvents == 2, "live progress updates repaint only the transfer bar")
        withExtendedLifetime((transferObservation, progressObservation)) {}
        try expect(!browser.canRetry, "successful retry clears the action")
        let names = try FileManager.default.contentsOfDirectory(atPath: destination.path)
        try expect(Set(names) == [first.name, second.name], "retry does not duplicate completed items")
        let received = try require(browser.history.first, "download appears in history")
        try expect(received.direction == .received && received.size == 3 && received.date <= .now
                   && received.localURL?.lastPathComponent == second.name, "received item keeps size, date and open path")
        try expect(try Data(contentsOf: require(received.localURL, "download path available")) == Data([3, 8, 9]),
                   "history points to the actual downloaded file")

        let source = scratch.appending(path: "Sent from Mac.txt")
        let bytes = Data([9, 8, 7, 6])
        try bytes.write(to: source)
        await browser.upload([source], to: phone.root, in: session)
        let sent = try require(browser.history.first, "upload appears first in history")
        try expect(sent.direction == .sent && sent.size == bytes.count && sent.localURL == nil, "sent entry keeps its size")
        try expect(try store.load() == browser.history, "complete history survives a restart")
    }

    private static func liveMetrics(in scratch: URL) throws {
        let phone = SimulatedPhone()
        phone.sampleDownloadProgress = true
        let destination = scratch.appending(path: "metrics", directoryHint: .isDirectory)
        try makeDirectory(destination)
        let image = phone.add(named: "Test image.bin", data: Data(repeating: 7, count: 4), to: phone.root)
        let observed = OSAllocatedUnfairLock(initialState: [TransferProgress]())
        let result = FileTransfer(phone: phone, control: TransferControl()) { progress in
            observed.withLock { $0.append(progress) }
        }.download([image], storageID: 1, to: destination)
        try expect(result.completed == 1, "slow copy completed")
        try expect(observed.withLock { updates in
            updates.contains { $0.fileBytes == 1 && $0.fileSize == 4 && ($0.bytesPerSecond ?? 0) > 0
                               && ($0.secondsRemaining ?? 0) > 0 }
        }, "progress includes real byte counts, measured speed, and remaining time during the copy")
    }

    private static func makeDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    private static func expect(_ value: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !value() { throw CheckFailure(message: message) }
    }

    private static func require<T>(_ value: T?, _ message: String) throws -> T {
        guard let value else { throw CheckFailure(message: message) }
        return value
    }
}

private struct CheckFailure: Error {
    let message: String
}

private final class SimulatedUSB: Sendable {
    private let connected = OSAllocatedUnfairLock(initialState: true)
    private let transferring = OSAllocatedUnfairLock(initialState: false)

    var isConnected: Bool {
        get { connected.withLock { $0 } }
        set { connected.withLock { $0 = newValue } }
    }

    var isTransferring: Bool {
        get { transferring.withLock { $0 } }
        set { transferring.withLock { $0 = newValue } }
    }
}

private final class SimulatedPhone: PhoneBackend {
    let root = PhoneFolder(storageID: 1, objectID: nil)
    private let key = PhoneKey(bus: 1, address: 2, vendor: 3, product: 4)
    private let usb: SimulatedUSB
    private var folders: [UInt32: [PhoneEntry]] = [:]
    private var files: [UInt32: Data] = [:]
    private var nextID: UInt32 = 100

    var showSecondPhone = false
    var unavailableConnections = 0
    var truncateDownloads = false
    var slowItem: UInt32?
    var failDownloadOnce: UInt32?
    var sampleDownloadProgress = false

    init(usb: SimulatedUSB = SimulatedUSB()) { self.usb = usb }

    func candidates() throws -> [PhoneCandidate] {
        guard usb.isConnected else { return [] }
        let phone = PhoneCandidate(id: key, name: "Simulated Android")
        if !showSecondPhone { return [phone] }
        let second = PhoneKey(bus: 1, address: 3, vendor: 3, product: 4)
        return [phone, PhoneCandidate(id: second, name: "Second phone")]
    }

    func connect(to key: PhoneKey) throws -> PhoneSession {
        if unavailableConnections > 0 {
            unavailableConnections -= 1
            throw PhoneError.connection("Unlock the phone to share its storage.")
        }
        return PhoneSession(key: key, name: "Simulated Android",
                            storages: [PhoneStorage(id: root.storageID, name: "Internal storage", isReadOnly: false),
                                       PhoneStorage(id: 2, name: "SD card", isReadOnly: true)])
    }

    func close() {}

    func entries(in folder: PhoneFolder) throws -> [PhoneEntry] {
        folders[folder.objectID ?? folder.storageID] ?? []
    }

    func createFolder(named name: String, in folder: PhoneFolder) throws -> UInt32 {
        add(named: name, to: folder).id
    }

    func deleteFile(_ entry: PhoneEntry) throws {
        guard !entry.isFolder, let parent = folders.first(where: { $0.value.contains(entry) })?.key else {
            throw PhoneError.operation("Missing file.")
        }
        folders[parent]?.removeAll { $0.id == entry.id }
        files.removeValue(forKey: entry.id)
    }

    func download(_ entry: PhoneEntry, to descriptor: Int32, progress: @escaping ByteProgress) throws {
        let data = files[entry.id] ?? Data()
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        try handle.write(contentsOf: data.prefix(1))
        if failDownloadOnce == entry.id {
            failDownloadOnce = nil
            throw PhoneError.operation("Simulated transfer problem.")
        }
        if sampleDownloadProgress { Thread.sleep(forTimeInterval: 0.16) }
        if entry.id == slowItem {
            usb.isTransferring = true
            while usb.isConnected && progress(1, entry.size) {
                Thread.sleep(forTimeInterval: 0.01)
            }
            throw PhoneError.operation("USB connection lost.")
        }
        guard progress(1, entry.size) else { throw PhoneError.cancelled }
        if !truncateDownloads {
            try handle.write(contentsOf: data.dropFirst())
        }
    }

    func upload(name: String, size: UInt64, from descriptor: Int32, to folder: PhoneFolder,
                progress: @escaping ByteProgress) throws {
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        let data = try handle.readToEnd() ?? Data()
        guard progress(UInt64(data.count), size) else { throw PhoneError.cancelled }
        _ = add(named: name, data: data, to: folder)
    }

    func add(named name: String, data: Data? = nil, modifiedAt: Date? = nil, to folder: PhoneFolder) -> PhoneEntry {
        let entry = PhoneEntry(id: nextID, name: name, isFolder: data == nil, size: UInt64(data?.count ?? 0),
                               modifiedAt: modifiedAt)
        folders[folder.objectID ?? folder.storageID, default: []].append(entry)
        files[nextID] = data
        nextID += 1
        return entry
    }
}
