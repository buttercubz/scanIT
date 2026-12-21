import CoreGraphics
import Foundation
import ImageIO
import ScanCore
import simd
import UniformTypeIdentifiers

/// Hallazgo estructurado del asistente (herramienta `report_findings`).
public struct AssistantFinding: Codable, Sendable, Equatable {
    public var severity: String
    public var category: String
    public var title: String
    public var evidence: [String]
    public var recommendation: String
}

public struct RecaptureStep: Codable, Sendable, Equatable {
    public var zone: String
    public var how: String
}

/// Propuesta de emparejar una cota conocida con rasgos detectados; el usuario la confirma.
public struct DimensionMatchProposal: Codable, Sendable, Equatable, Identifiable {
    public var id: String { dimensionID + ":" + featureIDs.joined(separator: ",") }
    public var dimensionID: String
    public var featureIDs: [String]
    public var explanation: String
}

/// Algo que el asistente propone CAMBIAR en la sesión. No se aplica solo: la app lo enseña con un botón «Aplicar».
public struct ProposedAction: Codable, Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        /// Recalcular la escala por la hoja con las medidas A–B/C–D guardadas.
        case recalculateScaleWithSheet = "recalculate_scale_with_sheet"
        /// Usar otra fuente de escala (`value`: markers, lidar, caliper, arkit).
        case preferScaleSource = "prefer_scale_source"
        /// Aislar la pieza del entorno (`value`: true/false).
        case setCrop = "set_crop"
        /// Apoyarla como estaba sobre la hoja (`value`: true/false).
        case setAlignToSheet = "set_align_to_sheet"
        /// Excluir fotos (`value`: índices separados por comas) y volver a procesar.
        case excludePhotos = "exclude_photos"
        /// Volver a procesar con otro detalle (`value`: reduced, medium, full, raw).
        case reprocess
        /// Compensar la superficie inflada al preparar para imprimir (`value`: auto, off o mm hacia dentro, p. ej. 0.3).
        case setSurfaceCompensation = "set_surface_compensation"
        /// Aplanar caras y redondear agujeros/resaltes (`value`: true/false).
        case setStraighten = "set_straighten"
        /// Ajustar escala y superficie a las cotas del calibre (`value`: true/false).
        case setFitToDimensions = "set_fit_to_dimensions"
    }

    public var id: String { kind.rawValue + ":" + value }
    public var kind: Kind
    public var title: String
    public var reason: String
    public var value: String
}

/// `exports/assistant_report.json`
public struct AssistantReport: Codable, Sendable {
    public var provider: ProviderID
    public var model: String
    public var createdAt: Date
    public var summary: String
    public var findings: [AssistantFinding]
    public var recapturePlan: [RecaptureStep]
    public var dimensionProposals: [DimensionMatchProposal]
    public var usage: TokenUsage
    public var costUSD: Double?
    public var photosSent: [Int]
    public var imagesSent: Int
    /// Cambios propuestos (informes anteriores no los traen).
    public var actions: [ProposedAction]?
}

