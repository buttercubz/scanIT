import Foundation

// MARK: - Claude (Messages API)

/// Claude por HTTP (no hay SDK oficial para Swift). Pensamiento adaptativo, `effort` explícito, herramientas estrictas
/// con `tool_choice: auto` (en Opus 5.5 el uso forzado da 400) y respaldo del servidor ante rechazos (`fallbacks: "default"`).
public actor ClaudeProvider: LLMProvider {
    public nonisolated let id = ProviderID.claude
    public nonisolated let model: String
    let apiKey: String
    let effort: String
    let maxTokens: Int
    let transport: any HTTPTransport
    let baseURL: URL
    private var system = ""
    private var tools: [JSONValue] = []
    private var messages: [JSONValue] = []

    public init(apiKey: String, model: String = "claude-opus-5-5", effort: String = "high", maxTokens: Int = 16000,
                transport: any HTTPTransport = URLSessionTransport(), baseURL: URL = URL(string: "https://api.anthropic.com")!) {
        self.apiKey = apiKey
        self.model = model
        self.effort = effort
        self.maxTokens = maxTokens
        self.transport = transport
        self.baseURL = baseURL
    }

    static func headers(_ key: String, beta: Bool) -> [String: String] {
        var h = ["x-api-key": key, "anthropic-version": "2026-10-21"]
        if beta { h["anthropic-beta"] = "server-side-fallback-2026-07-01" }
        return h
    }

    public static func listModels(apiKey: String, transport: any HTTPTransport = URLSessionTransport()) async throws -> [String] {
        let json = try await HTTP.getJSON(URL(string: "https://api.anthropic.com/v1/models?limit=100")!,
                                          headers: headers(apiKey, beta: false), transport: transport)
        return json["data"]?.array?.compactMap { $0["id"]?.string } ?? []
    }

    /// Historial nativo enviado (para tests y depuración).
    public var transcript: [JSONValue] { messages }

    public func start(system: String, tools: [ToolSpec], user: [ContentPart]) async throws -> ProviderTurnResult {
        self.system = system
        self.tools = tools.map { ["name": .string($0.name), "description": .string($0.description), "input_schema": $0.inputSchema, "strict": true] }
        messages = [["role": "user", "content": .array(user.map(Self.block))]]
        return try await send()
    }

    public func continueWith(toolOutputs: [ToolOutput], extraUser: [ContentPart]) async throws -> ProviderTurnResult {
        guard !messages.isEmpty else { throw ProviderError.notStarted }
        append(toolOutputs: toolOutputs, extraUser: extraUser)
        return try await send()
    }

    public func closeToolCalls(_ outputs: [ToolOutput]) {
        guard !messages.isEmpty, !outputs.isEmpty else { return }
        append(toolOutputs: outputs, extraUser: [])
    }

    private func append(toolOutputs: [ToolOutput], extraUser: [ContentPart]) {
        var content: [JSONValue] = toolOutputs.map { out in
            ["type": "tool_result", "tool_use_id": .string(out.callID), "content": .array(out.parts.map(Self.block)), "is_error": .bool(out.isError)]
        }
        content += extraUser.map(Self.block)
        messages.append(["role": "user", "content": .array(content)])
    }

    public func sendUser(_ parts: [ContentPart]) async throws -> ProviderTurnResult {
        guard !messages.isEmpty else { throw ProviderError.notStarted }
        messages.append(["role": "user", "content": .array(parts.map(Self.block))])
        return try await send()
    }

    static func block(_ part: ContentPart) -> JSONValue {
        switch part {
        case .text(let t): ["type": "text", "text": .string(t)]
        case .image(let data, let mediaType):
            ["type": "image", "source": ["type": "base64", "media_type": .string(mediaType), "data": .string(data.base64EncodedString())]]
        }
    }

    private func send() async throws -> ProviderTurnResult {
        var body: [String: JSONValue] = [
            "model": .string(model),
            "max_tokens": .number(Double(maxTokens)),
            "system": .string(system),
            "messages": .array(messages),
            // «summarized»: el pensamiento llega resumido y se le enseña al usuario (Opus 5.5 lo omite si no se pide).
            "thinking": ["type": "adaptive", "display": "summarized"],
            "output_config": ["effort": .string(effort)],
            "fallbacks": "default",
            // Caché automática: el punto de corte avanza solo con la conversación. El informe (~25 000 tokens) y las
            // imágenes del primer mensaje se releen de caché en cada ronda en vez de pagarse enteros otra vez.
            "cache_control": ["type": "ephemeral"],
        ]
        if !tools.isEmpty {
            body["tools"] = .array(tools)
            body["tool_choice"] = ["type": "auto"]
        }
        let json = try await HTTP.postJSON(baseURL.appending(path: "v1/messages"), headers: Self.headers(apiKey, beta: true),
                                           body: .object(body), transport: transport)
        guard let content = json["content"]?.array else { throw ProviderError.decoding("sin content") }
        // Se reenvía tal cual (bloques de pensamiento y `fallback` incluidos). Un rechazo sin salida no se añade.
        if !content.isEmpty { messages.append(["role": "assistant", "content": .array(content)]) }

        var text = "", calls: [ToolCall] = [], thinking: [String] = []
        for block in content {
            switch block["type"]?.string {
            case "thinking": if let t = block["thinking"]?.string, !t.isEmpty { thinking.append(t) }
            case "text": text += block["text"]?.string ?? ""
            case "tool_use":
                let input = block["input"] ?? .object([:])
                calls.append(ToolCall(id: block["id"]?.string ?? UUID().uuidString, name: block["name"]?.string ?? "",
                                      argumentsJSON: (try? input.data()) ?? Data("{}".utf8)))
            default: break
            }
        }
        let stop: StopReason = switch json["stop_reason"]?.string {
        case "end_turn", "stop_sequence": .endTurn
        case "tool_use": .toolUse
        case "max_tokens": .maxTokens
        case "refusal": .refusal(json["stop_details"]?["explanation"]?.string)
        case let other: .other(other ?? "desconocido")
        }
        // En Claude `input_tokens` son solo los tokens posteriores al último punto de caché:
        // total = input_tokens + cache_read_input_tokens + cache_creation_input_tokens.
        let u = json["usage"]
        let read = u?["cache_read_input_tokens"]?.int ?? 0, written = u?["cache_creation_input_tokens"]?.int ?? 0
        return ProviderTurnResult(text: text, toolCalls: calls, stop: stop,
                                  usage: TokenUsage(input: (u?["input_tokens"]?.int ?? 0) + read + written,
                                                    output: u?["output_tokens"]?.int ?? 0, cacheRead: read, cacheWrite: written),
                                  servedModel: json["model"]?.string, thinking: thinking)
    }
}

