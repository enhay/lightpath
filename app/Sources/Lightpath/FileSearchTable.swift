import AppKit
import SwiftUI
import LightpathCore

struct FileSearchTable: NSViewRepresentable {
    @ObservedObject var model: LauncherFileResultsModel
    func makeCoordinator() -> Coordinator { Coordinator(model: model) }
    func makeNSView(context: Context) -> NSScrollView {
        let table = FileResultsTableView()
        table.style = .plain
        table.delegate = context.coordinator; table.dataSource = context.coordinator
        table.rowHeight = 28; table.intercellSpacing = NSSize(width: 0, height: 0)
        table.headerView?.frame.size.height = 28
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.allowsMultipleSelection = true; table.allowsEmptySelection = true
        table.backgroundColor = ThemeToken.standaloneGridBackground.nsColor
        table.target = context.coordinator; table.doubleAction = #selector(Coordinator.openSelected)
        table.onOpen = { [weak coordinator = context.coordinator] row in
            guard let coordinator, let index = coordinator.resultIndex(row) else { return }; coordinator.model.open(index)
        }
        table.canActOnRow = { [weak coordinator = context.coordinator] row in coordinator?.resultIndex(row) != nil }
        table.makeContextMenu = { [weak coordinator = context.coordinator] in coordinator?.contextMenu() }
        table.onHotkey = { [weak model] event in
            guard let model, let action = model.availableActions().first(where: {
                ["Local", "Global"].contains($0.hotkeyScope) && $0.hotkey.flatMap(ShortcutBinding.parse)?.matches(event) == true
            }) else { return false }
            model.executeAction(action); return true
        }
        for (id, title, width, minimum) in [("name", L10n.name, 360.0, 200.0), ("path", L10n.path, 240.0, 140.0), ("modified", L10n.modified, 160.0, 140.0), ("size", L10n.fileSize, 100.0, 84.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.headerCell = FileResultHeaderCell(textCell: title)
            column.title = title; column.width = width; column.minWidth = minimum
            column.headerCell.font = .systemFont(ofSize: 12)
            column.headerCell.textColor = ThemeToken.standaloneHeaderForeground.nsColor
            column.sortDescriptorPrototype = NSSortDescriptor(key: id, ascending: id == "name" || id == "path")
            table.addTableColumn(column)
        }
        let scroll = FileResultsScrollView()
        scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true; scroll.autohidesScrollers = true
        scroll.drawsBackground = true; scroll.backgroundColor = ThemeToken.standaloneGridBackground.nsColor
        scroll.documentView = table
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        context.coordinator.table = table
        model.focusResults = { [weak table, weak model] in
            guard let table, let model else { return }
            table.window?.makeFirstResponder(table)
            if table.selectedRow < 0, let first = model.tableRows.firstIndex(where: { $0 != nil }) { table.selectRowIndexes(IndexSet(integer: first), byExtendingSelection: false) }
        }
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = context.coordinator.table else { return }
        let coordinator = context.coordinator
        coordinator.updating = true
        defer { coordinator.updating = false }
        let selection = IndexSet(model.selectedIDs.compactMap { model.tableIndex[$0] })
        let newSelected = model.selectedID.flatMap { model.tableIndex[$0] }
        if coordinator.revision != model.rowRevision {
            let anchorY = coordinator.primaryRow.map { table.rect(ofRow: $0).minY - scroll.contentView.bounds.minY }
            // Keep unchanged visible cells (and their icon tasks) across page appends and AI revisions.
            var changed = IndexSet()
            let nextEntries = model.tableRows
            table.enumerateAvailableRowViews { _, row in
                guard nextEntries.indices.contains(row) else { return }
                if let before = coordinator.resultIndex(row), let after = nextEntries[row] {
                    let old = coordinator.rows[before], new = model.rows[after]
                    if old == new, coordinator.decorations[old.item.id] == model.resultDecoration(for: new.item) { return }
                }
                changed.insert(row)
            }
            let resized = nextEntries.count != coordinator.entries.count
            coordinator.entries = nextEntries
            coordinator.rows = model.rows
            coordinator.decorations = model.featureState?.decorations ?? [:]
            coordinator.revision = model.rowRevision
            if resized { table.noteNumberOfRowsChanged() }
            if !changed.isEmpty {
                table.reloadData(forRowIndexes: changed, columnIndexes: IndexSet(integersIn: 0..<table.numberOfColumns))
            }
            if model.isFeatureMode, coordinator.previousPrimaryID == nil, let newSelected {
                table.scrollRowToVisible(newSelected)
            } else if model.isFeatureMode, coordinator.previousPrimaryID == model.selectedID, let anchorY, let newSelected,
               coordinator.primaryRow != newSelected {
                var point = scroll.contentView.bounds.origin
                point.y = min(max(0, table.rect(ofRow: newSelected).minY - anchorY), max(0, table.bounds.height - scroll.contentView.bounds.height))
                scroll.contentView.scroll(to: point); scroll.reflectScrolledClipView(scroll.contentView)
            }
        }
        coordinator.previousPrimaryID = model.selectedID
        coordinator.primaryRow = newSelected
        if table.selectedRowIndexes != selection { table.selectRowIndexes(selection, byExtendingSelection: false) }
        let key = Self.sortKeys.first { $0.value == model.sort }?.key
        let descriptors = key.map { [NSSortDescriptor(key: $0, ascending: model.ascending)] } ?? []
        if table.sortDescriptors != descriptors { table.sortDescriptors = descriptors }
    }

    private static let sortKeys: [String: FileSearchSort] = ["name": .name, "path": .path, "modified": .modified, "size": .size]

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        let model: LauncherFileResultsModel
        weak var table: NSTableView?
        var entries: [Int?]
        var revision = -1
        var primaryRow: Int?
        var rows: [FileSearchRow]
        var decorations: [String: SearchResultDecoration]
        var previousPrimaryID: String?
        func resultIndex(_ row: Int) -> Int? { entries.indices.contains(row) ? entries[row] : nil }
        var menuTargets: [SearchItem] = []
        var updating = false
        init(model: LauncherFileResultsModel) {
            self.model = model
            entries = model.tableRows
            rows = model.rows
            decorations = model.featureState?.decorations ?? [:]
        }
        func numberOfRows(in tableView: NSTableView) -> Int { entries.count }
        func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool { resultIndex(row) == nil }
        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { resultIndex(row) != nil }
        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let column = tableColumn else { return nil }
            guard let index = resultIndex(row) else {
                let label = NSTextField(labelWithString: model.sectionTitle(at: row) ?? "")
                label.font = .systemFont(ofSize: 11); label.textColor = ThemeToken.foregroundSecondary.nsColor
                return column.identifier.rawValue == "name" ? label : nil
            }
            let result = rows[index]
            if column.identifier.rawValue == "name" {
                let cell = (tableView.makeView(withIdentifier: column.identifier, owner: self) as? FileResultNameCell) ?? FileResultNameCell()
                cell.identifier = column.identifier; cell.configure(result.item, decoration: decorations[result.item.id]); return cell
            }
            let cell = (tableView.makeView(withIdentifier: column.identifier, owner: self) as? FileResultTextCell) ?? textCell(column.identifier)
            switch column.identifier.rawValue {
            case "path":
                cell.textField?.stringValue = result.item.target
                cell.toolTip = result.item.target
            case "size":
                cell.configureSize(result)
            default:
                cell.textField?.stringValue = result.modifiedAt.map { Date(timeIntervalSince1970: Double($0)).formatted(date: .numeric, time: .shortened) } ?? "—"
            }
            return cell
        }
        private func textCell(_ id: NSUserInterfaceItemIdentifier) -> FileResultTextCell {
            let cell = FileResultTextCell(); cell.identifier = id
            let label = NSTextField(labelWithString: "")
            label.font = .systemFont(ofSize: 13); label.lineBreakMode = .byTruncatingMiddle
            label.maximumNumberOfLines = 1; label.usesSingleLineMode = true
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            label.textColor = ThemeToken.standaloneGridSecondary.nsColor
            label.translatesAutoresizingMaskIntoConstraints = false; cell.addSubview(label); cell.textField = label
            NSLayoutConstraint.activate([label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 8),
                label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -8), label.centerYAnchor.constraint(equalTo: cell.centerYAnchor)])
            return cell
        }
        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { FileResultRowView() }
        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updating, let table else { return }
            model.select(IndexSet(table.selectedRowIndexes.compactMap(resultIndex)), primary: resultIndex(table.selectedRow) ?? -1)
        }
        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard !updating else { return }
            guard let descriptor = tableView.sortDescriptors.first else { model.setSort(.relevance, ascending: true); return }
            model.setSort(FileSearchTable.sortKeys[descriptor.key ?? ""] ?? .relevance, ascending: descriptor.ascending)
        }
        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
            guard let index = resultIndex(row) else { return nil }
            return URL(fileURLWithPath: rows[index].item.target) as NSURL
        }
        @objc func openSelected() { if let table, let index = resultIndex(table.clickedRow >= 0 ? table.clickedRow : table.selectedRow) { model.open(index) } }
        @objc func openMenuTarget() { if menuTargets.count == 1, let item = menuTargets.first { model.openItem(item) } }
        func contextMenu() -> NSMenu {
            menuTargets = table?.selectedRowIndexes.compactMap { row in
                resultIndex(row).map { rows[$0].item }
            } ?? []
            let menu = NSMenu()
            let open = NSMenuItem(title: L10n.text("打开"), action: #selector(openMenuTarget), keyEquivalent: "")
            open.target = self
            if menuTargets.count == 1 { menu.addItem(open); menu.addItem(.separator()) }
            for action in model.availableActions(for: menuTargets) {
                let item = NSMenuItem(title: action.displayTitle,
                                      action: #selector(performAction(_:)), keyEquivalent: "")
                item.target = self; item.representedObject = action.id; menu.addItem(item)
            }
            if !menuTargets.isEmpty {
                menu.addItem(.separator())
                let recycle = NSMenuItem(title: L10n.text("移到废纸篓"), action: #selector(moveToTrash), keyEquivalent: "")
                recycle.target = self
                menu.addItem(recycle)
            }
            return menu
        }
        @objc func moveToTrash() { model.moveToTrash(menuTargets) }
        @objc func performAction(_ sender: NSMenuItem) {
            guard let id = sender.representedObject as? String, let action = model.availableActions(for: menuTargets).first(where: { $0.id == id }) else { return }
            model.executeAction(action, targets: menuTargets)
        }
    }
}

private final class FileResultHeaderCell: NSTableHeaderCell {
    override func titleRect(forBounds rect: NSRect) -> NSRect {
        var title = super.titleRect(forBounds: rect)
        let trailing = title.maxX
        title.origin.x = rect.minX + 8
        title.size.width = max(0, trailing - title.minX)
        return title
    }
}

private final class FileResultsTableView: NSTableView {
    var onOpen: ((Int) -> Void)?
    var onHotkey: ((NSEvent) -> Bool)?
    var makeContextMenu: (() -> NSMenu?)?
    var canActOnRow: ((Int) -> Bool)?
    override func keyDown(with event: NSEvent) {
        if (window?.firstResponder as? NSTextView)?.hasMarkedText() == true {
            super.keyDown(with: event); return
        }
        if onHotkey?(event) == true { return }
        if event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
           event.keyCode == 36 || event.keyCode == 76 { onOpen?(selectedRow); return }
        super.keyDown(with: event)
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        let clicked = row(at: convert(event.locationInWindow, from: nil))
        guard clicked >= 0, canActOnRow?(clicked) != false else { return nil }
        if !selectedRowIndexes.contains(clicked) { selectRowIndexes(IndexSet(integer: clicked), byExtendingSelection: false) }
        return makeContextMenu?()
    }
}

private final class FileResultsScrollView: NSScrollView {
    private var fittedWidth: CGFloat = 0

    override func tile() {
        super.tile()
        guard let table = documentView as? NSTableView, table.tableColumns.count == 4 else { return }
        let viewport = contentView.bounds.width
        guard viewport > 0, abs(viewport - fittedWidth) > 0.5 else { return }
        fittedWidth = viewport
        let name = table.tableColumns[0], path = table.tableColumns[1], modified = table.tableColumns[2]
        let size = table.tableColumns[3]
        let available = max(viewport, name.minWidth + path.minWidth + modified.minWidth + size.minWidth)
        let dateWidth = min(modified.width, available - name.minWidth - path.minWidth - size.minWidth)
        size.width = min(size.width, available - name.minWidth - path.minWidth - dateWidth)
        let flexible = available - dateWidth - size.width
        // Allocate the remaining width using the current name/path proportion.
        let fraction = name.width / (name.width + path.width)
        let nameWidth = min(max(name.minWidth, flexible * fraction), flexible - path.minWidth)
        name.width = nameWidth
        path.width = flexible - nameWidth
        modified.width = dateWidth
        table.setFrameSize(NSSize(width: available, height: table.frame.height))
    }

    override func scrollWheel(with event: NSEvent) {
        guard event.modifierFlags.contains(.shift), let documentView else { super.scrollWheel(with: event); return }
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 10
        var point = contentView.bounds.origin
        point.x = min(max(0, point.x - delta), max(0, documentView.bounds.width - contentView.bounds.width))
        contentView.scroll(to: point); reflectScrolledClipView(contentView)
    }
}

private final class FileResultRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 4, yRadius: 4)
        ThemeToken.standaloneHighlight.nsColor.setFill(); path.fill()
    }
}

