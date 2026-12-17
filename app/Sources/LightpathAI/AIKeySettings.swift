import LightpathKit
import SwiftUI

private enum ServicePreset: Hashable {
    case compatible, deepSeek, ollama, lmStudio, custom

    var title: String {
        switch self {
        case .compatible: L10n.text("OpenAI 兼容")
        case .deepSeek: "DeepSeek"
        case .ollama: "Ollama"
        case .lmStudio: "LM Studio"
        case .custom: L10n.text("自定义本地服务")
        }
    }

    var local: Bool { self != .compatible && self != .deepSeek }
    static let ollamaURL = AISearchConfiguration().local.baseURL
    static let studioURL = "http://127.0.0.1:1234/v1"

    static func current(_ service: AIService) -> Self {
        if !service.isLocal { return service.provider == "openai" ? .compatible : .deepSeek }
        switch service.baseURL {
        case Self.ollamaURL: return .ollama
        case Self.studioURL: return .lmStudio
        default: return .custom
        }
    }
}

struct AIServiceSettings: View {
    let configuration: AISearchConfiguration
    let save: (AISearchConfiguration, String?) throws -> Void

    @State private var original: AIService?
    @State private var preset = ServicePreset.compatible
    @State private var address = ""
    @State private var model = ""
    @State private var key = ""
    @State private var saved = false
    @State private var replacing = false
    @State private var deleting: AIService?
    @State private var expanded = false
    @State private var picking = false
    @State private var search = ""
    @State private var models = [String]()
    @State private var modelTask: Task<Void, Never>?
    @State private var listError: String?
    @State private var testTask: Task<Void, Never>?
    @State private var tested = false
    @State private var error: String?

