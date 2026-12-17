import Foundation

struct WebSuggestions: Sendable {
    private let url: URL
    private let query: String

    init?(entry: WebSearchDefinition, query: String) {
        guard entry.enabled, let provider = entry.suggestionProvider else { return nil }
        let base: String
        let parameters: [URLQueryItem]
        switch provider.lowercased() {
        case "google":
            base = "https://www.google.com/complete/search"
            parameters = [URLQueryItem(name: "output", value: "chrome"), URLQueryItem(name: "q", value: query)]
        case "bing":
            base = "https://api.bing.com/osjson.aspx"
            parameters = [URLQueryItem(name: "query", value: query)]
        case "baidu":
            base = "https://suggestion.baidu.com/su"
            parameters = [URLQueryItem(name: "wd", value: query), URLQueryItem(name: "action", value: "opensearch"),
                          URLQueryItem(name: "ie", value: "utf-8"), URLQueryItem(name: "oe", value: "utf-8")]
        default: return nil
        }
        var components = URLComponents(string: base)
        components?.queryItems = parameters
        guard let url = components?.url else { return nil }
        self.url = url
        self.query = query
    }

    func fetch() async throws -> [String] {
        try Task.checkCancellation()
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else {
            throw URLError(.badServerResponse)
        }
        guard let decoded = try JSONSerialization.jsonObject(with: data) as? [Any],
              decoded.count > 1, let suggestions = decoded[1] as? [String] else {
            throw URLError(.cannotParseResponse)
        }
        var seen: Set<String> = [query]
        return Array(suggestions.lazy.filter { !$0.isEmpty && seen.insert($0).inserted }.prefix(20))
    }
}
