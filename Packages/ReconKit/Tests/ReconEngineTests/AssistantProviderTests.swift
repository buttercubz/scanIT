import Foundation
import Testing
@testable import ReconEngine

/// Transporte simulado: guarda cada petición y devuelve respuestas grabadas en orden.
final class MockTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var responses: [(Int, String)]
    private(set) var requests: [URLRequest] = []

    /// Sin esperas entre reintentos en los tests.
    var retryDelays: [TimeInterval] = []

    init(_ responses: [(Int, String)]) { self.responses = responses }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (status, body) = lock.withLock { () -> (Int, String) in
            requests.append(request)
            return responses.isEmpty ? (500, "{}") : responses.removeFirst()
        }
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }

    func body(_ i: Int) throws -> JSONValue { try JSONValue.parse(lock.withLock { requests[i].httpBody! }) }
    func header(_ i: Int, _ name: String) -> String? { lock.withLock { requests[i].value(forHTTPHeaderField: name) } }
    func url(_ i: Int) -> String { lock.withLock { requests[i].url!.absoluteString } }
}

let png = Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3])
let tool = ToolSpec(name: "render_view", description: "Renderiza una vista", inputSchema: [
    "type": "object", "additionalProperties": false, "required": ["view"],
    "properties": ["view": ["type": "string", "enum": ["top", "iso"]]],
])

