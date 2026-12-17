import AppKit
import SwiftUI
import LightpathCore

@MainActor
final class DialogBarLayoutState: ObservableObject {
    @Published var inputAtBottom: Bool
    @Published var listHeight: CGFloat?
    init(inputAtBottom: Bool = false) { self.inputAtBottom = inputAtBottom }
}

enum DialogMenu {
    case all, favorites, history, commands
}

struct DialogSearchView: View {
    @ObservedObject var model: LauncherModel
    @ObservedObject var layoutState: DialogBarLayoutState
    let showMenu: (DialogMenu) -> Void
    let infoChanged: (CGFloat) -> Void
    @State private var clippedRows: [Int: Bool] = [:]

    @MainActor
    init(model: LauncherModel, layoutState: DialogBarLayoutState = DialogBarLayoutState(),
         showMenu: @escaping (DialogMenu) -> Void, infoChanged: @escaping (CGFloat) -> Void) {
        self.model = model
        self.layoutState = layoutState
        self.showMenu = showMenu
        self.infoChanged = infoChanged
    }

    private var inputAtBottom: Bool { model.searchContext == .fileManager || layoutState.inputAtBottom }

    static func height(_ model: LauncherModel) -> CGFloat {
        36 + model.listHeight + (model.errorMessage == nil ? 0 : 48) + (model.statusMessage == nil ? 0 : 36)
            + (model.finderRecommendation == nil ? 0 : model.rowHeight)
            + (model.clipboardRecommendation == nil ? 0 : model.rowHeight)
            + (model.showsNoResults ? 28 : 0)
            + (model.showsDialogTip ? LauncherModel.tipRowHeight : 0)
            + model.featureStatusHeight
    }

    var body: some View {
        // Keep inputRow at a fixed structural position so flipping direction preserves NSTextField focus and IME state.
        DialogBarLayout(inputAtBottom: inputAtBottom) {
            inputRow
            if let presentation = model.searchSession?.presentation, model.actionTarget == nil {
                presentation.statusView(error: model.errorMessage) { model.performFeatureAction($0) }
                    .padding(.horizontal, 12)
            }
            bodySection
        }
        .frame(width: model.searchContext == .fileManager ? (model.previewEnabled ? 430 : 440) : 500)
        .background(ThemeToken.solidBackground.color)
        .overlay(Rectangle().stroke(ThemeToken.divider.color, lineWidth: 1))
        .onPreferenceChange(DialogClippedRows.self) { clippedRows = $0 }
        .onPreferenceChange(DialogInfoHeight.self, perform: infoChanged)
    }