private final class FileResultTextCell: NSTableCellView {
    private var sizeTask: Task<Void, Never>?

    func configureSize(_ row: FileSearchRow) {
        sizeTask?.cancel()
        if let bytes = row.sizeBytes {
            textField?.stringValue = ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
            return
        }
        textField?.stringValue = "—"
        guard row.item.kind == .file else { return }
        let url = URL(fileURLWithPath: row.item.target)
        sizeTask = Task { [weak self] in
            let bytes = await Task.detached { try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize }.value
            guard !Task.isCancelled, let bytes else { return }
            self?.textField?.stringValue = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
        }
    }
}

private final class FileResultNameCell: NSTableCellView {
    private var imageTask: Task<Void, Never>?
    private var path: String?
    private let grade = NSTextField(labelWithString: "")
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let icon = NSImageView(); icon.imageScaling = .scaleProportionallyUpOrDown
        let label = NSTextField(labelWithString: ""); label.lineBreakMode = .byTruncatingMiddle
        label.maximumNumberOfLines = 1; label.usesSingleLineMode = true
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.font = .systemFont(ofSize: 13); label.textColor = ThemeToken.standaloneForeground.nsColor
        grade.font = .systemFont(ofSize: 11); grade.textColor = ThemeToken.foregroundSecondary.nsColor
        grade.setContentCompressionResistancePriority(.required, for: .horizontal)
        for view in [icon, label, grade] { view.translatesAutoresizingMaskIntoConstraints = false; addSubview(view) }
        imageView = icon; textField = label
        NSLayoutConstraint.activate([icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8), icon.widthAnchor.constraint(equalToConstant: 20),
            icon.heightAnchor.constraint(equalToConstant: 20), icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8), label.trailingAnchor.constraint(lessThanOrEqualTo: grade.leadingAnchor, constant: -6),
            grade.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8), grade.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor)])
    }
    convenience init() { self.init(frame: .zero) }
    required init?(coder: NSCoder) { nil }
    func configure(_ item: SearchItem, decoration: SearchResultDecoration?) {
        grade.stringValue = decoration?.labels.joined(separator: " · ") ?? ""
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingMiddle
        let text = NSMutableAttributedString(string: item.title, attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: ThemeToken.standaloneForeground.nsColor, .paragraphStyle: paragraph])
        let positions = Set(item.highlightPositions)
        var offset = 0
        for (index, scalar) in item.title.unicodeScalars.enumerated() {
            let length = String(scalar).utf16.count
            if positions.contains(UInt32(index)) { text.addAttributes([.foregroundColor: ThemeToken.primaryAccent.nsColor, .font: NSFont.systemFont(ofSize: 13)], range: NSRange(location: offset, length: length)) }
            offset += length
        }
        textField?.attributedStringValue = text; toolTip = item.target
        guard path != item.target else { return }
        path = item.target; imageTask?.cancel()
        imageView?.image = FileIconStore.shared.cachedImage(for: item.target)
        imageTask = Task { [weak self] in
            let icon = await FileIconStore.shared.image(for: item.target)
            guard !Task.isCancelled, let self, self.path == item.target else { return }
            self.imageView?.image = icon
        }
    }
}