    private var editing: Bool { original != nil }
    private var newKey: String? {
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private var draft: AISearchConfiguration {
        var value = configuration
        value.mode = preset.local ? "local" : "cloud"
        let name = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let endpoint = AIEndpointConfiguration(baseURL: address.trimmingCharacters(in: .whitespacesAndNewlines), model: name)
        switch preset {
        case .compatible: value.provider = "openai"; value.openAI = endpoint
        case .deepSeek: value.provider = "deepseek"; value.deepSeek.model = name
        default: value.local = endpoint
        }
        return value
    }

    private var service: AIService { editing ? draft.service : configuration.service }
    private var ready: Bool {
        guard (try? service.endpoint) != nil else { return false }
        if let newKey { return AISearchTools.validText(newKey) }
        return !replacing && (saved || !service.requiresAPIKey)
    }
    private var complete: Bool { ready && AISearchTools.validText(service.model) }

    var body: some View {
        SettingsCard(L10n.text("模型服务")) {
            if editing { editor } else { summary }
            SettingsCardDivider()
            VStack(alignment: .leading, spacing: 6) {
                actions
                if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
                else if editing && !address.isEmpty && (try? service.endpoint) == nil {
                    Text(AISearchError.invalidService.localizedDescription).foregroundStyle(.red)
                }
                if !service.isLocal {
                    Text(L10n.text("测试仅发送虚构数据，会产生少量模型请求，服务商可能计费。"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
        }
        .onAppear { load(configuration.service) }
        .onChange(of: configuration.service) { _, value in
            if !editing && draft.service != value { load(value) }
        }
        .onDisappear { cancelTest(); cancelModels() }
        .alert(L10n.text("删除密钥？"), isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
               presenting: deleting) { target in
            Button(L10n.text("取消"), role: .cancel) {}
            Button(L10n.text("删除密钥"), role: .destructive) {
                do { try AIKeychain.delete(target); credentialsChanged() }
                catch { self.error = error.localizedDescription }
            }
        } message: { target in
            Text(L10n.text("将立即从钥匙串删除 %1$@ 的 API Key。", target.baseURL))
        }
    }

    @ViewBuilder private var summary: some View {
        SettingsRow(ServicePreset.current(service).title, subtitle: service.baseURL) {
            Button(L10n.text("编辑…")) { editService() }
        }
        SettingsCardDivider()
        SettingsRow(L10n.text("模型")) {
            Button { showModels() } label: {
                HStack(spacing: 5) {
                    Text(service.model.isEmpty ? L10n.text("选择模型") : service.model).lineLimit(1).truncationMode(.middle)
                    Image(systemName: "chevron.up.chevron.down").font(.caption)
                }
            }.disabled(!ready).popover(isPresented: $picking) { modelList }
        }
        SettingsCardDivider()
        SettingsRow("API Key") {
            if saved {
                Menu(L10n.text("已配置")) {
                    Button(L10n.text("更换密钥")) { editService(replaceKey: true) }
                    Button(L10n.text("删除密钥"), role: .destructive) { deleting = service }
                }.fixedSize()
            } else {
                Text(service.isLocal ? L10n.text("可选") : L10n.text("未配置")).foregroundStyle(.secondary)
            }
        }
    }

    private var editor: some View {
        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 12) {
            GridRow {
                Text(L10n.text("服务类型"))
                Picker(L10n.text("服务类型"), selection: Binding(get: { preset }, set: choose)) {
                    Section(L10n.text("云端服务")) {
                        Text(ServicePreset.compatible.title).tag(ServicePreset.compatible)
                        Text("DeepSeek").tag(ServicePreset.deepSeek)
                    }
                    Section(L10n.text("本地模型")) {
                        Text("Ollama").tag(ServicePreset.ollama)
                        Text("LM Studio").tag(ServicePreset.lmStudio)
                        Text(ServicePreset.custom.title).tag(ServicePreset.custom)
                    }
                }.labelsHidden()
            }
            if preset.local && preset != .custom {
                DisclosureGroup(L10n.text("高级设置"), isExpanded: $expanded) {}.gridCellColumns(2)
            }
            if !preset.local || expanded || preset == .custom {
                if preset != .deepSeek {
                    GridRow {
                        Text(L10n.text("服务地址"))
                        TextField(preset.local ? ServicePreset.ollamaURL : AIEndpointConfiguration().baseURL, text: Binding(get: { address }, set: changeAddress))
                            .accessibilityLabel(L10n.text("服务地址"))
                    }
                }
                GridRow {
                    Text("API Key")
                    if saved && !replacing {
                        HStack {
                            Text(L10n.text("已配置")).foregroundStyle(.secondary)
                            Spacer()
                            Button(L10n.text("更换密钥")) { replacing = true; invalidate() }
                        }
                    } else {
                        SecureField(service.isLocal ? L10n.text("API Key（可选）") : L10n.text("输入新的 API Key"),
                                    text: Binding(get: { key }, set: { key = $0; invalidate() }))
                    }
                }
            }
            GridRow {
                Text(L10n.text("模型"))
                HStack(spacing: 6) {
                    TextField(L10n.text("选择或输入模型名称"), text: Binding(get: { model }, set: changeModel))
                        .accessibilityLabel(L10n.text("模型"))
                    Button(action: showModels) { Image(systemName: "chevron.down") }
                        .buttonStyle(.borderless).accessibilityLabel(L10n.text("可用模型"))
                        .disabled(!ready).popover(isPresented: $picking) { modelList }
                }
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(16)
    }

    private var modelList: some View {
        VStack(spacing: 8) {
            HStack {
                TextField(L10n.text("搜索模型"), text: $search).textFieldStyle(.roundedBorder)
                if modelTask != nil { ProgressView().controlSize(.small) }
                Button { fetchModels() } label: { Image(systemName: "arrow.clockwise") }
                    .accessibilityLabel(L10n.text("刷新模型列表")).disabled(modelTask != nil)
            }
            if let listError { Text(listError).font(.caption).foregroundStyle(.secondary) }
            ScrollView {
                LazyVStack(alignment: .leading) {
                    ForEach(models.filter { search.isEmpty || $0.localizedCaseInsensitiveContains(search) }, id: \.self) { name in
                        Button {
                            picking = false
                            changeModel(name)
                            if !editing { apply() }
                        } label: {
                            HStack {
                                Text(name).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                if service.model == name { Image(systemName: "checkmark") }
                            }.padding(5).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
            }.frame(maxHeight: 200)
        }.padding(12).frame(width: 300)
    }

    private var actions: some View {
        HStack {
            if testTask != nil {
                ProgressView().controlSize(.small)
                Button(L10n.text("取消测试")) { cancelTest() }
            } else {
                if tested {
                    Label(L10n.text("测试通过"), systemImage: "checkmark.circle")
                } else if error == nil {
                    Text(complete ? L10n.text("未测试") : L10n.text("待配置")).foregroundStyle(.secondary)
                }
                Spacer()
                Button(L10n.text("测试连接"), action: testConnection).disabled(!complete)
            }
            if editing {
                Button(L10n.text("取消")) { original = nil; load(configuration.service) }
                Button(L10n.text("保存并使用"), action: apply)
                    .disabled(!complete || testTask != nil || (service == original && newKey == nil))
                    .keyboardShortcut(.defaultAction)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func editService(replaceKey: Bool = false) {
        original = configuration.service
        load(configuration.service)
        replacing = replaceKey
        expanded = replaceKey && service.isLocal
    }

    private func load(_ value: AIService) {
        preset = .current(value)
        address = value.baseURL
        model = value.model
        expanded = false
        credentialsChanged()
    }

    private func choose(_ value: ServicePreset) {
        guard preset != value else { return }
        var selection = configuration
        selection.mode = value.local ? "local" : "cloud"
        if !value.local { selection.provider = value == .compatible ? "openai" : "deepseek" }
        if value.local && ServicePreset.current(selection.service) != value {
            let url = value == .ollama ? ServicePreset.ollamaURL : value == .lmStudio ? ServicePreset.studioURL : ""
            selection.local = AIEndpointConfiguration(baseURL: url, model: "")
        }
        load(selection.service)
        preset = value
    }

    private func changeAddress(_ value: String) {
        let previous = try? service.keychainAccount
        address = value
        if preset.local { expanded = true; preset = .current(service) }
        guard previous != (try? service.keychainAccount) || previous == nil else { return }
        model = ""
        credentialsChanged()
    }

    private func changeModel(_ name: String) {
        model = name
        cancelTest()
        tested = false
        error = nil
    }

    private func credentialsChanged() {
        key = ""
        replacing = false
        saved = false
        invalidate()
        guard (try? service.endpoint) != nil else { return }
        do { saved = try AIKeychain.load(service) != nil }
        catch { self.error = error.localizedDescription }
    }

    private func invalidate() {
        cancelTest()
        tested = false
        error = nil
        cancelModels()
        models = []
        listError = nil
        picking = false
    }

    private func apply() {
        guard original == nil || original == configuration.service else {
            error = L10n.text("服务配置已变更，请取消后重新编辑。")
            return
        }
        do {
            try save(draft, newKey)
            original = nil
            if newKey != nil { saved = true }
            replacing = false
            key = ""
            error = nil
        } catch {
            if !editing { model = configuration.service.model }
            self.error = error.localizedDescription
        }
    }

    private func showModels() {
        search = ""
        picking = true
        if models.isEmpty { fetchModels() }
    }

    private func cancelModels() {
        modelTask?.cancel()
        modelTask = nil
    }

    private func fetchModels() {
        cancelModels()
        listError = nil
        let target = service, pending = newKey
        modelTask = Task {
            defer { if !Task.isCancelled { modelTask = nil } }
            do {
                let names = try await AIQueryClient().availableModels(service: target, apiKey: pending ?? AIKeychain.load(target))
                guard !Task.isCancelled else { return }
                models = names
                if names.isEmpty { listError = L10n.text("服务未返回可用模型，也可直接手填。") }
            } catch {
                guard !Task.isCancelled else { return }
                models = []
                listError = L10n.text("模型列表加载失败，可继续手填。%1$@", error.localizedDescription)
            }
        }
    }

    private func cancelTest() {
        testTask?.cancel()
        testTask = nil
    }

    private func testConnection() {
        cancelTest()
        tested = false
        error = nil
        let target = service, pending = newKey
        testTask = Task {
            defer { if !Task.isCancelled { testTask = nil } }
            do {
                try await AISearchSession.testConnection(service: target, apiKey: pending ?? AIKeychain.load(target))
                guard !Task.isCancelled else { return }
                tested = true
            } catch {
                guard !Task.isCancelled else { return }
                switch error {
                case AISearchError.invalidPlan: self.error = L10n.text("当前模型未能完成 AI 搜索所需的工具调用。")
                case AISearchError.response(401): self.error = L10n.text("密钥无效")
                default: self.error = error.localizedDescription
                }
            }
        }
    }
}