@Suite("Adaptadores de proveedores (sin red)")
struct AssistantProviderTests {
    @Test func claudeEncodesToolsImagesAndReplaysThinkingVerbatim() async throws {
        let t = MockTransport([
            (200, #"{"id":"msg_1","model":"claude-opus-5-5","content":[{"type":"thinking","thinking":"","signature":"sig-123"},{"type":"tool_use","id":"toolu_1","name":"render_view","input":{"view":"top"}}],"stop_reason":"tool_use","stop_details":null,"usage":{"input_tokens":900,"output_tokens":40,"cache_read_input_tokens":0}}"#),
            (200, #"{"id":"msg_2","model":"claude-opus-5-5","content":[{"type":"text","text":"Falta la base."}],"stop_reason":"end_turn","stop_details":null,"usage":{"input_tokens":1500,"output_tokens":20}}"#),
        ])
        let p = ClaudeProvider(apiKey: "k-test", transport: t)
        let r1 = try await p.start(system: "sys", tools: [tool], user: [.text("hola"), .image(png, mediaType: "image/png")])
        #expect(r1.stop == .toolUse)
        #expect(r1.toolCalls.first?.id == "toolu_1" && r1.toolCalls.first?.arguments["view"]?.string == "top")
        #expect(t.header(0, "anthropic-version") == "2026-10-21")
        #expect(t.header(0, "anthropic-beta") == "server-side-fallback-2026-07-01")
        let b1 = try t.body(0)
        #expect(b1["model"]?.string == "claude-opus-5-5")
        #expect(b1["thinking"]?["type"]?.string == "adaptive")
        #expect(b1["output_config"]?["effort"]?.string == "high")
        #expect(b1["fallbacks"]?.string == "default")
        #expect(b1["tool_choice"]?["type"]?.string == "auto")
        #expect(b1["tools"]?.array?.first?["strict"]?.bool == true)
        #expect(b1["messages"]?.array?.first?["content"]?.array?[1]["source"]?["data"]?.string == png.base64EncodedString())

        let r2 = try await p.continueWith(toolOutputs: [ToolOutput(callID: "toolu_1", name: "render_view",
                                                                   parts: [.text("vista"), .image(png, mediaType: "image/png")])],
                                          extraUser: [])
        #expect(r2.stop == .endTurn && r2.text == "Falta la base.")
        let msgs = try #require(try t.body(1)["messages"]?.array)
        #expect(msgs.count == 3)
        #expect(msgs[1]["content"]?.array?.first?["signature"]?.string == "sig-123") // pensamiento intacto
        let result = try #require(msgs[2]["content"]?.array?.first)
        #expect(result["type"]?.string == "tool_result" && result["tool_use_id"]?.string == "toolu_1")
        #expect(result["content"]?.array?[1]["type"]?.string == "image")
    }

    @Test func claudeRefusalIsReportedAndNotAppended() async throws {
        let t = MockTransport([(200, #"{"model":"claude-opus-5-5","content":[],"stop_reason":"refusal","stop_details":{"type":"refusal","category":null,"explanation":"declinado"},"usage":{"input_tokens":10,"output_tokens":0}}"#)])
        let p = ClaudeProvider(apiKey: "k", transport: t)
        let r = try await p.start(system: "s", tools: [], user: [.text("x")])
        #expect(r.stop == .refusal("declinado"))
        #expect(await p.transcript.count == 1)
    }

    @Test func claudeHTTPErrorsSurface() async throws {
        let t = MockTransport([(401, #"{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}"#)])
        let p = ClaudeProvider(apiKey: "bad", transport: t)
        await #expect(throws: ProviderError.self) { try await p.start(system: "s", tools: [], user: [.text("x")]) }
    }

    @Test func openAIReplaysReasoningAndSendsImagesInFunctionOutput() async throws {
        let t = MockTransport([
            (200, #"{"id":"resp_1","model":"gpt-test","status":"completed","output":[{"type":"reasoning","id":"rs_1","summary":[]},{"type":"function_call","id":"fc_1","call_id":"call_1","name":"render_view","arguments":"{\"view\":\"iso\"}"}],"usage":{"input_tokens":800,"output_tokens":30,"input_tokens_details":{"cached_tokens":100}}}"#),
            (200, #"{"id":"resp_2","model":"gpt-test","status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":[],"usage":{"input_tokens":900,"output_tokens":16000}}"#),
        ])
        let p = OpenAIProvider(apiKey: "sk-test", model: "gpt-test", transport: t)
        let r1 = try await p.start(system: "sys", tools: [tool], user: [.text("hola"), .image(png, mediaType: "image/png")])
        #expect(r1.stop == .toolUse && r1.toolCalls.first?.id == "call_1")
        #expect(r1.usage.cacheRead == 100)
        #expect(t.header(0, "Authorization") == "Bearer sk-test")
        let b1 = try t.body(0)
        #expect(b1["instructions"]?.string == "sys")
        #expect(b1["tools"]?.array?.first?["type"]?.string == "function")
        #expect(b1["tools"]?.array?.first?["strict"]?.bool == true)
        #expect(b1["input"]?.array?.first?["content"]?.array?[1]["image_url"]?.string?.hasPrefix("data:image/png;base64,") == true)

        let r2 = try await p.continueWith(toolOutputs: [ToolOutput(callID: "call_1", name: "render_view",
                                                                   parts: [.text("ok"), .image(png, mediaType: "image/png")])],
                                          extraUser: [])
        #expect(r2.stop == .maxTokens)
        let input = try #require(try t.body(1)["input"]?.array)
        #expect(input[1]["type"]?.string == "reasoning" && input[1]["id"]?.string == "rs_1") // razonamiento reenviado
        #expect(input[2]["type"]?.string == "function_call")
        #expect(input[3]["type"]?.string == "function_call_output" && input[3]["call_id"]?.string == "call_1")
        #expect(input[3]["output"]?.array?[1]["type"]?.string == "input_image")
    }

    @Test func geminiKeepsThoughtSignaturesAndAnswersByName() async throws {
        let t = MockTransport([
            (200, #"{"candidates":[{"content":{"role":"model","parts":[{"functionCall":{"name":"render_view","args":{"view":"top"}},"thoughtSignature":"abc=="}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":700,"candidatesTokenCount":15,"thoughtsTokenCount":50},"modelVersion":"gemini-test"}"#),
            (200, #"{"promptFeedback":{"blockReason":"SAFETY"},"usageMetadata":{"promptTokenCount":10}}"#),
        ])
        let p = GeminiProvider(apiKey: "g-test", model: "gemini-test", transport: t)
        let r1 = try await p.start(system: "sys", tools: [tool], user: [.text("hola"), .image(png, mediaType: "image/png")])
        #expect(r1.stop == .toolUse && r1.toolCalls.first?.name == "render_view")
        #expect(r1.usage.output == 65)
        #expect(t.url(0).hasSuffix("/v1beta/models/gemini-test:generateContent"))
        #expect(t.header(0, "x-goog-api-key") == "g-test")
        let b1 = try t.body(0)
        #expect(b1["tools"]?.array?.first?["functionDeclarations"]?.array?.first?["parametersJsonSchema"]?["type"]?.string == "object")
        #expect(b1["contents"]?.array?.first?["parts"]?.array?[1]["inlineData"]?["mimeType"]?.string == "image/png")

        let callID = try #require(r1.toolCalls.first?.id)
        let r2 = try await p.continueWith(toolOutputs: [ToolOutput(callID: callID, name: "render_view",
                                                                   parts: [.text("vista"), .image(png, mediaType: "image/png")])],
                                          extraUser: [])
        #expect(r2.stop == .refusal("SAFETY"))
        let contents = try #require(try t.body(1)["contents"]?.array)
        #expect(contents[1]["parts"]?.array?.first?["thoughtSignature"]?.string == "abc==") // firma intacta
        let fr = try #require(contents[2]["parts"]?.array?.first?["functionResponse"])
        #expect(fr["name"]?.string == "render_view")
        #expect(fr["id"] == nil) // el modelo no dio id: no se inventa uno en la respuesta
        #expect(fr["parts"]?.array?.first?["inlineData"] != nil)
    }

    @Test func pricingForOpus() {
        let cost = Pricing.estimateCostUSD(TokenUsage(input: 25_000, output: 2_000), model: "claude-opus-5-5")
        #expect(abs((cost ?? 0) - 0.14) < 1e-9)
        #expect(Pricing.estimateCostUSD(TokenUsage(input: 1), model: "modelo-desconocido") == nil)
    }
}

/// El usuario quiere ver lo que piensa el asistente: los tres proveedores devuelven un resumen del razonamiento.
@Suite("Razonamiento visible (sin red)")
struct AssistantThinkingTests {
    @Test func claudeAsksForSummarizedThinkingAndReturnsIt() async throws {
        let t = MockTransport([
            (200, #"{"id":"m","model":"claude-opus-5-5","content":[{"type":"thinking","thinking":"La base no se ve: miro la cobertura.","signature":"s"},{"type":"text","text":"Hecho."}],"stop_reason":"end_turn","usage":{"input_tokens":10,"output_tokens":5}}"#),
        ])
        let p = ClaudeProvider(apiKey: "k", transport: t)
        let r = try await p.start(system: "s", tools: [], user: [.text("hola")])
        #expect(try t.body(0)["thinking"]?["display"]?.string == "summarized")
        #expect(r.thinking == ["La base no se ve: miro la cobertura."])
        #expect(r.text == "Hecho.")
    }

    @Test func openAIReturnsReasoningSummaryAndFallsBackIfUnsupported() async throws {
        let t = MockTransport([
            (400, #"{"error":{"message":"Unsupported parameter: 'reasoning.summary' is not supported with this model."}}"#),
            (200, #"{"id":"r","model":"gpt-x","status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"Ok"}]}],"usage":{"input_tokens":5,"output_tokens":2}}"#),
            (200, #"{"id":"r2","model":"gpt-x","status":"completed","output":[{"type":"reasoning","id":"rs","summary":[{"type":"summary_text","text":"Comparo la hoja con ARKit."}]},{"type":"message","content":[{"type":"output_text","text":"Listo"}]}],"usage":{"input_tokens":5,"output_tokens":2}}"#),
        ])
        let p = OpenAIProvider(apiKey: "k", model: "gpt-x", transport: t)
        let r = try await p.start(system: "s", tools: [], user: [.text("hola")])
        #expect(r.text == "Ok")
        #expect(try t.body(0)["reasoning"]?["summary"]?.string == "auto")
        #expect(try t.body(1)["reasoning"] == nil, "se reintenta sin pedir el resumen")
        let r2 = try await p.sendUser([.text("¿y?")])
        #expect(try t.body(2)["reasoning"] == nil, "y ya no se vuelve a pedir")
        #expect(r2.thinking == ["Comparo la hoja con ARKit."])
    }

    @Test func geminiIncludesThoughtsAndSeparatesThemFromTheAnswer() async throws {
        let t = MockTransport([
            (200, #"{"candidates":[{"content":{"role":"model","parts":[{"text":"Pienso en la escala.","thought":true},{"text":"La escala es buena."}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":5,"candidatesTokenCount":3},"modelVersion":"gemini-x"}"#),
        ])
        let p = GeminiProvider(apiKey: "k", model: "gemini-x", transport: t)
        let r = try await p.start(system: "s", tools: [], user: [.text("hola")])
        #expect(try t.body(0)["generationConfig"]?["thinkingConfig"]?["includeThoughts"]?.bool == true)
        #expect(r.thinking == ["Pienso en la escala."])
        #expect(r.text == "La escala es buena.")
    }
}
