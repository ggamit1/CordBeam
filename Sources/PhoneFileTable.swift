import AppKit
import SwiftUI
import UniformTypeIdentifiers

private extension PhoneEntry {
    var displayName: String { name.isEmpty ? "Unnamed item" : name }
    var sizeText: String { isFolder ? "—" : size.formatted(.byteCount(style: .file)) }
    var modifiedDateText: String? { modifiedAt?.formatted(date: .abbreviated, time: .shortened) }
}

struct FilePaneView: NSViewRepresentable {
    let entries: [PhoneEntry]
    @Binding var selection: Set<UInt32>
    let sortOrder: PhoneSortOrder
    let setSortOrder: (PhoneSortOrder) -> Void
    let showsThumbnails: Bool
    let acceptsDrop: Bool
    let canPreview: Bool
    let accessibilityName: String
    let open: (PhoneEntry) -> Void
    let thumbnail: (PhoneEntry) async -> CGImage?
    let dragItem: (PhoneEntry, inout PhoneDragBatch?) -> (any NSPasteboardWriting)?
    let downloadSelection: (([PhoneEntry]) -> Void)?
    let deleteSelection: (([PhoneEntry]) -> Void)?
    let drop: ([URL]) -> Bool
    let highlightDrop: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let coordinator = context.coordinator
        if showsThumbnails {
            let grid = PaneGridView()
            let layout = NSCollectionViewFlowLayout()
            layout.itemSize = NSSize(width: 110, height: 116)
            layout.minimumInteritemSpacing = 8
            layout.minimumLineSpacing = 10
            layout.sectionInset = NSEdgeInsets(top: 12, left: 11, bottom: 12, right: 11)
            grid.collectionViewLayout = layout
            grid.isSelectable = true
            grid.allowsMultipleSelection = true
            grid.backgroundColors = [.clear]
            grid.autoresizingMask = [.width]
            grid.setAccessibilityLabel(accessibilityName)
            grid.register(GridCell.self, forItemWithIdentifier: GridCell.identifier)
            grid.dataSource = coordinator
            grid.delegate = coordinator
            grid.setDraggingSourceOperationMask([], forLocal: true)
            grid.setDraggingSourceOperationMask(.copy, forLocal: false)
            grid.registerForDraggedTypes([.fileURL])
            grid.beginGesture = { [weak coordinator] in coordinator?.dragBatch = nil }
            grid.endHover = { [weak coordinator] in coordinator?.parent.highlightDrop(false) }
            grid.openIndex = { [weak coordinator] index in coordinator?.openEntry(at: index) }
            grid.contextMenu = { [weak coordinator] index in coordinator?.menu(at: index) }
            scroll.documentView = grid
        } else {
            let list = PaneTableView()
            list.style = .inset
            list.autoresizingMask = [.width]
            list.backgroundColor = .clear
            list.rowSizeStyle = .custom
            list.rowHeight = 35
            list.intercellSpacing = NSSize(width: 4, height: 1)
            list.allowsMultipleSelection = true
            list.allowsColumnReordering = false
            list.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
            list.setAccessibilityLabel(accessibilityName)
            list.setDraggingSourceOperationMask([], forLocal: true)
            list.setDraggingSourceOperationMask(.copy, forLocal: false)
            list.registerForDraggedTypes([.fileURL])

            for field in PhoneSortOrder.Field.allCases {
                let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(field.rawValue))
                column.title = field.title
                column.sortDescriptorPrototype = NSSortDescriptor(key: field.rawValue, ascending: field.defaultAscending)
                switch field {
                case .name:
                    column.minWidth = 120
                    column.resizingMask = [.autoresizingMask, .userResizingMask]
                case .size:
                    column.width = 86
                    column.minWidth = 62
                case .modifiedDate:
                    column.width = 163
                    column.minWidth = 144
                }
                list.addTableColumn(column)
            }

