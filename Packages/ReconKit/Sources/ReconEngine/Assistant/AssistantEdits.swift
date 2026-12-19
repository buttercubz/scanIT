import Foundation
import ScanCore
import simd

/// Un cambio que hizo el asistente por su cuenta. Solo toca cómo se prepara la pieza para imprimir (reparar, compensar
/// la superficie, ajustar a las cotas, enderezar, pieza de revolución), el recorte y la limpieza de restos: la malla
/// reconstruida nunca se modifica, así que todo se puede deshacer. Se guarda en `exports/assistant_edits.json`.
public struct AssistantEdit: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var date: Date
    public var tool: String
    public var title: String
    public var reason: String
    /// Lo necesario para deshacerlo.
    public var previousPrep: PrintPrep?
    public var previousCropEnabled: Bool?
    public var previousSilhouette: SilhouetteCarve?
    public var touchedSilhouette: Bool
    public var before: PrintSnapshot?
    public var after: PrintSnapshot?
    public var undone: Bool
}

/// Lo que se imprimiría (la malla preparada, en mm) resumido para comparar antes y después.
public struct PrintSnapshot: Codable, Sendable, Equatable {
    public var sizeMillimeters: [Double]
    public var triangles: Int
    public var watertight: Bool
    public var holes: Int
    public var largestHolePerimeter: Double?
    public var components: Int
    public var volumeCubicCentimeters: Double?
    /// Pieza de revolución: corrección aplicada (o qué fracción de su altura es circular, aunque no se corrigiera).
    public var revolution: String?
    public var straightened: String?
    public var dimensions: [String: Double]
    public var notes: [String]

    public var text: String {
        var parts = [String(format: "%.2f × %.2f × %.2f mm", sizeMillimeters[0], sizeMillimeters[1], sizeMillimeters[2]),
                     "\(triangles) triángulos", watertight ? "cerrada" : "ABIERTA (\(holes) hueco(s)\(largestHolePerimeter.map { String(format: ", el mayor de %.0f mm", $0) } ?? ""))",
                     "\(components) componente(s)"]
        if let v = volumeCubicCentimeters { parts.append(String(format: "%.1f cm³", v)) }
        if let revolution { parts.append(revolution) }
        if let straightened { parts.append(straightened) }
        if !dimensions.isEmpty { parts.append("cotas: " + dimensions.sorted { $0.key < $1.key }.map { String(format: "%@ %.2f", $0.key, $0.value) }.joined(separator: ", ")) }
        return parts.joined(separator: " · ") + (notes.isEmpty ? "" : "\nNotas: " + notes.joined(separator: " "))
    }
}

public enum AssistantEditLog {
    public static func url(_ folder: SessionFolder) -> URL { folder.exportsDirectory.appending(path: "assistant_edits.json") }

    public static func load(_ folder: SessionFolder) -> [AssistantEdit] {
        guard let data = try? Data(contentsOf: url(folder)) else { return [] }
        return (try? ScanJSON.decoder().decode([AssistantEdit].self, from: data)) ?? []
    }

    static func save(_ edits: [AssistantEdit], folder: SessionFolder) throws {
        try ScanJSON.encoder().encode(edits).write(to: url(folder), options: .atomic)
    }

    /// Deshace un cambio (`"last"`: el último sin deshacer). Devuelve el cambio deshecho, o `nil` si no había.
    @discardableResult
    public static func undo(_ id: String, folder: SessionFolder) throws -> AssistantEdit? {
        var edits = load(folder)
        guard let i = id == "last" ? edits.lastIndex(where: { !$0.undone }) : edits.firstIndex(where: { $0.id == id && !$0.undone }) else {
            return nil
        }
        let edit = edits[i]
        if let prep = edit.previousPrep { try folder.updateManifest { $0.printPrep = prep } }
        if let enabled = edit.previousCropEnabled { try PartGeometry.setCropEnabled(enabled, folder: folder) }
        if edit.touchedSilhouette {
            if let previous = edit.previousSilhouette {
                try ScanJSON.encoder().encode(previous).write(to: SilhouetteCarve.url(folder), options: .atomic)
            } else {
                try? FileManager.default.removeItem(at: SilhouetteCarve.url(folder))
            }
        }
        edits[i].undone = true
        try save(edits, folder: folder)
        return edit
    }

