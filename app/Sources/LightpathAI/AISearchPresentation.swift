import LightpathKit
import AppKit
import SwiftUI

struct AICandidateDetails: Equatable {
    let grade: String?
    let clues: [String]
    let conditions: [String]
    let hasCandidate: Bool
    let error: String?
    let facts: [String]
    let inference: String?
    let requirements: [String]
    let unjudgedReason: String?
    @MainActor init(candidate: AISearchCandidate, session: (any AIConversation)?) {
        error = session?.errorMessage
        hasCandidate = true
        clues = session?.clues ?? []
        conditions = Self.conditions(session)
        grade = candidate.judgment?.level.title
        facts = candidate.judgment?.matches.map { match in
            switch match {
            case .name: L10n.text("文件名：%1$@", candidate.row.item.title)
            case .directory: L10n.text("目录：%1$@", URL(fileURLWithPath: candidate.row.item.target).deletingLastPathComponent().path)
            case .type: L10n.text("类型：%1$@", candidate.row.item.kind == .folder ? L10n.text("文件夹") : URL(fileURLWithPath: candidate.row.item.target).pathExtension.uppercased())
            case .addedTime: L10n.text("加入时间：%1$@", candidate.row.addedAt.map { Date(timeIntervalSince1970: Double($0)).formatted(date: .numeric, time: .shortened) } ?? "—")
            case .creationTime: L10n.text("创建时间：%1$@", candidate.row.createdAt.map { Date(timeIntervalSince1970: Double($0)).formatted(date: .numeric, time: .shortened) } ?? "—")
            case .size: L10n.text("大小：%1$@", candidate.row.sizeBytes.map { ByteCountFormatter.string(fromByteCount: Int64(clamping: $0), countStyle: .file) } ?? "—")
            case .source: L10n.text("下载来源匹配")
            case .content: L10n.text("文件内容匹配：%1$@", candidate.row.contentSnippet ?? "")
            case .modificationTime: L10n.text("修改时间：%1$@", candidate.row.modifiedAt.map { Date(timeIntervalSince1970: Double($0)).formatted(date: .numeric, time: .shortened) } ?? "—")
            }
        } ?? []
        inference = candidate.judgment?.inference
        requirements = session?.unappliedConditions ?? []
        unjudgedReason = candidate.unjudgedReason
    }
    @MainActor init(session: any AIConversation) {
        error = session.errorMessage
        hasCandidate = false; grade = nil; clues = session.clues; facts = []; inference = nil
        requirements = session.unappliedConditions; conditions = Self.conditions(session); unjudgedReason = nil
    }
    @MainActor private static func conditions(_ session: (any AIConversation)?) -> [String] {
        guard let hard = session?.hardConstraints else { return [] }
        var values = [String]()
        if let name = hard.exactFilename { values.append(L10n.text("准确文件名：%1$@", name)) }
        if !hard.filenameGroups.isEmpty { values.append(L10n.text("名称：%1$@", hard.filenameGroups.map { $0.joined(separator: " ") }.joined(separator: " / "))) }
        if !hard.extensions.isEmpty { values.append(L10n.text("类型：%1$@", hard.extensions.joined(separator: ", ").uppercased())) }
        if hard.itemType != .any { values.append(L10n.text("类型：%1$@", hard.itemType == .folder ? L10n.text("文件夹") : L10n.text("文件"))) }
        if !hard.pathFragments.isEmpty { values.append(L10n.text("目录：%1$@", hard.pathFragments.joined(separator: " / "))) }
        for root in hard.roots {
            let location: String
            if root.kind == .candidateID { location = session?.candidates.first { $0.id == root.value }?.row.item.title ?? L10n.text("文件夹") }
            else if root.kind == .location {
                switch root.value { case "home": location = L10n.text("个人目录"); case "documents": location = L10n.text("文稿"); case "downloads": location = L10n.text("下载"); case "desktop": location = L10n.text("桌面"); default: location = root.value }
            } else { location = root.value }
            values.append(L10n.text("目录：%1$@", location))
        }
        if let after = hard.modifiedAfter { values.append(L10n.text("修改时间自 %1$@", after)) }
        if let before = hard.modifiedBefore { values.append(L10n.text("修改时间早于 %1$@", before)) }
        for (label, value) in [("加入时间自 %1$@", hard.addedAfter), ("加入时间早于 %1$@", hard.addedBefore), ("创建时间自 %1$@", hard.createdAfter), ("创建时间早于 %1$@", hard.createdBefore)] {
            if let value { values.append(L10n.text(label, value)) }
        }
        if let min = hard.sizeMin { values.append(L10n.text("大小至少 %1$@ 字节", String(min))) }
        if let max = hard.sizeMax { values.append(L10n.text("大小至多 %1$@ 字节", String(max))) }
        if !hard.sourceTerms.isEmpty { values.append(L10n.text("下载来源：%1$@", hard.sourceTerms.joined(separator: " / "))) }
        return values
    }

}

