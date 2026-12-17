import Combine
import SwiftUI
import LightpathCore
import LightpathKit

@MainActor
public final class AISearchFeature: SearchFeature {
    private let makeSession: (AIService, SearchEngine, Bool) -> any AIConversation
    private let loadKey: (AIService) throws -> String?

    public convenience init() { self.init(makeSession: AISearchSession.live) }
    init(makeSession: @escaping (AIService, SearchEngine, Bool) -> any AIConversation, loadKey: @escaping (AIService) throws -> String? = AIKeychain.load) {
        self.makeSession = makeSession; self.loadKey = loadKey
    }

    public var settings: FeatureSettings { .init(title: L10n.text("AI 搜索"), icon: "sparkles", badge: "Beta") }
    public var configurationDefaults: [String: Any] {
        ["aiSearch": try! JSONSerialization.jsonObject(with: JSONEncoder().encode(AISearchConfiguration()))]
    }

    public func validateConfiguration(_ root: [String: Any], text: String) throws {
        func line(_ key: String) -> Int {
            guard !key.isEmpty, let range = text.range(of: "\"\(key)\"") else { return 1 }
            return text[..<range.lowerBound].filter { $0 == "\n" }.count + 1
        }
        let configuration: AISearchConfiguration
        do { configuration = try Self.decode(root["aiSearch"] ?? NSNull()) }
        catch {
            let nsError = error as NSError
            let detail = nsError.userInfo[NSDebugDescriptionErrorKey] as? String ?? error.localizedDescription
            let key: String
            if case DecodingError.typeMismatch(_, let context) = error { key = context.codingPath.last?.stringValue ?? "aiSearch" }
            else if case DecodingError.keyNotFound(let missing, _) = error { key = missing.stringValue }
            else { key = "aiSearch" }
            NSLog("LessFinder: Invalid AI configuration: %@", detail)
            throw ConfigurationIssue(line: line(key), message: L10n.text("AI 配置格式不正确，请检查服务、模型和地址设置。"))
        }
        guard ["cloud", "local"].contains(configuration.mode) else {
            throw ConfigurationIssue(line: line("mode"), message: L10n.text("AI 处理方式必须是云端服务或本地服务。"))
        }
        guard ["openai", "deepseek"].contains(configuration.provider) else {
            throw ConfigurationIssue(line: line("provider"), message: L10n.text("请选择 OpenAI 兼容或 DeepSeek。"))
        }
        do {
            for service in [AIService(provider: "openai", baseURL: configuration.openAI.baseURL, model: configuration.openAI.model),
                            AIService(provider: "deepseek", baseURL: "https://api.deepseek.com", model: configuration.deepSeek.model),
                            AIService(provider: "local", baseURL: configuration.local.baseURL, model: configuration.local.model)] {
                _ = try service.endpoint
                if !service.isLocal || !service.model.isEmpty { try service.validateModel() }
            }
        } catch { throw ConfigurationIssue(line: line("aiSearch"), message: error.localizedDescription) }
    }

    public func activate(query: String, configuration: ConfigurationStore, engine: SearchEngine) throws
        -> (session: any FeatureSearchSession, query: String)? {
        guard query.lowercased().hasPrefix("ai:") else { return nil }
        let value = try Self.currentConfiguration(configuration)
        guard value.enabled else { return nil }
        let session = AISearchFeatureSession(session: makeSession(value.service, engine, value.contentMatching),
                                             configuration: configuration, contentMatching: value.contentMatching)
        let description = String(query.dropFirst(3)).trimmingCharacters(in: .whitespaces)
        return (session, description)
    }

    public func contentSettings(configuration: ConfigurationStore) -> (enabled: Bool, contentMatching: Bool) {
        guard let ai = try? Self.currentConfiguration(configuration) else { return (false, false) }
        return (ai.enabled, ai.contentMatching)
    }

    public func settingsView(configuration: ConfigurationStore, openIndex: @escaping () -> Void) -> AnyView {
        AnyView(AISearchSettings(configuration: configuration, openIndex: openIndex))
    }

