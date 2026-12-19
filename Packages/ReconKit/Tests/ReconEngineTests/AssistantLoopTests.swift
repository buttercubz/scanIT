import Foundation
import simd
import Testing
@testable import ReconEngine
@testable import ScanCore

/// Proveedor guionizado: devuelve turnos predefinidos y guarda lo que recibe.
actor ScriptedProvider: LLMProvider {
    nonisolated let id = ProviderID.claude
    nonisolated let model = "claude-opus-5-5"
    private var turns: [ProviderTurnResult]
    private(set) var received: [[ToolOutput]] = []
    private(set) var startUser: [ContentPart] = []

    init(_ turns: [ProviderTurnResult]) { self.turns = turns }

    func start(system: String, tools: [ToolSpec], user: [ContentPart]) async throws -> ProviderTurnResult {
        startUser = user
        return turns.removeFirst()
    }

    func continueWith(toolOutputs: [ToolOutput], extraUser: [ContentPart]) async throws -> ProviderTurnResult {
        received.append(toolOutputs)
        return turns.removeFirst()
    }

    func sendUser(_ parts: [ContentPart]) async throws -> ProviderTurnResult {
        userMessages.append(parts)
        return turns.removeFirst()
    }

    func closeToolCalls(_ outputs: [ToolOutput]) { closed.append(outputs) }

    private(set) var userMessages: [[ContentPart]] = []
    private(set) var closed: [[ToolOutput]] = []
    /// Texto del primer mensaje (lo que se le pidió al empezar).
    var firstUserText: String {
        startUser.compactMap { if case .text(let t) = $0 { t } else { nil } }.joined(separator: "\n")
    }
}

func call(_ id: String, _ name: String, _ args: JSONValue) -> ToolCall {
    ToolCall(id: id, name: name, argumentsJSON: (try? args.data()) ?? Data("{}".utf8))
}

func turn(_ calls: [ToolCall], text: String = "") -> ProviderTurnResult {
    ProviderTurnResult(text: text, toolCalls: calls, stop: calls.isEmpty ? .endTurn : .toolUse,
                       usage: TokenUsage(input: 5000, output: 300), servedModel: "claude-opus-5-5")
}

