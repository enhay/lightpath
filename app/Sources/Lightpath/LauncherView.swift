import AppKit
import SwiftUI
import LightpathCore

struct LauncherView: View {
    @ObservedObject var model: LauncherModel
    let showFileSearch: () -> Void
    @State private var fileButtonHovered = false

    var body: some View {
        VStack(spacing: 0) {
            searchRow
            if let presentation = model.searchSession?.presentation, model.actionTarget == nil {
                presentation.statusView(error: model.errorMessage) { model.performFeatureAction($0) }
                    .padding(.horizontal, 20)
            }
            if !model.items.isEmpty {
                Rectangle().fill(ThemeToken.divider.color).frame(height: 1)
                    .padding(.horizontal, 20).padding(.bottom, 8)
                results
            } else if model.showsNoResults {
                if let suggestion = model.emptyResultsSuggestion {
                    Button(action: model.activateEmptyResultsSuggestion) {
                        HStack {
                            Text(suggestion.title).lineLimit(1).truncationMode(.tail)
                            Spacer(minLength: 8)
                            Image(systemName: "return").accessibilityHidden(true)
                        }.padding(.horizontal, 20).frame(maxWidth: .infinity).frame(height: 35)
                            .background(ThemeToken.highlightBackground.color).contentShape(Rectangle())
                    }.buttonStyle(.plain).font(.system(size: 15)).padding(.bottom, 9)
                } else {
                    Text(L10n.noResults).font(.system(size: 15))
                        .foregroundColor(ThemeToken.backgroundLabel.color)
                        .frame(height: 35).padding(.bottom, 9)
                }
            }
            if !model.isFeatureMode, let status = model.statusMessage {
                Text(status).font(.system(size: 12)).foregroundColor(ThemeToken.foregroundSecondary.color)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).frame(height: 36)
            }
            if !model.isFeatureMode, let error = model.errorMessage {
                Text(error).font(.system(size: 12))
                    .foregroundColor(ThemeToken.foregroundSecondary.color)
                    .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20).frame(height: 48)
                    .accessibilityLabel(error)
            }
            if model.showsLauncherTip {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 11.5))
                        .foregroundColor(ThemeToken.foregroundSecondary.color)
                    Text(L10n.text("→ 动作菜单 · ⌥P 预览 · 再按 %1$@ 进文件大窗口", model.launcherHotkeyDisplayName))
                        .font(.system(size: 11.5))
                        .foregroundColor(ThemeToken.foregroundSecondary.color)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    Button { model.dismissLauncherTip() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundColor(ThemeToken.foregroundSecondary.color)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L10n.text("关闭提示"))
                }
                .padding(.leading, 20)
                .padding(.trailing, 12)
                .frame(height: LauncherModel.tipRowHeight)
                .background(ThemeToken.standaloneFilterSelected.color)
                .overlay(alignment: .top) { Rectangle().fill(ThemeToken.divider.color).frame(height: 1) }
            }
        }
        .frame(width: 570)
        .background(ThemeToken.solidBackground.color)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(ThemeToken.border.color, lineWidth: 1))
        .overlay(alignment: .topTrailing) {
            if !model.isSnippetMode {
                Button(action: showFileSearch) {
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(ThemeToken.foregroundSecondary.color)
                        .frame(width: 20, height: 20)
                        .background(ThemeToken.solidBackground.color, in: Circle())
                        .overlay(Circle().stroke(ThemeToken.border.color, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .scaleEffect(fileButtonHovered ? 1.2 : 1)
                .animation(.easeInOut(duration: 0.2), value: fileButtonHovered)
                .onHover { fileButtonHovered = $0 }
                .help(L10n.showFileSearchTooltip + " · Beta")
                .accessibilityLabel(L10n.openFileSearch)
                .offset(x: 6, y: -6)
            }
        }
        // A small transparent margin keeps the floating button inside the native hit-test bounds.
        .padding(6)
    }

    private var searchRow: some View {
        HStack(spacing: 0) {
            if let title = model.modeTitle {
                if model.isFeatureSubmode {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(ThemeToken.primaryAccent.color)
                        .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(ThemeToken.primaryAccent.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
                        .padding(.leading, 16).padding(.trailing, 4)
                } else {
                    Text(title)
                        .font(.system(size: 20))
                        .foregroundColor(ThemeToken.foregroundLabel.color)
                        .lineLimit(1).frame(maxWidth: 180).fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 10)
                    Rectangle().fill(ThemeToken.divider.color).frame(width: 1, height: 30)
                }
            }
            LauncherInput(model: model)
                .frame(height: 34).padding(.leading, model.modeTitle == nil ? 20 : 10)
                .padding(.trailing, 10)
            if !model.isSnippetMode {
                FileShelfMenu(executor: model.executor, onFinish: model.shelfActionFinished)
            }
            SearchLogo(searching: model.isSearching)
                .frame(width: 32, height: 32)
                .overlay(LauncherDragHandle())
                .padding(.leading, 14).padding(.trailing, 18)
                .accessibilityHidden(true)
        }
        .frame(height: 58)
        .overlay(alignment: .bottom) {
            if model.isFeatureSubmode { Rectangle().fill(ThemeToken.primaryAccent.color).frame(height: 2) }
        }
    }

    @ViewBuilder private func resultRow(_ index: Int) -> some View {
        let item = model.items[index]
        let row = LauncherResultRow(item: item, selected: model.selectedIndex == index,
            hint: model.hotkeyHint(at: index), isAction: model.actionTarget != nil, isSnippet: model.isSnippetMode,
            decoration: model.actionTarget == nil ? model.resultDecoration(for: item) : nil)
            .overlay(LauncherRightClick { _ = model.enterActionMode(at: index) })
        if item.isPathItem, model.actionTarget == nil {
            row.onDrag { NSItemProvider(object: URL(fileURLWithPath: item.target) as NSURL) }
        } else { row }
    }

    private var results: some View {
        let listHeight = model.listHeight
        return ScrollViewReader { reader in
            ScrollView(.vertical) {
                LazyVStack(spacing: 0) {
                    ForEach(model.items.indices, id: \.self) { index in
                        VStack(spacing: 0) {
                            if let section = model.featureState?.sections.first(where: { $0.startIndex == index }), model.actionTarget == nil {
                                Text(section.title).font(.system(size: 11)).foregroundStyle(ThemeToken.foregroundSecondary.color)
                                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).frame(height: 24)
                            }
                            resultRow(index)
                                .contentShape(Rectangle())
                                .onTapGesture { model.executeRow(index) }
                                .accessibilityElement(children: .combine)
                                .accessibilityAddTraits(model.selectedIndex == index ? [.isSelected, .isButton] : .isButton)
                                .accessibilityAction { model.executeRow(index) }
                                .background(GeometryReader { geometry in
                                    let frame = geometry.frame(in: .named("launcher-results"))
                                    ThemeToken.clear.color.preference(key: VisibleSearchRows.self,
                                        value: frame.maxY > 0 && frame.minY < listHeight ? [index] : [])
                                })
                                .id(model.items[index].id)
                        }
                    }
                }
                .background {
                    if let state = model.featureState, model.actionTarget == nil {
                        SearchListScrollAnchor(selectedID: model.selectedItem?.id, selectedIndex: model.selectedIndex,
                                               sectionIndices: state.sections.map(\.startIndex), rowHeight: model.rowHeight)
                            .frame(width: 0, height: 0)
                    }
                }
            }
            .coordinateSpace(name: "launcher-results")
            .scrollIndicators(.visible)
            .frame(height: listHeight)
            .onPreferenceChange(VisibleSearchRows.self) { model.setVisibleIndices($0) }
            .onChange(of: model.selectedItem?.id) { _, id in
                let selection = model.selectedIndex
                if !model.visibleIndices.contains(selection), let id {
                    reader.scrollTo(id, anchor: selection < (model.visibleIndices.first ?? 0) ? .top : .bottom)
                }
            }
            .onChange(of: model.query) { _, _ in if !model.isFeatureMode, let id = model.items.first?.id { reader.scrollTo(id, anchor: .top) } }
        }
    }
}