    private var bodySection: some View {
        VStack(spacing: 0) {
            if model.showsDialogTip && inputAtBottom { dialogTipRow }
            if clippedRows[model.selectedIndex] == true, let item = model.selectedItem {
                Text(item.target).font(.system(size: 14)).foregroundColor(ThemeToken.foregroundSecondary.color)
                    .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(ThemeToken.solidBackground.color)
                    .background(GeometryReader { geometry in ThemeToken.clear.color.preference(key: DialogInfoHeight.self, value: geometry.size.height) })
            }
            if let folder = model.finderRecommendation {
                recommendation(folder, symbol: "finder", hint: "⌘G") { model.executeMenuItem(folder) }
            }
            if let item = model.clipboardRecommendation {
                recommendation(item, symbol: "clipboard", hint: model.inputFocused ? "⌘V" : "") {
                    model.onClipboardItem?(item)
                }
            }
            if !model.items.isEmpty { results }
            else if model.showsNoResults {
                if let suggestion = model.emptyResultsSuggestion {
                    Button(action: model.activateEmptyResultsSuggestion) {
                        HStack {
                            Text(suggestion.title).lineLimit(1).truncationMode(.tail)
                            Spacer(minLength: 8)
                            Image(systemName: "return").accessibilityHidden(true)
                        }.padding(.horizontal, 12).frame(maxWidth: .infinity).frame(height: 28)
                            .background(ThemeToken.highlightBackground.color).contentShape(Rectangle())
                    }.buttonStyle(.plain).font(.system(size: 15))
                } else {
                    Text(L10n.noResults).font(.system(size: 16)).foregroundColor(ThemeToken.foregroundSecondary.color).frame(height: 28)
                }
            }
            if let error = model.errorMessage {
                Text(error).font(.system(size: 12)).foregroundColor(ThemeToken.foregroundSecondary.color)
                    .lineLimit(3).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).frame(height: 48)
            }
            if let status = model.statusMessage {
                Text(status).font(.system(size: 12)).foregroundColor(ThemeToken.foregroundSecondary.color)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).frame(height: 36)
            }
            if model.showsDialogTip && !inputAtBottom { dialogTipRow }
        }
    }

    private func recommendation(_ item: SearchItem, symbol: String, hint: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            DialogResultRow(item: item, index: nil, selected: false, hint: hint, isAction: false,
                subtitle: (item.target as NSString).deletingLastPathComponent, decoration: nil, source: symbol)
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private var dialogTipRow: some View {
        HStack(spacing: 6) {
            Image(systemName: "info.circle")
                .font(.system(size: 11.5))
                .foregroundColor(ThemeToken.foregroundSecondary.color)
            Text(L10n.text("打字直搜 · ⌘G 跳到 Finder 目录 · ⌘V 粘贴路径或截图"))
                .font(.system(size: 11.5))
                .foregroundColor(ThemeToken.foregroundSecondary.color)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Button { model.dismissDialogTip() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(ThemeToken.foregroundSecondary.color)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.text("关闭提示"))
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .frame(height: LauncherModel.tipRowHeight)
        .background(ThemeToken.standaloneFilterSelected.color)
        .overlay(alignment: inputAtBottom ? .bottom : .top) {
            Rectangle().fill(ThemeToken.divider.color).frame(height: 1)
        }
    }

    private var inputRow: some View {
            HStack(spacing: 0) {
                if model.searchContext == .fileManager || (!model.inputFocused && model.modeTitle == nil) {
                    LauncherLogo(searching: model.searchContext == .fileManager && model.isSearching)
                        .frame(width: model.searchContext == .fileManager ? 22 : 20, height: model.searchContext == .fileManager ? 22 : 20)
                        .padding(.leading, model.searchContext == .fileManager ? 14 : 12).padding(.trailing, model.searchContext == .fileManager ? 12 : 6)
                }
                if let title = model.modeTitle {
                    if model.isFeatureSubmode {
                        Text(title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                            .foregroundColor(ThemeToken.primaryAccent.color)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(ThemeToken.primaryAccent.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                            .padding(.leading, model.searchContext == .fileManager ? 0 : 8)
                    } else {
                        Text(title).font(.system(size: 16, weight: .light)).lineLimit(1)
                            .foregroundColor(ThemeToken.foregroundLabel.color).padding(.horizontal, 5)
                        Rectangle().fill(ThemeToken.divider.color).frame(width: 1, height: 20)
                    }
                }
                LauncherInput(model: model, compact: true).frame(height: model.searchContext == .fileManager ? 24 : 26).padding(.leading, 12).padding(.trailing, 10)
                if model.searchContext != .fileManager && model.inputFocused && model.isSearching {
                    LauncherLogo(searching: true).frame(width: 20, height: 20).padding(.trailing, 15)
                }
                if !model.query.isEmpty && !model.isComposing {
                    Button {
                        model.setQuery("")
                        model.focusInput?()
                    } label: {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 14))
                            .foregroundColor(ThemeToken.foregroundSecondary.color).frame(width: 26, height: 30)
                    }.buttonStyle(.plain).accessibilityLabel(L10n.text("清空搜索"))
                }
                if model.searchContext == .dialog {
                    menuButton(.favorites, "star", L10n.text("收藏夹"))
                    menuButton(.history, "clock", L10n.text("历史"))
                    menuButton(.commands, "ellipsis", L10n.text("命令"))
                } else {
                    menuButton(.all, "line.3.horizontal", L10n.text("收藏夹、历史和命令"))
                }
            }.frame(height: 36)
                .overlay(alignment: inputAtBottom ? .top : .bottom) {
                    if model.isFeatureSubmode { Rectangle().fill(ThemeToken.primaryAccent.color).frame(height: 2) }
                    else if !model.items.isEmpty || model.finderRecommendation != nil || model.clipboardRecommendation != nil { Rectangle().fill(ThemeToken.divider.color).frame(height: 1) }
                }
    }

    private func menuButton(_ menu: DialogMenu, _ symbol: String, _ title: String) -> some View {
        Button { showMenu(menu) } label: {
            Image(systemName: symbol).font(.system(size: 13))
                .foregroundColor(ThemeToken.foregroundSecondary.color).frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(title)
    }

    private var results: some View {
        let listHeight = layoutState.listHeight ?? model.listHeight
        return ScrollViewReader { reader in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(model.items.indices, id: \.self) { index in
                        if let section = model.featureState?.sections.first(where: { $0.startIndex == index }), model.actionTarget == nil {
                            Text(section.title).font(.system(size: 11)).foregroundStyle(ThemeToken.foregroundSecondary.color)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).frame(height: 24)
                        }
                        row(index)
                            .contentShape(Rectangle())
                            .onTapGesture { model.executeRow(index) }
                            .overlay(LauncherRightClick { _ = model.enterActionMode(at: index) })
                            .accessibilityElement(children: .combine)
                            .accessibilityAddTraits(model.selectedIndex == index ? [.isSelected, .isButton] : .isButton)
                            .accessibilityAction { model.executeRow(index) }
                            .background(GeometryReader { geometry in
                                let frame = geometry.frame(in: .named("dialog-results"))
                                ThemeToken.clear.color.preference(key: VisibleDialogRows.self,
                                    value: frame.maxY > 0 && frame.minY < listHeight ? [index] : [])
                            }).id(model.items[index].id)
                    }
                }
                .background {
                    if let state = model.featureState, model.actionTarget == nil {
                        SearchListScrollAnchor(ids: model.items.map(\.id), selectedID: model.selectedItem?.id,
                                               sectionIndices: state.sections.map(\.startIndex), rowHeight: model.rowHeight)
                            .frame(width: 0, height: 0)
                    }
                }
            }
            .frame(height: listHeight)
            .coordinateSpace(name: "dialog-results")
            .onPreferenceChange(VisibleDialogRows.self) { model.setVisibleIndices($0) }
            .onChange(of: listHeight) { old, new in
                if new < old, let id = model.selectedItem?.id { reader.scrollTo(id) }
            }
            .onChange(of: model.selectedItem?.id) { _, id in
                if !model.visibleIndices.contains(model.selectedIndex), let id { reader.scrollTo(id) }
            }
            .onChange(of: model.query) { _, _ in if !model.isFeatureMode, let id = model.items.first?.id { reader.scrollTo(id, anchor: .top) } }
        }
    }

    @ViewBuilder private func row(_ index: Int) -> some View {
        let item = model.items[index]
        let row = DialogResultRow(item: item, index: index, selected: index == model.selectedIndex,
            hint: model.hotkeyHint(at: index), isAction: model.actionTarget != nil, subtitle: model.subtitle(for: item),
            decoration: model.actionTarget == nil ? model.resultDecoration(for: item) : nil)
        if item.isPathItem, model.actionTarget == nil {
            row.onDrag { NSItemProvider(object: URL(fileURLWithPath: item.target) as NSURL) }
        } else { row }
    }
}

