import CoreGraphics
import Foundation
import ImageIO
import ScanCore
import simd
import UniformTypeIdentifiers

/// Algo que la IA dejó dicho sobre la pieza (`report_findings`): lo que ve el usuario en «Qué revisar».
public struct AIFinding: Codable, Sendable, Equatable {
    /// critical, warning o info.
    public var severity: String
    public var title: String
    public var recommendation: String
    /// Dónde está (mm, sistema del STL), para señalarlo en el visor.
    public var at: [Double]?

    public init(severity: String, title: String, recommendation: String, at: [Double]? = nil) {
        self.severity = severity; self.title = title; self.recommendation = recommendation; self.at = at
    }
}

public struct RecaptureStep: Codable, Sendable, Equatable {
    public var zone: String
    public var how: String
}

/// Lo último que la IA conectada le dijo al usuario sobre un escaneo (`exports/ai_report.json`).
public struct AIReport: Codable, Sendable, Equatable {
    public var author: String
    public var date: Date
    public var summary: String
    public var findings: [AIFinding]
    public var recapturePlan: [RecaptureStep]

    public init(author: String, date: Date, summary: String, findings: [AIFinding], recapturePlan: [RecaptureStep] = []) {
        self.author = author; self.date = date; self.summary = summary; self.findings = findings; self.recapturePlan = recapturePlan
    }

    public static func url(_ folder: SessionFolder) -> URL { folder.exportsDirectory.appending(path: "ai_report.json") }
    public static func load(_ folder: SessionFolder) -> AIReport? {
        guard let data = try? Data(contentsOf: url(folder)) else { return nil }
        return try? ScanJSON.decoder().decode(AIReport.self, from: data)
    }
}

/// Qué puede hacer una IA conectada, según el usuario (`ai_settings.json`, junto a los escaneos: lo escribe la app y lo lee
/// el servidor MCP en cada llamada).
public struct AIPermissions: Codable, Sendable, Equatable {
    /// Cambiar la pieza (la reconstrucción nunca se toca y todo se puede deshacer) y pedir que se vuelva a procesar.
    public var edits = true
    /// Ver las fotos de la captura.
    public var photos = true
    public init() {}

    public static func url(_ sessionsRoot: URL) -> URL { sessionsRoot.appending(path: "ai_settings.json") }
    public static func load(_ sessionsRoot: URL) -> AIPermissions {
        (try? Data(contentsOf: url(sessionsRoot))).flatMap { try? JSONDecoder().decode(AIPermissions.self, from: $0) } ?? AIPermissions()
    }
    public func save(_ sessionsRoot: URL) throws { try JSONEncoder().encode(self).write(to: Self.url(sessionsRoot), options: .atomic) }
}

/// Herramientas para una IA (las sirve `MCPServer` a cualquier cliente MCP): diagnóstico, medir y mirar fotos, y, con permiso,
/// reparar o rehacer la pieza. Cambian cómo se prepara para imprimir, nunca la reconstrucción, y se pueden deshacer.
public final class AssistantToolbox: @unchecked Sendable {
    public let context: Diagnostics.Context
    /// Permiso para enviar fotos reales de la captura. Se puede cambiar a mitad de conversación (la interfaz lo refleja
    /// al instante: el permiso que vale es el del momento de cada petición de fotos).
    public var photosAllowed: Bool {
        get { lock.withLock { _photosAllowed } }
        set { lock.withLock { _photosAllowed = newValue } }
    }
    private var _photosAllowed: Bool
    /// Permiso para que la IA cambie el modelo por su cuenta (preparación para imprimir, recorte, limpieza de
    /// restos; nunca la reconstrucción, y todo se puede deshacer). Sin él solo propone.
    public var editsAllowed: Bool {
        get { lock.withLock { _editsAllowed } }
        set { lock.withLock { _editsAllowed = newValue } }
    }
    private var _editsAllowed = true
    /// Quién usa las herramientas (Claude, Codex, Gemini…): firma los cambios.
    public var author: String {
        get { lock.withLock { _author } }
        set { lock.withLock { _author = newValue } }
    }
    private var _author = "La IA"
    /// Lo que está mirando la IA (para enseñarlo en vivo en la app).
    public struct Look: Codable, Sendable, Equatable {
        public var photo: Int?
        public var center: [Double]?
        public var radius: Double?
    }
    public var lastLook: Look? { lock.withLock { _lastLook } }
    private var _lastLook: Look?
    func look(photo: Int?, center: SIMD3<Double>?, radius: Double?) {
        lock.withLock { _lastLook = Look(photo: photo, center: center.map { [$0.x, $0.y, $0.z] }, radius: radius) }
    }
    /// Resultado de la última herramienta en palabras para el usuario (nil si no hay nada que contar).
    public var outcome: String? { lock.withLock { _outcome } }
    private var _outcome: String?
    func tell(_ text: String) { lock.withLock { _outcome = text } }
    public func clearLook() { lock.withLock { _lastLook = nil; _outcome = nil } }
    /// Avance de una herramienta larga.
    public var onProgress: (@Sendable (String) -> Void)? {
        get { lock.withLock { _onProgress } }
        set { lock.withLock { _onProgress = newValue } }
    }
    private var _onProgress: (@Sendable (String) -> Void)?
    private let lock = NSLock()

