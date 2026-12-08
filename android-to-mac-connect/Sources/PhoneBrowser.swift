import Foundation
import Combine
import CoreGraphics

struct FolderCrumb: Equatable, Sendable {
    let id: UInt32
    let name: String
}

struct BrowserNotice: Identifiable {
    enum Kind {
        case success, info, problem
    }

    let id = UUID()
    let kind: Kind
    let title: String
    let detail: String?
}

@MainActor
final class ActiveTransfer: ObservableObject, Identifiable {
    let id = UUID()
    let control: TransferControl
    let verb: String
    let completionWord: String
    @Published var progress: TransferProgress
    @Published var isCancelling = false

    init(control: TransferControl, verb: String, completionWord: String, progress: TransferProgress) {
        self.control = control
        self.verb = verb
        self.completionWord = completionWord
        self.progress = progress
    }
}

@MainActor
final class PhoneBrowser: ObservableObject {
    private let worker: PhoneWorker
    private let phoneIsPresent: @Sendable (PhoneKey) async -> Bool?
    private let now: () -> ContinuousClock.Instant
    private let historyStore: TransferHistoryStore?

    @Published private(set) var session: PhoneSession?
    @Published private(set) var sessionID: UUID?
    @Published private(set) var candidates: [PhoneCandidate] = []
    @Published private(set) var storage: PhoneStorage?
    @Published private(set) var path: [FolderCrumb] = []
    @Published private(set) var entries: [PhoneEntry] = []
    @Published private(set) var sortOrder = PhoneSortOrder()
    @Published private(set) var connectionProblem: String?
    @Published private(set) var isConnecting = false
    @Published private(set) var isLoading = false
    @Published private(set) var hasLoadedFolder = false
    @Published private(set) var transfer: ActiveTransfer?
    @Published private(set) var history: [TransferHistoryEntry] = []
    @Published private(set) var historyProblem: String?
    @Published private var retry: RetryRequest?
    @Published var notice: BrowserNotice?
    @Published var selection: Set<UInt32> = []

    private var isScanning = false
    private var isClosingSession = false
    private var thumbnailRequests = TransferControl()
    private var automaticRetry: (key: PhoneKey, at: ContinuousClock.Instant)?
    private var historyReadFailed = false

    private enum RetryRequest {
        case upload([URL], PhoneFolder, UUID)
        case download([PhoneEntry], PhoneFolder, URL, UUID)
    }

    init(worker: PhoneWorker, phoneIsPresent: @escaping @Sendable (PhoneKey) async -> Bool?,
         now: @escaping () -> ContinuousClock.Instant = { .now }, historyStore: TransferHistoryStore? = nil) {
        self.worker = worker
        self.phoneIsPresent = phoneIsPresent
        self.now = now
        self.historyStore = historyStore
        do {
            history = try historyStore?.load() ?? []
        } catch {
            historyReadFailed = true
            historyProblem = "Couldn’t read saved transfer history."
        }
    }

    var currentFolder: PhoneFolder? {
        storage.map { PhoneFolder(storageID: $0.id, objectID: path.last?.id) }
    }

    var canNavigate: Bool {
        session != nil && !isLoading && transfer == nil
    }

    var canUpload: Bool {
        canNavigate && hasLoadedFolder && storage?.isReadOnly == false
    }

    var canDownload: Bool {
        canNavigate && !selection.isEmpty
    }

    var canRetry: Bool {
        guard canNavigate, let retry else { return false }
        switch retry {
        case .upload(_, let folder, let session):
            return canUpload && session == sessionID && folder == currentFolder
        case .download(let items, let folder, _, let session):
            return session == sessionID && folder == currentFolder && items.allSatisfy(entries.contains)
        }
    }

    var selectedEntries: [PhoneEntry] {
        entries.filter { selection.contains($0.id) }
    }

    func monitor() async {
        while !Task.isCancelled {
            await poll()
            try? await Task.sleep(for: .seconds(2))
        }
    }