@Suite("Asistente: diagnóstico, herramientas y bucle (proveedor simulado)")
struct AssistantLoopTests {
    /// Sesión con una caja de 40×30×20 mm con agujero Ø8 (modelo en metros, escala 1 → mm = modelo × 1000),
    /// cámaras solo por encima y una cota "Agujero Ø8" sin referencias.
    static func makeSession() throws -> SessionFolder {
        let root = FileManager.default.temporaryDirectory.appending(path: "assistant-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        var manifest = SessionManifest(name: "caja", captureMode: .heif48)
        manifest.knownDimensions = [KnownDimension(id: "D1", name: "Agujero de montaje", kind: .diameter, nominalMillimeters: 8, toleranceMillimeters: 0.1)]
        let folder = try SessionFolder.create(at: root, manifest: manifest)
        try FileManager.default.createDirectory(at: folder.modelOBJDirectory, withIntermediateDirectories: true)

        // Malla en Y arriba (como RealityKit): caja + pared del agujero vertical (eje Y).
        var obj = "", vcount = 0
        func quad(_ a: SIMD3<Double>, _ b: SIMD3<Double>, _ c: SIMD3<Double>, _ d: SIMD3<Double>) {
            for v in [a, b, c, d] { obj += "v \(v.x) \(v.y) \(v.z)\n" }
            obj += "f \(vcount + 1) \(vcount + 2) \(vcount + 3)\nf \(vcount + 1) \(vcount + 3) \(vcount + 4)\n"
            vcount += 4
        }
        let h = SIMD3<Double>(0.020, 0.010, 0.015), n = 10
        // Caras subdivididas en n×n para que haya triángulos suficientes.
        func face(_ o: SIMD3<Double>, _ u: SIMD3<Double>, _ v: SIMD3<Double>) {
            for i in 0..<n { for j in 0..<n {
                let a = o + u * Double(i) / Double(n) + v * Double(j) / Double(n)
                quad(a, a + u / Double(n), a + u / Double(n) + v / Double(n), a + v / Double(n))
            } }
        }
        face([-h.x, -h.y, h.z], [2 * h.x, 0, 0], [0, 2 * h.y, 0]); face([h.x, -h.y, -h.z], [-2 * h.x, 0, 0], [0, 2 * h.y, 0])
        face([h.x, -h.y, h.z], [0, 0, -2 * h.z], [0, 2 * h.y, 0]); face([-h.x, -h.y, -h.z], [0, 0, 2 * h.z], [0, 2 * h.y, 0])
        face([-h.x, h.y, h.z], [2 * h.x, 0, 0], [0, 0, -2 * h.z]); face([-h.x, -h.y, -h.z], [2 * h.x, 0, 0], [0, 0, 2 * h.z])
        let seg = 48, r = 0.004
        for s in 0..<seg {
            let a0 = 2 * Double.pi * Double(s) / Double(seg), a1 = 2 * Double.pi * Double(s + 1) / Double(seg)
            for k in 0..<6 {
                let y0 = -h.y + 2 * h.y * Double(k) / 6, y1 = -h.y + 2 * h.y * Double(k + 1) / 6
                // Pared de un agujero: normales hacia el eje.
                quad([r * cos(a0), y0, r * sin(a0)], [r * cos(a1), y0, r * sin(a1)], [r * cos(a1), y1, r * sin(a1)], [r * cos(a0), y1, r * sin(a0)])
            }
        }
        try obj.write(to: folder.modelOBJDirectory.appending(path: "baked_mesh.obj"), atomically: true, encoding: .utf8)

        // Cámaras por encima (Y arriba), mirando al centro, convención OpenGL.
        var entries: [PoseFile.Entry] = []
        for i in 0..<16 {
            let az = Double(i) / 16 * 2 * .pi, el = (i % 2 == 0 ? 30.0 : 60.0) * .pi / 180
            let eye = SIMD3(cos(el) * cos(az), sin(el), cos(el) * sin(az)) * 0.25
            let f = simd_normalize(-eye), right = simd_normalize(simd_cross(f, [0, 1, 0])), up = simd_cross(right, f)
            let q = simd_quatd(simd_double3x3(columns: (right, up, -f)))
            entries.append(.init(id: i + 1, pose: CameraPose(translation: SIMD3<Float>(eye),
                                                             rotation: simd_quatf(ix: Float(q.imag.x), iy: Float(q.imag.y), iz: Float(q.imag.z), r: Float(q.real)))))
            manifest.shots.append(ShotRecord(index: i + 1, frameFile: "frames/\(i + 1).heic", sha256: "", byteCount: 0,
                                             intrinsics: CameraIntrinsics(fx: 3000, fy: 3000, cx: 1512, cy: 2016, referenceSize: .init(width: 3024, height: 4032)),
                                             imageSize: .init(width: 3024, height: 4032), ring: .mid))
        }
        try folder.writeManifest(manifest)
        try ScanJSON.encoder().encode(PoseFile(entries: entries)).write(to: folder.posesURL)
        return folder
    }

    @Test func diagnosticsFindsHoleBottomAndUnresolvedDimension() throws {
        let folder = try Self.makeSession()
        let ctx = try Diagnostics.run(folder: folder, renderImages: false)
        let r = ctx.report
        #expect(r.features.cylinders.count == 1)
        #expect(abs((r.features.cylinders.first?.diameter ?? 0) - 8) < 0.05)
        #expect(r.features.cylinders.first?.isHole == true)
        #expect(r.coverage?.regions.first?.direction == "base (−Z)") // las cámaras solo miran desde arriba
        #expect(r.knownDimensions.first?.status == .unresolved)
        #expect(r.issues.contains { $0.category == "coverage" && $0.evidence.contains("Z1") })
        #expect(r.issues.contains { $0.category == "scale" && $0.severity == .critical }) // sin escala métrica
    }

    @Test func loopRunsToolsCollectsFindingsAndProposalResolvesDimension() async throws {
        let folder = try Self.makeSession()
        let ctx = try Diagnostics.run(folder: folder, renderImages: false)
        let provider = ScriptedProvider([
            turn([call("t1", "get_diagnostics", [:]), call("t2", "render_view", ["view": "bottom", "mode": "coverage"])]),
            turn([call("t3", "propose_dimension_match", ["dimension_id": "D1", "feature_ids": ["C1"], "explanation": "único agujero, Ø8,00"]),
                  call("t4", "measure_features", ["a": "C1", "b": "P1"])]),
            turn([call("t5", "report_findings", [
                "summary": "Falta la base.",
                "findings": [["severity": "critical", "category": "coverage", "title": "Base sin capturar", "evidence": ["Z1"],
                              "recommendation": "Pasada volteada."]],
                "recapture_plan": [["zone": "base (−Z)", "how": "anillo Volteada"]],
            ])]),
            turn([], text: "Resumen: repite la base."),
        ])
        let toolbox = AssistantToolbox(context: ctx, photosAllowed: false)
        let session = AssistantSession(provider: provider, toolbox: toolbox)
        let events = EventLog()
        let report = try #require(try await session.review { events.append($0) })

        #expect(report.findings.first?.evidence == ["Z1"])
        #expect(report.recapturePlan.first?.how == "anillo Volteada")
        #expect(report.dimensionProposals.first?.featureIDs == ["C1"])
        #expect(abs((report.costUSD ?? 0) - 4 * (5000 * 4 + 300 * 20) / 1_000_000) < 1e-9)
        let received = await provider.received
        #expect(received[0][1].parts.contains { if case .image = $0 { true } else { false } }) // el render llegó como imagen
        #expect(received[1][1].parts.first.map { if case .text(let t) = $0 { t.contains("Ø8") } else { false } } == true)
        #expect(FileManager.default.fileExists(atPath: AssistantSession.reportURL(folder).path))
        #expect(events.texts.contains("Resumen: repite la base."))
        let intro = await provider.startUser
        #expect(intro.filter { if case .image = $0 { true } else { false } }.count == 3)

        // El usuario confirma la propuesta → la cota queda referenciada y en tolerancia.
        try DimensionMatcher.apply(report.dimensionProposals[0], context: ctx)
        let again = try Diagnostics.run(folder: folder, renderImages: false)
        let d1 = try #require(again.report.knownDimensions.first)
        #expect(d1.status == .ok)
        #expect(d1.featureIDs == ["C1"])
        #expect(abs((d1.measuredMillimeters ?? 0) - 8) < 0.05)
    }

    static let findings: JSONValue = [
        "summary": "ok",
        "findings": [["severity": "info", "category": "coverage", "title": "t", "evidence": ["Z1"], "recommendation": "r"]],
        "recapture_plan": [],
    ]

    /// El asistente repara él mismo (con permiso): el cambio queda en la sesión con antes/después y se deshace.
    @Test func assistantAppliesAFixAndUndoesIt() async throws {
        let folder = try Self.makeSession()
        let ctx = try Diagnostics.run(folder: folder, renderImages: false)
        let toolbox = AssistantToolbox(context: ctx, photosAllowed: false)
        let inspect = await toolbox.execute(call("i1", "inspect_print_mesh", ["view": "none"]))
        #expect(!inspect.isError)
        let fix: JSONValue = ["repair": "keep", "surface": "0.2", "fit_to_dimensions": "keep", "straighten": "true",
                                        "revolution": "off", "title": "Enderezar", "reason": "C1 y P1 detectados"]
        let applied = await toolbox.execute(call("a1", "apply_print_fix", fix))
        #expect(!applied.isError)
        var prep = try folder.readManifest().printPrep
        #expect(prep?.straighten == true && prep?.surface == .manual(0.2) && prep?.revolution == .off)
        var log = AssistantEditLog.load(folder)
        #expect(log.count == 1 && log[0].id == "E1" && log[0].before != nil && log[0].after != nil)
        #expect(toolbox.editCount == 1)

        let undone = await toolbox.execute(call("u1", "undo_edit", ["id": "last"]))
        #expect(!undone.isError)
        prep = try folder.readManifest().printPrep
        #expect(prep?.straighten == false && prep?.surface == .auto && prep?.revolution == .auto)
        log = AssistantEditLog.load(folder)
        #expect(log[0].undone)
        #expect(toolbox.editCount == 2)

        // Sin permiso, no cambia nada.
        toolbox.editsAllowed = false
        _ = await toolbox.execute(call("a2", "apply_print_fix", fix))
        #expect(try folder.readManifest().printPrep?.straighten == false)
        #expect(AssistantEditLog.load(folder).count == 1)
    }

    /// Deshacer un cambio intermedio deshace antes los posteriores (cada uno guarda el estado de justo antes).
    @Test func undoingAnEarlierEditUndoesTheLaterOnesFirst() async throws {
        let folder = try Self.makeSession()
        let ctx = try Diagnostics.run(folder: folder, renderImages: false)
        let toolbox = AssistantToolbox(context: ctx, photosAllowed: false)
        func fix(_ key: String) -> JSONValue {
            var o: [String: JSONValue] = ["repair": "keep", "surface": "keep", "fit_to_dimensions": "keep", "straighten": "keep",
                                          "revolution": "keep", "title": .string(key), "reason": "prueba"]
            o[key] = key == "revolution" ? "off" : "true"
            return .object(o)
        }
        _ = await toolbox.execute(call("a", "apply_print_fix", fix("straighten")))
        _ = await toolbox.execute(call("b", "apply_print_fix", fix("revolution")))
        let mid = try folder.readManifest().printPrep
        #expect(mid?.revolution == .off)
        _ = await toolbox.execute(call("u", "undo_edit", ["id": "E1"]))
        let prep = try folder.readManifest().printPrep
        #expect(prep?.straighten == false && prep?.revolution == .auto)
        let undone = AssistantEditLog.load(folder).map(\.undone)
        #expect(undone == [true, true])
    }

    /// Procesamiento con IA: el primer mensaje le pide dejar la pieza lo mejor posible, y lo que aplica queda en la sesión.
    @Test func improveGoalAsksToFixAndAppliesChanges() async throws {
        let folder = try Self.makeSession()
        let ctx = try Diagnostics.run(folder: folder, renderImages: false)
        let fix: JSONValue = ["repair": "keep", "surface": "keep", "fit_to_dimensions": "keep", "straighten": "true",
                              "revolution": "keep", "title": "Enderezar", "reason": "P1 y C1"]
        let provider = ScriptedProvider([
            turn([call("i1", "inspect_print_mesh", ["view": "none"])]),
            turn([call("a1", "apply_print_fix", fix)]),
            turn([call("r1", "report_findings", Self.findings)]),
            turn([], text: "Enderecé caras y agujeros."),
        ])
        let toolbox = AssistantToolbox(context: ctx, photosAllowed: false, editsAllowed: true)
        let report = try await AssistantSession(provider: provider, toolbox: toolbox).review(goal: .improve) { _ in }
        #expect(report?.summary == "ok")
        let intro = await provider.firstUserText
        #expect(intro.contains("Procesamiento con IA"))
        #expect(try folder.readManifest().printPrep?.straighten == true)
        #expect(toolbox.editCount == 1)
    }

    @Test func truncatedToolCallIsAnsweredWithoutRunningIt() async throws {
        let ctx = try Diagnostics.run(folder: try Self.makeSession(), renderImages: false)
        // La respuesta se cortó por el límite de tokens justo en una llamada: sus argumentos pueden estar incompletos.
        var cut = turn([call("t1", "propose_dimension_match", ["dimension_id": "D1", "feature_ids": ["C1"], "explanation": "x"])])
        cut.stop = .maxTokens
        let provider = ScriptedProvider([cut, turn([call("t2", "report_findings", Self.findings)]), turn([], text: "fin")])
        let toolbox = AssistantToolbox(context: ctx, photosAllowed: false)
        let report = try await AssistantSession(provider: provider, toolbox: toolbox).review { _ in }
        let received = await provider.received
        // La llamada cortada recibió su resultado (un error) y NO se ejecutó: no hay propuesta registrada.
        #expect(received[0].map(\.callID) == ["t1"] && received[0][0].isError)
        #expect(report?.dimensionProposals.isEmpty == true)
        #expect(report?.summary == "ok")
    }

    @Test func modelThatForgetsTheReportIsAskedOnce() async throws {
        let ctx = try Diagnostics.run(folder: try Self.makeSession(), renderImages: false)
        let provider = ScriptedProvider([
            turn([], text: "Todo bien."),                                  // termina sin informe estructurado
            turn([call("t1", "report_findings", Self.findings)]),          // tras el recordatorio lo entrega
            turn([], text: "Listo."),
        ])
        let report = try await AssistantSession(provider: provider, toolbox: AssistantToolbox(context: ctx, photosAllowed: false)).review { _ in }
        #expect(report?.summary == "ok")
        let reminders = await provider.userMessages
        #expect(reminders.count == 1)
    }

    @Test func runawayToolUseEndsWithEveryCallAnswered() async throws {
        let ctx = try Diagnostics.run(folder: try Self.makeSession(), renderImages: false)
        // El modelo nunca deja de pedir herramientas.
        let endless = (0..<10).map { turn([call("t\($0)", "check_known_dimensions", [:])]) }
        let provider = ScriptedProvider(endless)
        let events = EventLog()
        let session = AssistantSession(provider: provider, toolbox: AssistantToolbox(context: ctx, photosAllowed: false), maxToolRounds: 2)
        let report = try await session.review { events.append($0) }
        #expect(report == nil)
        let received = await provider.received
        let closed = await provider.closed
        // Rondas 1–4 contestadas por envío normal y la 5.ª cerrada sin enviar: ninguna llamada queda sin resultado.
        #expect(received.count == 4)
        #expect(closed.count == 1 && closed[0].map(\.callID) == ["t4"])
        // Pasado el límite ya no se ejecutan herramientas (salvo el informe).
        #expect(!received[1][0].isError && received[2][0].isError)
        // Se puede seguir preguntando después: la conversación no quedó rota ni "ocupada".
        try await session.ask("¿y ahora?") { _ in }
    }

    @Test func photosPermissionCanChangeMidConversationAndOverviewHasNoTextureWithoutIt() async throws {
        let ctx = try Diagnostics.run(folder: try Self.makeSession(), renderImages: false)
        let toolbox = AssistantToolbox(context: ctx, photosAllowed: true)
        toolbox.photosAllowed = false
        let out = await toolbox.execute(call("p1", "get_photos", ["indices": [1]]))
        #expect(out.parts.allSatisfy { if case .image = $0 { false } else { true } })
        // El informe ya enviado en el primer mensaje no se reenvía entero.
        toolbox.reportAlreadySent = true
        let again = await toolbox.execute(call("d1", "get_diagnostics", [:]))
        #expect(again.parts.count == 1)
        if case .text(let text)? = again.parts.first { #expect(text.count < 200) }
    }

    @Test func injectedHoleAndFloaterAreFlagged() throws {
        let folder = try Self.makeSession()
        let objURL = folder.modelOBJDirectory.appending(path: "baked_mesh.obj")
        var lines = try String(contentsOf: objURL, encoding: .utf8).components(separatedBy: "\n")
        // Hueco: quitar 8 caras contiguas de la cara superior (las primeras de la malla).
        var removed = 0
        lines = lines.filter { line in
            if line.hasPrefix("f "), removed < 8 { removed += 1; return false }
            return true
        }
        // Pieza suelta: un triángulo pequeño lejos de la caja.
        let nVerts = lines.filter { $0.hasPrefix("v ") }.count
        lines += ["v 0.05 0 0", "v 0.051 0 0", "v 0.05 0.001 0", "f \(nVerts + 1) \(nVerts + 2) \(nVerts + 3)"]
        try lines.joined(separator: "\n").write(to: objURL, atomically: true, encoding: .utf8)

        let r = try Diagnostics.run(folder: folder, renderImages: false).report
        #expect(!r.mesh.isWatertight)
        #expect(r.issues.contains { $0.category == "holes" && $0.evidence.contains("H1") })
        #expect(r.issues.contains { $0.category == "floaters" && $0.evidence.contains("K2") })
        #expect(r.mesh.components.first { $0.id == "K2" }?.isFloater == true)
    }

    @Test func photosAreRefusedWhenNotAllowed() async throws {
        let folder = try Self.makeSession()
        let toolbox = AssistantToolbox(context: try Diagnostics.run(folder: folder, renderImages: false), photosAllowed: false)
        let out = await toolbox.execute(call("p", "get_photos", ["indices": [1, 2]]))
        #expect(out.parts.count == 1)
        #expect(toolbox.sentPhotos.isEmpty)
    }
}

final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _texts: [String] = []
    var texts: [String] { lock.withLock { _texts } }
    func append(_ e: AssistantSession.Event) {
        if case .text(let t) = e { lock.withLock { _texts.append(t) } }
    }
}