    public init(context: Diagnostics.Context, photosAllowed: Bool, editsAllowed: Bool = true) {
        self.context = context
        self._photosAllowed = photosAllowed
        self._editsAllowed = editsAllowed
    }

    // MARK: - Definiciones (esquemas estrictos)

    static let empty: JSONValue = ["type": "object", "properties": [:], "required": [], "additionalProperties": false]

    public static var specs: [ToolSpec] {
        let views = JSONValue.array(ViewRenderer.View.allCases.map { .string($0.rawValue) })
        let modes = JSONValue.array([ViewRenderer.Mode.texture, .shaded, .coverage, .features].map { .string($0.rawValue) })
        return [
            ToolSpec(name: "get_diagnostics",
                     description: "Devuelve el informe de diagnóstico completo en JSON (mm, sistema de impresión con Z arriba): captura, reconstrucción, escala, malla (huecos H*, componentes K*), rasgos (planos P*, cilindros C*), cobertura (zonas Z*), cotas conocidas (D*) y problemas detectados por reglas (I*).",
                     inputSchema: empty),
            ToolSpec(name: "get_session_context",
                     description: "Resumen de todo lo que sabe la app de esta sesión: cómo se capturó (modo, pasadas, resolución, ISO y exposición, fotos excluidas y por qué, máscaras, LiDAR), la escala (cada fuente con su incertidumbre y cuánto difieren), el proceso automático (pasos, tiempos, avisos), el recorte y el STL. Ya va en el primer mensaje; úsala si algo cambió.",
                     inputSchema: empty),
            ToolSpec(name: "render_view",
                     description: "Renderiza la pieza desde una vista. Modos: texture (color real), shaded (forma), coverage (rojo = ninguna cámara, naranja = 1–2, verde = 3+), features (planos en azul, cilindros en violeta, con IDs).",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["view", "mode"],
                                   "properties": ["view": ["type": "string", "enum": views], "mode": ["type": "string", "enum": modes]]]),
            ToolSpec(name: "list_photos",
                     description: "Lista las fotos de la captura: índice, desde dónde mira a la pieza (azimut y elevación, los mismos ángulos que view_part: 0 = frente −Y, 90 = derecha +X, 180 = detrás +Y, 270 = izquierda −X), nitidez relativa, si tiene LiDAR y si está excluida (con motivo).",
                     inputSchema: empty),
            ToolSpec(name: "get_photos",
                     description: "Devuelve hasta 6 fotos reales de la captura (reducidas a 1280 px) por índice, para revisar reflejos, desenfoque, iluminación o el fondo.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["indices"],
                                   "properties": ["indices": ["type": "array", "items": ["type": "integer"], "maxItems": 6]]]),
            ToolSpec(name: "measure_features",
                     description: "Mide entre dos rasgos detectados (IDs P* o C*): espesor entre planos paralelos, distancia y ángulo entre ejes de cilindros, o distancia de un eje a un plano. Resultado en mm.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["a", "b"],
                                   "properties": ["a": ["type": "string"], "b": ["type": "string"]]]),
            ToolSpec(name: "check_known_dimensions",
                     description: "Comprueba las cotas conocidas del usuario contra la malla: medida, desvío y estado (ok, outOfTolerance, unresolved).",
                     inputSchema: empty),
            ToolSpec(name: "report_findings",
                     description: "Deja en ReconStudio lo que el usuario tiene que saber al terminar: un resumen y la lista «Qué revisar» (lo que has supuesto, lo que las fotos no enseñan, lo que no quedó bien y conviene corregir a mano, con su sitio en mm si lo tiene) y, si merece la pena, qué volver a fotografiar. Sustituye a la anterior. Llámala al final.",
                     inputSchema: [
                        "type": "object", "additionalProperties": false, "required": ["summary", "findings"],
                        "properties": [
                            "summary": ["type": "string", "description": "Una o dos frases, sin tecnicismos"],
                            "findings": ["type": "array", "items": [
                                "type": "object", "additionalProperties": false, "required": ["severity", "title", "recommendation"],
                                "properties": ["severity": ["type": "string", "enum": ["critical", "warning", "info"]], "title": ["type": "string"],
                                               "recommendation": ["type": "string", "description": "Qué hacer, concreto"],
                                               "at": ["type": "array", "items": ["type": "number"], "minItems": 3, "maxItems": 3, "description": "mm, sistema del STL"]],
                            ]],
                            "recapture_plan": ["type": "array", "items": [
                                "type": "object", "additionalProperties": false, "required": ["zone", "how"],
                                "properties": ["zone": ["type": "string"], "how": ["type": "string"]],
                            ]],
                        ],
                     ]),
        ] + editSpecs + fidelitySpecs + modelingSpecs
    }

    // MARK: - Ejecución

    public func execute(_ call: ToolCall) async -> ToolOutput {
        do {
            let parts = try await run(call.name, call.arguments)
            // Contestar nada deja a la IA sin saber si la pieza no tiene o es que pidió mal.
            guard !parts.isEmpty else { throw ToolError.badArguments("con esos argumentos no hay nada que dar") }
            return ToolOutput(callID: call.id, name: call.name, parts: parts)
        } catch {
            return ToolOutput(callID: call.id, name: call.name, parts: [.text("Error: \(error.localizedDescription)" + Self.missingHint(call, error))], isError: true)
        }
    }

    /// Si pidió mal, qué le falta.
    static func missingHint(_ call: ToolCall, _ error: any Error) -> String {
        guard case ToolError.badArguments = error, let schema = specs.first(where: { $0.name == call.name })?.inputSchema else { return "" }
        let missing = (schema["required"]?.array ?? []).compactMap(\.string).filter { call.arguments[$0] == nil }
        let unknown = (call.arguments.object ?? [:]).keys.filter { schema["properties"]?[$0] == nil }.sorted()
        return (missing.isEmpty ? "" : ". Faltan: \(missing.joined(separator: ", "))") + (unknown.isEmpty ? "" : ". No existen: \(unknown.joined(separator: ", "))")
    }

    /// El diagnóstico con el que se compara: con el borrador, las cámaras recolocadas al ajustarlo.
    var current: Diagnostics.Context {
        guard PrintPart.checkingDraft, let manifest = try? context.folder.readManifest(), let data = try? Data(contentsOf: context.folder.posesURL),
              let poses = try? ScanJSON.decoder().decode(PoseFile.self, from: data) else { return context }
        var c = context
        c.cameras = Diagnostics.cameras(folder: context.folder, manifest: manifest, poses: poses, frame: context.frame, refined: true).0
        return c
    }

    func run(_ name: String, _ args: JSONValue) async throws -> [ContentPart] {
        // «mesh: draft»: la misma herramienta, mirando el borrador en vez de la pieza que se imprime.
        if name != "section_part", !PrintPart.checkingDraft, args["mesh"]?.string == "draft" {
            guard try ModelWorkshop.current(folder: context.folder) != nil else { throw ToolError.badArguments("no hay borrador (build_model)") }
            let parts = try await PrintPart.$checkingDraft.withValue(true) { try await run(name, args) }
            return [.text("BORRADOR (aún no se imprime):")] + parts
        }
        if let parts = try await runEdit(name, args) { return parts }
        if let parts = try await runFidelity(name, args) { return parts }
        if let parts = try await runModeling(name, args) { return parts }
        let report = context.report
        switch name {
        case "get_diagnostics":
            return [.text(try Self.compactJSON(report))]

        case "render_view":
            guard let view = args["view"]?.string.flatMap(ViewRenderer.View.init),
                  let mode = args["mode"]?.string.flatMap(ViewRenderer.Mode.init) else { throw ToolError.badArguments("view/mode") }
            if mode == .coverage, context.scene.triangleViews == nil { throw ToolError.badArguments("no hay datos de cobertura (faltan poses)") }
            let image = try ViewRenderer.render(context.scene, view: view, mode: mode)
            return [.text("Vista \(view.displayName), modo \(mode.rawValue)."), .image(try Self.png(image), mediaType: "image/png")]

        case "list_photos":
            let manifest = try context.folder.readManifest()
            let q = manifest.shots.compactMap { context.folder.readMeta(index: $0.index)?.quality?.laplacianVariance }.sorted()
            let median = q.isEmpty ? 0 : q[q.count / 2]
            let bounds = context.scene.mesh.bounds, middle = SIMD3<Double>((bounds.min + bounds.max) / 2)
            let lines = manifest.shots.map { s -> String in
                let sharp = context.folder.readMeta(index: s.index)?.quality.map { median > 0 ? String(format: "%.0f%%", $0.laplacianVariance / median * 100) : "?" } ?? "?"
                let from = context.cameras.first { $0.shotIndex == s.index }.map { c -> String in
                    let d = c.center - middle
                    let az = (atan2(d.x, -d.y) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360), el = asin(d.z / max(simd_length(d), 1e-9)) * 180 / .pi
                    return String(format: "azimut=%.0f° elevación=%.0f°", az, el)
                } ?? "SIN ALINEAR"
                return "#\(s.index) \(from) nitidez=\(sharp)"
                    + (s.depthFile != nil ? " " + manifest.depthSource(of: s).displayName : "") + (s.excluded ? " EXCLUIDA(\(s.exclusionReason ?? ""))" : "")
            }
            return [.text(lines.joined(separator: "\n"))]

        case "get_photos":
            guard photosAllowed else {
                return [.text("El usuario no permite enviar fotos de la captura. Usa render_view y las métricas.")]
            }
            let indices = try Self.photoIndices(args)
            let manifest = try context.folder.readManifest()
            var parts: [ContentPart] = []
            for i in indices {
                guard let shot = manifest.shot(index: i) else { parts.append(.text("#\(i): no existe")); continue }
                parts.append(.text("Foto #\(i) (anillo \(shot.ring.rawValue)\(shot.excluded ? ", excluida" : "")):"))
                parts.append(.image(try Self.photoJPEG(try context.folder.resolve(shot.frameFile)), mediaType: "image/jpeg"))
            }
            return parts

        case "measure_features":
            guard let a = args["a"]?.string, let b = args["b"]?.string else { throw ToolError.badArguments("a/b") }
            return [.text(try measure(a, b, features: report.features))]

        case "check_known_dimensions":
            return [.text(try Self.compactJSON(report.knownDimensions))]

        case "get_session_context":
            return [.text(Self.sessionBrief(context))]

        case "report_findings":
            let findings: [AIFinding] = (args["findings"]?.array ?? []).map {
                let at = $0["at"]?.array?.compactMap(\.double)
                return AIFinding(severity: $0["severity"]?.string ?? "info", title: $0["title"]?.string ?? "", recommendation: $0["recommendation"]?.string ?? "",
                                 at: at?.count == 3 ? at : nil)
            }
            let plan = (args["recapture_plan"]?.array ?? []).map { RecaptureStep(zone: $0["zone"]?.string ?? "", how: $0["how"]?.string ?? "") }
            let report = AIReport(author: author, date: Date(), summary: args["summary"]?.string ?? "", findings: findings, recapturePlan: plan)
            try ScanJSON.encoder().encode(report).write(to: AIReport.url(context.folder), options: .atomic)
            return [.text("Guardado: el usuario lo ve en ReconStudio, panel IA › Qué revisar.")]

        default:
            throw ToolError.badArguments("herramienta desconocida \(name)")
        }
    }

    func measure(_ a: String, _ b: String, features: MeshFeatures) throws -> String {
        let planes = Dictionary(uniqueKeysWithValues: features.planes.map { ($0.id, $0) })
        let cyls = Dictionary(uniqueKeysWithValues: features.cylinders.map { ($0.id, $0) })
        if let pa = planes[a], let pb = planes[b] {
            let angle = acos(min(1, abs(simd_dot(pa.normal.simd, pb.normal.simd)))) * 180 / .pi
            if let t = FeatureExtractor.distance(between: pa, and: pb) {
                return String(format: "%@–%@: caras paralelas (%.1f°), espesor %.3f mm", a, b, angle, t)
            }
            return String(format: "%@–%@: no son paralelas (forman %.1f°)", a, b, angle)
        }
        if let ca = cyls[a], let cb = cyls[b] {
            let angle = acos(min(1, abs(simd_dot(ca.axis.simd, cb.axis.simd)))) * 180 / .pi
            let d = ca.center.simd - cb.center.simd
            let perp = simd_length(d - simd_dot(d, ca.axis.simd) * ca.axis.simd)
            return String(format: "%@ (Ø%.3f) – %@ (Ø%.3f): ejes a %.3f mm (perpendicular al eje de %@), ángulo entre ejes %.1f°",
                          a, ca.diameter, b, cb.diameter, perp, a, angle)
        }
        if let (p, c) = planes[a].flatMap({ p in cyls[b].map { (p, $0) } }) ?? planes[b].flatMap({ p in cyls[a].map { (p, $0) } }) {
            let dist = abs(simd_dot(p.normal.simd, c.center.simd) - p.offset)
            let angle = asin(min(1, abs(simd_dot(p.normal.simd, c.axis.simd)))) * 180 / .pi
            return String(format: "Eje de %@ (Ø%.3f) a la cara %@: %.3f mm (centro del cilindro); el eje forma %.1f° con la cara",
                          c.id, c.diameter, p.id, dist, angle)
        }
        throw ToolError.badArguments("rasgos no encontrados: \(a), \(b)")
    }

    // MARK: - Utilidades

    enum ToolError: Error, LocalizedError {
        case badArguments(String)
        var errorDescription: String? { if case .badArguments(let m) = self { "argumentos no válidos: \(m)" } else { nil } }
    }

    static func photoIndices(_ args: JSONValue) throws -> ArraySlice<Int> {
        let indices = (args["indices"]?.array ?? []).compactMap(\.int).prefix(6)
        guard !indices.isEmpty else { throw ToolError.badArguments("indices: di qué fotos (hasta 6; list_photos las enumera)") }
        return indices
    }

    static func compactJSON<T: Encodable>(_ value: T) throws -> String {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        return String(decoding: try e.encode(value), as: UTF8.self)
    }

    static func png(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw ToolError.badArguments("png")
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw ToolError.badArguments("png") }
        return data as Data
    }

    /// Foto girada a vertical y reducida a 1280 px (JPEG 0,85): suficiente para ver reflejos y desenfoque, barata en tokens.
    static func photoJPEG(_ url: URL, maxSide: Int = 1280) throws -> Data {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxSide,
              ] as CFDictionary) else { throw ToolError.badArguments("no se pudo leer \(url.lastPathComponent)") }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw ToolError.badArguments("jpeg")
        }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw ToolError.badArguments("jpeg") }
        return data as Data
    }
}