            list.dataSource = coordinator
            list.delegate = coordinator
            list.target = coordinator
            list.doubleAction = #selector(Coordinator.openRow(_:))
            list.beginGesture = { [weak coordinator] in coordinator?.dragBatch = nil }
            list.endHover = { [weak coordinator] in coordinator?.parent.highlightDrop(false) }
            list.openSelection = { [weak coordinator] row in coordinator?.openEntry(at: row) }
            list.contextMenu = { [weak coordinator] index in coordinator?.menu(at: index) }
            scroll.documentView = list
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        let entriesChanged = coordinator.entries != entries
        let restartPreview = !coordinator.parent.canPreview && canPreview
        coordinator.parent = self
        coordinator.updating = true
        defer { coordinator.updating = false }
        if entriesChanged {
            if Set(coordinator.entries) != Set(entries) { coordinator.thumbnails.removeAllObjects() }
            coordinator.entries = entries
        }
        let indices = coordinator.entries.indices.filter { selection.contains(coordinator.entries[$0].id) }
        if let table = scroll.documentView as? NSTableView {
            let descriptor = NSSortDescriptor(key: sortOrder.field.rawValue, ascending: sortOrder.ascending)
            if table.sortDescriptors != [descriptor] { table.sortDescriptors = [descriptor] }
            if entriesChanged { table.reloadData() }
            let wanted = IndexSet(indices)
            if table.selectedRowIndexes != wanted { table.selectRowIndexes(wanted, byExtendingSelection: false) }
        } else if let grid = scroll.documentView as? NSCollectionView {
            if entriesChanged || restartPreview { grid.reloadData() }
            let wanted = Set(indices.map { IndexPath(item: $0, section: 0) })
            if grid.selectionIndexPaths != wanted { grid.selectionIndexPaths = wanted }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate,
                             NSCollectionViewDataSource, NSCollectionViewDelegate {
        var parent: FilePaneView
        var updating = false
        var entries: [PhoneEntry] = []
        var dragBatch: PhoneDragBatch?
        let thumbnails = NSCache<NSString, NSImage>()

        init(_ parent: FilePaneView) {
            self.parent = parent
            thumbnails.countLimit = 120
        }

        func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard let identifier = column?.identifier, let field = PhoneSortOrder.Field(rawValue: identifier.rawValue),
                  let item = entry(at: row) else { return nil }
            let cell = (tableView.makeView(withIdentifier: identifier, owner: nil) as? FileCell)
                ?? FileCell(field: field)
            cell.show(item)
            return cell
        }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard !updating, let descriptor = tableView.sortDescriptors.first, let key = descriptor.key,
                  let field = PhoneSortOrder.Field(rawValue: key) else { return }
            parent.setSortOrder(PhoneSortOrder(field: field, ascending: descriptor.ascending))
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updating, let table = notification.object as? NSTableView else { return }
            parent.selection = Set(table.selectedRowIndexes.compactMap { entry(at: $0)?.id })
        }

        @objc func openRow(_ table: NSTableView) { openEntry(at: table.clickedRow) }

        func openEntry(at index: Int) {
            if let item = entry(at: index) { parent.open(item) }
        }

        func menu(at index: Int) -> NSMenu? {
            guard let item = entry(at: index) else { return nil }
            let picked = parent.selection
            let items = picked.contains(item.id) ? entries.filter { picked.contains($0.id) } : [item]
            let menu = NSMenu()
            if parent.downloadSelection != nil {
                addMenuItem("Download…", action: #selector(downloadItems(_:)), items: items, to: menu)
            }
            let files = items.filter { !$0.isFolder }
            if parent.deleteSelection != nil, !files.isEmpty {
                addMenuItem("Delete…", action: #selector(deleteItems(_:)), items: files, to: menu)
            }
            return menu.items.isEmpty ? nil : menu
        }

        private func addMenuItem(_ title: String, action: Selector, items: [PhoneEntry], to menu: NSMenu) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = items
            menu.addItem(item)
        }

        @objc private func downloadItems(_ action: NSMenuItem) {
            if let items = action.representedObject as? [PhoneEntry] { parent.downloadSelection?(items) }
        }

        @objc private func deleteItems(_ action: NSMenuItem) {
            if let items = action.representedObject as? [PhoneEntry] { parent.deleteSelection?(items) }
        }

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
            writer(at: row)
        }

