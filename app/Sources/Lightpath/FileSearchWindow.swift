import AppKit
import SwiftUI
import Combine
import QuickLookUI
import LightpathCore

@MainActor
final class FileSearchWindowController: NSWindowController, NSWindowDelegate {
    let model: LauncherFileResultsModel
    var onClose: (() -> Void)?
    private var subscription: AnyCancellable?
    private var modeSubscription: AnyCancellable?
    private var headerSubscription: AnyCancellable?
    private let split = NSSplitViewController()
    private var previewItem: NSSplitViewItem?

    init(model: LauncherFileResultsModel, theme: AppTheme) {
        self.model = model
        let window = FileSearchWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = L10n.fileSearch; window.minSize = NSSize(width: 400, height: 300)
        window.isReleasedWhenClosed = false; window.appearance = theme.appearance
        window.backgroundColor = ThemeToken.standaloneBackground.nsColor
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.delegate = self
        window.onPreview = { [weak model] in model?.previewEnabled.toggle() }
        window.onSearchContinue = { [weak model] in model?.handleSearchContinue() ?? false }
        window.onCancelSubmode = { [weak model] in
            guard let model, model.isFeatureSubmode else { return false }
            model.exitSearchSubmode()
            return true
        }
        window.onFocusSearch = { [weak model] in model?.focusInput?() }
        let root = NSViewController(); root.view = NSView()
        let header = NSHostingView(rootView: FileSearchHeader(model: model))
        let status = NSHostingView(rootView: FileSearchStatus(model: model))
        let sidebar = NSSplitViewItem(viewController: NSHostingController(rootView: FileSearchSidebar(model: model)))
        sidebar.minimumThickness = 150; sidebar.maximumThickness = 250; sidebar.canCollapse = true
        // Preserve side widths on resize while allowing AppKit divider positioning (priority 490).
        sidebar.holdingPriority = NSLayoutConstraint.Priority(260)
        split.addSplitViewItem(sidebar)
        let results = NSSplitViewItem(viewController: NSHostingController(rootView: FileSearchResults(model: model)))
        results.minimumThickness = 100
        results.holdingPriority = .defaultLow
        split.addSplitViewItem(results)
        let preview = NSSplitViewItem(viewController: NSHostingController(rootView: FileSearchPreview(model: model.preview)))
        preview.minimumThickness = 200; preview.maximumThickness = 700; preview.canCollapse = true
        preview.holdingPriority = NSLayoutConstraint.Priority(260)
        preview.isCollapsed = !model.previewEnabled
        split.addSplitViewItem(preview); previewItem = preview
        root.addChild(split)
        for view in [header, split.view, status] { view.translatesAutoresizingMaskIntoConstraints = false; root.view.addSubview(view) }
        let headerHeight = header.heightAnchor.constraint(equalToConstant: model.isFeatureMode ? 68 + model.featureStatusHeight : 68)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.view.topAnchor), header.leadingAnchor.constraint(equalTo: root.view.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: root.view.trailingAnchor), headerHeight,
            split.view.topAnchor.constraint(equalTo: header.bottomAnchor), split.view.leadingAnchor.constraint(equalTo: root.view.leadingAnchor, constant: 16),
            split.view.trailingAnchor.constraint(equalTo: root.view.trailingAnchor, constant: -16), split.view.bottomAnchor.constraint(equalTo: status.topAnchor),
            status.leadingAnchor.constraint(equalTo: root.view.leadingAnchor), status.trailingAnchor.constraint(equalTo: root.view.trailingAnchor),
            status.bottomAnchor.constraint(equalTo: root.view.bottomAnchor), status.heightAnchor.constraint(equalToConstant: 34)
        ])
        modeSubscription = model.$searchSession.sink { session in
            headerHeight.constant = session.map { 68 + $0.presentation.statusHeight } ?? 68
        }
        headerSubscription = model.objectWillChange.sink { [weak model] in
            DispatchQueue.main.async {
                guard let model else { return }
                let target = model.isFeatureMode ? 68 + model.featureStatusHeight : 68
                if abs(headerHeight.constant - target) > 0.5 { headerHeight.constant = target }
            }
        }
        window.contentViewController = root
        // Installing the controller adopts its initial view size; apply the opening size afterward.
        window.setContentSize(NSSize(width: 1000, height: 720))
        if !window.setFrameUsingName("LessFinderFileSearch") { window.center() }
        subscription = model.$previewEnabled.removeDuplicates().sink { [weak self] visible in
            guard let self else { return }
            self.previewItem?.isCollapsed = !visible
            if visible {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.model.previewEnabled else { return }
                    self.window?.contentView?.layoutSubtreeIfNeeded()
                    if self.split.splitView.bounds.width > 740 {
                        self.split.splitView.setPosition(self.split.splitView.bounds.width - 420 - self.split.splitView.dividerThickness, ofDividerAt: 1)
                    }
                }
            }
        }
    }
    required init?(coder: NSCoder) { nil }
    func present() {
        guard let window else { return }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.window?.contentView?.layoutSubtreeIfNeeded()
            self.split.splitView.setPosition(200, ofDividerAt: 0)
            self.model.focusInput?()
        }
    }
    func stop() { modeSubscription?.cancel(); modeSubscription = nil; headerSubscription?.cancel(); headerSubscription = nil; subscription?.cancel(); subscription = nil; model.stop() }
    func windowWillClose(_ notification: Notification) { window?.saveFrame(usingName: "LessFinderFileSearch"); stop(); onClose?() }
}