// MARK: - Contexto de la sesión

extension AssistantToolbox {
    /// Todo lo que la app sabe de la sesión, en texto compacto: va en el primer mensaje para que el modelo no tenga que
    /// adivinar cómo se capturó, de dónde sale la escala ni qué hizo el proceso automático.
    public static func sessionBrief(_ context: Diagnostics.Context) -> String {
        let folder = context.folder
        guard let m = try? folder.readManifest() else { return "No se pudo leer session.json." }
        var lines: [String] = []
        func pct(_ r: Double) -> String { ScalePrecision.percent(r) }

        lines.append("## Captura")
        if let g = m.guided {
            let flipped = g.passes.filter(\.flipped).count
            var t = "- Modo guiado (ARKit): \(g.passes.count) pasada(s)"
            if g.passes.count > 1 { t += flipped > 0 ? ", \(flipped) con la pieza volteada" : ", sin voltear (una interrupción abrió otra pasada)" }
            lines.append(t)
            for p in g.passes {
                lines.append(String(format: "  - Pasada %d%@: %d de %d puntos de la cúpula; pieza estimada Ø %.0f mm × %.0f mm%@",
                                    p.id, p.flipped ? " (volteada)" : "", p.capturedTargets.count, p.targetsTotal,
                                    p.radius * 2000, p.height * 1000,
                                    p.tableHeight == nil ? "; el iPhone NO midió la mesa" : ""))
            }
        } else {
            lines.append("- Modo manual (foto a foto, \(m.captureMode.rawValue))")
        }
        let active = m.activeShots.count, excluded = m.shots.filter(\.excluded)
        lines.append("- Fotos: \(m.shots.count) (\(active) activas, \(excluded.count) excluidas)")
        let reasons = Dictionary(grouping: excluded, by: { ($0.exclusionReason ?? "sin motivo").components(separatedBy: " (").first ?? "" })
        for (reason, shots) in reasons.sorted(by: { $0.value.count > $1.value.count }) {
            lines.append("  - \(shots.count) × \(reason): \(shots.map { String($0.index) }.joined(separator: ", "))")
        }
        if let size = m.shots.first?.imageSize {
            lines.append(String(format: "- Resolución: %d × %d (%.0f MP)", size.width, size.height, Double(size.width * size.height) / 1e6))
        }
        let focals = m.activeShots.compactMap { s -> Double? in
            guard let k = s.intrinsics else { return nil }
            return k.fx / Double(max(k.referenceSize.width, k.referenceSize.height, 1))
        }
        if focals.count >= 10, let lo = focals.min(), let hi = focals.max(), lo > 0 {
            lines.append(String(format: "- Focal entre fotos (ARKit): varía %.1f %% (al reenfocar a distancias distintas la lente cambia de focal; por encima de ~1,5 %% afecta a la precisión)", (hi / lo - 1) * 100))
        }
        lines.append("- Máscaras de Vision: \(m.shots.filter { $0.maskFile != nil }.count) · profundidad: " + (m.depthSourcesUsed.isEmpty ? "ninguna" : m.depthSourcesUsed.map { source in "\(source.displayName) \(m.shots.filter { m.depthSource(of: $0) == source }.count)" }.joined(separator: ", ")))
        if let st = m.stereoScale {
            let current = m.effectiveScale.factor
            lines.append(String(format: "- Comprobación con la profundidad estéreo: escala ×%.5f (dispersión %.1f %%)", st.factor, st.relativeMAD * 100)
                         + (current > 0 ? String(format: ", %+.1f %% respecto a la vigente", (st.factor / current - 1) * 100) : "")
                         + ". Solo es una comprobación: aún no se sabe cuánto acierta la cámara doble a esta distancia.")
        }
        if let c = m.camera {
            let iso = Int(c.iso.rounded())
            lines.append(String(format: "- Exposición bloqueada: ISO %d, 1/%.0f s%@", iso, 1 / max(c.exposureDurationSeconds, 1e-4),
                                iso > 1600 ? " → MUY POCA LUZ (ruido: peor textura y peor aislamiento de la pieza)" : iso > 800 ? " → luz justa" : ""))
        }
        lines.append("- Captura terminada en el iPhone: \(m.captureFinishedAt == nil ? "no" : "sí")")

        lines.append("\n## Escala (mm = modelo × 1000 × factor)")
        let eff = m.effectiveScale
        if let precision = ScalePrecision.estimate(m) {
            let longest = context.report.mesh.boundsMax.simd - context.report.mesh.boundsMin.simd
            lines.append("- Vigente: \(eff.source.rawValue) ×\(String(format: "%.5f", eff.factor)) · precisión \(precision.describe(longestSide: max(longest.x, longest.y, longest.z))) · \(precision.basis)")
        } else {
            lines.append("- Sin escala métrica (las medidas no son milímetros reales)")
        }
        for other in m.availableScales where other.source != eff.source {
            let d = m.scaleDifference(other.source, eff.source) ?? 0
            let expected = ScalePrecision.expectedDifference(other.source, eff.source, in: m) ?? 0.02
            lines.append("- \(other.source.rawValue): ×\(String(format: "%.5f", other.factor)) · difiere \(pct(d)) (esperable hasta \(pct(expected)))\(d > expected ? " → NO CUADRA" : "")")
        }
        if let e = m.markerScale {
            let measured = e.sheet.isMeasured ? String(format: "medida con calibre A–B %.2f / C–D %.2f mm", e.sheet.measuredHorizontalMillimeters ?? 0, e.sheet.measuredVerticalMillimeters ?? 0) : "SIN medir (se asume impresión al 100 %)"
            lines.append(String(format: "- Hoja: %d marcadores en %d fotos · residuo %.2f mm RMS (máx %.2f) · deformación H/V %@ · %@",
                                e.markersUsed, e.shotsUsed, e.residualRMSMillimeters, e.residualMaxMillimeters,
                                e.anisotropy.map { pct($0) } ?? "—", measured))
            if let c = e.checks {
                lines.append(String(format: "  Puntos de chequeo (escala recalculada apartando %d pares de marcadores opuestos y medida con ellos): error de escala %@ RMS (máx %@), marcadores apartados a %.2f mm RMS (máx %.2f) de su sitio",
                                    c.pairs, pct(c.scaleRMS), pct(c.scaleMax), c.positionRMSMillimeters, c.positionMaxMillimeters))
            }
        }
        if let a = m.arkitScale {
            lines.append(String(format: "- ARKit: %d tomas · dispersión %@ · residuo de trayectoria %.1f mm", a.shotsUsed, pct(a.relativeMAD), a.residualRMSMillimeters))
        }
        if let c = m.calibration { lines.append(String(format: "- Calibre: %.2f mm medidos entre dos puntos", c.measuredMillimeters)) }

        if let auto = AutoPipeline.loadReport(folder) {
            lines.append("\n## Proceso automático (\(auto.succeeded ? "terminado" : "falló: " + (auto.error ?? "")))")
            lines.append("- Ajustes: \(auto.settings)")
            for step in auto.steps {
                lines.append(String(format: "- %@: %@ (%.0f s)%@", step.stage.displayName, step.status, step.seconds, step.detail.map { " · " + $0 } ?? ""))
            }
            for w in auto.warnings { lines.append("- Aviso: \(w)") }
            if let stl = auto.stl {
                lines.append(String(format: "- STL: %.1f × %.1f × %.1f mm · %d triángulos · recortada: %@ · orientación: %@",
                                    stl.sizeMillimeters[0], stl.sizeMillimeters[1], stl.sizeMillimeters[2], stl.triangles,
                                    stl.cropped ? "sí" : "no", stl.orientation))
            }
        }
        if let crop = CropVolume.load(folder) {
            let cut = crop.planes.isEmpty ? "ninguno (no hay mesa ni hoja: la base no se corta)" : "\(crop.planes.count) plano(s) de apoyo"
            lines.append("\n## Recorte de la pieza\n- \(crop.enabled ? "Activado" : "Desactivado por el usuario") · corte de la base: \(cut)")
        }
        if let data = try? Data(contentsOf: folder.exportsDirectory.appending(path: "print_check.json")),
           let check = try? ScanJSON.decoder().decode(MeshRepair.PrintCheck.self, from: data) {
            lines.append("\n## Comprobación para imprimir (\(check.isPrintReady ? "lista" : "NO lista"))")
            for issue in check.issues { lines.append("- [\(issue.severity.rawValue)] \(issue.message)") }
            for r in check.thinRegions.prefix(5) {
                lines.append(String(format: "- %@: pared de %.2f mm (mediana %.2f) en (%.0f, %.0f, %.0f) mm, %.0f mm²",
                                    r.id, r.minThickness, r.medianThickness, r.thinnestPoint.x, r.thinnestPoint.y, r.thinnestPoint.z, r.area))
            }
        }
        if let prep = PrintPrepReport.load(folder) {
            lines.append("\n## Preparación para imprimir (lo que lleva el STL)")
            if let masking = prep.objectMasking {
                lines.append(masking ? "- Reconstruida CON el recorte automático de RealityKit: la superficie suele salir inflada 0,4–0,8 mm (validado con escenas sintéticas)."
                                     : "- Reconstruida SIN el recorte de RealityKit (malla acotada a la pieza): superficie ±0,05 mm en escenas sintéticas.")
            }
            if let r = prep.repair {
                lines.append("- Reparada: \(r.holesFilled) huecos tapados, \(r.holesLeft) sin tapar, \(r.floatersRemoved) piezas sueltas fuera, \(r.watertight ? "cerrada" : "abierta")")
            }
            if abs(prep.surfaceOffset) >= 0.01 {
                lines.append(String(format: "- Superficie desplazada %.2f mm hacia dentro (%@)", prep.surfaceOffset, prep.surfaceSource ?? ""))
            }
            if let fit = prep.fit {
                lines.append(String(format: "- Ajuste a cotas: escala %.4f (σ %.4f), inflado %.2f mm (σ %.2f), error RMS %.2f → %.2f mm",
                                    fit.scale, fit.scaleSigma, fit.offset, fit.offsetSigma, fit.rmsBefore, fit.rmsAfter))
            }
            for d in prep.dimensions {
                lines.append("- Cota \(d.id) «\(d.name)»: nominal \(String(format: "%.2f", d.nominal)) ± \(String(format: "%.2f", d.tolerance)); malla \(d.before.map { String(format: "%.2f", $0) } ?? "—") → STL \(d.after.map { String(format: "%.2f", $0) } ?? "—")")
            }
            if let snap = prep.straighten { lines.append("- Enderezado: \(snap.changes.count) rasgos, máx. \(String(format: "%.2f", snap.maxDisplacement)) mm") }
            lines.append("- Ajustes: reparar \(prep.prep.repair), superficie \(prep.prep.surface), ajustar a cotas \(prep.prep.fitToDimensions), enderezar \(prep.prep.straighten)")
        }
        if let ref = ReferencePart.load(folder) {
            lines.append("\n## Comparación con la pieza de referencia impresa (diseño 70 × 45 × 12, Ø10, Ø16 × 14; incluye el error de la impresora)")
            for m in ref.measures {
                lines.append("- \(m.name): diseño \(String(format: "%.2f", m.nominal)) → escaneo \(m.measured.map { String(format: "%.2f", $0) } ?? "sin detectar")\(m.deviation.map { String(format: " (%+.2f)", $0) } ?? "")")
            }
            if let e = ref.meanAbsoluteError { lines.append(String(format: "- Error medio %.2f mm", e)) }
        }
        if !m.knownDimensions.isEmpty {
            lines.append("\n## Cotas que dio el usuario: \(m.knownDimensions.count) (ver check_known_dimensions)")
        }
        return lines.joined(separator: "\n")
    }
}

