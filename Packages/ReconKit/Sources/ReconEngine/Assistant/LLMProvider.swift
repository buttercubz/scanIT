import Foundation

/// JSON genérico: esquemas de herramientas, argumentos y el historial nativo de cada proveedor (que se reenvía intacto).
public enum JSONValue: Codable, Sendable, Equatable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case null
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let d = try? c.decode(Double.self) { self = .number(d) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let s): try c.encode(s)
        case .number(let d):
            if d.rounded() == d, abs(d) < 1e15 { try c.encode(Int64(d)) } else { try c.encode(d) }
        case .bool(let b): try c.encode(b)
        case .null: try c.encodeNil()
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    public subscript(key: String) -> JSONValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }

    public var string: String? { if case .string(let s) = self { s } else { nil } }
    public var double: Double? { if case .number(let d) = self { d } else { nil } }
    /// `nil` si no es un número finito representable (un modelo puede devolver 1e23: `Int(1e23)` detendría la app).
    public var int: Int? {
        guard let d = double, d.isFinite, abs(d) < 9e15 else { return nil }
        return Int(d)
    }
    public var bool: Bool? { if case .bool(let b) = self { b } else { nil } }
    public var array: [JSONValue]? { if case .array(let a) = self { a } else { nil } }
    public var object: [String: JSONValue]? { if case .object(let o) = self { o } else { nil } }

    public func data() throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try e.encode(self)
    }

    public static func parse(_ data: Data) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: data) }

    public static func from<T: Encodable>(_ value: T) throws -> JSONValue {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return try parse(e.encode(value))
    }
}

extension JSONValue: ExpressibleByStringLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByFloatLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(integerLiteral value: Int) { self = .number(Double(value)) }
    public init(floatLiteral value: Double) { self = .number(value) }
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, b in b }))
    }
}

public enum ProviderID: String, Codable, Sendable, CaseIterable {
    case claude, openai, gemini

    public var displayName: String {
        switch self {
        case .claude: "Claude (Anthropic)"
        case .openai: "OpenAI"
        case .gemini: "Gemini (Google)"
        }
    }

    /// Modelo por defecto si el usuario no elige otro. OpenAI y Gemini cambian de nombres a menudo: se eligen de la lista en vivo.
    public var defaultModel: String? {
        switch self {
        case .claude: "claude-opus-5-5"
        case .openai, .gemini: nil
        }
    }
}

public enum ContentPart: Sendable, Equatable {
    case text(String)
    /// PNG o JPEG ya reducidos (≤ 1568 px de lado largo).
    case image(Data, mediaType: String)
}

public struct ToolSpec: Sendable, Equatable {
    public var name: String
    public var description: String
    /// Esquema JSON estricto: `additionalProperties: false` y todos los campos en `required`.
    public var inputSchema: JSONValue

    public init(name: String, description: String, inputSchema: JSONValue) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
    }
}

public struct ToolCall: Sendable, Equatable {
    public var id: String
    public var name: String
    public var argumentsJSON: Data

    public init(id: String, name: String, argumentsJSON: Data) {
        self.id = id
        self.name = name
        self.argumentsJSON = argumentsJSON
    }

    public var arguments: JSONValue { (try? JSONValue.parse(argumentsJSON)) ?? .object([:]) }
}

public struct ToolOutput: Sendable, Equatable {
    public var callID: String
    /// Gemini identifica la respuesta por nombre de función.
    public var name: String
    public var parts: [ContentPart]
    public var isError: Bool

    public init(callID: String, name: String, parts: [ContentPart], isError: Bool = false) {
        self.callID = callID
        self.name = name
        self.parts = parts
        self.isError = isError
    }
}

public enum StopReason: Sendable, Equatable {
    case endTurn
    case toolUse
    case maxTokens
    /// Rechazo de seguridad del proveedor (con su explicación, si la da).
    case refusal(String?)
    case other(String)
}

public struct TokenUsage: Sendable, Codable, Equatable {
    /// Tokens de entrada TOTALES, incluidos los leídos de la caché y los escritos en ella (así se comparan igual los
    /// tres proveedores; Claude informa los tres por separado y aquí se suman).
    public var input: Int
    public var output: Int
    public var cacheRead: Int
    /// Tokens escritos en la caché de prompts (solo Claude los cobra aparte, a 1,25× la entrada).
    public var cacheWrite: Int

    public init(input: Int = 0, output: Int = 0, cacheRead: Int = 0, cacheWrite: Int = 0) {
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite
    }

    private enum CodingKeys: String, CodingKey { case input, output, cacheRead, cacheWrite }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        input = try c.decodeIfPresent(Int.self, forKey: .input) ?? 0
        output = try c.decodeIfPresent(Int.self, forKey: .output) ?? 0
        cacheRead = try c.decodeIfPresent(Int.self, forKey: .cacheRead) ?? 0
        cacheWrite = try c.decodeIfPresent(Int.self, forKey: .cacheWrite) ?? 0
    }

    public static func + (a: TokenUsage, b: TokenUsage) -> TokenUsage {
        TokenUsage(input: a.input + b.input, output: a.output + b.output, cacheRead: a.cacheRead + b.cacheRead,
                   cacheWrite: a.cacheWrite + b.cacheWrite)
    }
}