        func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession,
                       endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            dragBatch = nil
        }

        func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo,
                       proposedRow row: Int, proposedDropOperation operation: NSTableView.DropOperation) -> NSDragOperation {
            let action = validate(info)
            if action == .copy { tableView.setDropRow(-1, dropOperation: .on) }
            return action
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo,
                       row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
            accept(info)
        }

        func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
            entries.count
        }

        func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath)
            -> NSCollectionViewItem {
            let cell = collectionView.makeItem(withIdentifier: GridCell.identifier, for: indexPath)
            if let cell = cell as? GridCell, let item = entry(at: indexPath.item) {
                let key = String(item.id) as NSString
                cell.show(item, cached: thumbnails.object(forKey: key)) { [weak self] in
                    guard let self, self.parent.canPreview else { return nil }
                    let photo = await self.parent.thumbnail(item)
                    guard !Task.isCancelled, let photo else { return nil }
                    let image = NSImage(cgImage: photo, size: .zero)
                    self.thumbnails.setObject(image, forKey: key)
                    return image
                }
            }
            return cell
        }

        func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
            updateSelection(collectionView)
        }

        func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) {
            updateSelection(collectionView)
        }

        func collectionView(_ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath)
            -> (any NSPasteboardWriting)? {
            writer(at: indexPath.item)
        }

        func collectionView(_ collectionView: NSCollectionView, draggingSession session: NSDraggingSession,
                            endedAt screenPoint: NSPoint, dragOperation operation: NSDragOperation) {
            dragBatch = nil
        }

        func collectionView(_ collectionView: NSCollectionView, validateDrop info: any NSDraggingInfo,
                            proposedIndexPath indexPath: AutoreleasingUnsafeMutablePointer<NSIndexPath>,
                            dropOperation: UnsafeMutablePointer<NSCollectionView.DropOperation>) -> NSDragOperation {
            let action = validate(info)
            if action == .copy { dropOperation.pointee = .before }
            return action
        }

        func collectionView(_ collectionView: NSCollectionView, acceptDrop info: any NSDraggingInfo,
                            indexPath: IndexPath, dropOperation: NSCollectionView.DropOperation) -> Bool {
            accept(info)
        }

        private func updateSelection(_ collection: NSCollectionView) {
            guard !updating else { return }
            parent.selection = Set(collection.selectionIndexPaths.compactMap { entry(at: $0.item)?.id })
        }

        private func writer(at index: Int) -> (any NSPasteboardWriting)? {
            guard let item = entry(at: index) else { return nil }
            return parent.dragItem(item, &dragBatch)
        }

        private func entry(at index: Int) -> PhoneEntry? {
            entries.indices.contains(index) ? entries[index] : nil
        }

        private func validate(_ info: any NSDraggingInfo) -> NSDragOperation {
            let valid = parent.acceptsDrop && info.draggingPasteboard.canReadObject(
                forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]
            )
            parent.highlightDrop(valid)
            return valid ? .copy : []
        }

        private func accept(_ info: any NSDraggingInfo) -> Bool {
            parent.highlightDrop(false)
            guard parent.acceptsDrop else { return false }
            let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                       options: [.urlReadingFileURLsOnly: true])?.compactMap { $0 as? URL } ?? []
            return !urls.isEmpty && parent.drop(urls)
        }
    }
}

private final class PaneTableView: NSTableView {
    var beginGesture: (() -> Void)?
    var endHover: (() -> Void)?
    var openSelection: ((Int) -> Void)?
    var contextMenu: ((Int) -> NSMenu?)?

    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenu?(row(at: convert(event.locationInWindow, from: nil))) ?? super.menu(for: event)
    }

    override func mouseDown(with event: NSEvent) {
        beginGesture?()
        super.mouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if (event.keyCode == 36 || event.keyCode == 76), selectedRowIndexes.count == 1 {
            openSelection?(selectedRow)
        } else {
            super.keyDown(with: event)
        }
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        super.draggingExited(sender)
        endHover?()
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        super.draggingEnded(sender)
        endHover?()
    }
}