    func poll(retry: Bool = false) async {
        if let session, let observedID = sessionID {
            let connected = await phoneIsPresent(session.key)
            if connected == false, observedID == sessionID {
                await disconnect()
            }
            return
        }

        guard !isScanning, !isConnecting, !isClosingSession, !isLoading, transfer == nil else { return }
        isScanning = true
        defer { isScanning = false }

        if retry {
            automaticRetry = nil
            connectionProblem = nil
        }

        do {
            let detected = try await worker.run { try $0.candidates() }
            guard session == nil, !isConnecting else { return }
            if detected != candidates { connectionProblem = nil }
            candidates = detected
            if detected.count == 1, let candidate = detected.first {
                if let automaticRetry, automaticRetry.key == candidate.id, now() < automaticRetry.at { return }
                await connect(to: candidate)
                automaticRetry = session == nil ? (candidate.id, now().advanced(by: .seconds(4))) : nil
            } else {
                automaticRetry = nil
            }
        } catch {
            connectionProblem = error.localizedDescription
        }
    }

    func connect(to candidate: PhoneCandidate) async {
        guard session == nil, !isConnecting, !isClosingSession else { return }
        isConnecting = true
        connectionProblem = nil
        defer { isConnecting = false }

        do {
            let session = try await worker.run { try $0.connect(to: candidate.id) }
            guard let firstStorage = session.storages.first else {
                _ = try? await worker.run { $0.close() }
                throw PhoneError.connection("The phone hasn’t shared its storage. Unlock it and select File transfer.")
            }
            self.session = session
            sessionID = UUID()
            storage = firstStorage
            await load(firstStorage, path: [])
        } catch {
            connectionProblem = error.localizedDescription
        }
    }

    func openFolder(_ entry: PhoneEntry) async {
        guard canNavigate, entry.isFolder, entries.contains(entry), let storage else { return }
        await load(storage, path: path + [FolderCrumb(id: entry.id, name: entry.name)])
    }

    func openPath(depth: Int) async {
        guard canNavigate, depth >= 0, depth < path.count, let storage else { return }
        await load(storage, path: Array(path.prefix(depth)))
    }

    func openStorage(_ storage: PhoneStorage) async {
        guard canNavigate, self.storage?.id != storage.id, session?.storages.contains(storage) == true else { return }
        await load(storage, path: [])
    }

    func refresh() async {
        guard canNavigate, let storage else { return }
        await load(storage, path: path, preserveSelection: true)
    }

    func upload(_ sources: [URL], to folder: PhoneFolder, in expectedSession: UUID) async {
        guard canUpload, !sources.isEmpty, expectedSession == sessionID, folder == currentFolder else { return }
        let result = await runTransfer(verb: "Uploading", name: sources[0].lastPathComponent, count: sources.count,
                                       session: expectedSession) { transfer in
            transfer.upload(sources, to: folder)
        }
        if expectedSession == sessionID, let storage {
            if result.completed < sources.count {
                retry = .upload(Array(sources.dropFirst(result.completed)), folder, expectedSession)
            }
            await load(storage, path: path, preserveSelection: true, reportErrors: notice == nil)
        }
    }

    func download(_ items: [PhoneEntry], storageID: UInt32, to destination: URL, in expectedSession: UUID) async {
        guard canNavigate, !items.isEmpty, expectedSession == sessionID, let folder = currentFolder,
              storageID == folder.storageID else { return }
        let result = await runTransfer(verb: "Downloading", name: items[0].name, count: items.count,
                                       session: expectedSession) { transfer in
            transfer.download(items, storageID: storageID, to: destination)
        }
        if expectedSession == sessionID, result.completed < items.count {
            retry = .download(Array(items.dropFirst(result.completed)), folder, destination, expectedSession)
        }
    }