private final class FileSearchWindow: NSWindow {
    var onPreview: (() -> Void)?
    var onFocusSearch: (() -> Void)?
    var onSearchContinue: (() -> Bool)?
    var onCancelSubmode: (() -> Bool)?
    override func cancelOperation(_ sender: Any?) {
        if (firstResponder as? NSTextView)?.hasMarkedText() != true, onCancelSubmode?() == true { return }
        super.cancelOperation(sender)
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if (firstResponder as? NSTextView)?.hasMarkedText() != true {
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "r", onSearchContinue?() == true { return true }
            if modifiers == .option, event.charactersIgnoringModifiers?.lowercased() == "p" { onPreview?(); return true }
            if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "f" { onFocusSearch?(); return true }
        }
        return super.performKeyEquivalent(with: event)
    }
}

private struct FileSearchHeader: View {
    @ObservedObject var model: LauncherFileResultsModel
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                if let presentation = model.searchSession?.presentation {
                    if model.isFeatureSubmode {
                        Text(presentation.title).font(.system(size: 12, weight: .semibold)).foregroundStyle(ThemeToken.primaryAccent.color)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(ThemeToken.primaryAccent.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                    } else {
                        Text(presentation.title).font(.system(size: 14)).foregroundStyle(ThemeToken.foregroundSecondary.color)
                    }
                }
                FileSearchInput(model: model)
                if let presentation = model.searchSession?.presentation {
                    Button { model.exitSearchFeature() } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).help(presentation.exitLabel).accessibilityLabel(presentation.exitLabel)
                } else {
                    Button { model.reload() } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.plain).accessibilityLabel(L10n.text("刷新"))
                }
                SearchLogo(searching: model.isSearching).frame(width: 24, height: 24).accessibilityHidden(true)
            }.padding(.horizontal, 16).frame(height: 44)
                .background(ThemeToken.standaloneSearchBackground.color)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(model.isFeatureSubmode ? ThemeToken.primaryAccent.color : ThemeToken.standaloneBorder.color, lineWidth: 1))
            if let presentation = model.searchSession?.presentation {
                presentation.statusView(error: model.errorMessage) { model.performFeatureAction($0) }
            }
        }.padding(.horizontal, 16).padding(.vertical, 12)
            .background(ThemeToken.standaloneBackground.color)
    }
}