/// Herramientas que el asistente puede llamar: de diagnóstico (solo lectura) y, con permiso, de reparación
/// (`AssistantEdits.swift`): cambian cómo se prepara la pieza para imprimir, nunca la reconstrucción, y se pueden deshacer.
public final class AssistantToolbox: @unchecked Sendable {
    public let context: Diagnostics.Context
    /// Permiso para enviar fotos reales de la captura. Se puede cambiar a mitad de conversación (la interfaz lo refleja
    /// al instante: el permiso que vale es el del momento de cada petición de fotos).
    public var photosAllowed: Bool {
        get { lock.withLock { _photosAllowed } }
        set { lock.withLock { _photosAllowed = newValue } }
    }
    private var _photosAllowed: Bool
    /// Permiso para que el asistente cambie el modelo por su cuenta (preparación para imprimir, recorte, limpieza de
    /// restos; nunca la reconstrucción, y todo se puede deshacer). Sin él solo propone.
    public var editsAllowed: Bool {
        get { lock.withLock { _editsAllowed } }
        set { lock.withLock { _editsAllowed = newValue } }
    }
    private var _editsAllowed = true
    /// Cambios aplicados en esta conversación: la app rehace el STL y el visor al terminar.
    public var editCount: Int { lock.withLock { _editCount } }
    private var _editCount = 0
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
    public func clearLook() { lock.withLock { _lastLook = nil } }
    /// Avance de una herramienta larga.
    public var onProgress: (@Sendable (String) -> Void)? {
        get { lock.withLock { _onProgress } }
        set { lock.withLock { _onProgress = newValue } }
    }
    private var _onProgress: (@Sendable (String) -> Void)?
    func markEdited() { lock.withLock { _editCount += 1 } }
    func bumpImages() { lock.withLock { imagesSent += 1 } }
    /// El informe de diagnóstico ya viaja en el primer mensaje de la revisión.
    public var reportAlreadySent: Bool {
        get { lock.withLock { _reportAlreadySent } }
        set { lock.withLock { _reportAlreadySent = newValue } }
    }
    private var _reportAlreadySent = false
    private let lock = NSLock()
    private(set) var findings: (summary: String, items: [AssistantFinding], plan: [RecaptureStep])?
    private(set) var proposals: [DimensionMatchProposal] = []
    private(set) var actions: [ProposedAction] = []
    private(set) var photosSent: [Int] = []
    private(set) var imagesSent = 0

    public init(context: Diagnostics.Context, photosAllowed: Bool, editsAllowed: Bool = true) {
        self.context = context
        self._photosAllowed = photosAllowed
        self._editsAllowed = editsAllowed
    }