// MARK: - OpenAI (Responses API)

/// OpenAI Responses API: la salida (`output`, con los ítems de razonamiento) se añade tal cual a `input` en cada turno.
public actor OpenAIProvider: LLMProvider {
    public nonisolated let id = ProviderID.openai
    public nonisolated let model: String
    let apiKey: String
    let maxTokens: Int
    let transport: any HTTPTransport
    let baseURL: URL
    private var instructions = ""
    private var tools: [JSONValue] = []
    private var input: [JSONValue] = []
    /// Pedir el resumen del razonamiento; si el modelo no razona (o la cuenta no puede verlo) se deja de pedir.
    private var reasoningSummaries = true

    public init(apiKey: String, model: String, maxTokens: Int = 16000, transport: any HTTPTransport = URLSessionTransport(),
                baseURL: URL = URL(string: "https://api.openai.com")!) {
        self.apiKey = apiKey
        self.model = model
        self.maxTokens = maxTokens
        self.transport = transport
        self.baseURL = baseURL
    }

    public static func listModels(apiKey: String, transport: any HTTPTransport = URLSessionTransport()) async throws -> [String] {
        let json = try await HTTP.getJSON(URL(string: "https://api.openai.com/v1/models")!,
                                          headers: ["Authorization": "Bearer \(apiKey)"], transport: transport)
        return (json["data"]?.array?.compactMap { $0["id"]?.string } ?? []).sorted()
    }

    public var transcript: [JSONValue] { input }

    public func start(system: String, tools: [ToolSpec], user: [ContentPart]) async throws -> ProviderTurnResult {
        instructions = system
        self.tools = tools.map {
            ["type": "function", "name": .string($0.name), "description": .string($0.description), "parameters": $0.inputSchema, "strict": true]
        }
        input = [Self.userMessage(user)]
        return try await send()
    }

    public func continueWith(toolOutputs: [ToolOutput], extraUser: [ContentPart]) async throws -> ProviderTurnResult {
        guard !input.isEmpty else { throw ProviderError.notStarted }
        append(toolOutputs)
        if !extraUser.isEmpty { input.append(Self.userMessage(extraUser)) }
        return try await send()
    }

    public func closeToolCalls(_ outputs: [ToolOutput]) {
        guard !input.isEmpty else { return }
        append(outputs)
    }

    private func append(_ toolOutputs: [ToolOutput]) {
        for out in toolOutputs {
            let hasImages = out.parts.contains { if case .image = $0 { true } else { false } }
            let output: JSONValue = hasImages ? .array(out.parts.map(Self.inputPart))
                : .string(out.parts.compactMap { if case .text(let t) = $0 { t } else { nil } }.joined(separator: "\n"))
            input.append(["type": "function_call_output", "call_id": .string(out.callID), "output": output])
        }
    }

    public func sendUser(_ parts: [ContentPart]) async throws -> ProviderTurnResult {
        guard !input.isEmpty else { throw ProviderError.notStarted }
        input.append(Self.userMessage(parts))
        return try await send()
    }

    static func userMessage(_ parts: [ContentPart]) -> JSONValue {
        ["role": "user", "content": .array(parts.map(inputPart))]
    }

    static func inputPart(_ part: ContentPart) -> JSONValue {
        switch part {
        case .text(let t): ["type": "input_text", "text": .string(t)]
        case .image(let data, let mediaType):
            ["type": "input_image", "image_url": .string("data:\(mediaType);base64,\(data.base64EncodedString())")]
        }
    }

    private func send() async throws -> ProviderTurnResult {
        var body: [String: JSONValue] = [
            "model": .string(model),
            "instructions": .string(instructions),
            "input": .array(input),
            "max_output_tokens": .number(Double(maxTokens)),
        ]
        if !tools.isEmpty { body["tools"] = .array(tools) }
        if reasoningSummaries { body["reasoning"] = ["summary": "auto"] }
        let json: JSONValue
        do {
            json = try await HTTP.postJSON(baseURL.appending(path: "v1/responses"), headers: ["Authorization": "Bearer \(apiKey)"],
                                           body: .object(body), transport: transport)
        } catch ProviderError.http(let status, let message) where status == 400 && reasoningSummaries
                    && (message.contains("reasoning") || message.contains("summary")) {
            reasoningSummaries = false
            body["reasoning"] = nil
            json = try await HTTP.postJSON(baseURL.appending(path: "v1/responses"), headers: ["Authorization": "Bearer \(apiKey)"],
                                           body: .object(body), transport: transport)
        }
        guard let output = json["output"]?.array else { throw ProviderError.decoding("sin output") }
        input += output

        var text = "", calls: [ToolCall] = [], refusal: String?, thinking: [String] = []
        for item in output {
            switch item["type"]?.string {
            case "reasoning":
                for part in item["summary"]?.array ?? [] {
                    if let t = part["text"]?.string, !t.isEmpty { thinking.append(t) }
                }
            case "message":
                for part in item["content"]?.array ?? [] {
                    if part["type"]?.string == "output_text" { text += part["text"]?.string ?? "" }
                    if part["type"]?.string == "refusal" { refusal = part["refusal"]?.string ?? "" }
                }
            case "function_call":
                calls.append(ToolCall(id: item["call_id"]?.string ?? UUID().uuidString, name: item["name"]?.string ?? "",
                                      argumentsJSON: Data((item["arguments"]?.string ?? "{}").utf8)))
            default: break
            }
        }
        let stop: StopReason
        if let refusal { stop = .refusal(refusal) }
        else if json["status"]?.string == "incomplete" {
            let reason = json["incomplete_details"]?["reason"]?.string
            stop = reason == "max_output_tokens" ? .maxTokens : reason == "content_filter" ? .refusal("content_filter") : .other(reason ?? "incomplete")
        } else { stop = calls.isEmpty ? .endTurn : .toolUse }
        let u = json["usage"]
        return ProviderTurnResult(text: text, toolCalls: calls, stop: stop,
                                  usage: TokenUsage(input: u?["input_tokens"]?.int ?? 0, output: u?["output_tokens"]?.int ?? 0,
                                                    cacheRead: u?["input_tokens_details"]?["cached_tokens"]?.int ?? 0),
                                  servedModel: json["model"]?.string, thinking: thinking)
    }
}