struct VisibleSearchRows: PreferenceKey {
    static let defaultValue: [Int] = []
    static func reduce(value: inout [Int], nextValue: () -> [Int]) { value.append(contentsOf: nextValue()) }
}

private struct LauncherResultRow: View {
    let item: SearchItem
    let selected: Bool
    let hint: String
    let isAction: Bool
    let isSnippet: Bool
    var decoration: SearchResultDecoration?
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 0) {
            icon.frame(width: isAction ? 16 : 32, height: isAction ? 16 : 32).padding(.leading, 20).padding(.trailing, 12)
            VStack(alignment: .leading, spacing: 0) {
                highlightedTitle.font(.system(size: 14))
                    .lineLimit(1).truncationMode(item.isPathItem ? .middle : .tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: isAction ? 36 : item.subtitle.isEmpty ? 32 : 20, alignment: .leading)
                if !isAction && !item.subtitle.isEmpty {
                    Text(item.subtitle).font(.system(size: 12))
                        .foregroundColor((selected ? ThemeToken.highlightForegroundSecondary : .foregroundSecondary).color)
                        .lineLimit(1).truncationMode(.middle).frame(height: 24, alignment: .leading)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let decoration {
                VStack(alignment: .trailing, spacing: 2) {
                    ForEach(decoration.labels.indices, id: \.self) { Text(decoration.labels[$0]) }
                }.font(.system(size: 11)).foregroundStyle(ThemeToken.foregroundSecondary.color)
            }
            Text(hint).font(.system(size: 12))
                .lineLimit(1).fixedSize(horizontal: true, vertical: false)
                .foregroundColor((hovered ? ThemeToken.foregroundSecondary : .foregroundHotkey).color)
                .padding(.horizontal, 20)
        }
        .frame(height: isAction ? 36 : 52)
        .background((selected ? ThemeToken.highlightBackground : hovered ? .hoverBackground : .clear).color)
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .help(item.isPathItem ? item.target : item.subtitle.isEmpty ? item.title : item.subtitle)
    }

    private var highlightedTitle: Text {
        var title = AttributedString(item.title)
        title.foregroundColor = (selected ? ThemeToken.highlightForegroundPrimary : .foregroundPrimary).color
        let positions = Set(item.highlightPositions)
        guard !positions.isEmpty else { return Text(title) }
        var scalarOffset: UInt32 = 0
        var index = title.startIndex
        for character in item.title {
            let end = title.characters.index(after: index)
            let scalarCount = UInt32(character.unicodeScalars.count)
            if (scalarOffset..<(scalarOffset + scalarCount)).contains(where: positions.contains) {
                title[index..<end].foregroundColor = ThemeToken.primaryAccent.color
            }
            scalarOffset += scalarCount
            index = end
        }
        return Text(title)
    }

    @ViewBuilder private var icon: some View {
        if item.isPathItem && !isAction {
            FileIconView(path: item.target, isFolder: item.kind == .folder || item.kind == .filterFolder)
        } else {
            Image(systemName: isSnippet ? "text.quote" : item.kind == .command ? "terminal" : item.kind == .moreResults ? "magnifyingglass" : "globe")
                .resizable().scaledToFit().padding(3)
                .foregroundColor((selected ? ThemeToken.highlightForegroundPrimary : .foregroundPrimary).color)
        }
    }
}