    public var reportedFindings: (summary: String, items: [AssistantFinding], plan: [RecaptureStep])? { lock.withLock { findings } }
    public var dimensionProposals: [DimensionMatchProposal] { lock.withLock { proposals } }
    public var proposedActions: [ProposedAction] { lock.withLock { actions } }
    public var sentPhotos: [Int] { lock.withLock { photosSent } }
    public var sentImages: Int { lock.withLock { imagesSent } }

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
                     description: "Lista las fotos de la captura: índice, anillo, guiñada, inclinación, nitidez relativa, si tiene LiDAR y si está excluida (con motivo).",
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
            ToolSpec(name: "propose_dimension_match",
                     description: "Propone qué rasgo(s) corresponden a una cota conocida sin referencias (p. ej. D2 ↔ C1). No cambia nada: el usuario confirma la propuesta en la app.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["dimension_id", "feature_ids", "explanation"],
                                   "properties": ["dimension_id": ["type": "string"],
                                                  "feature_ids": ["type": "array", "items": ["type": "string"]],
                                                  "explanation": ["type": "string"]]]),
            ToolSpec(name: "propose_action",
                     description: "Propone un cambio que la app puede aplicar con un clic (el usuario decide). kind y value: recalculate_scale_with_sheet (value \"\"), prefer_scale_source (value markers | lidar | caliper | arkit), set_crop (value true | false), set_align_to_sheet (value true | false), exclude_photos (value índices separados por comas, p. ej. \"28,32,33\"), reprocess (value reduced | medium | full | raw), set_surface_compensation (value auto | off | mm hacia dentro, p. ej. \"0.3\"), set_straighten (value true | false: aplanar caras y redondear agujeros al preparar para imprimir), set_fit_to_dimensions (value true | false). title: frase corta de lo que hará; reason: por qué, citando IDs o datos.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["kind", "title", "reason", "value"],
                                   "properties": ["kind": ["type": "string", "enum": .array(ProposedAction.Kind.allCases.map { .string($0.rawValue) })],
                                                  "title": ["type": "string"], "reason": ["type": "string"], "value": ["type": "string"]]]),
            ToolSpec(name: "report_findings",
                     description: "Entrega el informe final: resumen, hallazgos priorizados (cada uno con evidencia citando IDs y una recomendación concreta) y plan de recaptura. Llámala una sola vez, al final.",
                     inputSchema: [
                        "type": "object", "additionalProperties": false, "required": ["summary", "findings", "recapture_plan"],
                        "properties": [
                            "summary": ["type": "string"],
                            "findings": ["type": "array", "items": [
                                "type": "object", "additionalProperties": false,
                                "required": ["severity", "category", "title", "evidence", "recommendation"],
                                "properties": [
                                    "severity": ["type": "string", "enum": ["critical", "warning", "info"]],
                                    "category": ["type": "string", "enum": ["coverage", "holes", "floaters", "capture", "lighting", "surface",
                                                                            "reconstruction", "scale", "dimensions"]],
                                    "title": ["type": "string"],
                                    "evidence": ["type": "array", "items": ["type": "string"]],
                                    "recommendation": ["type": "string"],
                                ],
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
            return ToolOutput(callID: call.id, name: call.name, parts: parts)
        } catch {
            return ToolOutput(callID: call.id, name: call.name, parts: [.text("Error: \(error.localizedDescription)")], isError: true)
        }
    }

    func run(_ name: String, _ args: JSONValue) async throws -> [ContentPart] {
        if let parts = try await runEdit(name, args) { return parts }
        if let parts = try await runFidelity(name, args) { return parts }
        if let parts = try await runModeling(name, args) { return parts }
        let report = context.report
        switch name {
        case "get_diagnostics":
            // Reenviarlo duplicaría ~25 000 tokens que el modelo ya tiene delante.
            if reportAlreadySent { return [.text("El informe completo ya está en el primer mensaje de esta conversación y no ha cambiado.")] }
            return [.text(try Self.compactJSON(report))]

        case "render_view":
            guard let view = args["view"]?.string.flatMap(ViewRenderer.View.init),
                  let mode = args["mode"]?.string.flatMap(ViewRenderer.Mode.init) else { throw ToolError.badArguments("view/mode") }
            if mode == .coverage, context.scene.triangleViews == nil { throw ToolError.badArguments("no hay datos de cobertura (faltan poses)") }
            let image = try ViewRenderer.render(context.scene, view: view, mode: mode)
            lock.withLock { imagesSent += 1 }
            return [.text("Vista \(view.displayName), modo \(mode.rawValue)."), .image(try Self.png(image), mediaType: "image/png")]

        case "list_photos":
            let manifest = try context.folder.readManifest()
            let q = manifest.shots.compactMap { context.folder.readMeta(index: $0.index)?.quality?.laplacianVariance }.sorted()
            let median = q.isEmpty ? 0 : q[q.count / 2]
            let lines = manifest.shots.map { s -> String in
                let sharp = context.folder.readMeta(index: s.index)?.quality.map { median > 0 ? String(format: "%.0f%%", $0.laplacianVariance / median * 100) : "?" } ?? "?"
                return "#\(s.index) anillo=\(s.ring.rawValue) guiñada=\(s.yawDegrees.map { String(format: "%.0f°", $0) } ?? "?") "
                    + "inclinación=\(s.pitchDegrees.map { String(format: "%.0f°", $0) } ?? "?") nitidez=\(sharp)"
                    + (s.depthFile != nil ? " " + manifest.depthSource(of: s).displayName : "") + (s.excluded ? " EXCLUIDA(\(s.exclusionReason ?? ""))" : "")
            }
            return [.text(lines.joined(separator: "\n"))]

        case "get_photos":
            guard photosAllowed else {
                return [.text("El usuario no permite enviar fotos de la captura. Usa render_view y las métricas.")]
            }
            let indices = (args["indices"]?.array ?? []).compactMap(\.int).prefix(6)
            let manifest = try context.folder.readManifest()
            var parts: [ContentPart] = []
            for i in indices {
                guard let shot = manifest.shot(index: i) else { parts.append(.text("#\(i): no existe")); continue }
                parts.append(.text("Foto #\(i) (anillo \(shot.ring.rawValue)\(shot.excluded ? ", excluida" : "")):"))
                parts.append(.image(try Self.photoJPEG(try context.folder.resolve(shot.frameFile)), mediaType: "image/jpeg"))
                lock.withLock { photosSent.append(i); imagesSent += 1 }
            }
            return parts

        case "measure_features":
            guard let a = args["a"]?.string, let b = args["b"]?.string else { throw ToolError.badArguments("a/b") }
            return [.text(try measure(a, b, features: report.features))]

        case "check_known_dimensions":
            return [.text(try Self.compactJSON(report.knownDimensions))]

        case "propose_dimension_match":
            guard let dim = args["dimension_id"]?.string, let ids = args["feature_ids"]?.array?.compactMap(\.string), !ids.isEmpty else {
                throw ToolError.badArguments("dimension_id/feature_ids")
            }
            let known = Set(report.features.planes.map(\.id) + report.features.cylinders.map(\.id))
            guard ids.allSatisfy(known.contains) else { throw ToolError.badArguments("rasgos desconocidos: \(ids.filter { !known.contains($0) })") }
            guard report.knownDimensions.contains(where: { $0.id == dim }) else { throw ToolError.badArguments("cota desconocida \(dim)") }
            lock.withLock {
                proposals.append(DimensionMatchProposal(dimensionID: dim, featureIDs: ids, explanation: args["explanation"]?.string ?? ""))
            }
            return [.text("Propuesta registrada; el usuario la confirmará en la app.")]

        case "get_session_context":
            return [.text(Self.sessionBrief(context))]

        case "propose_action":
            guard let kind = args["kind"]?.string.flatMap(ProposedAction.Kind.init(rawValue:)) else { throw ToolError.badArguments("kind") }
            let value = (args["value"]?.string ?? "").trimmingCharacters(in: .whitespaces)
            switch kind {
            case .preferScaleSource:
                guard ["markers", "lidar", "caliper", "arkit"].contains(value) else { throw ToolError.badArguments("value: markers | lidar | caliper | arkit") }
                let manifest = try context.folder.readManifest()
                guard manifest.availableScales.contains(where: { $0.source.rawValue == value }) else {
                    throw ToolError.badArguments("esa fuente de escala no está disponible en esta sesión")
                }
            case .setCrop, .setAlignToSheet:
                guard value == "true" || value == "false" else { throw ToolError.badArguments("value: true | false") }
            case .excludePhotos:
                let indices = value.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
                guard !indices.isEmpty else { throw ToolError.badArguments("value: índices separados por comas") }
            case .reprocess:
                guard ["reduced", "medium", "full", "raw"].contains(value) else { throw ToolError.badArguments("value: reduced | medium | full | raw") }
            case .recalculateScaleWithSheet:
                break
            case .setSurfaceCompensation:
                let mm = Double(value.replacingOccurrences(of: ",", with: "."))
                guard ["auto", "off"].contains(value) || mm.map({ abs($0) <= 2 }) == true else {
                    throw ToolError.badArguments("value: auto | off | mm entre −2 y 2")
                }
            case .setStraighten, .setFitToDimensions:
                guard ["true", "false"].contains(value) else { throw ToolError.badArguments("value: true | false") }
            }
            let action = ProposedAction(kind: kind, title: args["title"]?.string ?? kind.rawValue, reason: args["reason"]?.string ?? "", value: value)
            lock.withLock { if !actions.contains(action) { actions.append(action) } }
            return [.text("Propuesta registrada: el usuario la verá con un botón «Aplicar». No digas que ya está hecha.")]

        case "report_findings":
            let items: [AssistantFinding] = (args["findings"]?.array ?? []).map {
                AssistantFinding(severity: $0["severity"]?.string ?? "info", category: $0["category"]?.string ?? "capture",
                                 title: $0["title"]?.string ?? "", evidence: $0["evidence"]?.array?.compactMap(\.string) ?? [],
                                 recommendation: $0["recommendation"]?.string ?? "")
            }
            let plan = (args["recapture_plan"]?.array ?? []).map { RecaptureStep(zone: $0["zone"]?.string ?? "", how: $0["how"]?.string ?? "") }
            lock.withLock { findings = (args["summary"]?.string ?? "", items, plan) }
            return [.text("Informe recibido. Cierra con un resumen breve para el usuario.")]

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