public struct ProviderTurnResult: Sendable {
    public var text: String
    public var toolCalls: [ToolCall]
    public var stop: StopReason
    public var usage: TokenUsage
    /// Modelo que respondió (con Claude puede ser el de respaldo tras un rechazo).
    public var servedModel: String?
    /// Resumen del razonamiento del modelo en este turno (lo que el proveedor deja ver), para mostrarlo al usuario.
    public var thinking: [String] = []
}

/// Un proveedor mantiene la conversación en su formato NATIVO y solo añade al final: los tres exigen reenviar intactos
/// el pensamiento/razonamiento/firmas del modelo. La vista normalizada (`ProviderTurnResult`) es solo para la app.
public protocol LLMProvider: AnyObject, Sendable {
    var id: ProviderID { get }
    var model: String { get }
    func start(system: String, tools: [ToolSpec], user: [ContentPart]) async throws -> ProviderTurnResult
    func continueWith(toolOutputs: [ToolOutput], extraUser: [ContentPart]) async throws -> ProviderTurnResult
    func sendUser(_ parts: [ContentPart]) async throws -> ProviderTurnResult
    /// Añade resultados de herramientas al historial SIN enviar nada. Sirve para cerrar llamadas que quedaron sin
    /// respuesta (límite de rondas, respuesta cortada): los tres proveedores rechazan un historial con una llamada
    /// a herramienta sin su resultado, y la conversación quedaría inservible.
    func closeToolCalls(_ outputs: [ToolOutput]) async
}

public enum ProviderError: Error, LocalizedError, Equatable {
    case http(status: Int, body: String)
    case decoding(String)
    case missingKey(ProviderID)
    case notStarted
    case busy

    public var errorDescription: String? {
        switch self {
        case .busy: return "El asistente todavía está respondiendo: espera a que termine."
        case .http(let status, let body):
            let hint = status == 401 || status == 403 ? " (revisa la clave en Ajustes)" : status == 429 ? " (límite de uso: espera y reintenta)" : ""
            return "El proveedor respondió \(status)\(hint): \(body.prefix(400))"
        case .decoding(let m): return "Respuesta inesperada del proveedor: \(m)"
        case .missingKey(let p):
            let env = ["claude": "ANTHROPIC_API_KEY", "openai": "OPENAI_API_KEY", "gemini": "GEMINI_API_KEY"][p.rawValue] ?? ""
            return "Falta la clave de \(p.displayName): añádela en la pestaña Asistente de ReconStudio (Llavero) o en la variable \(env)."
        case .notStarted: return "La conversación no se ha iniciado."
        }
    }
}

// MARK: - Transporte

public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
    /// Esperas antes de cada reintento ante un error pasajero (vacío = sin reintentos).
    var retryDelays: [TimeInterval] { get }
}

extension HTTPTransport {
    public var retryDelays: [TimeInterval] { [2, 6] }
}

public struct URLSessionTransport: HTTPTransport {
    public init() {}

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ProviderError.decoding("respuesta no HTTP") }
        return (data, http)
    }
}

enum HTTP {
    /// Códigos que merece la pena reintentar: límite de ritmo, sobrecarga y fallos del servidor.
    static let transientStatus: Set<Int> = [429, 500, 502, 503, 504, 529]

    static func postJSON(_ url: URL, headers: [String: String], body: JSONValue, transport: any HTTPTransport) async throws -> JSONValue {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 600 // respuestas largas con imágenes y pensamiento
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        request.httpBody = try body.data()
        return try await decode(send(request, transport: transport))
    }

    static func getJSON(_ url: URL, headers: [String: String], transport: any HTTPTransport) async throws -> JSONValue {
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        return try await decode(send(request, transport: transport))
    }

    /// Envía con reintentos ante errores pasajeros. Reintentar es seguro: la petición lleva el historial entero y la
    /// respuesta solo se añade a él cuando llega un 2xx, así que no rompe el "solo añadir".
    private static func send(_ request: URLRequest, transport: any HTTPTransport) async throws -> (Data, HTTPURLResponse) {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            let delays = transport.retryDelays
            do {
                let result = try await transport.send(request)
                guard transientStatus.contains(result.1.statusCode), attempt < delays.count else { return result }
                // El servidor puede decir cuánto esperar (acotado para no colgar la interfaz).
                let asked = result.1.value(forHTTPHeaderField: "retry-after").flatMap(Double.init)
                try await Task.sleep(for: .seconds(min(asked ?? delays[attempt], 30)))
            } catch let error as URLError where [.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost]
                .contains(error.code) && attempt < delays.count {
                try await Task.sleep(for: .seconds(delays[attempt]))
            }
            attempt += 1
        }
    }

    private static func decode(_ result: (Data, HTTPURLResponse)) throws -> JSONValue {
        let (data, response) = result
        guard (200..<300).contains(response.statusCode) else {
            throw ProviderError.http(status: response.statusCode, body: String(decoding: data, as: UTF8.self))
        }
        do { return try JSONValue.parse(data) } catch { throw ProviderError.decoding(error.localizedDescription) }
    }
}
