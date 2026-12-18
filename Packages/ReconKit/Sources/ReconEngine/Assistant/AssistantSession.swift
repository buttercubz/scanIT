import Foundation
import ScanCore
import simd

/// Conversación del asistente sobre una sesión: bucle manual de herramientas (las de solo lectura se ejecutan solas;
/// en esta entrega no hay ninguna que modifique la malla).
public actor AssistantSession {
    public enum Event: Sendable {
        case text(String)
        case toolCall(name: String, arguments: String)
        case toolResult(name: String, summary: String, images: [Data], isError: Bool)
        case usage(TokenUsage, costUSD: Double?)
        case stopped(StopReason)
        case finished(AssistantReport?)
    }

    public static let systemPrompt = """
    Eres el asistente de calidad de scanIT, una herramienta de fotogrametría (iPhone → RealityKit en el Mac) para escanear piezas \
    y imprimirlas en 3D. Tu trabajo: revisar el escaneo, decir qué falla, por qué y qué repetir, y contrastar las cotas conocidas.

    Datos que recibes (sistema de impresión: milímetros, Z arriba, la pieza apoyada en Z = 0):
    - Informe de diagnóstico calculado por código determinista: huecos H*, componentes K* (los flotantes son ruido), caras planas P*,
      cilindros C* (agujeros o resaltes, con Ø), zonas poco vistas Z* (cobertura de cámaras), cotas conocidas D*, problemas por reglas I*.
    - Escala: hoja de calibración con QR (markers), LiDAR o calibre; "residuo" es el error en mm de esa fuente.
    - Vistas renderizadas (render_view) y, si el usuario lo permite, fotos reales (get_photos).

    Reglas:
    - No inventes medidas: usa solo las del informe o las herramientas, y cita los IDs (Z1, H2, C1, D3, I4…) como evidencia.
    - Recomendaciones concretas y accionables: qué anillo repetir (Bajo, 45°, Superior, Volteada, Detalle), desde qué lado, luz difusa,
      spray mate para superficies brillantes o transparentes, retirar la hoja en la pasada volteada, medir la hoja con calibre, o ajustes
      de reconstrucción (detalle, sensibilidad de rasgos alta, reducción controlada de resolución).
    - Distingue causas: si todas las cotas se desvían en la misma proporción es la escala; si solo una zona, es cobertura o superficie.
    - Si una cota conocida está "unresolved" y un rasgo encaja claramente (tipo y valor), usa propose_dimension_match.
    - Pide vistas o fotos solo cuando aporten algo; cada imagen cuesta.
    - Termina llamando a report_findings una sola vez (hallazgos ordenados por importancia) y después escribe un resumen breve
      (máximo 5 líneas) en español para el usuario.
    """

    let provider: any LLMProvider
    let toolbox: AssistantToolbox
    let maxToolRounds: Int
    private var usage = TokenUsage()
    private var started = false

    public init(provider: any LLMProvider, toolbox: AssistantToolbox, maxToolRounds: Int = 12) {
        self.provider = provider
        self.toolbox = toolbox
        self.maxToolRounds = maxToolRounds
    }

    /// Revisión completa: envía el informe y tres vistas clave, deja que el modelo pida más y recoge `report_findings`.
    public func review(onEvent: @escaping @Sendable (Event) -> Void) async throws -> AssistantReport? {
        let context = toolbox.context
        var intro: [ContentPart] = []
        // Imágenes primero (mejor rendimiento de visión), con etiqueta.
        for (view, mode) in [(ViewRenderer.View.iso, ViewRenderer.Mode.texture), (.iso, .coverage), (.bottom, .coverage)]
        where mode != .coverage || context.scene.triangleViews != nil {
            if let image = try? ViewRenderer.render(context.scene, view: view, mode: mode),
               let png = try? AssistantToolbox.png(image) {
                intro.append(.text("Vista \(view.displayName), modo \(mode.rawValue):"))
                intro.append(.image(png, mediaType: "image/png"))
            }
        }
        intro.append(.text("Informe de diagnóstico (JSON):\n" + (try AssistantToolbox.compactJSON(context.report))))
        intro.append(.text("Revisa este escaneo para imprimirlo en 3D. Usa las herramientas que necesites y termina con report_findings."
                           + (toolbox.photosAllowed ? "" : " El usuario no permite enviar fotos de la captura.")))
        started = true
        let first = try await provider.start(system: Self.systemPrompt, tools: AssistantToolbox.specs, user: intro)
        try await loop(first, onEvent: onEvent)
        let report = makeReport()
        if let report { try? save(report) }
        onEvent(.finished(report))
        return report
    }

    /// Pregunta de seguimiento sobre la misma conversación.
    public func ask(_ question: String, onEvent: @escaping @Sendable (Event) -> Void) async throws {
        guard started else { throw ProviderError.notStarted }
        let result = try await provider.sendUser([.text(question)])
        try await loop(result, onEvent: onEvent)
        if let report = makeReport() { try? save(report) }
    }

    private func loop(_ first: ProviderTurnResult, onEvent: @escaping @Sendable (Event) -> Void) async throws {
        var result = first
        var rounds = 0
        while true {
            account(result.usage, onEvent: onEvent)
            if !result.text.isEmpty { onEvent(.text(result.text)) }
            guard result.stop == .toolUse, !result.toolCalls.isEmpty else {
                onEvent(.stopped(result.stop))
                return
            }
            rounds += 1
            var outputs: [ToolOutput] = []
            for call in result.toolCalls {
                onEvent(.toolCall(name: call.name, arguments: String(decoding: call.argumentsJSON, as: UTF8.self)))
                let out = await toolbox.execute(call)
                let images = out.parts.compactMap { if case .image(let d, _) = $0 { d } else { nil } }
                let summary = out.parts.compactMap { if case .text(let t) = $0 { t } else { nil } }.joined(separator: " ")
                onEvent(.toolResult(name: call.name, summary: String(summary.prefix(300)), images: images, isError: out.isError))
                outputs.append(out)
            }
            // Al llegar al límite se pide cerrar (en Opus 5.5 no se puede forzar una herramienta: se indica en el mensaje).
            let nudge: [ContentPart] = rounds >= maxToolRounds
                ? [.text("Has llegado al límite de herramientas: llama ahora a report_findings con lo que tengas y cierra.")] : []
            result = try await provider.continueWith(toolOutputs: outputs, extraUser: nudge)
            if rounds > maxToolRounds + 1 {
                account(result.usage, onEvent: onEvent)
                onEvent(.stopped(.other("límite de herramientas")))
                return
            }
        }
    }

    private func account(_ u: TokenUsage, onEvent: @Sendable (Event) -> Void) {
        usage = usage + u
        onEvent(.usage(usage, costUSD: Pricing.estimateCostUSD(usage, model: provider.model)))
    }

    func makeReport() -> AssistantReport? {
        guard let f = toolbox.reportedFindings else { return nil }
        return AssistantReport(provider: provider.id, model: provider.model, createdAt: Date(), summary: f.summary, findings: f.items,
                               recapturePlan: f.plan, dimensionProposals: toolbox.dimensionProposals, usage: usage,
                               costUSD: Pricing.estimateCostUSD(usage, model: provider.model), photosSent: toolbox.sentPhotos,
                               imagesSent: toolbox.sentImages + 3)
    }

    public static func reportURL(_ folder: SessionFolder) -> URL { folder.exportsDirectory.appending(path: "assistant_report.json") }

    func save(_ report: AssistantReport) throws {
        try ScanJSON.encoder().encode(report).write(to: Self.reportURL(toolbox.context.folder), options: .atomic)
    }
}

