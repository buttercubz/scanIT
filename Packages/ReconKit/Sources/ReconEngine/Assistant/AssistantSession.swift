import Foundation
import ScanCore
import simd

/// Conversación del asistente sobre una sesión: bucle manual de herramientas (las de solo lectura se ejecutan solas;
/// en esta entrega no hay ninguna que modifique la malla).
public actor AssistantSession {
    public enum Event: Sendable {
        /// Resumen del razonamiento del modelo (lo que el proveedor deja ver).
        case thinking(String)
        case text(String)
        case toolCall(name: String, arguments: String)
        case toolResult(name: String, summary: String, images: [Data], isError: Bool)
        case usage(TokenUsage, costUSD: Double?)
        case stopped(StopReason)
        case finished(AssistantReport?)
    }

    public static let systemPrompt = """
    Eres el asistente de calidad de scanIT, una herramienta de fotogrametría (iPhone → RealityKit en el Mac) para escanear piezas \
    y imprimirlas en 3D. Tu trabajo: revisar el escaneo, decir qué falla, por qué y qué repetir, contrastar las cotas conocidas \
    y, cuando se pueda arreglar sin volver a fotografiar, arreglarlo tú y comprobar que quedó mejor.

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
    - El primer mensaje trae el contexto completo de la sesión: modo de captura, ISO y exposición, fotos excluidas, cada fuente
      de escala con su incertidumbre, el proceso automático y el recorte. Úsalo para encontrar la CAUSA (p. ej. ISO alto → ruido;
      el iPhone no midió la mesa → la hoja o la mesa dentro del STL; ARKit que no cuadra con la hoja → manda la hoja).
    - Puedes REPARAR la pieza tú mismo (si el usuario lo permite) con herramientas que aplican el cambio y devuelven
      antes/después: apply_print_fix (reparar, compensar superficie, ajustar a cotas, enderezar caras y agujeros, pieza de
      revolución), clean_remnants (aislar la pieza en las fotos y quitar trozos de hoja o mesa pegados a la base) y set_crop.
      Solo cambian cómo se prepara la pieza para imprimir, nunca la reconstrucción, y se deshacen con undo_edit.
      Método: inspect_print_mesh (cómo se imprimiría) → un cambio cada vez, con una razón que cite IDs o datos → comprueba
      el resultado (inspect_print_mesh con una vista si hace falta) → si empeora (abierta, tamaño que no cuadra, cotas peor,
      una zona deformada), undo_edit. No apliques algo que no esté justificado por los datos.
    - Defectos locales: find_defects da bultos, hoyos y huecos (S*) con posición, tamaño y si están en una cara plana, y
      un mapa de color (scale_mm 8 para lo pequeño, 20–40 para abolladuras grandes); render_region los enseña de cerca.
      Arregla cada uno con edit_mesh (flatten en caras planas, smooth en superficies curvas, round para abolladuras grandes
      de piezas de revolución, fill_holes para huecos grandes) y comprueba la zona después. Lo que sea de la pieza (un
      rótulo en relieve, un cable, una arista) no es un defecto: míralo antes de tocarlo.
    - Formas ideales: interpreta la pieza (imágenes + find_defects, que mide cada cara plana P*, agujero o resalte C* y
      las secciones de una pieza de revolución respecto a su forma ideal) y deja exactas las que la pieza tiene de verdad
      con perfect_shape (un plano, un cilindro con su diámetro si una cota o una medida estándar lo dicen con seguridad).
      Mira la mejora en mm que devuelve y vuelve a pedir find_defects (los IDs cambian tras cada cambio).
    - Fiel a la pieza real: las fotos son la referencia. get_part_photos cutout enseña la pieza recortada (aristas,
      agujeros, detalles reales) y compare_with_photos MIDE en cada foto cuánto sobra o falta la malla frente a la
      silueta real (mm) y qué zonas F* se salen; mira las peores con get_part_photos compare antes de retocar (una
      máscara mala no es un defecto). view_part la enseña desde cualquier ángulo (espesor, fidelidad, marcas) e
      inspect_topology cuenta huecos, piezas sueltas, agujeros pasantes y paredes finas: compáralos con la pieza de las
      fotos (si la real tiene 2 agujeros pasantes y la malla 1, uno se cerró).
    - Si el escaneo trae profundidad (TrueDepth, LiDAR), compare_with_depth es una segunda opinión sobre la forma: si dudas
      de un bulto, hoyo o hueco de varios mm, dice si el sensor también lo ve. Falla 0,5–0,7 mm y redondea los rincones:
      con diferencias menores mandan las fotos, y nunca muevas la superficie para seguir esos puntos.
    - Pieza de revolución (lata, botella, casquillo, polea, eje): las zonas lisas y brillantes salen abolladas; con
      revolution auto/on cada sección circular vuelve a su radio. No la uses en piezas que no lo sean.
    - Lo que necesita volver a procesar o decide el usuario (otra fuente de escala, excluir fotos, otro detalle de
      reconstrucción, recalcular la escala con la hoja) va con propose_action: el usuario lo aplica con un botón, no digas
      que ya está hecho. Lo que solo se arregla volviendo a fotografiar va en el plan.
    - Precisión dimensional: el recorte automático de RealityKit infla la superficie 0,4–0,8 mm (cotas exteriores grandes,
      agujeros pequeños). Las capturas guiadas nuevas se procesan sin él; si el contexto dice que una se reconstruyó CON él,
      propón volver a procesar (reprocess). En capturas manuales, con cotas de calibre la app lo compensa sola
      (set_fit_to_dimensions); sin cotas, pide al usuario medir una cota exterior y un agujero en vez de adivinar. Propón
      set_straighten solo en piezas mecánicas con caras planas o agujeros detectados.
    - Antes de cada herramienta, explica en una frase qué vas a comprobar y por qué (el usuario ve tus pasos).
    - Pide vistas o fotos solo cuando aporten algo; cada imagen cuesta.
    - Termina llamando a report_findings una sola vez (hallazgos ordenados por importancia) y después escribe un resumen breve
      (máximo 5 líneas) en español para el usuario.
    """

    let provider: any LLMProvider
    let toolbox: AssistantToolbox
    let maxToolRounds: Int
    private var usage = TokenUsage()
    private var started = false
    /// Hay un turno en marcha: el actor es reentrante y dos turnos a la vez mezclarían el historial.
    private var busy = false
    /// Modelo que respondió de verdad (con Claude puede ser el de respaldo del servidor).
    private var servedModel: String?
    private var introImages = 0

    public init(provider: any LLMProvider, toolbox: AssistantToolbox, maxToolRounds: Int = 40) {
        self.provider = provider
        self.toolbox = toolbox
        self.maxToolRounds = maxToolRounds
    }

    private func beginTurn() throws {
        guard !busy else { throw ProviderError.busy }
        busy = true
    }

    /// Qué se le pide: revisar (diagnosticar y, con permiso, arreglar si hace falta) o mejorar (procesamiento con IA: dejar
    /// la pieza lo mejor posible para imprimir sin que el usuario intervenga).
    public enum Goal: Sendable {
        case review
        case improve
    }

    static let improveInstruction = """
    Procesamiento con IA: el usuario eligió que dejes esta pieza lo mejor posible para imprimir, sin intervenir. Mira cómo \
    se imprimiría (inspect_print_mesh), aplica uno a uno los arreglos que justifiquen los datos (clean_remnants, \
    apply_print_fix, set_crop), luego los defectos locales (find_defects, render_region, edit_mesh) y la fidelidad a las \
    fotos (compare_with_photos, get_part_photos), comprueba cada uno y \
    deshaz (undo_edit) lo que empeore. La meta: sin huecos, bultos, hoyos ni deformaciones que no sean de la pieza. No cambies lo que ya está bien. \
    Lo que solo se arregla volviendo a procesar o a fotografiar, propónlo (propose_action) o ponlo en el plan. Termina con \
    report_findings: en el resumen, qué cambiaste, por qué y cómo quedó la pieza.
    """

    /// Revisión completa: envía el informe y tres vistas clave, deja que el modelo pida más y recoge `report_findings`.
    public func review(goal: Goal = .review, onEvent: @escaping @Sendable (Event) -> Void) async throws -> AssistantReport? {
        try beginTurn()
        defer { busy = false }
        let context = toolbox.context
        var intro: [ContentPart] = []
        // Imágenes primero (mejor rendimiento de visión), con etiqueta. Sin permiso de fotos, la vista general va
        // sombreada: la textura es fotografía real de la pieza.
        let overview: ViewRenderer.Mode = toolbox.photosAllowed ? .texture : .shaded
        for (view, mode) in [(ViewRenderer.View.iso, overview), (.iso, .coverage), (.bottom, .coverage)]
        where mode != .coverage || context.scene.triangleViews != nil {
            if let image = try? ViewRenderer.render(context.scene, view: view, mode: mode),
               let png = try? AssistantToolbox.png(image) {
                intro.append(.text("Vista \(view.displayName), modo \(mode.rawValue):"))
                intro.append(.image(png, mediaType: "image/png"))
                introImages += 1
            }
        }
        intro.append(.text("Contexto de la sesión (lo que sabe la app):\n" + AssistantToolbox.sessionBrief(context)))
        intro.append(.text("Informe de diagnóstico (JSON):\n" + (try AssistantToolbox.compactJSON(context.report))))
        let task = goal == .improve ? Self.improveInstruction
            : "Revisa este escaneo para imprimirlo en 3D. Usa las herramientas que necesites y termina con report_findings."
        intro.append(.text(task + (toolbox.photosAllowed ? "" : " El usuario no permite enviar fotos de la captura.")))
        toolbox.reportAlreadySent = true
        started = true
        let first = try await provider.start(system: Self.systemPrompt, tools: AssistantToolbox.specs, user: intro)
        try await loop(first, requireReport: true, onEvent: onEvent)
        let report = makeReport()
        if let report { try? save(report) }
        onEvent(.finished(report))
        return report
    }

    /// Pregunta de seguimiento sobre la misma conversación.
    public func ask(_ question: String, onEvent: @escaping @Sendable (Event) -> Void) async throws {
        guard started else { throw ProviderError.notStarted }
        try beginTurn()
        defer { busy = false }
        let result = try await provider.sendUser([.text(question)])
        try await loop(result, requireReport: false, onEvent: onEvent)
        if let report = makeReport() { try? save(report) }
    }

    /// Bucle de herramientas. Garantía: al volver, el historial del proveedor no contiene ninguna llamada a herramienta
    /// sin su resultado (si no, la siguiente pregunta fallaría siempre con un 400).
    private func loop(_ first: ProviderTurnResult, requireReport: Bool, onEvent: @escaping @Sendable (Event) -> Void) async throws {
        var result = first
        var rounds = 0
        var askedForReport = false
        while true {
            if let served = result.servedModel { servedModel = served }
            account(result.usage, onEvent: onEvent)
            for t in result.thinking { onEvent(.thinking(t)) }
            if !result.text.isEmpty { onEvent(.text(result.text)) }

            if result.toolCalls.isEmpty {
                // Terminó con texto pero sin el informe estructurado: se pide una vez.
                if requireReport, !askedForReport, result.stop == .endTurn, toolbox.reportedFindings == nil {
                    askedForReport = true
                    result = try await provider.sendUser([.text("Falta el informe estructurado: llama ahora a report_findings con tus hallazgos.")])
                    continue
                }
                onEvent(.stopped(result.stop))
                return
            }

            rounds += 1
            let truncated = result.stop == .maxTokens // los argumentos pueden venir cortados: no se ejecutan
            let overLimit = rounds > maxToolRounds
            var outputs: [ToolOutput] = []
            for call in result.toolCalls {
                onEvent(.toolCall(name: call.name, arguments: String(decoding: call.argumentsJSON, as: UTF8.self)))
                let out: ToolOutput
                if truncated {
                    out = ToolOutput(callID: call.id, name: call.name,
                                     parts: [.text("No ejecutada: la respuesta se cortó por el límite de tokens. Repite la llamada con menos texto.")],
                                     isError: true)
                } else if overLimit, call.name != "report_findings" {
                    out = ToolOutput(callID: call.id, name: call.name,
                                     parts: [.text("No ejecutada: se alcanzó el límite de herramientas de esta revisión.")], isError: true)
                } else {
                    out = await toolbox.execute(call)
                }
                let images = out.parts.compactMap { if case .image(let d, _) = $0 { d } else { nil } }
                let summary = out.parts.compactMap { if case .text(let t) = $0 { t } else { nil } }.joined(separator: " ")
                onEvent(.toolResult(name: call.name, summary: String(summary.prefix(300)), images: images, isError: out.isError))
                outputs.append(out)
            }
            if rounds > maxToolRounds + 2 {
                // El modelo insiste en pedir herramientas: se responden sus llamadas sin enviar nada más y se corta.
                await provider.closeToolCalls(outputs)
                onEvent(.stopped(.other("límite de herramientas")))
                return
            }
            // Al llegar al límite se pide cerrar (en Opus 5.5 no se puede forzar una herramienta: se indica en el mensaje).
            var nudge: [ContentPart] = []
            if rounds >= maxToolRounds {
                nudge = [.text(toolbox.reportedFindings == nil
                    ? "Has llegado al límite de herramientas: llama ahora a report_findings con lo que tengas y cierra."
                    : "Has llegado al límite de herramientas: no llames a ninguna más y escribe el resumen final.")]
            }
            // Si este envío falla, el historial sigue siendo válido: `continueWith` añade los resultados antes de enviar.
            result = try await provider.continueWith(toolOutputs: outputs, extraUser: nudge)
        }
    }

    private func account(_ u: TokenUsage, onEvent: @Sendable (Event) -> Void) {
        usage = usage + u
        onEvent(.usage(usage, costUSD: Pricing.estimateCostUSD(usage, model: servedModel ?? provider.model)))
    }

    func makeReport() -> AssistantReport? {
        guard let f = toolbox.reportedFindings else { return nil }
        let model = servedModel ?? provider.model
        return AssistantReport(provider: provider.id, model: model, createdAt: Date(), summary: f.summary, findings: f.items,
                               recapturePlan: f.plan, dimensionProposals: toolbox.dimensionProposals, usage: usage,
                               costUSD: Pricing.estimateCostUSD(usage, model: model), photosSent: toolbox.sentPhotos,
                               imagesSent: toolbox.sentImages + introImages, actions: toolbox.proposedActions)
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
