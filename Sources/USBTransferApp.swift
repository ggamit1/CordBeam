import AppKit
import SwiftUI
import UniformTypeIdentifiers

@main
struct USBTransferApp: App {
    @StateObject private var browser: PhoneBrowser
    @NSApplicationDelegateAdaptor(USBTransferDelegate.self) private var delegate

    init() {
        let presence = USBPresenceMonitor()
        _browser = StateObject(wrappedValue: PhoneBrowser(worker: PhoneWorker(MTPBackend()),
                                                   phoneIsPresent: { await presence.contains($0) },
                                                   historyStore: .forApp))
    }

    var body: some Scene {
        Window("CordBeam", id: "transfer") {
            TransferWindow(browser: browser)
                .frame(minWidth: 680, minHeight: 520)
                .onAppear { delegate.startMonitoring(browser) }
        }
        .defaultSize(width: 840, height: 620)
    }
}

@MainActor
final class USBTransferDelegate: NSObject, NSApplicationDelegate {
    private weak var browser: PhoneBrowser?
    private var monitor: Task<Void, Never>?

    func startMonitoring(_ browser: PhoneBrowser) {
        guard monitor == nil else { return }
        self.browser = browser
        monitor = Task { await browser.monitor() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        monitor?.cancel()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let browser, browser.transfer != nil else { return .terminateNow }
        browser.cancelTransfer()
        Task { @MainActor in
            while browser.transfer != nil {
                try? await Task.sleep(for: .milliseconds(150))
            }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

private struct TransferWindow: View {
    @ObservedObject var browser: PhoneBrowser
    @State private var phoneThumbnails = false
    @State private var phoneDropTargeted = false
    @State private var deletion: DeletionRequest?
    @State private var showsHistory = false

    private struct DeletionRequest {
        let files: [PhoneEntry]
        let folder: PhoneFolder
        let session: UUID

        var title: String { files.count == 1 ? "Delete this file?" : "Delete \(files.count) files?" }
        var message: String {
            files.count == 1 ? "“\(files[0].name)” will be permanently deleted from your phone."
                : "These \(files.count) files will be permanently deleted from your phone."
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if browser.session != nil {
                fileBrowser
            } else {
                ConnectView(candidates: browser.candidates, isConnecting: browser.isConnecting,
                            problem: browser.connectionProblem) { candidate in
                    Task { await browser.connect(to: candidate) }
                } retry: {
                    Task { await browser.poll(retry: true) }
                }
            }
            if let transfer = browser.transfer {
                TransferStatusView(transfer: transfer, cancel: browser.cancelTransfer)
            } else if let notice = browser.notice {
                noticeBar(notice)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .alert(deletion?.title ?? "Delete files?", isPresented: Binding(
            get: { deletion != nil },
            set: { if !$0 { deletion = nil } }
        ), presenting: deletion) { request in
            Button("Delete", role: .destructive) {
                Task { await browser.deleteFiles(request.files, in: request.folder, session: request.session) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { request in
            Text(request.message)
        }
        .sheet(isPresented: $showsHistory) { TransferHistoryView(browser: browser) }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if browser.session != nil {
                    Button(action: chooseUpload) {
                        Label("Upload", systemImage: "arrow.up")
                    }
                    .labelStyle(.titleAndIcon)
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut("o", modifiers: .command)
                    .disabled(!browser.canUpload)
                    .help("Copy files or folders to this phone folder")

                    Button { chooseDownload(browser.selectedEntries) } label: {
                        Label("Download", systemImage: "arrow.down")
                    }
                    .labelStyle(.titleAndIcon)
                    .buttonStyle(.glass)
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(!browser.canDownload)
                    .help("Copy selected items to your Mac")

                    Button { chooseDeletion(browser.selectedEntries) } label: {
                        Label("Delete", systemImage: "trash")
                    }
                    .labelStyle(.iconOnly)
                    .disabled(!browser.canUpload || !browser.selectedEntries.contains { !$0.isFolder })
                    .help("Permanently delete the selected Android files")

                    Button {
                        Task { await browser.refresh() }
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .labelStyle(.iconOnly)
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(!browser.canNavigate)
                    .help("Refresh this folder")
                }
                Button { showsHistory = true } label: {
                    Label("History", systemImage: "clock.arrow.circlepath")
                }
                .labelStyle(.titleAndIcon)
                .keyboardShortcut("y", modifiers: [.command, .shift])
                .help("View sent and received files")
            }
        }
    }

    private var fileBrowser: some View {
        VStack(spacing: 12) {
            connectedHeader
            phonePanel
            HStack {
                Label(phoneDropTargeted ? "Release to upload" : "Drop from Finder to upload", systemImage: "arrow.down.to.line")
                    .foregroundStyle(phoneDropTargeted ? Color.accentColor : Color.primary)
                Spacer()
                Label("Drag to Finder to download", systemImage: "arrow.up.right")
                    .foregroundStyle(.secondary)
            }
            .font(.callout.weight(.medium))
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .contentShape(.rect)
            .glassEffect(.regular.tint(Color.accentColor.opacity(phoneDropTargeted ? 0.25 : 0.06)),
                         in: .rect(cornerRadius: 12))
            .dropDestination(for: URL.self) { urls, _ in
                dropOnPhone(urls.filter(\.isFileURL))
            } isTargeted: {
                phoneDropTargeted = $0 && browser.canUpload
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 15)
        .padding(.bottom, 11)
        .background {
            RadialGradient(colors: [Color.accentColor.opacity(0.16), .clear],
                           center: UnitPoint(x: 0.06, y: 0), startRadius: 5, endRadius: 460)
        }
        .onChange(of: browser.canUpload) {
            if !browser.canUpload { phoneDropTargeted = false }
        }
    }

    private var connectedHeader: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 13) {
                Image(systemName: "smartphone")
                    .font(.system(size: 21, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 46, height: 46)
                    .glassEffect(.regular.tint(.accentColor.opacity(0.20)), in: .rect(cornerRadius: 14))
                    .accessibilityHidden(true)
                Text(browser.session?.name ?? "Android phone")
                    .font(.system(size: 22, weight: .semibold))
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Label {
                    Text("USB connected").font(.caption.weight(.semibold))
                } icon: {
                    Circle().fill(.green).frame(width: 7, height: 7)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .glassEffect(.regular.tint(.green.opacity(0.13)))
            }
        }
    }

    private var phonePanel: some View {
        VStack(spacing: 0) {
            HStack {
                folderBar
                sortMenu
                Picker("File view", selection: $phoneThumbnails) {
                    Label("List", systemImage: "list.bullet").labelStyle(.iconOnly).tag(false)
                    Label("Thumbnails", systemImage: "square.grid.2x2").labelStyle(.iconOnly).tag(true)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 80)
                .help("Switch between list and thumbnail view")
                .padding(.trailing, 12)
            }
            .background(.bar)
            Divider()
            ZStack {
                FilePaneView(entries: browser.entries, selection: $browser.selection, sortOrder: browser.sortOrder,
                             setSortOrder: browser.setSortOrder, showsThumbnails: phoneThumbnails,
                             acceptsDrop: browser.canUpload, canPreview: browser.canNavigate, accessibilityName: "Android files",
                             open: openPhoneItem, thumbnail: { await browser.thumbnail(for: $0) }, dragItem: phoneDragItem,
                             downloadSelection: browser.canNavigate ? { chooseDownload($0) } : nil,
                             deleteSelection: browser.canUpload ? { chooseDeletion($0) } : nil,
                             drop: dropOnPhone, highlightDrop: { phoneDropTargeted = $0 })
                    .id(phoneThumbnails)

                if browser.isLoading {
                    ProgressView("Opening folder…")
                        .controlSize(.small)
                        .padding(12)
                        .glassEffect(in: .rect(cornerRadius: 10))
                        .allowsHitTesting(false)
                } else if browser.entries.isEmpty {
                    ContentUnavailableView {
                        Label {
                            Text(browser.hasLoadedFolder ? "Folder is empty" : "Folder unavailable")
                        } icon: {
                            Image(nsImage: GlassFolderIcon.thumbnail)
                        }
                    } description: {
                        if browser.canUpload { Text("Drag items here from Finder.") }
                    }
                    .allowsHitTesting(false)
                }
                if phoneDropTargeted {
                    DropOverlay(title: "Drop to upload").padding(6).allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            selectionFooter
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.88))
        .clipShape(.rect(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(Color.primary.opacity(0.10))
                .allowsHitTesting(false)
        }
    }

    private var sortMenu: some View {
        let order = browser.sortOrder
        return Menu {
            Picker("Sort by", selection: Binding(
                get: { browser.sortOrder.field },
                set: { browser.setSortOrder(PhoneSortOrder(field: $0)) }
            )) {
                ForEach(PhoneSortOrder.Field.allCases, id: \.self) { field in
                    Text(field.title).tag(field)
                }
            }
            Divider()
            Picker("Sort order", selection: Binding(
                get: { browser.sortOrder.ascending },
                set: { browser.setSortOrder(PhoneSortOrder(field: browser.sortOrder.field, ascending: $0)) }
            )) {
                Text(order.field.ascendingTitle).tag(true)
                Text(order.field.descendingTitle).tag(false)
            }
        } label: {
            Label("Sort", systemImage: "arrow.up.arrow.down")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Sort files by \(order.field.title)")
    }

    private var selectionFooter: some View {
        let count = browser.entries.count
        let selected = browser.selection.count
        return HStack(spacing: 7) {
            Text(count == 1 ? "1 item" : "\(count) items")
            if selected > 0 {
                Text("·").accessibilityHidden(true)
                Text("\(selected) selected")
            }
            Spacer()
            Button(selected == count && count > 0 ? "Deselect All" : "Select All") {
                browser.selection = selected == count ? [] : Set(browser.entries.map(\.id))
            }
            .buttonStyle(.borderless)
            .disabled(count == 0)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func openPhoneItem(_ item: PhoneEntry) {
        guard browser.canNavigate else { return }
        if item.isFolder {
            Task { await browser.openFolder(item) }
        } else {
            chooseDownload([item])
        }
    }

    private func phoneDragItem(_ entry: PhoneEntry, batch: inout PhoneDragBatch?) -> (any NSPasteboardWriting)? {
        guard browser.canNavigate, let session = browser.sessionID, let storage = browser.storage,
              FileTransfer.isSafeName(entry.name) else { return nil }
        let active = batch ?? PhoneDragBatch(browser: browser, sessionID: session, storageID: storage.id)
        batch = active
        return active.promise(for: entry)
    }

    private func dropOnPhone(_ urls: [URL]) -> Bool {
        guard !urls.isEmpty, browser.canUpload, let folder = browser.currentFolder,
              let session = browser.sessionID else { return false }
        Task { await browser.upload(urls, to: folder, in: session) }
        return true
    }

    private func chooseDeletion(_ selected: [PhoneEntry]) {
        let files = selected.filter { !$0.isFolder }
        guard browser.canUpload, !files.isEmpty, let folder = browser.currentFolder, let session = browser.sessionID else { return }
        deletion = DeletionRequest(files: files, folder: folder, session: session)
    }

    private var folderBar: some View {
        HStack(spacing: 12) {
            Button {
                Task { await browser.openPath(depth: browser.path.count - 1) }
            } label: {
                Label("Parent folder", systemImage: "chevron.left")
                    .labelStyle(.iconOnly)
                    .frame(width: 25, height: 25)
            }
            .buttonStyle(.glass)
            .disabled(!browser.canNavigate || browser.path.isEmpty)
            .help("Go to the parent folder")

            ScrollView(.horizontal) {
                HStack(spacing: 7) {
                    storageCrumb
                    ForEach(Array(browser.path.enumerated()), id: \.element.id) { depth, folder in
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                        if depth == browser.path.count - 1 {
                            Text(folder.name)
                                .font(.callout.weight(.semibold))
                        } else {
                            Button(folder.name) { Task { await browser.openPath(depth: depth + 1) } }
                                .buttonStyle(.plain)
                                .foregroundStyle(.secondary)
                                .disabled(!browser.canNavigate)
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            .scrollIndicators(.hidden)

            if browser.storage?.isReadOnly == true {
                Label("Read only", systemImage: "lock")
                    .labelStyle(.iconOnly)
                    .help("This phone storage is read only")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Folder path")
    }

    @ViewBuilder private var storageCrumb: some View {
        if let storage = browser.storage {
            if let storages = browser.session?.storages, storages.count > 1 {
                Menu {
                    ForEach(storages) { target in
                        Button {
                            Task { await browser.openStorage(target) }
                        } label: {
                            if target.id == storage.id {
                                Label(target.name, systemImage: "checkmark")
                            } else {
                                Text(target.name)
                            }
                        }
                    }
                    Divider()
                    Button("Storage root") { Task { await browser.openPath(depth: 0) } }
                        .disabled(browser.path.isEmpty)
                } label: {
                    Label(storage.name, systemImage: "internaldrive")
                        .font(.callout.weight(.semibold))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(!browser.canNavigate)
                .accessibilityHint("Choose a phone storage location")
            } else if browser.path.isEmpty {
                Label(storage.name, systemImage: "internaldrive")
                    .font(.callout.weight(.semibold))
            } else {
                Button {
                    Task { await browser.openPath(depth: 0) }
                } label: {
                    Label(storage.name, systemImage: "internaldrive")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .disabled(!browser.canNavigate)
            }
        }
    }

    private func noticeBar(_ notice: BrowserNotice) -> some View {
        HStack(spacing: 10) {
            Image(systemName: notice.kind == .success ? "checkmark.circle.fill"
                  : notice.kind == .problem ? "exclamationmark.circle.fill" : "info.circle")
                .foregroundStyle(notice.kind == .success ? Color.green
                                 : notice.kind == .problem ? Color.orange : Color.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(notice.title).font(.callout.weight(.medium))
                if let detail = notice.detail {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if browser.canRetry {
                Button("Retry") { Task { await browser.retryLastTransfer() } }
                    .buttonStyle(.glass)
                    .help("Copy the remaining items again")
            }
            Button {
                browser.notice = nil
            } label: {
                Label("Dismiss message", systemImage: "xmark")
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 16)
        .background(alignment: .top) { Divider() }
    }

    private func chooseUpload() {
        guard browser.canUpload, let session = browser.sessionID, let folder = browser.currentFolder else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Upload"
        present(panel) {
            let urls = panel.urls
            Task { await browser.upload(urls, to: folder, in: session) }
        }
    }

    private func chooseDownload(_ items: [PhoneEntry]) {
        guard browser.canNavigate, !items.isEmpty, let session = browser.sessionID,
              let storageID = browser.storage?.id else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Download Here"
        panel.message = "Choose where to save the items from your phone."
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        present(panel) {
            guard let destination = panel.url else { return }
            Task { await browser.download(items, storageID: storageID, to: destination, in: session) }
        }
    }

    private func present(_ panel: NSOpenPanel, onAccept: @escaping @MainActor () -> Void) {
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            if response == .OK { onAccept() }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            panel.begin(completionHandler: completion)
        }
    }
}

private struct TransferStatusView: View {
    @ObservedObject var transfer: ActiveTransfer
    let cancel: () -> Void

    private var progress: TransferProgress { transfer.progress }
    private var isCopy: Bool { transfer.completionWord == "copied" }
    private var fraction: Double {
        if isCopy { return progress.fraction ?? 0 }
        return Double(progress.completed) / Double(max(progress.total, 1))
    }

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "arrow.left.arrow.right")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 33, height: 33)
                .glassEffect(in: .rect(cornerRadius: 10))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(transfer.isCancelling ? "Canceling…" : "\(transfer.verb) \(progress.name)")
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Text("\(progress.completed) of \(progress.total)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 64, alignment: .trailing)
                        .accessibilityLabel("\(progress.completed) of \(progress.total) items \(transfer.completionWord)")
                }

                GeometryReader { geometry in
                    Capsule()
                        .fill(Color.accentColor.opacity(0.14))
                        .overlay(alignment: .leading) {
                            Capsule()
                                .fill(Color.accentColor)
                                .frame(width: geometry.size.width * fraction)
                        }
                }
                .frame(height: 5)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(isCopy ? "Current item progress" : "Deletion progress")
                .accessibilityValue(isCopy && progress.fraction == nil
                                    ? "Preparing" : fraction.formatted(.percent.precision(.fractionLength(0))))

                if isCopy { transferMetrics }
            }

            Button("Cancel", action: cancel)
                .buttonStyle(.glass)
                .disabled(transfer.isCancelling)
        }
        .padding(14)
        .background(alignment: .top) { Divider() }
        .transaction {
            $0.animation = nil
            $0.disablesAnimations = true
        }
    }

    private var transferMetrics: some View {
        HStack(spacing: 12) {
            Text(byteCount)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Text(transferSpeed)
                .frame(width: 87, alignment: .trailing)
            Text(remainingTime)
                .frame(width: 94, alignment: .trailing)
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }

    private var byteCount: String {
        guard let bytes = progress.fileBytes, let size = progress.fileSize else { return "Preparing…" }
        return "\(bytes.formatted(.byteCount(style: .file))) of \(size.formatted(.byteCount(style: .file)))"
    }

    private var transferSpeed: String {
        guard let speed = progress.bytesPerSecond else { return "— MB/s" }
        return "\((speed / 1_000_000).formatted(.number.precision(.fractionLength(2)))) MB/s"
    }

    private var remainingTime: String {
        guard let seconds = progress.secondsRemaining else { return "— left" }
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .abbreviated
        formatter.allowedUnits = [.hour, .minute, .second]
        formatter.maximumUnitCount = 2
        return formatter.string(from: ceil(seconds)).map { "\($0) left" } ?? "— left"
    }
}

private struct TransferHistoryView: View {
    @ObservedObject var browser: PhoneBrowser
    @Environment(\.dismiss) private var dismiss
    @State private var filter: TransferHistoryEntry.Direction?
    @State private var missingFile: String?
    @State private var sortOrder = [KeyPathComparator(\TransferHistoryEntry.date, order: .reverse)]

    private var entries: [TransferHistoryEntry] {
        let matching = filter.map { direction in browser.history.filter { $0.direction == direction } } ?? browser.history
        return matching.sorted(using: sortOrder)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Transfer History")
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Menu {
                    Button("Newest First") { sortOrder = [KeyPathComparator(\.date, order: .reverse)] }
                    Button("Oldest First") { sortOrder = [KeyPathComparator(\.date, order: .forward)] }
                } label: {
                    Label("Sort by Date", systemImage: "arrow.up.arrow.down")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                Picker("Filter transfer history", selection: $filter) {
                    Text("All").tag(TransferHistoryEntry.Direction?.none)
                    Text("Sent").tag(Optional(TransferHistoryEntry.Direction.sent))
                    Text("Received").tag(Optional(TransferHistoryEntry.Direction.received))
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 220)
            }
            .padding(16)
            Divider()

            if entries.isEmpty {
                ContentUnavailableView("No \(filter?.rawValue.appending(" ") ?? "")transfers yet", systemImage: "clock")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Table(entries, sortOrder: $sortOrder) {
                    TableColumn("Item", value: \.name) { entry in
                        Label {
                            Text(entry.name)
                        } icon: {
                            if entry.isFolder {
                                Image(nsImage: GlassFolderIcon.small)
                            } else {
                                Image(systemName: "document")
                            }
                        }
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(entry.name)
                    }
                    TableColumn("Direction") { entry in
                        Text(entry.direction == .sent ? "Sent" : "Received")
                    }
                    .width(min: 66, ideal: 75)
                    TableColumn("Size", value: \.size) { entry in
                        Text(entry.size.formatted(.byteCount(style: .file)))
                            .monospacedDigit()
                    }
                    .width(min: 66, ideal: 82)
                    TableColumn("Date", value: \.date) { entry in
                        Text(entry.date.formatted(date: .abbreviated, time: .shortened))
                            .lineLimit(1)
                    }
                    .width(min: 145, ideal: 162)
                    TableColumn("Action") { entry in
                        if let url = entry.localURL {
                            Button("Open") { open(url, name: entry.name) }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("Open \(entry.name)")
                        }
                    }
                    .width(66)
                }
            }
            Divider()
            HStack {
                if let problem = browser.historyProblem {
                    Label(problem, systemImage: "exclamationmark.circle")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(12)
        }
        .frame(minWidth: 680, idealWidth: 740, minHeight: 360, idealHeight: 440)
        .alert("Couldn’t open the item", isPresented: Binding(
            get: { missingFile != nil }, set: { if !$0 { missingFile = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(missingFile ?? "")
        }
    }

    private func open(_ url: URL, name: String) {
        guard url.isFileURL, FileManager.default.fileExists(atPath: url.path), NSWorkspace.shared.open(url) else {
            missingFile = "“\(name)” may have been moved or removed from your Mac."
            return
        }
    }
}

private struct DropOverlay: View {
    let title: String

    var body: some View {
        RoundedRectangle(cornerRadius: 13)
            .fill(Color.accentColor.opacity(0.12))
            .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 5]))
            .overlay {
                Label(title, systemImage: "arrow.left.arrow.right.circle.fill")
                    .font(.headline)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 11)
                    .glassEffect()
            }
            .accessibilityHidden(true)
    }
}

private struct ConnectView: View {
    let candidates: [PhoneCandidate]
    let isConnecting: Bool
    let problem: String?
    let connect: (PhoneCandidate) -> Void
    let retry: () -> Void

    var body: some View {
        ViewThatFits(in: .vertical) {
            content
            ScrollView { content }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            ZStack {
                Color(nsColor: .windowBackgroundColor)
                RadialGradient(colors: [Color.accentColor.opacity(0.16), .clear],
                               center: UnitPoint(x: 0.50, y: 0.26), startRadius: 12, endRadius: 385)
            }
            .accessibilityHidden(true)
        }
    }

    private var content: some View {
        VStack(spacing: 22) {
            connectionArtwork
            VStack(spacing: 7) {
                Text(title)
                    .font(.system(size: 32, weight: .semibold))
                    .tracking(-0.8)
                    .accessibilityAddTraits(.isHeader)
                Text(subtitle)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 400)
            }
            if candidates.count > 1 && !isConnecting {
                VStack(spacing: 8) {
                    ForEach(candidates) { candidate in
                        Button { connect(candidate) } label: {
                            Label(candidate.name, systemImage: "smartphone")
                                .frame(minWidth: 190)
                        }
                        .buttonStyle(.glass)
                        .accessibilityHint("USB device \(candidate.id.address)")
                    }
                }
            } else if !isConnecting {
                Divider().frame(width: 396)
                HStack(alignment: .top, spacing: 20) {
                    instruction("cable.connector", "Connect a USB\ndata cable")
                    instruction("lock.open", "Unlock your\nAndroid phone")
                    instruction("arrow.left.arrow.right", "Choose File transfer\nin USB settings")
                }
                Button("Try Again", action: retry)
                    .buttonStyle(.glass)
                    .keyboardShortcut("r", modifiers: .command)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 30)
        .frame(maxWidth: .infinity)
    }

    private var title: String {
        if isConnecting { return "Opening phone…" }
        if candidates.count > 1 { return "Choose your phone" }
        if problem != nil { return "Couldn’t connect" }
        return "Connect your Android"
    }

    private var subtitle: String {
        if isConnecting { return "Looking for shared storage." }
        if let problem { return problem }
        if candidates.count > 1 { return "Select the phone you’d like to browse." }
        return "Copy files and folders between your phone and Mac."
    }

    private var connectionArtwork: some View {
        ZStack(alignment: .bottomTrailing) {
            RoundedRectangle(cornerRadius: 34)
                .fill(
                    LinearGradient(colors: [Color.accentColor.opacity(0.48), .cyan.opacity(0.18)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                )
                .frame(width: 108, height: 108)
                .rotationEffect(.degrees(-13))
            Image(systemName: "smartphone")
                .font(.system(size: 52, weight: .ultraLight))
                .foregroundStyle(.primary)
                .frame(width: 108, height: 108)
                .glassEffect(.regular.tint(.blue.opacity(0.16)), in: .rect(cornerRadius: 30))
            Group {
                if isConnecting {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "cable.connector")
                        .font(.system(size: 14, weight: .semibold))
                }
            }
            .frame(width: 36, height: 36)
            .glassEffect(.regular, in: .circle)
            .offset(x: 10, y: 7)
        }
        .padding(12)
        .accessibilityHidden(true)
    }

    private func instruction(_ icon: String, _ title: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            Text(title)
                .font(.callout.weight(.medium))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(width: 120)
    }
}