/// Aplicar una propuesta de emparejamiento confirmada por el usuario: guarda referencias en coordenadas del modelo.
public enum DimensionMatcher {
    public static func apply(_ proposal: DimensionMatchProposal, context: Diagnostics.Context) throws {
        let f = context.report.features
        let frame = context.frame
        var anchors: [Vector3] = []
        for id in proposal.featureIDs {
            if let c = f.cylinders.first(where: { $0.id == id }) {
                // Un punto sobre la superficie del cilindro (el comprobador busca el cilindro más cercano a él).
                let axis = c.axis.simd
                let helper: SIMD3<Double> = abs(axis.x) < 0.9 ? [1, 0, 0] : [0, 1, 0]
                let u = simd_normalize(simd_cross(axis, helper))
                anchors.append(vector(frame.inverse(c.center.simd + u * c.radius)))
            } else if let p = f.planes.first(where: { $0.id == id }) {
                anchors.append(vector(frame.inverse(p.centroid.simd)))
            }
        }
        try context.folder.updateManifest { m in
            guard let i = m.knownDimensions.firstIndex(where: { $0.id == proposal.dimensionID }) else { return }
            m.knownDimensions[i].anchors = anchors
        }
    }

    static func vector(_ v: SIMD3<Double>) -> Vector3 { Vector3(x: v.x, y: v.y, z: v.z) }
}