// MARK: - Gemini (generateContent)

/// Gemini `models.generateContent`: el `content` del modelo (con sus `thoughtSignature`) se reenvía sin cambios;
/// las imágenes de las herramientas viajan dentro de `functionResponse.parts`.
public actor GeminiProvider: LLMProvider {
    public nonisolated let id = ProviderID.gemini
    public nonisolated let model: String
    let apiKey: String
    let maxTokens: Int
    let transport: any HTTPTransport
    let baseURL: URL
    private var system = ""
    private var tools: [JSONValue] = []
    private var contents: [JSONValue] = []
    /// Pedir los pensamientos resumidos; si el modelo no piensa, se deja de pedir.
    private var includeThoughts = true
    /// Ids sintéticos para llamadas sin `id` → si el original no tenía id, no se envía.
    private var syntheticIDs = Set<String>()

    public init(apiKey: String, model: String, maxTokens: Int = 16000, transport: any HTTPTransport = URLSessionTransport(),
                baseURL: URL = URL(string: "https://generativelanguage.googleapis.com")!) {
        self.apiKey = apiKey
        self.model = model
        self.maxTokens = maxTokens
        self.transport = transport
        self.baseURL = baseURL
    }

    public static func listModels(apiKey: String, transport: any HTTPTransport = URLSessionTransport()) async throws -> [String] {
        let json = try await HTTP.getJSON(URL(string: "https://generativelanguage.googleapis.com/v1beta/models?pageSize=200")!,
                                          headers: ["x-goog-api-key": apiKey], transport: transport)
        return (json["models"]?.array ?? [])
            .filter { $0["supportedGenerationMethods"]?.array?.contains(.string("generateContent")) ?? true }
            .compactMap { $0["name"]?.string?.replacingOccurrences(of: "models/", with: "") }
            .sorted()
    }

    public var transcript: [JSONValue] { contents }

    public func start(system: String, tools: [ToolSpec], user: [ContentPart]) async throws -> ProviderTurnResult {
        self.system = system
        self.tools = tools.isEmpty ? [] : [["functionDeclarations": .array(tools.map {
            ["name": .string($0.name), "description": .string($0.description), "parametersJsonSchema": $0.inputSchema]
        })]]
        contents = [["role": "user", "parts": .array(user.map(Self.part))]]
        syntheticIDs = []
        return try await send()
    }

    public func continueWith(toolOutputs: [ToolOutput], extraUser: [ContentPart]) async throws -> ProviderTurnResult {
        guard !contents.isEmpty else { throw ProviderError.notStarted }
        append(toolOutputs: toolOutputs, extraUser: extraUser)
        return try await send()
    }

    public func closeToolCalls(_ outputs: [ToolOutput]) {
        guard !contents.isEmpty, !outputs.isEmpty else { return }
        append(toolOutputs: outputs, extraUser: [])
    }

    private func append(toolOutputs: [ToolOutput], extraUser: [ContentPart]) {
        var parts: [JSONValue] = toolOutputs.map { out in
            let text = out.parts.compactMap { if case .text(let t) = $0 { t } else { nil } }.joined(separator: "\n")
            var fr: [String: JSONValue] = [
                "name": .string(out.name),
                "response": out.isError ? ["error": .string(text)] : ["result": .string(text)],
            ]
            if !syntheticIDs.contains(out.callID) { fr["id"] = .string(out.callID) }
            let images = out.parts.filter { if case .image = $0 { true } else { false } }
            if !images.isEmpty { fr["parts"] = .array(images.map(Self.part)) }
            return ["functionResponse": .object(fr)]
        }
        parts += extraUser.map(Self.part)
        contents.append(["role": "user", "parts": .array(parts)])
    }

    public func sendUser(_ parts: [ContentPart]) async throws -> ProviderTurnResult {
        guard !contents.isEmpty else { throw ProviderError.notStarted }
        contents.append(["role": "user", "parts": .array(parts.map(Self.part))])
        return try await send()
    }

    static func part(_ p: ContentPart) -> JSONValue {
        switch p {
        case .text(let t): ["text": .string(t)]
        case .image(let data, let mediaType): ["inlineData": ["mimeType": .string(mediaType), "data": .string(data.base64EncodedString())]]
        }
    }

    private func send() async throws -> ProviderTurnResult {
        var body: [String: JSONValue] = [
            "contents": .array(contents),
            "systemInstruction": ["parts": [["text": .string(system)]]],
            "generationConfig": includeThoughts
                ? ["maxOutputTokens": .number(Double(maxTokens)), "thinkingConfig": ["includeThoughts": true]]
                : ["maxOutputTokens": .number(Double(maxTokens))],
        ]
        if !tools.isEmpty { body["tools"] = .array(tools) }
        let url = baseURL.appending(path: "v1beta/models/\(model):generateContent")
        let json: JSONValue
        do {
            json = try await HTTP.postJSON(url, headers: ["x-goog-api-key": apiKey], body: .object(body), transport: transport)
        } catch ProviderError.http(let status, let message) where status == 400 && includeThoughts && message.lowercased().contains("think") {
            includeThoughts = false
            body["generationConfig"] = ["maxOutputTokens": .number(Double(maxTokens))]
            json = try await HTTP.postJSON(url, headers: ["x-goog-api-key": apiKey], body: .object(body), transport: transport)
        }
        let u = json["usageMetadata"]
        let usage = TokenUsage(input: u?["promptTokenCount"]?.int ?? 0,
                               output: (u?["candidatesTokenCount"]?.int ?? 0) + (u?["thoughtsTokenCount"]?.int ?? 0),
                               cacheRead: u?["cachedContentTokenCount"]?.int ?? 0)
        if let block = json["promptFeedback"]?["blockReason"]?.string {
            return ProviderTurnResult(text: "", toolCalls: [], stop: .refusal(block), usage: usage, servedModel: model)
        }
        guard let candidate = json["candidates"]?.array?.first else { throw ProviderError.decoding("sin candidates") }
        let content = candidate["content"] ?? ["role": "model", "parts": []]
        if !(content["parts"]?.array ?? []).isEmpty { contents.append(content) }

        var text = "", calls: [ToolCall] = [], thinking: [String] = []
        for part in content["parts"]?.array ?? [] {
            if part["thought"]?.bool == true {
                if let t = part["text"]?.string, !t.isEmpty { thinking.append(t) }
                continue
            }
            if let t = part["text"]?.string { text += t }
            if let fc = part["functionCall"] {
                var callID = fc["id"]?.string
                if callID == nil {
                    callID = "gemini-\(UUID().uuidString.prefix(8))"
                    syntheticIDs.insert(callID!)
                }
                calls.append(ToolCall(id: callID!, name: fc["name"]?.string ?? "",
                                      argumentsJSON: (try? (fc["args"] ?? .object([:])).data()) ?? Data("{}".utf8)))
            }
        }
        let finish = candidate["finishReason"]?.string ?? "STOP"
        let stop: StopReason = switch finish {
        case "STOP": calls.isEmpty ? .endTurn : .toolUse
        case "MAX_TOKENS": .maxTokens
        case "SAFETY", "PROHIBITED_CONTENT", "BLOCKLIST", "SPII", "RECITATION", "IMAGE_SAFETY": .refusal(finish)
        default: calls.isEmpty ? .other(finish) : .toolUse
        }
        return ProviderTurnResult(text: text, toolCalls: calls, stop: stop, usage: usage, servedModel: json["modelVersion"]?.string ?? model,
                                  thinking: thinking)
    }
}