private struct FileSearchSidebar: View {
    @ObservedObject var model: LauncherFileResultsModel
    @State private var showAllFilters = false
    @State private var datesExpanded = true
    @State private var advancedExpanded = true
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(L10n.text("筛选")).font(.system(size: 12, weight: .medium))
                    Spacer()
                    Button { model.openSettings(page: .filters) } label: { Image(systemName: "square.and.pencil").font(.system(size: 13)) }
                        .buttonStyle(.plain).help(L10n.text("编辑筛选条件"))
                }.padding(.horizontal, 8).frame(height: 28)
                filterRow(L10n.text("全部"), icon: "doc.on.doc", keyword: nil)
                ForEach(Array((showAllFilters ? model.filters : Array(model.filters.prefix(6))).enumerated()), id: \.offset) { _, filter in
                    filterRow(filter.displayTitle, icon: icon(filter.keyword), keyword: filter.keyword)
                }
                if model.filters.count > 6 {
                    Button(showAllFilters ? L10n.text("收起") : L10n.text("更多")) { showAllFilters.toggle() }
                        .buttonStyle(.plain).font(.system(size: 13)).frame(height: 28).padding(.leading, 32)
                }
                DisclosureGroup(L10n.text("最近修改"), isExpanded: $datesExpanded) {
                    VStack(alignment: .leading, spacing: 2) {
                        dateRow(L10n.text("不限时间"), days: nil)
                        ForEach([UInt32(1), 7, 30, 90], id: \.self) { days in dateRow(L10n.text("最近 %1$@ 天", String(describing: days)), days: days) }
                    }
                }.disclosureGroupStyle(FileSearchDisclosureStyle()).padding(.top, 12)
                if !model.isFeatureMode {
                    DisclosureGroup(L10n.text("高级"), isExpanded: $advancedExpanded) {
                        Toggle(isOn: Binding(get: { model.includeUncommon }, set: model.setIncludeUncommon)) {
                            Label(L10n.text("不常用文件"), systemImage: "archivebox").font(.system(size: 13))
                        }.toggleStyle(.checkbox).tint(ThemeToken.primaryAccent.color).padding(.horizontal, 10).frame(height: 28)
                    }.disclosureGroupStyle(FileSearchDisclosureStyle()).padding(.top, 12)
                }
                Spacer(minLength: 12)
            }.padding(.horizontal, 8)
        }.background(ThemeToken.standaloneGridBackground.color)
            .foregroundColor(ThemeToken.standaloneForeground.color)
    }
    private func filterRow(_ title: String, icon: String, keyword: String?) -> some View {
        let selected = keyword.map { model.filterKeywords.contains($0) } ?? model.filterKeywords.isEmpty
        return Button { model.setFilter(keyword, extending: NSEvent.modifierFlags.contains(.command)) } label: {
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 2).fill(selected ? ThemeToken.primaryAccent.color : ThemeToken.clear.color)
                    .frame(width: 2, height: 16).frame(width: 4)
                Image(systemName: icon).frame(width: 18, height: 18)
                Text(title).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
                if !model.filterCounts.isEmpty { Text((model.filterCounts[keyword ?? ""] ?? 0).formatted()).monospacedDigit() }
            }.font(.system(size: 13)).frame(height: 28).padding(.trailing, 6)
                .background(selected ? ThemeToken.standaloneFilterSelected.color : ThemeToken.clear.color)
                .clipShape(RoundedRectangle(cornerRadius: 4))
        }.buttonStyle(.plain)
    }
    private func dateRow(_ title: String, days: UInt32?) -> some View {
        Button { model.setModifiedWithinDays(days) } label: {
            HStack(spacing: 6) {
                Color.clear.frame(width: 4)
                Image(systemName: model.modifiedWithinDays == days ? "largecircle.fill.circle" : "circle").font(.system(size: 12)).frame(width: 18, height: 18)
                Text(title).font(.system(size: 13)).lineLimit(1); Spacer(minLength: 0)
                if !model.dateCounts.isEmpty { Text((model.dateCounts[days ?? 0] ?? 0).formatted()).font(.system(size: 13)).monospacedDigit() }
            }.foregroundColor(ThemeToken.standaloneForeground.color).frame(height: 28)
        }.buttonStyle(.plain)
    }
    private func icon(_ keyword: String) -> String {
        switch keyword {
        case "folder": "folder"
        case "pic": "photo"
        case "video": "film"
        case "audio": "music.note"
        default: "doc"
        }
    }
}

