import Foundation

enum AnthropicError: LocalizedError {
    case noKey
    case http(Int, String)
    case api(String)

    var errorDescription: String? {
        switch self {
        case .noKey: return L.t("先在设置里填 Anthropic API Key。", "Add your Anthropic API key in Settings first.")
        case let .http(code, body):
            if code == 401 { return L.t("API Key 无效（401）。", "The API key was rejected (401).") }
            if code == 429 { return L.t("请求太频繁或额度用完了（429）。", "Rate limited or out of credit (429).") }
            return "HTTP \(code): \(body.prefix(400))"
        case let .api(message): return message
        }
    }
}

/// Minimal Anthropic Messages API client: model list and streaming messages.
struct AnthropicClient {
    static let keyAccount = "anthropic-api-key"
    static let baseURLKey = "anthropicBaseURL"

    let apiKey: String
    /// Defaults to api.anthropic.com; can point at a compatible proxy.
    let baseURL: URL

    init?() {
        guard let key = Keychain.string(for: Self.keyAccount) else { return nil }
        apiKey = key
        baseURL = Self.normalize(UserDefaults.standard.string(forKey: Self.baseURLKey))
    }

    /// Accepts "https://host", "https://host/", "https://host/v1" or "host"; returns the root
    /// that "v1/…" paths are appended to. Defaults to api.anthropic.com.
    static func normalize(_ text: String?) -> URL {
        var value = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { return URL(string: "https://api.anthropic.com")! }
        if !value.contains("://") { value = "https://" + value }
        while value.hasSuffix("/") { value.removeLast() }
        if value.hasSuffix("/v1") { value.removeLast(3) }
        return URL(string: value) ?? URL(string: "https://api.anthropic.com")!
    }

    /// `path` may carry a query ("v1/models?limit=100"); appendingPathComponent would escape the "?".
    static func endpoint(_ base: URL, _ path: String) -> URL {
        URL(string: base.absoluteString + "/" + path) ?? base
    }

    private func request(_ path: String, method: String = "GET", body: Data? = nil) -> URLRequest {
        var request = URLRequest(url: Self.endpoint(baseURL, path))
        request.httpMethod = method
        request.httpBody = body
        request.timeoutInterval = 300
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        // Gateways often want OpenAI-style auth; Anthropic itself would treat it as an OAuth token.
        if !isOfficial { request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        return request
    }

    var isOfficial: Bool { baseURL.host == "api.anthropic.com" }

    struct Model: Decodable, Hashable, Identifiable {
        var id: String
        var display_name: String?
        var name: String { display_name ?? id }
    }

    /// Asks the endpoint which models it has: /v1/models (Anthropic or OpenAI
    /// shape), then /v1beta/models (Gemini shape) for gateways that only serve that.
    func models() async throws -> [Model] {
        var lastError: Error = AnthropicError.api("no models")
        for path in ["v1/models?limit=1000", "v1beta/models?pageSize=1000"] {
            var request = request(path)
            request.timeoutInterval = 20
            if path.hasPrefix("v1beta") { request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key") }
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                try Self.check(response, data)
                let models = ModelListParser.parse(data)
                if !models.isEmpty { return models }
                lastError = AnthropicError.api(L.t("接口返回的模型列表是空的", "The endpoint returned no models"))
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    /// Streams one assistant turn. `onText` gets text as it arrives.
    /// `temperature` is left out of the request when nil, so the endpoint's default applies.
    func stream(model: String, system: String, messages: [JSONValue], tools: [JSONValue],
                maxTokens: Int = 8192, temperature: Double? = nil,
                onText: @escaping @MainActor (String) -> Void) async throws -> AssistantTurn
    {
        if ChatProtocol.current.resolved(for: model) == .openai {
            return try await streamOpenAI(model: model, system: system, messages: messages, tools: tools,
                                          temperature: temperature, onText: onText)
        }
        var body: [String: JSONValue] = [
            "model": .string(model),
            "max_tokens": .int(maxTokens),
            "system": .string(system),
            "messages": .array(messages),
            "stream": .bool(true),
        ]
        if !tools.isEmpty { body["tools"] = .array(tools) }
        if let temperature { body["temperature"] = .number((temperature * 100).rounded() / 100) }
        let request = request("v1/messages", method: "POST", body: try JSONValue.object(body).encoded())

        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            var text = ""
            for try await line in bytes.lines { text += line; if text.count > 4000 { break } }
            throw AnthropicError.http(http.statusCode, Self.errorMessage(text))
        }
        var parser = SSEParser()
        var message = MessageStream()
        // bytes.lines drops empty lines, which separate SSE events; rebuild them.
        for try await line in bytes.lines {
            try Task.checkCancellation()
            for payload in parser.feed(line + "\n" + (line.isEmpty ? "" : "\n")) {
                if case let .text(_, delta) = message.handle(payload) {
                    await onText(delta)
                }
            }
        }
        if let error = message.error { throw AnthropicError.api(error) }
        return AssistantTurn(content: message.content, stopReason: message.stopReason,
                             inputTokens: message.inputTokens, outputTokens: message.outputTokens)
    }

    /// One turn through /v1/chat/completions, for GPT, Gemini, DeepSeek and the like.
    private func streamOpenAI(model: String, system: String, messages: [JSONValue], tools: [JSONValue],
                              temperature: Double?, onText: @escaping @MainActor (String) -> Void) async throws -> AssistantTurn
    {
        var body: [String: JSONValue] = [
            "model": .string(model),
            "messages": .array(OpenAIAdapter.messages(system: system, history: messages)),
            "stream": .bool(true),
        ]
        if !tools.isEmpty { body["tools"] = .array(OpenAIAdapter.tools(tools)) }
        if let temperature { body["temperature"] = .number((temperature * 100).rounded() / 100) }
        var request = request("v1/chat/completions", method: "POST", body: try JSONValue.object(body).encoded())
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            var text = ""
            for try await line in bytes.lines { text += line; if text.count > 4000 { break } }
            throw AnthropicError.http(http.statusCode, Self.errorMessage(text))
        }
        var parser = SSEParser()
        var stream = ChatCompletionStream()
        loop: for try await line in bytes.lines {
            try Task.checkCancellation()
            for payload in parser.feed(line + "\n" + (line.isEmpty ? "" : "\n")) {
                switch stream.handle(payload) {
                case let .text(delta)?: await onText(delta)
                case .finished?: break loop
                case nil: break
                }
            }
        }
        if let error = stream.error { throw AnthropicError.api(error) }
        return stream.turn
    }

    private static func check(_ response: URLResponse, _ data: Data) throws {
        guard let http = response as? HTTPURLResponse, http.statusCode != 200 else { return }
        throw AnthropicError.http(http.statusCode, errorMessage(String(decoding: data, as: UTF8.self)))
    }

    private static func errorMessage(_ body: String) -> String {
        (try? JSONValue.decode(Data(body.utf8)))?["error"]?["message"]?.stringValue ?? body
    }
}