extension AIFileJudgment.Level {
    var title: String {
        switch self { case .high: L10n.text("高匹配"); case .medium: L10n.text("中匹配"); case .low: L10n.text("低匹配") }
    }
}

struct AIStatusView<Session: AIConversation>: View {
    @ObservedObject var session: Session
    var initialPrompt: String?
    var error: String?
    let action: () -> Void
    let onFocusInput: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var status: String {
        if session.isEdited || session.isSubmodeActive { return session.status }
        return error ?? initialPrompt ?? session.status
    }
    var body: some View {
        VStack(spacing: 0) {
            if session.hasContextStrip {
                contextStrip
            }
            HStack(spacing: 8) {
                ZStack(alignment: .leading) {
                    Text(status).id(status).lineLimit(1).truncationMode(.tail)
                        .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity), removal: .move(edge: .top).combined(with: .opacity)))
                }.frame(maxWidth: .infinity, alignment: .leading).clipped()
                    .animation(reduceMotion || session.phase != .running || session.isEdited ? nil : .easeInOut(duration: 0.18), value: status)
                    .accessibilityLabel(session.phase == .idle || session.isEdited || session.isSubmodeActive ? status : error ?? session.accessibilityStatus)
                if session.isRunning && !session.isEdited { ProgressView().controlSize(.mini).accessibilityHidden(true) }
                if let label = session.statusAction {
                    Button(label, action: action).buttonStyle(.plain).foregroundStyle(ThemeToken.primaryAccent.color)
                        .padding(.horizontal, 4).frame(minHeight: 24).contentShape(Rectangle())
                        .accessibilityLabel(label)
                }
                if session.isSubmodeActive {
                    Button(L10n.text("取消")) {
                        session.exitSubmode()
                        DispatchQueue.main.async { onFocusInput() }
                    }.buttonStyle(.plain).foregroundStyle(ThemeToken.foregroundSecondary.color)
                        .padding(.horizontal, 4).frame(minHeight: 24).contentShape(Rectangle())
                        .accessibilityLabel(L10n.text("取消"))
                }
            }.font(.system(size: 12)).foregroundStyle(ThemeToken.foregroundSecondary.color)
                .frame(height: 26)
        }
    }

    private var contextStrip: some View {
        HStack(spacing: 6) {
            Text(session.isSubmodeActive ? L10n.text("上下文") : L10n.text("线索"))
                .font(.system(size: 11))
                .foregroundStyle(ThemeToken.foregroundSecondary.color)
                .fixedSize(horizontal: true, vertical: false)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    if session.isSubmodeActive {
                        HStack(spacing: 4) {
                            Text(L10n.text("原描述")).foregroundStyle(ThemeToken.foregroundSecondary.color)
                            Text(session.description).fontWeight(.medium).foregroundStyle(ThemeToken.foregroundPrimary.color)
                                .lineLimit(1).truncationMode(.tail)
                        }
                        .font(.system(size: 11))
                        .padding(.horizontal, 7).frame(height: 22)
                        .frame(maxWidth: 220)
                        .background(ThemeToken.hoverBackground.color, in: RoundedRectangle(cornerRadius: 4))
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(ThemeToken.border.color, style: StrokeStyle(lineWidth: 1, dash: [3, 2])))
                        .help(session.description)
                    }
                    ForEach(Array(session.clues.enumerated()), id: \.offset) { index, clue in
                        HStack(spacing: 4) {
                            Text(clue).lineLimit(1).truncationMode(.tail).frame(maxWidth: 180)
                                .foregroundStyle(ThemeToken.foregroundPrimary.color)
                            Button {
                                session.removeClue(at: index)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(ThemeToken.foregroundSecondary.color)
                                    .frame(width: 14, height: 14)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(session.isRunning)
                            .accessibilityLabel(L10n.text("移除线索：%1$@", clue))
                        }
                        .font(.system(size: 11))
                        .padding(.leading, 8).padding(.trailing, 4).frame(height: 22)
                        .background(ThemeToken.hoverBackground.color, in: Capsule())
                        .overlay(Capsule().stroke(ThemeToken.border.color, lineWidth: 1))
                        .help(clue)
                    }
                }
            }
        }
        .frame(height: 30)
    }
}