    func retryLastTransfer() async {
        guard canRetry, let retry else { return }
        switch retry {
        case .upload(let sources, let folder, let session):
            await upload(sources, to: folder, in: session)
        case .download(let items, let folder, let destination, let session):
            await download(items, storageID: folder.storageID, to: destination, in: session)
        }
    }

    func fulfillPromise(_ item: PhoneEntry, storageID: UInt32, to destination: URL,
                        in expectedSession: UUID, control: TransferControl) async throws {
        try control.check()
        guard expectedSession == sessionID, let session else {
            throw PhoneError.connection("The phone disconnected. Reconnect it and drag the item again.")
        }
        guard canNavigate, session.storages.contains(where: { $0.id == storageID }) else {
            throw PhoneError.operation("Wait until the app is ready, then drag the item again.")
        }

        let source = currentFolder
        let result = await runTransfer(verb: "Downloading", name: item.name, count: 1,
                                       session: expectedSession, control: control) { transfer in
            transfer.downloadPromised(item, storageID: storageID, to: destination)
        }
        if result.completed == 1 { return }
        if expectedSession != sessionID { throw PhoneError.connection("The phone disconnected during the copy.") }
        if let source, source.storageID == storageID, entries.contains(item) {
            retry = .download([item], source, destination.deletingLastPathComponent(), expectedSession)
        }
        if result.cancelled { throw PhoneError.cancelled }
        throw PhoneError.operation(result.failure ?? "Couldn’t copy the item to your Mac.")
    }

    func deleteFiles(_ files: [PhoneEntry], in folder: PhoneFolder, session expectedSession: UUID) async {
        guard canUpload, !files.isEmpty, files.allSatisfy({ !$0.isFolder }), folder == currentFolder,
              expectedSession == sessionID else { return }
        await runTransfer(verb: "Deleting", name: files[0].name, count: files.count,
                          session: expectedSession, completionWord: "deleted") { transfer in
            transfer.deleteFiles(files, from: folder)
        }
        if expectedSession == sessionID, let storage {
            await load(storage, path: path, preserveSelection: true, reportErrors: false)
        }
    }

    func thumbnail(for entry: PhoneEntry) async -> CGImage? {
        guard canNavigate, let sessionID, let folder = currentFolder else { return nil }
        let navigation = thumbnailRequests
        let request = TransferControl()
        let image = try? await withTaskCancellationHandler {
            try await worker.run { backend in
                try ImageThumbnails.phone(entry, in: folder, backend: backend) {
                    !navigation.isCancelled && !request.isCancelled
                }
            }
        } onCancel: {
            request.cancel()
        }
        guard sessionID == self.sessionID, !navigation.isCancelled, !request.isCancelled else { return nil }
        return image
    }

    private func cancelThumbnails() {
        thumbnailRequests.cancel()
        thumbnailRequests = TransferControl()
    }

    func cancelTransfer() {
        guard let transfer else { return }
        transfer.control.cancel()
        self.transfer?.isCancelling = true
    }

    func setSortOrder(_ order: PhoneSortOrder) {
        guard order != sortOrder else { return }
        sortOrder = order
        entries.sort(by: order.precedes)
    }

    private func load(_ storage: PhoneStorage, path: [FolderCrumb], preserveSelection: Bool = false,
                      reportErrors: Bool = true) async {
        guard let sessionID, !isLoading else { return }
        cancelThumbnails()
        isLoading = true
        defer { isLoading = false }
        if reportErrors { notice = nil }

        let folder = PhoneFolder(storageID: storage.id, objectID: path.last?.id)
        do {
            let contents = try await worker.run { try $0.entries(in: folder) }
            guard sessionID == self.sessionID else { return }
            self.storage = storage
            self.path = path
            hasLoadedFolder = true
            entries = contents.sorted(by: sortOrder.precedes)
            if preserveSelection {
                selection.formIntersection(entries.map(\.id))
            } else {
                selection.removeAll()
            }
        } catch {
            guard sessionID == self.sessionID, reportErrors else { return }
            notice = BrowserNotice(kind: .problem, title: "Couldn’t load folder", detail: error.localizedDescription)
        }
    }