private final class PaneGridView: NSCollectionView {
    var beginGesture: (() -> Void)?
    var endHover: (() -> Void)?
    var openIndex: ((Int) -> Void)?
    var contextMenu: ((Int) -> NSMenu?)?

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let index = indexPathForItem(at: convert(event.locationInWindow, from: nil)) else {
            return super.menu(for: event)
        }
        return contextMenu?(index.item) ?? super.menu(for: event)
    }

    override func mouseDown(with event: NSEvent) {
        beginGesture?()
        if event.clickCount == 2, let index = indexPathForItem(at: convert(event.locationInWindow, from: nil)) {
            openIndex?(index.item)
        } else {
            super.mouseDown(with: event)
        }
    }

    override func keyDown(with event: NSEvent) {
        if (event.keyCode == 36 || event.keyCode == 76), selectionIndexPaths.count == 1,
           let index = selectionIndexPaths.first {
            openIndex?(index.item)
        } else {
            super.keyDown(with: event)
        }
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        super.draggingExited(sender)
        endHover?()
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        super.draggingEnded(sender)
        endHover?()
    }
}

private final class FileCell: NSTableCellView {
    private let fileIcon = NSImageView()
    private let title = NSTextField(labelWithString: "")
    private let field: PhoneSortOrder.Field

    init(field: PhoneSortOrder.Field) {
        self.field = field
        let showsName = field == .name
        super.init(frame: .zero)
        identifier = NSUserInterfaceItemIdentifier(field.rawValue)
        title.lineBreakMode = .byTruncatingMiddle
        title.font = showsName ? .systemFont(ofSize: 13, weight: .medium) : .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        title.textColor = showsName ? .labelColor : .secondaryLabelColor
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textField = title

        let stack = NSStackView(views: showsName ? [fileIcon, title] : [title])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: showsName ? 6 : 3),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -6),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        if showsName {
            fileIcon.imageScaling = .scaleProportionallyDown
            fileIcon.widthAnchor.constraint(equalToConstant: 21).isActive = true
            fileIcon.heightAnchor.constraint(equalToConstant: 18).isActive = true
            imageView = fileIcon
        }
    }

    required init?(coder: NSCoder) { nil }

    func show(_ item: PhoneEntry) {
        switch field {
        case .name:
            title.stringValue = item.displayName
            fileIcon.image = item.isFolder ? GlassFolderIcon.small
                : NSImage(systemSymbolName: "document", accessibilityDescription: "File")
            fileIcon.contentTintColor = item.isFolder ? nil : .secondaryLabelColor
            toolTip = item.displayName
        case .size:
            title.stringValue = item.sizeText
        case .modifiedDate:
            let date = item.modifiedDateText
            title.stringValue = date ?? "—"
            title.setAccessibilityLabel(date ?? "Modified date unavailable")
            toolTip = date
        }
    }
}