struct AIFileDetailsView: View {
    let details: AICandidateDetails
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(details.hasCandidate ? details.grade ?? L10n.text("尚未判断") : L10n.text("本次搜索条件")).font(.system(size: 12, weight: .medium))
            if !details.clues.isEmpty { Text(L10n.text("已补充线索：%1$@", details.clues.joined(separator: " → "))).font(.system(size: 12)).textSelection(.enabled) }
            ForEach(details.conditions, id: \.self) { Text($0).font(.system(size: 12)).textSelection(.enabled) }
            ForEach(details.facts, id: \.self) { Text($0).font(.system(size: 12)).textSelection(.enabled) }
            if let inference = details.inference { Text(L10n.text("AI 推断：%1$@", inference)).font(.system(size: 12)).textSelection(.enabled) }
            if let error = details.error { Text(error).font(.system(size: 12)).textSelection(.enabled) }
            if let reason = details.unjudgedReason { Text(reason).font(.system(size: 12)) }
            if !details.requirements.isEmpty { Text(L10n.text("未应用条件：%1$@", details.requirements.joined(separator: "、"))).font(.system(size: 12)).textSelection(.enabled) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

// The existing SwiftUI list scrolls on selection changes. A reorder keeps the selected file
// at the same viewport offset instead, including every section header.
struct AIListScrollAnchor: NSViewRepresentable {
    let ids: [String]
    let selectedID: String?
    let sectionIndices: [Int]
    let rowHeight: CGFloat
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {
        let coordinator = context.coordinator
        let previous = coordinator.ids, previousID = coordinator.selectedID, oldGroups = coordinator.sectionIndices
        coordinator.ids = ids; coordinator.selectedID = selectedID; coordinator.sectionIndices = sectionIndices
        guard previousID == selectedID, let selectedID, let old = previous.firstIndex(of: selectedID),
              let new = ids.firstIndex(of: selectedID), (previous != ids || oldGroups != sectionIndices) else { return }
        let header = CGFloat(sectionIndices.filter { $0 <= new }.count - oldGroups.filter { $0 <= old }.count) * 24
        let delta = CGFloat(new - old) * rowHeight + header
        DispatchQueue.main.async { [weak view] in
            guard let scroll = view?.enclosingScrollView, let document = scroll.documentView else { return }
            var point = scroll.contentView.bounds.origin
            point.y = min(max(0, point.y + delta), max(0, document.bounds.height - scroll.contentView.bounds.height))
            scroll.contentView.scroll(to: point); scroll.reflectScrolledClipView(scroll.contentView)
        }
    }
    final class Coordinator { var ids = [String](); var selectedID: String?; var sectionIndices = [Int]() }
}