    /// La pieza tal como se imprimiría ahora, resumida.
    public static func snapshot(folder: SessionFolder) throws -> (PrintSnapshot, TriangleMesh) {
        let prepared = try PrintPart.prepare(folder: folder)
        let mesh = prepared.part.mesh
        let a = MeshAnalyzer.analyze(mesh)
        let size = a.boundsMax.simd - a.boundsMin.simd
        let r = prepared.report
        var revolution: String?
        if let rev = r.revolution {
            revolution = String(format: "revolución: %.0f %% de la altura circular, %d vértices corregidos (media %.2f mm, máx %.2f mm), Ø mediano %.2f mm",
                                rev.circularFraction * 100, rev.verticesMoved, rev.meanCorrection, rev.maxCorrection, rev.medianDiameter)
        } else if r.prep.revolution != .off, let fit = RevolutionFit.detect(mesh) {
            revolution = String(format: "revolución: sin corregir (%.0f %% de la altura circular; en automático hace falta ≥ 60 %%)", fit.circularFraction * 100)
        }
        let straightened = r.straighten.map { String(format: "enderezada: %d rasgos, %d vértices (máx %.2f mm)", $0.changes.count, $0.movedVertices, $0.maxDisplacement) }
        var dims: [String: Double] = [:]
        for d in r.dimensions { if let v = d.after ?? d.before { dims[d.id] = v } }
        let snapshot = PrintSnapshot(sizeMillimeters: [size.x, size.y, size.z], triangles: a.triangleCount, watertight: a.isWatertight,
                                     holes: a.holes.count, largestHolePerimeter: a.holes.map(\.perimeter).max(),
                                     components: a.components.count, volumeCubicCentimeters: a.volume.map { $0 / 1000 },
                                     revolution: revolution, straightened: straightened, dimensions: dims, notes: r.notes)
        return (snapshot, mesh)
    }
}

// MARK: - Herramientas de edición