private struct FileSearchDisclosureStyle: DisclosureGroupStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Button { configuration.isExpanded.toggle() } label: {
                HStack {
                    configuration.label
                    Spacer(minLength: 0)
                    Image(systemName: configuration.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .medium))
                }.font(.system(size: 12)).foregroundColor(ThemeToken.standaloneHeaderForeground.color)
                    .padding(.horizontal, 8).frame(height: 28).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityValue(configuration.isExpanded ? L10n.text("已展开") : L10n.text("已折叠"))
            if configuration.isExpanded { configuration.content }
        }
    }
}

private struct FileSearchResults: View {
    @ObservedObject var model: LauncherFileResultsModel
    var body: some View {
        VStack(spacing: 0) {
            FileSearchTable(model: model)
                .overlay {
                    if model.rows.isEmpty && !model.isSearching { emptyState }
                }
            if model.hasMore {
                Button(L10n.text("加载更多（已显示 %1$@ / %2$@）", String(describing: model.rows.count), String(describing: model.total))) { model.loadMore() }
                    .buttonStyle(.plain).font(.system(size: 12)).frame(height: 30)
            }
        }.background(ThemeToken.standaloneGridBackground.color)
    }
    private var emptyState: some View {
        VStack(spacing: 30) {
            ZStack {
                RoundedRectangle(cornerRadius: 12).fill(ThemeToken.standaloneFilterSelected.color).frame(width: 156, height: 116).rotationEffect(.degrees(-8))
                Image(systemName: "folder").font(.system(size: 100, weight: .ultraLight)).foregroundColor(ThemeToken.iconSecondary.color)
                Image(systemName: "magnifyingglass").font(.system(size: 60, weight: .light)).foregroundColor(ThemeToken.primaryAccent.color).offset(x: 46, y: 27)
            }.frame(width: 200, height: 150)
            VStack(spacing: 10) {
                Text(model.featureState?.rows.isEmpty == false ? L10n.text("暂无数据") : model.searchSession?.presentation.emptyMessage ?? (model.query.isEmpty ? L10n.text("输入关键词开始搜索吧～") : L10n.text("没有找到相关结果。换个关键词再试试？")))
                    .font(.system(size: 13)).multilineTextAlignment(.center)
                if !model.isFeatureMode && !model.query.isEmpty && !model.includeUncommon {
                    Button(L10n.text("包含不常用文件")) { model.setIncludeUncommon(true) }.buttonStyle(.link)
                }
            }.foregroundColor(ThemeToken.standaloneGridSecondary.color)
        }.padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(ThemeToken.standaloneGridBackground.color)
    }
}

