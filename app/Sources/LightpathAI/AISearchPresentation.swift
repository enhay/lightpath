import LightpathKit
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
    init(candidate: AISearchCandidate?, error: String?, clues: [String], requirements: [String],
         constraints: AISearchConditions?, directoryTitle: (String) -> String?) {
        self.error = error
        self.clues = clues
        self.requirements = requirements
        conditions = Self.conditions(constraints, directoryTitle: directoryTitle)
        hasCandidate = candidate != nil
        guard let candidate else {
            grade = nil; facts = []; inference = nil; unjudgedReason = nil
            return
        }
        grade = candidate.judgment?.level.title
        var evidence: [String] = candidate.judgment?.matches.map { match in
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
        // A local match can be inspected before the model replies, or if it skips this file.
        if candidate.row.contentMatched, let snippet = candidate.row.contentSnippet, !snippet.isEmpty,
           candidate.judgment?.matches.contains(.content) != true {
            evidence.insert(L10n.text("本机命中摘录：%1$@", snippet), at: 0)
        }
        facts = evidence
        inference = candidate.judgment?.inference
        switch candidate.unjudgedReason {
        case .unsafeDirectory: unjudgedReason = L10n.status(.unsafeDirectory)
        case .metadataTooLong: unjudgedReason = L10n.status(.metadataTooLong)
        case nil: unjudgedReason = nil
        }
    }

    private static func conditions(_ hard: AISearchConditions?, directoryTitle: (String) -> String?) -> [String] {
        guard let hard else { return [] }
        var values = [String]()
        if let name = hard.exactFilename { values.append(L10n.text("准确文件名：%1$@", name)) }
        if !hard.filenameGroups.isEmpty { values.append(L10n.text("名称：%1$@", hard.filenameGroups.map { $0.joined(separator: " ") }.joined(separator: " / "))) }
        if !hard.extensions.isEmpty { values.append(L10n.text("类型：%1$@", hard.extensions.joined(separator: ", ").uppercased())) }
        if hard.itemType != .any { values.append(L10n.text("类型：%1$@", hard.itemType == .folder ? L10n.text("文件夹") : L10n.text("文件"))) }
        if !hard.pathFragments.isEmpty { values.append(L10n.text("目录：%1$@", hard.pathFragments.joined(separator: " / "))) }
        for root in hard.roots {
            let location: String
            if root.kind == .candidateID { location = directoryTitle(root.value) ?? L10n.text("文件夹") }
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

extension AIStatusAction {
    var title: String {
        switch self {
        case .retry: L10n.status(.retry)
        case .findMore: L10n.status(.findMore)
        case .applyClues: L10n.status(.applyClues)
        case .submitSubmode: L10n.status(.submitSubmode)
        }
    }
}

extension AISearchFeatureSession {
    var statusMessage: String {
        if session.isEdited { return L10n.status(.edited) }
        if session.isSubmodeActive {
            return L10n.status(session.activeDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .addClue : .submitClue)
        }
        if session.cluesDirty { return L10n.status(.cluesChanged) }
        if session.failure != nil { return L10n.status(session.visibleCandidates.isEmpty ? .failed : .failedWithResults) }
        if !session.unappliedConditions.isEmpty { return L10n.status(.unsupported) }
        if session.phase == .idle { return L10n.status(.idle) }
        let run = session.run
        let continuing = run.kind == .findMore || run.kind == .updateClues
        if session.isRunning {
            switch run.stage {
            case .preparing:
                switch run.kind {
                case .initial: return L10n.status(.understanding)
                case .revised: return L10n.status(.revised)
                case .findMore: return L10n.status(.more)
                case .updateClues: return L10n.status(.newClues)
                }
            case .searching: return L10n.status(continuing ? .searchingMore : .searching)
            case .evaluating: return L10n.status(continuing ? .evaluatingMore : .evaluating)
            case .waiting:
                if session.visibleCandidates.isEmpty { return L10n.status(.waiting) }
                return L10n.status(continuing ? .waitingForMore : .waitingWithResults)
            }
        }
        if session.candidates.isEmpty { return L10n.status(.noMatches) }
        if continuing {
            if run.addedCount > 0 { return L10n.status(.added, String(run.addedCount)) }
            return L10n.status(run.judgmentsChanged ? .updated : .noMore)
        }
        let high = session.highMatchCount
        return high > 0 ? L10n.status(.highMatches, String(high)) : L10n.status(.similarMatches, String(session.candidates.count))
    }
}

struct AIStatusState {
    let message: String
    let accessibilityMessage: String
    let actionTitle: String?
    let isRunning: Bool
    let showsProgress: Bool
    let showsContext: Bool
    let isSubmodeActive: Bool
    let description: String
    let clues: [String]
    static let lineHeight: CGFloat = 26
    static let contextHeight: CGFloat = 30
}

struct AIStatusView: View {
    let state: AIStatusState
    let action: () -> Void
    let onCancel: () -> Void
    let onRemoveClue: (Int) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        VStack(spacing: 0) {
            if state.showsContext {
                contextStrip
            }
            HStack(spacing: 8) {
                ZStack(alignment: .leading) {
                    Text(state.message).id(state.message).lineLimit(1).truncationMode(.tail)
                        .transition(.asymmetric(insertion: .move(edge: .bottom).combined(with: .opacity), removal: .move(edge: .top).combined(with: .opacity)))
                }.frame(maxWidth: .infinity, alignment: .leading).clipped()
                    .animation(reduceMotion || !state.showsProgress ? nil : .easeInOut(duration: 0.18), value: state.message)
                    .accessibilityLabel(state.accessibilityMessage)
                if state.showsProgress { ProgressView().controlSize(.mini).accessibilityHidden(true) }
                if let label = state.actionTitle {
                    Button(label, action: action).buttonStyle(.plain).foregroundStyle(ThemeToken.primaryAccent.color)
                        .padding(.horizontal, 4).frame(minHeight: 24).contentShape(Rectangle())
                        .accessibilityLabel(label)
                }
                if state.isSubmodeActive {
                    Button(L10n.text("取消"), action: onCancel).buttonStyle(.plain).foregroundStyle(ThemeToken.foregroundSecondary.color)
                        .padding(.horizontal, 4).frame(minHeight: 24).contentShape(Rectangle())
                        .accessibilityLabel(L10n.text("取消"))
                }
            }.font(.system(size: 12)).foregroundStyle(ThemeToken.foregroundSecondary.color)
                .frame(height: AIStatusState.lineHeight)
        }
    }

    private var contextStrip: some View {
        HStack(spacing: 6) {
            Text(L10n.status(state.isSubmodeActive ? .context : .clues))
                .font(.system(size: 11))
                .foregroundStyle(ThemeToken.foregroundSecondary.color)
                .fixedSize(horizontal: true, vertical: false)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    if state.isSubmodeActive {
                        HStack(spacing: 4) {
                            Text(L10n.status(.original)).foregroundStyle(ThemeToken.foregroundSecondary.color)
                            Text(state.description).fontWeight(.medium).foregroundStyle(ThemeToken.foregroundPrimary.color)
                                .lineLimit(1).truncationMode(.tail)
                        }
                        .font(.system(size: 11))
                        .padding(.horizontal, 7).frame(height: 22)
                        .frame(maxWidth: 220)
                        .background(ThemeToken.hoverBackground.color, in: RoundedRectangle(cornerRadius: 4))
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(ThemeToken.border.color, style: StrokeStyle(lineWidth: 1, dash: [3, 2])))
                        .help(state.description)
                    }
                    ForEach(Array(state.clues.enumerated()), id: \.offset) { index, clue in
                        HStack(spacing: 4) {
                            Text(clue).lineLimit(1).truncationMode(.tail).frame(maxWidth: 180)
                                .foregroundStyle(ThemeToken.foregroundPrimary.color)
                            Button {
                                onRemoveClue(index)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(ThemeToken.foregroundSecondary.color)
                                    .frame(width: 14, height: 14)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(state.isRunning)
                            .accessibilityLabel(L10n.status(.removeClue, clue))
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
        .frame(height: AIStatusState.contextHeight)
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