private struct DialogResultRow: View {
    let item: SearchItem
    let index: Int?
    let selected: Bool
    let hint: String
    let isAction: Bool
    let subtitle: String
    let decoration: SearchResultDecoration?
    var source: String? = nil
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 0) {
            Group {
                if item.isPathItem, !isAction {
                    FileIconView(path: item.target, isFolder: item.kind == .folder || item.kind == .filterFolder)
                } else { Image(systemName: item.kind == .command ? "terminal" : "magnifyingglass").resizable().scaledToFit() }
            }.foregroundColor(ThemeToken.foregroundPrimary.color).frame(width: 16, height: 16).padding(.leading, 12).padding(.trailing, 8)
            Text(highlightedTitle).font(.system(size: 15)).lineLimit(1).layoutPriority(1)
            if let source {
                Image(systemName: source).font(.system(size: 12)).foregroundColor(ThemeToken.foregroundSecondary.color)
                    .fixedSize().padding(.leading, 6)
            }
            if !isAction {
                Text(subtitle).font(.system(size: 13)).foregroundColor(ThemeToken.foregroundSecondary.color)
                    .lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .trailing).padding(.leading, 30)
                    .background(GeometryReader { geometry in
                        if let index {
                            ThemeToken.clear.color.preference(key: DialogClippedRows.self,
                                value: [index: (subtitle as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13)]).width > max(0, geometry.size.width - 30)])
                        }
                    })
            } else { Spacer(minLength: 0) }
            if let decoration {
                Text(decoration.labels.joined(separator: " · ")).font(.system(size: 11))
                    .foregroundStyle(ThemeToken.foregroundSecondary.color).lineLimit(1)
            }
            Text(hint).font(.system(size: 13)).foregroundColor((hovered ? ThemeToken.foregroundSecondary : .foregroundHotkey).color)
                .frame(minWidth: 30).padding(.horizontal, 8)
        }
        .frame(height: 32)
        .background((selected ? ThemeToken.highlightBackground : hovered ? .hoverBackground : .clear).color)
        .onHover { hovered = $0 }
        .help(item.target)
    }
    private var highlightedTitle: AttributedString {
        var text = AttributedString(item.title)
        text.foregroundColor = ThemeToken.foregroundPrimary.color
        let matches = Set(item.highlightPositions)
        var offset: UInt32 = 0
        var start = text.startIndex
        for character in item.title {
            let end = text.characters.index(after: start)
            let count = UInt32(character.unicodeScalars.count)
            if (offset..<(offset + count)).contains(where: matches.contains) { text[start..<end].foregroundColor = ThemeToken.primaryAccent.color }
            start = end
            offset += count
        }
        return text
    }
}

private struct DialogBarLayout: Layout {
    let inputAtBottom: Bool

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let childProposal = ProposedViewSize(width: proposal.width, height: nil)
        var width = proposal.width ?? 0
        var height: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(childProposal)
            width = max(width, size.width)
            height += size.height
        }
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let ordered = inputAtBottom ? Array(subviews.reversed()) : Array(subviews)
        var y = bounds.minY
        for subview in ordered {
            let size = subview.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
            subview.place(at: CGPoint(x: bounds.minX, y: y), anchor: .topLeading,
                          proposal: ProposedViewSize(width: bounds.width, height: size.height))
            y += size.height
        }
    }
}

private struct DialogClippedRows: PreferenceKey {
    static let defaultValue: [Int: Bool] = [:]
    static func reduce(value: inout [Int: Bool], nextValue: () -> [Int: Bool]) { value.merge(nextValue(), uniquingKeysWith: { _, next in next }) }
}
private struct VisibleDialogRows: PreferenceKey {
    static let defaultValue: [Int] = []
    static func reduce(value: inout [Int], nextValue: () -> [Int]) { value.append(contentsOf: nextValue()) }
}
private struct DialogInfoHeight: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}