private struct FileSearchStatus: View {
    @ObservedObject var model: LauncherFileResultsModel
    var body: some View {
        HStack(spacing: 12) {
            Text((model.isFeatureMode ? nil : model.errorMessage) ?? L10n.text("%1$@ 个项目", String(describing: model.total))).font(.system(size: 12)).lineLimit(1).help(model.errorMessage ?? "")
            Spacer(minLength: 0)
            if model.isSearching && !model.isFeatureMode { ProgressView().controlSize(.small) }
            FileShelfMenu(executor: model.executor, fileResults: model, onFinish: model.shelfActionFinished)
            Menu {
                Button(L10n.text("相关性")) { model.setSort(.relevance, ascending: true) }
                Button(L10n.text("名称：升序")) { model.setSort(.name, ascending: true) }
                Button(L10n.text("名称：降序")) { model.setSort(.name, ascending: false) }
                Button(L10n.text("路径：升序")) { model.setSort(.path, ascending: true) }
                Button(L10n.text("路径：降序")) { model.setSort(.path, ascending: false) }
                Button(L10n.text("大小：从小到大")) { model.setSort(.size, ascending: true) }
                Button(L10n.text("大小：从大到小")) { model.setSort(.size, ascending: false) }
                Button(L10n.text("修改时间：最新在前")) { model.setSort(.modified, ascending: false) }
                Button(L10n.text("修改时间：最早在前")) { model.setSort(.modified, ascending: true) }
            } label: { Image(systemName: "arrow.up.arrow.down") }.menuStyle(.borderlessButton).fixedSize().help(L10n.text("排序"))
            Button { model.previewEnabled.toggle() } label: {
                Image(systemName: "sidebar.right").foregroundColor(model.previewEnabled ? ThemeToken.primaryAccent.color : ThemeToken.standaloneGridSecondary.color)
                    .frame(width: 32, height: 32)
            }.buttonStyle(.plain).help(L10n.text("切换预览（⌥P）"))
        }.padding(.horizontal, 16).frame(height: 34)
            .foregroundColor(ThemeToken.standaloneGridSecondary.color).background(ThemeToken.standaloneBackground.color)
    }
}

private struct FileSearchPreview: View {
    @ObservedObject var model: PreviewModel
    var body: some View {
        GeometryReader { geometry in
            if let item = model.item, item.kind == .file, item.isPathItem {
                VStack(alignment: .leading, spacing: 0) {
                    QuickLookPreview(url: URL(fileURLWithPath: item.target)).id(item.target)
                    Rectangle().fill(ThemeToken.standaloneBorder.color).frame(height: 1)
                    VStack(alignment: .leading, spacing: 8) {
                        Text(item.title).font(.system(size: 15, weight: .medium)).lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled).help(item.title)
                        Text(item.target).font(.system(size: 12)).lineLimit(2).truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .foregroundColor(ThemeToken.standaloneGridSecondary.color).textSelection(.enabled).help(item.target)
                        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                            row(L10n.fileSize, model.fileSize ?? "—")
                            row(L10n.created, model.created.map { $0.formatted(date: .numeric, time: .shortened) } ?? "—")
                            row(L10n.modified, model.modified.map { $0.formatted(date: .numeric, time: .shortened) } ?? "—")
                        }.padding(.top, 4)
                        if let details = model.featureDetails { details.padding(.top, 8) }
                        if let error = model.errorMessage { Text(error).font(.system(size: 12)).foregroundColor(ThemeToken.standaloneGridSecondary.color) }
                    }.padding(16)
                }
            } else if let item = model.item {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if let image = model.image {
                            Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: .infinity)
                                .frame(height: min(300, max(128, geometry.size.height * 0.32)))
                        }
                        Text(item.title).font(.system(size: 15, weight: .medium)).lineSpacing(3)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                        Text(item.target).font(.system(size: 12)).lineLimit(3).truncationMode(.middle)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .foregroundColor(ThemeToken.standaloneGridSecondary.color).textSelection(.enabled).help(item.target)
                        Rectangle().fill(ThemeToken.standaloneBorder.color).frame(height: 1)
                        attribute(L10n.fileSize, model.fileSize ?? "—")
                        attribute(L10n.created, model.created.map { $0.formatted(date: .numeric, time: .shortened) } ?? "—")
                        attribute(L10n.modified, model.modified.map { $0.formatted(date: .numeric, time: .shortened) } ?? "—")
                        if let details = model.featureDetails { details.padding(.top, 8) }
                        if let error = model.errorMessage { Text(error).font(.system(size: 12)).foregroundColor(ThemeToken.standaloneGridSecondary.color) }
                    }.frame(width: max(0, geometry.size.width - 40), alignment: .leading).padding(20)
                }
            } else if let details = model.featureDetails {
                ScrollView { details.padding(16) }
            } else {
                Text(L10n.text("选择文件查看预览")).font(.system(size: 13)).foregroundColor(ThemeToken.standaloneGridSecondary.color)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }.foregroundColor(ThemeToken.standaloneForeground.color).background(ThemeToken.standaloneGridBackground.color)
    }
    private func attribute(_ name: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(name).font(.system(size: 12)).foregroundColor(ThemeToken.standaloneHeaderForeground.color)
            Text(value).font(.system(size: 13)).textSelection(.enabled)
        }
    }
    private func row(_ name: String, _ value: String) -> some View {
        GridRow {
            Text(name).font(.system(size: 12)).foregroundColor(ThemeToken.standaloneHeaderForeground.color)
            Text(value).font(.system(size: 12)).lineLimit(1).textSelection(.enabled)
        }
    }
}