extension AssistantToolbox {
    static var editSpecs: [ToolSpec] {
        let views = JSONValue.array(ViewRenderer.View.allCases.map { .string($0.rawValue) } + [.string("none")])
        let keepBool: JSONValue = ["type": "string", "enum": ["keep", "true", "false"]]
        return [
            ToolSpec(name: "inspect_print_mesh",
                     description: "La pieza TAL COMO SE IMPRIMIRÍA ahora (malla preparada en mm, no la reconstrucción): tamaño, si está cerrada, huecos, componentes, volumen, corrección de pieza de revolución, enderezado, cotas y notas; con view distinto de none, además una imagen sombreada de esa malla. Úsala antes y después de cada cambio para comprobarlo.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["view"],
                                   "properties": ["view": ["type": "string", "enum": views]]]),
            ToolSpec(name: "apply_print_fix",
                     description: "APLICA (no propone) un cambio en cómo se prepara la pieza para imprimir y devuelve antes/después. La reconstrucción no se toca y se puede deshacer (undo_edit). Cada campo: keep para no cambiarlo. repair: cerrar huecos, quitar flotantes, orientar caras. surface: auto | off | mm hacia dentro (p. ej. \"0.3\") para compensar superficie inflada. fit_to_dimensions: ajustar escala y superficie a las cotas del calibre. straighten: aplanar caras y redondear agujeros (piezas mecánicas). revolution: auto | on | off: pieza de revolución (lata, botella, casquillo): cada sección circular a su radio, quita abolladuras de zonas lisas; on la fuerza aunque solo parte de la pieza sea circular.",
                     inputSchema: ["type": "object", "additionalProperties": false,
                                   "required": ["repair", "surface", "fit_to_dimensions", "straighten", "revolution", "title", "reason"],
                                   "properties": ["repair": keepBool, "surface": ["type": "string"], "fit_to_dimensions": keepBool,
                                                  "straighten": keepBool,
                                                  "revolution": ["type": "string", "enum": ["keep", "auto", "on", "off"]],
                                                  "title": ["type": "string"], "reason": ["type": "string"]]]),
            ToolSpec(name: "clean_remnants",
                     description: "APLICA: recalcula en cada foto la máscara de la pieza sola (sin hoja ni mesa) y quita de la malla los trozos de hoja o mesa pegados a la base (lo que cae fuera de la silueta de la pieza en la mayoría de las fotos). También agranda el recorte si la pieza se salía de él. Tarda unos segundos; devuelve antes/después.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["title", "reason"],
                                   "properties": ["title": ["type": "string"], "reason": ["type": "string"]]]),
            ToolSpec(name: "set_crop",
                     description: "APLICA: aislar la pieza del entorno con el volumen de la captura guiada (true) o usar la malla entera (false). Devuelve antes/después.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["enabled", "reason"],
                                   "properties": ["enabled": ["type": "boolean"], "reason": ["type": "string"]]]),
            ToolSpec(name: "undo_edit",
                     description: "Deshace un cambio tuyo (id de la lista, o \"last\" para el último). Úsalo si después de un cambio la pieza quedó peor.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["id"],
                                   "properties": ["id": ["type": "string"]]]),
            ToolSpec(name: "list_edits",
                     description: "Cambios que has hecho en esta sesión (tuyos y de revisiones anteriores), con antes/después y si se deshicieron.",
                     inputSchema: empty),
        ]
    }

    /// `nil` si la herramienta no es de edición.
    func runEdit(_ name: String, _ args: JSONValue) async throws -> [ContentPart]? {
        let folder = context.folder
        switch name {
        case "inspect_print_mesh":
            let (snapshot, mesh) = try AssistantEditLog.snapshot(folder: folder)
            var parts: [ContentPart] = [.text("Pieza para imprimir: " + snapshot.text)]
            if let view = args["view"]?.string.flatMap(ViewRenderer.View.init) {
                let image = try ViewRenderer.render(ViewRenderer.Scene(mesh: mesh), view: view, mode: .shaded)
                bumpImages()
                parts.append(.image(try Self.png(image), mediaType: "image/png"))
            }
            return parts

        case "list_edits":
            let edits = AssistantEditLog.load(folder)
            guard !edits.isEmpty else { return [.text("Aún no hay cambios del asistente en esta sesión.")] }
            return [.text(edits.map { e in
                "\(e.id) · \(e.title)\(e.undone ? " (DESHECHO)" : "") — \(e.reason)\n  antes: \(e.before?.text ?? "?")\n  después: \(e.after?.text ?? "?")"
            }.joined(separator: "\n"))]

        case "apply_print_fix", "clean_remnants", "set_crop":
            guard editsAllowed else {
                return [.text("El usuario no permite que el asistente cambie el modelo. Usa propose_action para proponerlo.")]
            }
            return try await applyEdit(name, args, folder: folder)

        case "undo_edit":
            guard editsAllowed else { return [.text("El usuario no permite que el asistente cambie el modelo.")] }
            let wanted = args["id"]?.string ?? "last"
            guard let edit = try AssistantEditLog.undo(wanted, folder: folder) else {
                throw ToolError.badArguments("no hay ningún cambio \(wanted) sin deshacer")
            }
            markEdited()
            let (now, _) = try AssistantEditLog.snapshot(folder: folder)
            return [.text("Deshecho «\(edit.title)». Ahora: " + now.text)]

        default:
            return nil
        }
    }

    private func applyEdit(_ name: String, _ args: JSONValue, folder: SessionFolder) async throws -> [ContentPart] {
        let manifest = try folder.readManifest()
        let (before, _) = try AssistantEditLog.snapshot(folder: folder)
        var edit = AssistantEdit(id: "E\(AssistantEditLog.load(folder).count + 1)", date: Date(), tool: name,
                                 title: args["title"]?.string ?? name, reason: args["reason"]?.string ?? "",
                                 previousPrep: nil, previousCropEnabled: nil, previousSilhouette: nil, touchedSilhouette: false,
                                 before: before, after: nil, undone: false)
        switch name {
        case "apply_print_fix":
            let old = manifest.printPrep ?? PrintPrep()
            var prep = old
            func flag(_ key: String) throws -> Bool? {
                switch args[key]?.string ?? "keep" {
                case "keep": return nil
                case "true": return true
                case "false": return false
                default: throw ToolError.badArguments("\(key): keep | true | false")
                }
            }
            if let v = try flag("repair") { prep.repair = v }
            if let v = try flag("fit_to_dimensions") { prep.fitToDimensions = v }
            if let v = try flag("straighten") { prep.straighten = v }
            let surface = (args["surface"]?.string ?? "keep").trimmingCharacters(in: .whitespaces)
            switch surface {
            case "keep": break
            case "auto": prep.surface = .auto
            case "off": prep.surface = .off
            default:
                guard let mm = Double(surface.replacingOccurrences(of: ",", with: ".")), abs(mm) <= 2 else {
                    throw ToolError.badArguments("surface: keep | auto | off | mm entre −2 y 2")
                }
                prep.surface = .manual(mm)
            }
            if let r = args["revolution"]?.string, r != "keep" {
                guard let v = PrintPrep.Revolution(rawValue: r) else { throw ToolError.badArguments("revolution: keep | auto | on | off") }
                prep.revolution = v
            }
            guard prep != old else { return [.text("Nada que cambiar: la preparación ya era esa. Ahora: " + before.text)] }
            edit.previousPrep = old
            try folder.updateManifest { $0.printPrep = prep }

        case "clean_remnants":
            edit.touchedSilhouette = true
            edit.previousSilhouette = SilhouetteCarve.load(folder)
            let masks = try await PartMasks.regenerate(folder: folder)
            let carve = try? SilhouetteCarve.build(folder: folder)
            edit.reason += String(format: " [máscaras de la pieza en %d de %d fotos; %@]", masks.shots.count,
                                  masks.shots.count + masks.failed.count,
                                  carve.map { "\($0.removedPartVertices) vértices de restos fuera" + ($0.extent != nil ? ", recorte ajustado a la pieza" : "") }
                                    ?? "sin restos que quitar")

        case "set_crop":
            guard let enabled = args["enabled"]?.bool else { throw ToolError.badArguments("enabled") }
            let current = PartGeometry.currentCrop(folder: folder, manifest: manifest, alignment: ARKitAlignmentFile.load(folder))
            guard let current else { throw ToolError.badArguments("esta sesión no tiene volumen de recorte (no es una captura guiada)") }
            guard current.enabled != enabled else { return [.text("El recorte ya estaba \(enabled ? "activado" : "desactivado"). Ahora: " + before.text)] }
            edit.previousCropEnabled = current.enabled
            edit.title = enabled ? "Aislar la pieza" : "Usar la malla entera"
            try PartGeometry.setCropEnabled(enabled, folder: folder)

        default:
            throw ToolError.badArguments(name)
        }
        let (after, _) = try AssistantEditLog.snapshot(folder: folder)
        edit.after = after
        var edits = AssistantEditLog.load(folder)
        edits.append(edit)
        try AssistantEditLog.save(edits, folder: folder)
        markEdited()
        return [.text("Aplicado \(edit.id) «\(edit.title)».\nAntes: \(before.text)\nDespués: \(after.text)\nSi quedó peor, undo_edit \(edit.id).")]
    }
}