private final class GridCell: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("thumbnail")
    private let preview = NSImageView()
    private let caption = NSTextField(labelWithString: "")
    private let date = NSTextField(labelWithString: "")
    private let folderBadge = NSImageView()
    private var request: Task<Void, Never>?

    override func loadView() {
        view = NSView()
        view.wantsLayer = true
        view.layer?.cornerRadius = 10
        preview.imageScaling = .scaleProportionallyUpOrDown
        folderBadge.image = GlassFolderIcon.small
        folderBadge.imageScaling = .scaleProportionallyDown
        folderBadge.wantsLayer = true
        folderBadge.layer?.shadowColor = NSColor.black.cgColor
        folderBadge.layer?.shadowOpacity = 0.6
        folderBadge.layer?.shadowRadius = 2
        caption.alignment = .center
        caption.lineBreakMode = .byTruncatingMiddle
        caption.font = .systemFont(ofSize: 11, weight: .medium)
        date.alignment = .center
        date.lineBreakMode = .byTruncatingTail
        date.font = .systemFont(ofSize: 10)
        date.textColor = .secondaryLabelColor
        for element in [preview as NSView, caption, date, folderBadge] {
            element.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(element)
        }
        NSLayoutConstraint.activate([
            preview.topAnchor.constraint(equalTo: view.topAnchor, constant: 7),
            preview.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
            preview.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
            preview.heightAnchor.constraint(equalToConstant: 68),
            folderBadge.trailingAnchor.constraint(equalTo: preview.trailingAnchor),
            folderBadge.bottomAnchor.constraint(equalTo: preview.bottomAnchor),
            folderBadge.widthAnchor.constraint(equalToConstant: 20),
            folderBadge.heightAnchor.constraint(equalToConstant: 16),
            caption.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 5),
            caption.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -5),
            caption.topAnchor.constraint(equalTo: preview.bottomAnchor, constant: 6),
            date.leadingAnchor.constraint(equalTo: caption.leadingAnchor),
            date.trailingAnchor.constraint(equalTo: caption.trailingAnchor),
            date.topAnchor.constraint(equalTo: caption.bottomAnchor, constant: 2),
        ])
    }

    override var isSelected: Bool {
        didSet {
            view.layer?.backgroundColor = isSelected ? NSColor.controlAccentColor.withAlphaComponent(0.26).cgColor : nil
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        request?.cancel()
    }

    func show(_ item: PhoneEntry, cached: NSImage?, thumbnail: @escaping @MainActor () async -> NSImage?) {
        request?.cancel()
        caption.stringValue = item.displayName
        date.stringValue = item.modifiedAt?.formatted(date: .abbreviated, time: .omitted) ?? ""
        view.toolTip = [item.displayName, item.modifiedDateText].compactMap { $0 }.joined(separator: "\n")
        if let modifiedDate = item.modifiedDateText {
            view.setAccessibilityLabel("\(item.displayName), modified \(modifiedDate)")
        } else {
            view.setAccessibilityLabel(item.displayName)
        }
        let configuration = NSImage.SymbolConfiguration(pointSize: 34, weight: .regular)
        let placeholder = item.isFolder ? GlassFolderIcon.thumbnail
            : NSImage(systemSymbolName: "document", accessibilityDescription: "File")?.withSymbolConfiguration(configuration)
        preview.image = cached ?? placeholder
        preview.contentTintColor = cached == nil && !item.isFolder ? .secondaryLabelColor : nil
        preview.imageScaling = cached == nil ? .scaleNone : .scaleProportionallyUpOrDown
        folderBadge.isHidden = cached == nil || !item.isFolder
        guard cached == nil, item.isFolder || ImageThumbnails.isImage(item.name) else { return }
        request = Task { @MainActor [weak self] in
            guard let image = await thumbnail(), !Task.isCancelled, let self else { return }
            preview.image = image
            preview.contentTintColor = nil
            preview.imageScaling = .scaleProportionallyUpOrDown
            folderBadge.isHidden = !item.isFolder
        }
    }
}
@MainActor
final class PhoneDragBatch {
    private weak var browser: PhoneBrowser?
    private let sessionID: UUID
    private let storageID: UInt32
    private let control = TransferControl()
    private var previous: Task<Void, Never>?

    init(browser: PhoneBrowser, sessionID: UUID, storageID: UInt32) {
        self.browser = browser
        self.sessionID = sessionID
        self.storageID = storageID
    }

    func promise(for item: PhoneEntry) -> NSFilePromiseProvider {
        let ext = (item.name as NSString).pathExtension
        let type: UTType
        if item.isFolder {
            type = .directory
        } else if ext.isEmpty {
            type = .data
        } else {
            type = UTType(filenameExtension: ext, conformingTo: .data) ?? .data
        }
        let delegate = FinderPromise(name: item.name) { [self] url in
            let preceding = previous
            let write = Task { @MainActor in
                await preceding?.value
                guard let browser else { throw PhoneError.connection("Open CordBeam and drag the item again.") }
                try await browser.fulfillPromise(item, storageID: storageID, to: url, in: sessionID, control: control)
            }
            previous = Task { _ = try? await write.value }
            try await write.value
        }
        let provider = NSFilePromiseProvider(fileType: type.identifier, delegate: delegate)
        provider.userInfo = delegate  // NSFilePromiseProvider holds its delegate weakly.
        return provider
    }
}

private final class FinderPromise: NSObject, NSFilePromiseProviderDelegate {
    private let name: String
    private let write: @MainActor @Sendable (URL) async throws -> Void

    init(name: String, write: @escaping @MainActor @Sendable (URL) async throws -> Void) {
        self.name = name
        self.write = write
    }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        name
    }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL,
                             completionHandler: @escaping @Sendable (Error?) -> Void) {
        Task { @MainActor [write] in
            do {
                try await write(url)
                completionHandler(nil)
            } catch {
                completionHandler(error)
            }
        }
    }
}
