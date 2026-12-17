import Foundation
import Security

struct AIEndpointConfiguration: Codable, Sendable {
    var baseURL = "https://api.openai.com/v1"
    var model = "gpt-5-mini"
}

struct DeepSeekConfiguration: Codable, Sendable {
    var model = "deepseek-flash"
}

struct AISearchConfiguration: Codable, Sendable {
    var enabled = true
    var contentMatching = false
    var mode = "cloud"
    var provider = "openai"
    var openAI = AIEndpointConfiguration()
    var local = AIEndpointConfiguration(baseURL: "http://127.0.0.1:11434/v1", model: "")
    var deepSeek = DeepSeekConfiguration()
    var informedServiceAddresses = [String]()

    var service: AIService {
        if mode == "local" { return AIService(provider: "local", baseURL: local.baseURL, model: local.model) }
        return provider == "deepseek"
            ? AIService(provider: provider, baseURL: "https://api.deepseek.com", model: deepSeek.model)
            : AIService(provider: provider, baseURL: openAI.baseURL, model: openAI.model)
    }
}

struct AIService: Equatable, Sendable {
    let provider: String
    let baseURL: String
    let model: String

    var isLocal: Bool { provider == "local" }
    var requiresAPIKey: Bool { !isLocal }
    var capacity: AIModelCapacity? { AIModelCapacity.resolve(provider: provider, model: model) }

    func validateModel() throws {
        guard AISearchTools.validText(model) else { throw AISearchError.invalidService }
    }

    var endpoint: URL {
        get throws {
            guard ["openai", "deepseek", "local"].contains(provider),
                  !baseURL.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  var components = URLComponents(string: baseURL),
                  let host = components.host?.lowercased(), !host.isEmpty,
                  !isLocal || ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host),
                  components.user == nil, components.password == nil, components.query == nil, components.fragment == nil,
                  components.scheme?.lowercased() == "https" || (components.scheme?.lowercased() == "http" && ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host)),
                  components.port == nil || (1...65535).contains(components.port!),
                  !components.path.contains("\\"),
                  !components.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
                throw AISearchError.invalidService
            }
            components.scheme = components.scheme?.lowercased()
            components.host = host
            if components.port == (components.scheme == "https" ? 443 : 80) { components.port = nil }
            components.path = "/" + components.path.split(separator: "/").joined(separator: "/")
            if components.path == "/" { components.path = "" }
            components.path += "/chat/completions"
            guard let endpoint = components.url else { throw AISearchError.invalidService }
            return endpoint
        }
    }

    var keychainAccount: String { get throws { try provider + ":" + endpoint.absoluteString } }

}

enum AISearchError: Error, LocalizedError {
    case invalidService, missingKey, invalidPlan, response(Int), keychain(OSStatus), network, budget, conditions

    var errorDescription: String? {
        switch self {
        case .budget: L10n.text("描述或文件信息超出本次处理范围，请缩短描述后重试。")
        case .conditions: L10n.text("请补充文件名、类型、日期、大小、下载来源或搜索目录。")
        case .network: L10n.text("无法连接 AI 服务，请检查网络和服务地址后重试。")
        case .invalidService: L10n.text("请检查 AI 服务、模型和 BaseURL；仅支持 HTTPS 或本机 HTTP 地址。")
        case .missingKey: L10n.text("请先在设置的 AI 搜索页面保存当前服务的 API Key。")
        case .invalidPlan: L10n.text("AI 未返回有效的搜索条件，请换一种描述后重试。")
        case .response(let status):
            if (500...599).contains(status) {
                L10n.text("AI 服务暂时异常或繁忙（HTTP %1$@），请稍后重试。", String(status))
            } else {
                L10n.text("AI 服务请求失败（HTTP %1$@），请检查服务配置、密钥或额度。", String(status))
            }
        case .keychain(let status): L10n.text("无法访问 AI 密钥（%1$@）。", String(status))
        }
    }
}

enum AIKeychain {
    private static func query(_ service: AIService) throws -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "dev.zhaohua.lightpath.ai",
         kSecAttrAccount as String: try service.keychainAccount]
    }

    static func load(_ service: AIService) throws -> String? {
        var request = try query(service)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data, let key = String(data: data, encoding: .utf8) else {
            throw AISearchError.keychain(status)
        }
        return key
    }

    static func save(_ key: String, for service: AIService) throws {
        guard !key.isEmpty, !key.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { throw AISearchError.missingKey }
        var request = try query(service)
        let data = Data(key.utf8)
        var status = SecItemUpdate(request as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            request[kSecValueData as String] = data
            request[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(request as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw AISearchError.keychain(status) }
    }

    static func delete(_ service: AIService) throws {
        let status = SecItemDelete(try query(service) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw AISearchError.keychain(status) }
    }
}