    static func saveService(_ draft: AISearchConfiguration, key: String?, configuration: ConfigurationStore) throws {
        let service = draft.service
        _ = try service.endpoint
        try service.validateModel()
        let path = ["aiSearch"]
        guard let previous = try configuration.currentSettingsObject(at: path) as? [String: Any] else { throw AISearchError.invalidService }
        var next = previous
        next["mode"] = draft.mode
        next["provider"] = draft.provider
        let section = service.isLocal ? "local" : service.provider == "openai" ? "openAI" : "deepSeek"
        guard var fields = previous[section] as? [String: Any] else { throw AISearchError.invalidService }
        fields["model"] = service.model
        if section != "deepSeek" { fields["baseURL"] = service.baseURL }
        next[section] = fields
        let oldKey = try AIKeychain.load(service)
        if let key { try AIKeychain.save(key, for: service) }
        else if service.requiresAPIKey && oldKey == nil { throw AISearchError.missingKey }
        do {
            try configuration.saveSetting(at: path, value: next, expected: previous)
        } catch {
            // Restore this address's prior credential if the configuration write lost a race.
            if key != nil {
                if let oldKey { try AIKeychain.save(oldKey, for: service) }
                else { try AIKeychain.delete(service) }
            }
            throw error
        }
    }

    public func emptyResultsSuggestion(query: String, configuration: ConfigurationStore) -> SearchFeatureSuggestion? {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let ai = try? Self.currentConfiguration(configuration), ai.enabled else { return nil }
        let service = ai.service
        guard (try? service.validateModel()) != nil, (try? service.endpoint) != nil else { return nil }
        if service.requiresAPIKey {
            guard let key = try? loadKey(service), AISearchTools.validText(key) else { return nil }
        }
        return .init(title: L10n.text("用 AI 找：%1$@", query), activationQuery: "AI: " + query)
    }
    public func welcomeView(openSettings: @escaping () -> Void) -> AnyView { AnyView(AISearchWelcome(openSettings: openSettings)) }

    static func currentConfiguration(_ store: ConfigurationStore) throws -> AISearchConfiguration {
        try decode(store.currentSettingsObject(at: ["aiSearch"]))
    }
    private static func decode(_ object: Any) throws -> AISearchConfiguration {
        try JSONDecoder().decode(AISearchConfiguration.self, from: JSONSerialization.data(withJSONObject: object, options: .fragmentsAllowed))
    }
}

@MainActor
final class AISearchFeatureSession: FeatureSearchSession {
    let session: any AIConversation
    private let configuration: ConfigurationStore
    private let contentMatching: Bool
    var configurationIsCurrent: Bool {
        guard let current = try? AISearchFeature.currentConfiguration(configuration) else { return false }
        return current.enabled && current.contentMatching == contentMatching && current.service == session.service
    }
    init(session: any AIConversation, configuration: ConfigurationStore, contentMatching: Bool = false) {
        self.contentMatching = contentMatching
        self.session = session; self.configuration = configuration
    }
    // @Published signals before assignment. Collapse the mutations of a single turn
    // and let the host read rows, sections and selection after the last write.
    var changes: AnyPublisher<Void, Never> {
        session.objectWillChange.debounce(for: .zero, scheduler: DispatchQueue.main).eraseToAnyPublisher()
    }
    var presentation: any FeatureSearchPresentation { self }
    var state: FeatureSearchState {
        let candidates = session.visibleCandidates
        var sections = [SearchResultSection]()
        var decorations = [String: SearchResultDecoration]()
        decorations.reserveCapacity(candidates.count)
        var hasUnjudged = false, hasLow = false
        for (index, candidate) in candidates.enumerated() {
            let level = candidate.judgment?.level
            if level == nil && !hasUnjudged {
                sections.append(.init(startIndex: index, title: L10n.text("尚未判断")))
                hasUnjudged = true
            } else if level == .low && !hasLow {
                sections.append(.init(startIndex: index, title: AIFileJudgment.Level.low.title))
                hasLow = true
            }
            var labels = [String]()
            if let level { labels.append(level.title) }
            if candidate.isNew { labels.append(L10n.text("新")) }
            decorations[candidate.row.item.id] = .init(labels: labels)
        }
        return .init(draft: session.activeDraft, rows: candidates.map(\.row), sections: sections,
                     decorations: decorations, selectedIDs: session.selectedIDs, selectedID: session.selectedID,
                     previewEnabled: session.previewEnabled, isSearching: session.isRunning && !session.isEdited,
                     isSubmodeActive: session.isSubmodeActive)
    }

    func edit(_ value: String) { session.edit(value) }
    func cancel() { session.cancel() }
    func select(ids: Set<String>, primary: String?) { session.select(ids: ids, primary: primary) }
    func setPreviewEnabled(_ enabled: Bool) {
        if session.previewEnabled != enabled { session.previewEnabled = enabled }
    }