/// System Quick Look rendering, so documents keep their layout and media stays playable.
/// Callers give each file its own view identity: swapping the item of a live QLPreviewView between
/// file types raises a KVO exception inside QuickLookUI when its scrollers are rebuilt.
private struct QuickLookPreview: NSViewRepresentable {
    let url: URL
    func makeNSView(context: Context) -> QLPreviewView {
        let view: QLPreviewView = QLPreviewView(frame: .zero, style: .normal)
        view.shouldCloseWithWindow = false
        view.previewItem = url as NSURL
        return view
    }
    func updateNSView(_ view: QLPreviewView, context: Context) {}
    // A view torn down while its window stays open is never closed by the window.
    static func dismantleNSView(_ view: QLPreviewView, coordinator: ()) { view.close() }
}

private struct FileSearchInput: NSViewRepresentable {
    @ObservedObject var model: LauncherFileResultsModel
    func makeCoordinator() -> Coordinator { Coordinator(model: model) }
    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.isBordered = false; field.drawsBackground = false; field.focusRingType = .none
        // The header already has a search logo; leave the placeholder's leading edge clear.
        (field.cell as? NSSearchFieldCell)?.searchButtonCell = nil
        field.font = .systemFont(ofSize: 14); field.textColor = ThemeToken.standaloneForeground.nsColor
        field.placeholderString = model.searchSession?.presentation.placeholder ?? L10n.text("搜索文件"); field.delegate = context.coordinator
        field.stringValue = model.query
        model.focusInput = { [weak field] in
            guard let field else { return }
            field.window?.makeFirstResponder(field)
            if let editor = field.currentEditor() as? NSTextView, !editor.hasMarkedText() {
                editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
            }
        }
        return field
    }
    func updateNSView(_ field: NSSearchField, context: Context) {
        field.placeholderString = model.searchSession?.presentation.placeholder ?? L10n.text("搜索文件")
        let editor = field.currentEditor() as? NSTextView
        if editor?.hasMarkedText() != true, field.stringValue != model.query {
            field.stringValue = model.query
            editor?.setSelectedRange(NSRange(location: model.query.utf16.count, length: 0))
        }
    }
    @MainActor final class Coordinator: NSObject, NSSearchFieldDelegate {
        let model: LauncherFileResultsModel
        init(model: LauncherFileResultsModel) { self.model = model }
        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField, (field.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
            model.setQuery(field.stringValue)
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)), model.isFeatureSubmode { model.exitSearchSubmode(); return true }
            if commandSelector == #selector(NSResponder.moveDown(_:)), !model.isFeatureSubmode { model.focusResults?(); return true }
            if commandSelector == #selector(NSResponder.insertNewline(_:)) { model.inputReturn(); return true }
            if commandSelector == #selector(NSResponder.deleteBackward(_:)), model.isFeatureMode, textView.string.isEmpty {
                if model.isFeatureSubmode { model.exitSearchSubmode() }
                else { model.exitSearchFeature() }
                return true
            }
            return false
        }
    }
}
