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
}

/// Herramientas que el asistente puede llamar. Todas de solo lectura sobre la sesión: no editan la malla ni `session.json`.
public final class AssistantToolbox: @unchecked Sendable {
    public let context: Diagnostics.Context
    /// Permiso para enviar fotos reales de la captura. Se puede cambiar a mitad de conversación (la interfaz lo refleja
    /// al instante: el permiso que vale es el del momento de cada petición de fotos).
    public var photosAllowed: Bool {
        get { lock.withLock { _photosAllowed } }
        set { lock.withLock { _photosAllowed = newValue } }
    }
    private var _photosAllowed: Bool
    /// El informe de diagnóstico ya viaja en el primer mensaje de la revisión.
    public var reportAlreadySent: Bool {
        get { lock.withLock { _reportAlreadySent } }
        set { lock.withLock { _reportAlreadySent = newValue } }
    }
    private var _reportAlreadySent = false
    private let lock = NSLock()
    private(set) var findings: (summary: String, items: [AssistantFinding], plan: [RecaptureStep])?
    private(set) var proposals: [DimensionMatchProposal] = []
    private(set) var photosSent: [Int] = []
    private(set) var imagesSent = 0

    public init(context: Diagnostics.Context, photosAllowed: Bool) {
        self.context = context
        self._photosAllowed = photosAllowed
    }

    public var reportedFindings: (summary: String, items: [AssistantFinding], plan: [RecaptureStep])? { lock.withLock { findings } }
    public var dimensionProposals: [DimensionMatchProposal] { lock.withLock { proposals } }
    public var sentPhotos: [Int] { lock.withLock { photosSent } }
    public var sentImages: Int { lock.withLock { imagesSent } }

    // MARK: - Definiciones (esquemas estrictos)

    static let empty: JSONValue = ["type": "object", "properties": [:], "required": [], "additionalProperties": false]

    public static var specs: [ToolSpec] {
        let views = JSONValue.array(ViewRenderer.View.allCases.map { .string($0.rawValue) })
        let modes = JSONValue.array(ViewRenderer.Mode.allCases.map { .string($0.rawValue) })
        return [
            ToolSpec(name: "get_diagnostics",
                     description: "Devuelve el informe de diagnóstico completo en JSON (mm, sistema de impresión con Z arriba): captura, reconstrucción, escala, malla (huecos H*, componentes K*), rasgos (planos P*, cilindros C*), cobertura (zonas Z*), cotas conocidas (D*) y problemas detectados por reglas (I*).",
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
        ]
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
                    + (s.depthFile != nil ? " lidar" : "") + (s.excluded ? " EXCLUIDA(\(s.exclusionReason ?? ""))" : "")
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