    func perform(_ action: FeatureSearchAction) throws -> FeatureSearchEffect {
        switch action {
        case .submit:
            guard session.shouldSubmit else { return .openSelection }
            try submit()
        case .continueSearching:
            switch session.statusActionKind {
            case .submitSubmode: try submit()
            case .applyClues, .retry: session.continueSearching(clue: nil)
            case .findMore:
                session.enterSubmode()
                return .focusInput
            case nil: return .ignored
            }
        case .exitSubmode:
            session.exitSubmode()
            return .focusInput
        }
        return .handled
    }

    private func disclosureKey(_ address: String) -> String { (contentMatching ? "content-v1:" : "metadata-v1:") + address }
    private func submit() throws {
        guard session.isSubmodeActive || session.cluesDirty || !session.activeDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard let account = session.serviceAddress else { throw AISearchError.invalidService }
        let previous = try AISearchFeature.currentConfiguration(configuration).informedServiceAddresses
        if !session.isLocalService && !previous.contains(disclosureKey(account)) {
            try configuration.saveSetting(at: ["aiSearch", "informedServiceAddresses"], value: previous + [disclosureKey(account)], expected: previous)
        }
        session.submit()
    }
}

extension AISearchFeatureSession: FeatureSearchPresentation {
    private var showsContext: Bool { session.isSubmodeActive || !session.clues.isEmpty }
    var statusHeight: CGFloat { AIStatusState.lineHeight + (showsContext ? AIStatusState.contextHeight : 0) }
    var title: String { session.isSubmodeActive ? L10n.status(.followUpTitle) : L10n.text("AI 搜索") }
    var placeholder: String { L10n.status(session.isSubmodeActive ? .followUpPlaceholder : .placeholder) }
    var exitLabel: String { L10n.status(.exit) }
    var emptyMessage: String { session.phase == .idle ? L10n.status(.empty) : statusMessage }

    func statusView(error: String?, perform: @escaping (FeatureSearchAction) -> Void) -> AnyView {
        let editing = session.isEdited || session.isSubmodeActive
        let message = editing ? statusMessage : error ?? initialPrompt ?? statusMessage
        let running = session.isRunning && !session.isEdited
        let state = AIStatusState(message: message,
                                  accessibilityMessage: running && !editing && error == nil ? L10n.status(.searching) : message,
                                  actionTitle: session.statusActionKind?.title, isRunning: session.isRunning,
                                  showsProgress: running, showsContext: showsContext, isSubmodeActive: session.isSubmodeActive,
                                  description: session.description, clues: session.clues)
        return AnyView(AIStatusView(state: state, action: { perform(.continueSearching) },
                                    onCancel: { perform(.exitSubmode) },
                                    onRemoveClue: { [weak self] index in self?.session.removeClue(at: index) }))
    }

    private var initialPrompt: String? {
        guard session.phase == .idle, let address = session.serviceAddress,
              let current = try? AISearchFeature.currentConfiguration(configuration),
              session.isLocalService || !current.informedServiceAddresses.contains(disclosureKey(address)) else { return nil }
        let recipient = (try? session.service.endpoint.host) ?? session.service.baseURL
        return L10n.status(contentMatching ? .contentDisclosure : .metadataDisclosure, recipient)
    }
    func detailsView(for item: SearchItem?) -> AnyView? {
        let candidate = item.flatMap { item in session.visibleCandidates.first { $0.row.item.id == item.id } }
        let details = AICandidateDetails(candidate: candidate, error: session.failure?.localizedDescription, clues: session.clues,
                                         requirements: session.unappliedConditions, constraints: session.hardConstraints) { id in
            session.candidates.first { $0.id == id }?.row.item.title
        }
        return AnyView(AIFileDetailsView(details: details))
    }
}

private struct AISearchSettings: View {
    @ObservedObject var configuration: ConfigurationStore
    let openIndex: () -> Void
    @ObservedObject private var status = ContentIndexController.status
    @State private var error: String?