struct SearchLogo: View {
    let searching: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulsing = false

    private static var magnifierPath: Path {
        Path { path in
            path.addEllipse(in: CGRect(x: 3, y: 3, width: 20, height: 20))
            path.move(to: CGPoint(x: 20.5, y: 20.5))
            path.addLine(to: CGPoint(x: 29, y: 29))
        }
    }

    private static var lightningPath: Path {
        Path { path in
            path.move(to: CGPoint(x: 14.2, y: 7.8))
            path.addLine(to: CGPoint(x: 9.8, y: 13.8))
            path.addLine(to: CGPoint(x: 12.8, y: 13.8))
            path.addLine(to: CGPoint(x: 11.8, y: 18.2))
            path.addLine(to: CGPoint(x: 16.2, y: 12.2))
            path.addLine(to: CGPoint(x: 13.2, y: 12.2))
            path.closeSubpath()
        }
    }

    static let menuBarImage: NSImage = {
        let magnifier = magnifierPath.cgPath, lightning = lightningPath.cgPath
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { bounds in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.scaleBy(x: bounds.width / 32, y: bounds.height / 32)
            context.setStrokeColor(NSColor.black.cgColor)
            context.setLineWidth(2.5)
            context.setLineCap(.round)
            context.addPath(magnifier)
            context.strokePath()
            context.setFillColor(NSColor.black.cgColor)
            context.addPath(lightning)
            context.fillPath()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = L10n.text("轻径")
        return image
    }()

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Self.magnifierPath.stroke(ThemeToken.primaryAccent.color, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                Self.lightningPath.fill(ThemeToken.logoLightning.color)
                    .opacity(pulsing && !reduceMotion ? 0.4 : 1)
                    .animation(pulsing && !reduceMotion ? .easeInOut(duration: 0.65).repeatForever(autoreverses: true) : .default,
                               value: pulsing && !reduceMotion)
            }
            .frame(width: 32, height: 32)
            .scaleEffect(min(geometry.size.width, geometry.size.height) / 32)
            .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
        }
        .onAppear { pulsing = searching }
        .onChange(of: searching) { _, value in pulsing = value }
    }
}