    private func disconnect() async {
        isClosingSession = true
        defer { isClosingSession = false }
        transfer?.control.cancel()
        cancelThumbnails()
        session = nil
        sessionID = nil
        storage = nil
        path = []
        entries = []
        hasLoadedFolder = false
        selection = []
        retry = nil
        candidates = []
        automaticRetry = nil
        connectionProblem = nil
        if transfer == nil {
            notice = BrowserNotice(kind: .info, title: "Phone disconnected", detail: nil)
        }
        _ = try? await worker.run { $0.close() }
    }

    @discardableResult
    private func runTransfer(verb: String, name: String, count: Int, session: UUID,
                             control: TransferControl = TransferControl(), completionWord: String = "copied",
                             perform: @escaping @Sendable (FileTransfer) -> TransferResult) async -> TransferResult {
        cancelThumbnails()
        let operation = ActiveTransfer(control: control, verb: verb, completionWord: completionWord,
                                       progress: TransferProgress(name: name, completed: 0, total: count, fraction: nil))
        transfer = operation
        notice = nil
        retry = nil

        let (updates, progressSink) = AsyncStream<TransferProgress>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let displayUpdates = Task { @MainActor [weak self] in
            for await progress in updates {
                guard self?.transfer?.id == operation.id else { return }
                self?.transfer?.progress = progress
            }
        }
        defer {
            progressSink.finish()
            displayUpdates.cancel()
            transfer = nil
        }

        do {
            let result = try await worker.run { backend in
                let runner = FileTransfer(phone: backend, control: control) { progress in
                    progressSink.yield(progress)
                }
                return perform(runner)
            }
            // The USB operation can fail before periodic detection notices a removed phone.
            if session == sessionID, let phone = self.session, (result.failure != nil || result.cancelled) {
                let stillPresent = await phoneIsPresent(phone.key)
                if stillPresent == false, session == sessionID { await disconnect() }
            }
            recordHistory(result.history)
            let interrupted = session != sessionID
            present(result, disconnected: interrupted, completionWord: completionWord)
            return result
        } catch {
            let reason = error.localizedDescription
            notice = BrowserNotice(kind: .problem, title: "Transfer interrupted", detail: reason)
            return TransferResult(completed: 0, total: count, failure: reason)
        }
    }

    private func recordHistory(_ finished: [TransferHistoryEntry]) {
        guard !finished.isEmpty else { return }
        history.insert(contentsOf: finished.reversed(), at: 0)
        guard let historyStore, !historyReadFailed else { return }
        do {
            try historyStore.save(history)
            historyProblem = nil
        } catch {
            historyProblem = "Couldn’t save transfer history to this Mac."
        }
    }

    private func present(_ result: TransferResult, disconnected: Bool, completionWord: String) {
        let operation = completionWord == "deleted" ? "Deletion" : "Transfer"
        let count = result.completed
        if count == result.total {
            notice = BrowserNotice(kind: .success, title: count == 1 ? "1 item \(completionWord)" : "\(count) items \(completionWord)",
                                   detail: nil)
            return
        }

        let title: String
        let reason: String?
        if disconnected {
            title = "Phone disconnected"
            reason = "Reconnect your phone to start another transfer."
        } else if result.cancelled {
            title = "\(operation) canceled"
            reason = nil
        } else {
            title = "\(operation) stopped"
            reason = result.failure
        }
        let finished = count > 0 ? "\(count) of \(result.total) items \(completionWord)." : nil
        let remaining = result.partialUpload ? "A partial copy may remain on your phone." : nil
        let detail = [reason, finished, remaining].compactMap { $0 }.joined(separator: " ")
        notice = BrowserNotice(kind: result.cancelled && !disconnected ? .info : .problem, title: title,
                               detail: detail.isEmpty ? nil : detail)
    }
}
