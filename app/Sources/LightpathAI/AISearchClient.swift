import Foundation
import OpenAI

private final class AIRedirectPolicy: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

// TODO(zhaohua): SDK 发布含 HTTP 状态修复的版本后移除。
private final class AIHTTPStatus: OpenAIMiddleware, @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int?
    var status: Int? { lock.withLock { value } }

    func intercept(response: URLResponse?, request: URLRequest, data: Data?) -> (response: URLResponse?, data: Data?) {
        let status = (response as? HTTPURLResponse)?.statusCode
        lock.withLock { value = status }
        // An error page with success-shaped JSON must not become a successful result.
        return (response, status.map { (200...299).contains($0) } == true ? data : Data())
    }
}

struct AIQueryClient: Sendable {
    enum Selection: Sendable, Equatable { case search, refine, followUp, finish }
    private let session: URLSession

    init(configuration: URLSessionConfiguration = .ephemeral) {
        session = URLSession(configuration: configuration, delegate: AIRedirectPolicy(), delegateQueue: nil)
    }

    private func sdk(service: AIService, apiKey: String?, status: AIHTTPStatus) throws -> OpenAI {
        guard apiKey.map(AISearchTools.validText) ?? !service.requiresAPIKey else { throw AISearchError.missingKey }
        let endpoint = try service.endpoint
        guard let components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false), let host = components.host else {
            throw AISearchError.invalidService
        }
        return OpenAI(configuration: .init(token: apiKey, host: host, port: components.port ?? (components.scheme == "http" ? 80 : 443),
                                             scheme: components.scheme!, basePath: endpoint.deletingLastPathComponent().deletingLastPathComponent().path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))),
                         session: session, middlewares: [status])
    }

    func availableModels(service: AIService, apiKey: String?) async throws -> [String] {
        let status = AIHTTPStatus()
        let sdk = try sdk(service: service, apiKey: apiKey, status: status)
        do {
            let result = try await sdk.models()
            try Task.checkCancellation()
            guard let code = status.status else { throw AISearchError.network }
            guard (200...299).contains(code) else { throw AISearchError.response(code) }
            guard result.data.allSatisfy({ AISearchTools.validText($0.id) }) else { throw AISearchError.invalidPlan }
            return Array(Set(result.data.map(\.id))).sorted()
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            if let code = status.status, !(200...299).contains(code) { throw AISearchError.response(code) }
            if let error = error as? AISearchError { throw error }
            if status.status != nil { throw AISearchError.invalidPlan }
            throw AISearchError.network
        }
    }

    func call(messages: [ChatQuery.ChatCompletionMessageParam], selection: Selection, service: AIService,
              apiKey: String?, timeZone: TimeZone = .current) async throws -> AIToolCall {
        let request = try AIModelRequest(messages: messages, selection: selection, service: service)
        return try await call(request, apiKey: apiKey, timeZone: timeZone)
    }

    func call(_ request: AIModelRequest, apiKey: String?, timeZone: TimeZone = .current) async throws -> AIToolCall {
        let status = AIHTTPStatus()
        let sdk = try sdk(service: request.service, apiKey: apiKey, status: status)
        let selection = request.selection
        do {
            let response = try await sdk.chats(query: request.query)
            try Task.checkCancellation()
            guard let code = status.status else { throw AISearchError.network }
            guard (200...299).contains(code) else { throw AISearchError.response(code) }
            guard response.choices.count == 1, let result = response.choices.first,
                  result.finishReason == "tool_calls", result.message.role == "assistant", result.message.refusal == nil,
                  let calls = result.message.toolCalls, let call = calls.first,
                  AISearchTools.validText(call.id) else { throw AISearchError.invalidPlan }
            switch selection {
            case .search, .refine, .followUp: guard call.function.name == "search_files" else { throw AISearchError.invalidPlan }
            case .finish: guard call.function.name == "finish_search" else { throw AISearchError.invalidPlan }
            }
            let arguments = try AISearchTools.decode(name: call.function.name, arguments: call.function.arguments, timeZone: timeZone, cluesOnly: selection == .refine)
            // DeepSeek may return several calls despite parallel_tool_calls=false. Only the first is executed, so the
            // assistant message keeps only that call and no call is left without a result.
            return AIToolCall(id: call.id, arguments: arguments, message: .assistant(.init(toolCalls: [call])))
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            if let code = status.status, !(200...299).contains(code) { throw AISearchError.response(code) }
            if let error = error as? AISearchError { throw error }
            if status.status != nil { throw AISearchError.invalidPlan }
            throw AISearchError.network
        }
    }

    static func query(messages: [ChatQuery.ChatCompletionMessageParam], selection: Selection, service: AIService) throws -> ChatQuery {
        try service.validateModel()
        let choice: ChatQuery.ChatCompletionFunctionCallOptionParam
        switch selection {
        case .search, .refine, .followUp: choice = .function("search_files")
        case .finish: choice = .function("finish_search")
        }
        let official = try service.endpoint.host == "api.openai.com" && service.provider == "openai"
        let deepSeek = service.provider == "deepseek"
        let effort: ChatQuery.ReasoningEffort?
        // Luna requires non-thinking mode for forced tool calls, including through gateways.
        if deepSeek || (service.provider == "openai" && service.model == "gpt-6-luna") { effort = .some(.none) }
        else if official && service.model == "gpt-5-mini" { effort = .minimal }
        else if official && service.model == "gpt-6.1-sol" { effort = .low }
        else { effort = nil }
        var query = ChatQuery(messages: messages, model: service.model, reasoningEffort: effort,
                              maxCompletionTokens: official ? AIRequestBudget.outputLimit : nil,
                              parallelToolCalls: official || deepSeek ? false : nil,
                              store: official ? false : nil,
                              toolChoice: choice, tools: try AISearchTools.definitions(cluesOnly: selection == .refine, requiredTool: selection == .finish ? "finish_search" : "search_files"))
        if !official { query.maxTokens = AIRequestBudget.outputLimit }
        return query
    }
}