struct LauncherLogo: View {
    let searching: Bool
    @State private var spinning = false

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                ZStack {
                    LauncherLogoRing().stroke(ThemeToken.iconSecondary.color,
                                              style: StrokeStyle(lineWidth: 1.9, lineCap: .round))
                    Circle().fill(ThemeToken.iconSecondary.color).frame(width: 5, height: 5)
                        .position(x: 21.3125, y: 3.25)
                    Circle().fill(ThemeToken.iconSecondary.color).frame(width: 5, height: 5)
                        .position(x: 10.6875, y: 28.75)
                }
                    .rotationEffect(.degrees(spinning ? 360 : 0))
                    .animation(spinning ? .linear(duration: 1.5).repeatForever(autoreverses: false) : .default, value: spinning)
                Path { path in
                    path.addEllipse(in: CGRect(x: 8.5, y: 8.5, width: 15, height: 15))
                    path.move(to: CGPoint(x: 21.8, y: 21.8))
                    path.addLine(to: CGPoint(x: 29, y: 29))
                }.stroke(ThemeToken.iconSecondary.color, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
            }
            .frame(width: 32, height: 32)
            .scaleEffect(min(geometry.size.width, geometry.size.height) / 32)
            .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
        }
        .onAppear { spinning = searching }
        .onChange(of: searching) { _, value in spinning = value }
    }
}

private struct LauncherLogoRing: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = rect.width * 221 / 512
        path.addArc(center: center, radius: radius, startAngle: .degrees(157.5), endAngle: .degrees(292.5), clockwise: false)
        path.move(to: CGPoint(x: center.x + radius * cos(.pi / 8), y: center.y - radius * sin(.pi / 8)))
        path.addArc(center: center, radius: radius, startAngle: .degrees(-22.5), endAngle: .degrees(112.5), clockwise: false)
        return path
    }
}

// The existing SwiftUI list scrolls on selection changes. A reorder keeps the selected file
// at the same viewport offset instead, including every section header.
struct SearchListScrollAnchor: NSViewRepresentable {
    let selectedID: String?
    let selectedIndex: Int
    let sectionIndices: [Int]
    let rowHeight: CGFloat
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {
        let coordinator = context.coordinator
        let offset = CGFloat(selectedIndex) * rowHeight + CGFloat(sectionIndices.filter { $0 <= selectedIndex }.count) * 24
        let delta = offset - coordinator.offset
        let previousID = coordinator.selectedID
        coordinator.selectedID = selectedID
        coordinator.offset = offset
        guard selectedID != nil, previousID == selectedID, delta != 0 else { return }
        DispatchQueue.main.async { [weak view] in
            guard let scroll = view?.enclosingScrollView, let document = scroll.documentView else { return }
            var point = scroll.contentView.bounds.origin
            point.y = min(max(0, point.y + delta), max(0, document.bounds.height - scroll.contentView.bounds.height))
            scroll.contentView.scroll(to: point); scroll.reflectScrolledClipView(scroll.contentView)
        }
    }
    final class Coordinator { var selectedID: String?; var offset: CGFloat = 0 }
}