    var body: some View {
        SettingsForm {
            if let ai = try? AISearchFeature.currentConfiguration(configuration) {
                SettingsCard {
                    SettingsToggleRow(L10n.text("启用 AI 搜索"), subtitle: L10n.text("输入 AI:，用自然语言查找文件"),
                                      isOn: setting("enabled", ai.enabled))
                    if ai.enabled {
                        SettingsCardDivider()
                        SettingsToggleRow(L10n.text("匹配文件内容"), subtitle: L10n.text("提取文档和图片文字，向所选服务发送相关摘录。关闭后清除本地摘录。"),
                                          isOn: setting("contentMatching", ai.contentMatching))
                            .padding(.leading, 16)
                        if ai.contentMatching {
                            SettingsCardDivider(inset: 32)
                            SettingsRow(L10n.text("内容索引")) {
                                if status.phase == .running { ProgressView().controlSize(.small) }
                                Text(phaseTitle).foregroundStyle(.secondary)
                                Button(L10n.text("增强索引…"), action: openIndex)
                            }.padding(.leading, 16)
                        }
                    }
                }
                AIServiceSettings(configuration: ai) { draft, key in
                    try AISearchFeature.saveService(draft, key: key, configuration: configuration)
                }
                SettingsCard(L10n.text("数据与隐私")) {
                    DisclosureGroup(L10n.text("AI 会收到哪些信息？")) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(ai.service.baseURL).textSelection(.enabled)
                            if ai.enabled {
                                Text(L10n.text("搜索描述、日期与时区、搜索规则、已尝试条件、候选文件 ID、文件名、相对目录、类型、时间、大小和来源匹配结果。"))
                                Text(L10n.text(ai.contentMatching ? "发送相关文字摘录，摘录可能包含敏感信息。" : "不读取或发送文件内容。"))
                                Text(L10n.text("不发送文件原件和缩略图。"))
                            } else { Text(L10n.text("AI 搜索已关闭")) }
                        }.font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
                    }.padding(.horizontal, 16).padding(.vertical, 12)
                    if ai.contentMatching || status.bytes > 0 || status.phase == .failed {
                        SettingsCardDivider()
                        SettingsRow(L10n.text("本地内容摘录"), subtitle: status.phase == .failed ? L10n.text("内容索引操作失败") :
                            ai.enabled && ai.contentMatching && status.phase != .onDemand ? L10n.text("清除后，下次索引更新时重新提取。") : nil) {
                            Text(status.bytes.formatted(.byteCount(style: .file, spellsOutZero: false))).foregroundStyle(.secondary)
                            Button(L10n.text("清除")) { status.clear() }.disabled(status.bytes == 0 && status.phase != .failed)
                        }
                    }
                }
            }
        }
        .alert(L10n.text("无法保存设置"), isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button(L10n.text("好"), role: .cancel) { error = nil }
        } message: { Text(error ?? "") }
    }

    private var phaseTitle: String {
        switch status.phase {
        case .running: L10n.text("正在提取…")
        case .paused: L10n.text("已暂停")
        case .complete: L10n.text("已完成")
        case .failed: L10n.text("提取失败")
        case .onDemand: L10n.text("仅按需提取")
        case .idle: L10n.text("等待提取")
        }
    }

    private func setting(_ name: String, _ value: Bool) -> Binding<Bool> {
        Binding(get: { value }, set: { next in
            do { try configuration.saveSetting(at: ["aiSearch", name], value: next, expected: value) }
            catch { self.error = error.localizedDescription }
        })
    }
}

private struct AISearchWelcome: View {
    let openSettings: () -> Void
    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Text(L10n.text("输入 AI:，描述你记得的文件线索，按回车搜索。"))
                Text(L10n.text("例如：AI: 下载文件夹里的 PDF"))
                    .font(.system(.body, design: .monospaced)).textSelection(.enabled)
                Button(L10n.text("配置 AI 搜索…"), action: openSettings)
                Text(L10n.text("可连接云端 AI 服务或这台 Mac 上自部署的模型服务。云端模型费用由服务商收取。"))
                    .font(.callout).foregroundStyle(.secondary)
                DisclosureGroup(L10n.text("AI 会发送哪些信息？")) {
                    Text(L10n.text("所选服务会收到搜索描述、搜索条件和候选文件信息。仅开启匹配文件内容后才会发送相关文字摘录。"))
                        .font(.callout).foregroundStyle(.secondary).padding(.top, 4)
                    Text(L10n.text("开启内容匹配后，增强索引会在本机保存文档和图片的文字摘录。关闭增强索引会清除摘录，指定目录仍可按需提取。"))
                        .font(.callout).foregroundStyle(.secondary).padding(.top, 4)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
        } label: {
            Label(L10n.text("用自然语言找文件 · AI 搜索 Beta"), systemImage: "sparkles")
        }
    }
}
