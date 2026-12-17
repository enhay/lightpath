import Foundation
import OpenAI

struct AIModelCapacity: Sendable {
    let id: String
    let context: Int
    let input: Int
    let output: Int
    // Verified 2026-11-07 against the official model pages and DeepSeek /models documentation.
    static func resolve(provider: String, model: String) -> AIModelCapacity? {
        switch (provider, model) {
        case ("openai", "gpt-5-mini"): .init(id: model, context: 400_000, input: 272_000, output: 128_000)
        case ("openai", "gpt-6.1-sol"): .init(id: model, context: 1_050_000, input: 922_000, output: 128_000)
        case ("deepseek", "deepseek-flash"): .init(id: model, context: 1_048_576, input: 1_048_576, output: 393_216)
        default: nil
        }
    }
}

struct AIRequestBudget: Sendable {
    static let totalLimit = 256_000
    static let outputLimit = 8192
    // Byte-level text bounds deliberately overestimate normal BPE usage. These additional
    // allowances cover provider message/tool templates and protocol controls; this is not an exact tokenizer.
    static func estimate(_ query: ChatQuery) throws -> Int {
        let bytes = try JSONEncoder().encode(query).count
        let schemaBytes = try JSONEncoder().encode(query.tools).count
        return bytes + schemaBytes + query.messages.count * 128 + 4096
    }
    static func validate(_ query: ChatQuery, service: AIService) throws -> Int {
        try service.validateModel()
        let capacity = service.capacity
        let input = try estimate(query)
        let output = min(outputLimit, capacity?.output ?? outputLimit)
        guard input <= (capacity?.input ?? totalLimit),
              input + output <= min(totalLimit, capacity?.context ?? totalLimit) else { throw AISearchError.budget }
        return input + output
    }
}

struct AIModelRequest: Sendable {
    let query: ChatQuery
    let service: AIService
    let selection: AIQueryClient.Selection
    let candidateIDs: Set<String>
    let estimatedTotalTokens: Int
    var messages: [ChatQuery.ChatCompletionMessageParam] { query.messages }

    init(messages: [ChatQuery.ChatCompletionMessageParam], selection: AIQueryClient.Selection,
         service: AIService, candidateIDs: Set<String> = []) throws {
        query = try AIQueryClient.query(messages: messages, selection: selection, service: service)
        estimatedTotalTokens = try AIRequestBudget.validate(query, service: service)
        self.service = service
        self.selection = selection
        self.candidateIDs = candidateIDs
    }
}
