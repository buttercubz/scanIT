import Foundation
import ScanCore
import simd

/// Un cambio en la pieza que hizo una IA conectada (o el usuario, al corregir una medida). Solo toca cómo se prepara la pieza para imprimir (reparar, compensar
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
    /// Cotas antes de añadir una (`add_known_dimension`).
    public var previousDimensions: [KnownDimension]? = nil
    /// Quién lo hizo: "Claude", "Codex", "Tú"…
    public var author: String? = nil
    /// Error típico de la pieza frente a su contorno en las fotos después del cambio (mm), si se midió.
    public var photoError: Double? = nil
    /// Escala antes de cambiarla (`set_scale`).
    public var previousScale: ScaleState? = nil
    /// En un reprocesado que conservó la pieza: los ajustes con los que se imprimiría el escaneo nuevo.
    public var scanPrep: PrintPrep? = nil

    public struct ScaleState: Codable, Sendable, Equatable {
        var markerScale: MarkerScaleEstimate?
        var calibrationSheet: CalibrationSheetInfo?
        var calibration: ScaleCalibration?
        var preferred: ScaleSource?
        init(_ m: SessionManifest) {
            (markerScale, calibrationSheet, calibration, preferred) = (m.markerScale, m.calibrationSheet, m.calibration, m.preferredScaleSource)
        }
        /// `rebuilt`: la reconstrucción es otra, y la escala de la hoja era de la malla de entonces. Vuelve lo que se midió (la
        /// hoja, el calibre, ya trasladado) y lo elegido; la escala de la hoja de ahora se corrige por lo que cambie la medida.
        func restore(_ m: inout SessionManifest, rebuilt: Bool = false) {
            guard !rebuilt else {
                func size(_ s: CalibrationSheetInfo?) -> Double { ((s?.measuredHorizontalMillimeters ?? CalibrationSheet.nominalCheckDistance) + (s?.measuredVerticalMillimeters ?? CalibrationSheet.nominalCheckDistance)) / 2 }
                m.markerScale?.factor *= size(calibrationSheet) / size(m.calibrationSheet)
                (m.calibrationSheet, m.calibration, m.preferredScaleSource) = (calibrationSheet, calibration, preferred)
                return
            }
            (m.markerScale, m.calibrationSheet, m.calibration, m.preferredScaleSource) = (markerScale, calibrationSheet, calibration, preferred)
        }
    }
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

    /// Misma pieza a efectos prácticos: no cuentan un par de triángulos degenerados de menos.
    func sameShape(as o: Self) -> Bool {
        abs(triangles - o.triangles) <= max(4, triangles / 5000) && holes == o.holes && components == o.components && watertight == o.watertight
            && zip(sizeMillimeters, o.sizeMillimeters).allSatisfy { abs($0 - $1) < 0.01 }
            && abs((volumeCubicCentimeters ?? 0) - (o.volumeCubicCentimeters ?? 0)) < 0.002
    }

    public var text: String {
        var parts = [String(format: "%.2f × %.2f × %.2f mm", sizeMillimeters[0], sizeMillimeters[1], sizeMillimeters[2]),
                     "\(triangles) triángulos", watertight ? "cerrada" : holes == 0 ? "cerrada, con paredes que se tocan" : "ABIERTA (\(holes) hueco(s)\(largestHolePerimeter.map { String(format: ", el mayor de %.0f mm", $0) } ?? ""))",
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

    /// Añade un cambio y guarda cómo quedó la pieza (y, con el primero, cómo estaba): la línea de tiempo de la app la enseña
    /// en cualquier punto sin rehacer nada. Hay que llamarlo con el cambio ya aplicado.
    public static func append(_ edit: AssistantEdit, folder: SessionFolder) throws {
        let edits = try SessionFolder.exclusively(folder.exportsDirectory) {
            var edits = load(folder)
            edits.append(edit)
            try save(edits, folder: folder)
            return edits
        }
        keep(edit.id, folder: folder)
        // Las más antiguas se van: son unos MB cada una.
        for old in edits.dropLast(40) { ExactModel.remove(folder, id: old.id, in: .history) }
    }

    /// La pieza tal como está antes de cambiarla ("E0", el escaneo, si aún no la ha cambiado nadie), si no se guardó ya.
    public static func keepBefore(_ folder: SessionFolder) {
        let id = load(folder).last { !$0.undone }?.id ?? "E0"
        guard ExactModel.load(folder, id: id, in: .history) == nil else { return }
        keep(id, folder: folder)
    }

    /// La pieza que se imprime ahora, guardada con su sitio (sigue valiendo si se vuelve a procesar).
    private static func keep(_ id: String, folder: SessionFolder) {
        guard let prepared = try? PrintPart.prepare(folder: folder), var shape = try? current(folder, prepared: prepared) else { return }
        shape.id = id
        try? shape.save(folder, mesh: prepared.part.mesh, in: .history)
    }

    /// Deshace un cambio (`"last"`: el último sin deshacer) y, si no era el último, antes los que vinieron después (cada
    /// cambio guarda el estado de justo antes: deshacer uno intermedio sin los siguientes los borraría sin avisar).
    /// Devuelve el cambio pedido, o `nil` si no había.
    @discardableResult
    public static func undo(_ id: String, folder: SessionFolder) throws -> AssistantEdit? {
        var edits = load(folder)
        guard let i = id == "last" ? edits.lastIndex(where: { !$0.undone }) : edits.firstIndex(where: { $0.id == id && !$0.undone }) else {
            return nil
        }
        // Al volver a antes de un reprocesado que conservó la pieza, la de entonces se recupera con su forma.
        let crossing = edits[i...].contains { !$0.undone && $0.tool == reprocessed }
        let target = edits[..<i].last { !$0.undone }?.id ?? "E0", rebuilt = reconstructedAt(folder)
        for k in stride(from: edits.count - 1, through: i, by: -1) where !edits[k].undone {
            let edit = edits[k]
            if let prep = edit.previousPrep { try folder.updateManifest { $0.printPrep = prep } }
            if let enabled = edit.previousCropEnabled { try PartGeometry.setCropEnabled(enabled, folder: folder) }
            if let dims = edit.previousDimensions { try folder.updateManifest { $0.knownDimensions = dims } }
            if let scale = edit.previousScale { try folder.updateManifest { scale.restore(&$0, rebuilt: rebuilt.map { edit.date < $0 } ?? false) } }
            if edit.touchedSilhouette {
                if let previous = edit.previousSilhouette {
                    try ScanJSON.encoder().encode(previous).write(to: SilhouetteCarve.url(folder), options: .atomic)
                } else {
                    try? FileManager.default.removeItem(at: SilhouetteCarve.url(folder))
                }
            }
            edits[k].undone = true
        }
        if crossing { try restoreShape(of: target, folder: folder) }
        let undone = Set(edits.filter(\.undone).map(\.id))
        // Se marca sobre lo que haya ahora: la IA puede haber añadido un cambio mientras tanto.
        try SessionFolder.exclusively(folder.exportsDirectory) {
            var now = load(folder)
            for j in now.indices where undone.contains(now[j].id) { now[j].undone = true }
            try save(now, folder: folder)
        }
        return edits[i]
    }

    /// Identifica la reconstrucción actual (fecha del OBJ): los retoques guardan sobre cuál se hicieron.
    public static func reconstructionStamp(_ folder: SessionFolder) -> String? {
        guard let url = ReconOutputs.objURL(for: folder),
              let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return nil }
        return String(Int(date.timeIntervalSince1970))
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
                     description: "APLICA (no propone) un cambio en cómo se prepara la pieza para imprimir y devuelve antes/después. La reconstrucción no se toca y se puede deshacer (undo_edit). Cada campo: keep para no cambiarlo. repair: cerrar huecos, quitar flotantes, orientar caras. surface: auto | off | mm hacia dentro (p. ej. \"0.3\") para compensar superficie inflada. fit_to_dimensions: ajustar escala y superficie a las cotas del calibre. straighten: aplanar caras y redondear agujeros (piezas mecánicas). revolution: auto | on | off: pieza de revolución (lata, botella, casquillo): cada sección circular a su radio, quita abolladuras de zonas lisas; on la fuerza aunque solo parte de la pieza sea circular. silhouette: ajustar a las siluetas de las fotos (envolvente visual): rellena abolladuras lisas de hasta 4 mm y mete lo que se sale de la pieza real (activado por defecto; apágalo si rellena un rebaje real).",
                     inputSchema: ["type": "object", "additionalProperties": false,
                                   "required": ["repair", "surface", "fit_to_dimensions", "straighten", "revolution", "silhouette", "title", "reason"],
                                   "properties": ["repair": keepBool, "surface": ["type": "string"], "fit_to_dimensions": keepBool,
                                                  "straighten": keepBool,
                                                  "revolution": ["type": "string", "enum": ["keep", "auto", "on", "off"]],
                                                  "silhouette": keepBool,
                                                  "title": ["type": "string"], "reason": ["type": "string"]]]),
            ToolSpec(name: "clean_remnants",
                     description: "APLICA: recalcula en cada foto la máscara de la pieza sola (sin hoja ni mesa) y quita de la malla los trozos de hoja o mesa pegados a la base (lo que cae fuera de la silueta de la pieza en la mayoría de las fotos). También agranda el recorte si la pieza se salía de él. Tarda unos segundos; devuelve antes/después.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["title", "reason"],
                                   "properties": ["title": ["type": "string"], "reason": ["type": "string"]]]),
            ToolSpec(name: "set_crop",
                     description: "APLICA: aislar la pieza del entorno con el volumen de la captura guiada (true) o usar la malla entera (false). Devuelve antes/después.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["enabled", "reason"],
                                   "properties": ["enabled": ["type": "boolean"], "reason": ["type": "string"]]]),
            ToolSpec(name: "find_defects",
                     description: "Defectos locales de la pieza tal como se imprimiría: bultos y hoyos (abolladuras) con su altura o profundidad en mm, tamaño, centro (mm, sistema del STL) y si están en una cara plana, y huecos con su perímetro (IDs S*). La referencia es la propia superficie suavizada respetando aristas: piezas muy finas (un cable) o curvas cerradas pueden salir como bulto; míralas con render_region antes de tocarlas. Con view distinto de none, mapa de color de toda la pieza (rojo bulto, azul hoyo, gris bien).",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["view", "scale_mm"],
                                   "properties": ["mesh": ["type": "string", "enum": ["print", "draft"], "description": "print (por defecto): lo que se imprime; draft: el borrador del modelo exacto, para comprobarlo antes de aplicarlo"], "view": ["type": "string", "enum": views],
                                                  "scale_mm": ["type": "number", "description": "Radio de la referencia (mm): se ven los defectos de hasta ~la mitad: 8 para bultos y hoyos pequeños; 20–40 para abolladuras grandes."]]]),
            ToolSpec(name: "render_region",
                     description: "Primer plano de una zona de la pieza tal como se imprimiría (centro en mm, sistema del STL, y radio en mm), mirada desde fuera. mode shaded (forma) o deviation (rojo bulto, azul hoyo). Para ver un defecto antes y después de arreglarlo.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["center", "radius", "mode"],
                                   "properties": ["center": ["type": "array", "items": ["type": "number"], "minItems": 3, "maxItems": 3],
                                                  "radius": ["type": "number"],
                                                  "mode": ["type": "string", "enum": ["shaded", "deviation"]]]]),
            ToolSpec(name: "edit_mesh",
                     description: "APLICA un retoque local en la pieza que se imprime (se guarda en la preparación, sale en el STL y el visor, y se deshace con undo_edit). operation: flatten (lleva la zona al plano de la cara que la rodea: hoyos o bultos en caras planas), smooth (suaviza la zona sin redondear aristas vivas: bultos, hoyos u ondulaciones en superficies curvas; strength 0–1), fill_holes (tapa huecos de hasta size mm de perímetro en toda la pieza; center se ignora), round (pieza de revolución: devuelve una abolladura grande a la redondez llevando hacia fuera lo hundido hasta el radio de la parte sana de cada sección; para lo que smooth no rellena). center: mm, sistema del STL (el de find_defects). size: radio de la zona en mm (algo mayor que el defecto). Devuelve antes/después, también la desviación máxima en la zona (con round, júzgalo con render_region y find_defects a escala grande: rellenar cambia la curvatura local).",
                     inputSchema: ["type": "object", "additionalProperties": false,
                                   "required": ["operation", "center", "size", "strength", "title", "reason"],
                                   "properties": ["operation": ["type": "string", "enum": .array(MeshEdit.Operation.allCases.map { .string($0.rawValue) })],
                                                  "center": ["type": "array", "items": ["type": "number"], "minItems": 3, "maxItems": 3],
                                                  "size": ["type": "number"], "strength": ["type": "number"],
                                                  "title": ["type": "string"], "reason": ["type": "string"]]]),
            ToolSpec(name: "perfect_shape",
                     description: "APLICA: deja exacta una forma detectada (IDs de find_defects o get_diagnostics, de la pieza tal como está ahora: vuelve a pedirlos después de cada cambio). Una cara plana P* va exactamente a su plano; un agujero o resalte C* va exactamente a un cilindro, con el diámetro diameter (mm) si lo sabes (de una cota del usuario o porque es una medida estándar, p. ej. 8 para un agujero de M8 pasante no: dilo solo si es seguro) o 0 para el que se midió. Devuelve la desviación de esa forma antes y después. Úsalo en las formas que la pieza tiene de verdad (lo que se ve en las imágenes), no en superficies libres.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["feature", "diameter", "title", "reason"],
                                   "properties": ["feature": ["type": "string"], "diameter": ["type": "number"],
                                                  "title": ["type": "string"], "reason": ["type": "string"]]]),
            ToolSpec(name: "undo_edit",
                     description: "Deshace un cambio tuyo (id de la lista, o \"last\" para el último); si no es el último, deshace también los que vinieron después. Úsalo si después de un cambio la pieza quedó peor.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["id"],
                                   "properties": ["id": ["type": "string"]]]),
            ToolSpec(name: "list_edits",
                     description: "Cambios que has hecho en esta sesión (tuyos y de revisiones anteriores), con antes/después y si se deshicieron.",
                     inputSchema: empty),
        ]
    }

    /// El cambio, con quién lo hizo.
    func signed(_ edit: AssistantEdit) -> AssistantEdit {
        var e = edit
        e.author = author
        return e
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
                parts.append(.image(try Self.png(image), mediaType: "image/png"))
            }
            return parts

        case "find_defects":
            let (_, mesh) = try AssistantEditLog.snapshot(folder: folder)
            var options = SurfaceDefects.Options()
            if let scale = args["scale_mm"]?.double, scale >= 1, scale <= 60 { options.scale = scale }
            let (defects, deviation) = SurfaceDefects.find(mesh, options: options)
            var text = defects.isEmpty ? "Sin defectos locales: la superficie es lisa y cerrada."
                : "Defectos locales (de más a menos graves):\n" + defects.map(\.text).joined(separator: "\n")
            // Formas ideales detectadas y cuánto se apartan (para perfect_shape).
            let shapes = ShapeConformance.shapes(mesh).shapes.prefix(12)
            if !shapes.isEmpty {
                text += "\n\nFormas detectadas y su desviación respecto a la forma ideal (perfect_shape las deja exactas):\n"
                    + shapes.map(\.text).joined(separator: "\n")
            }
            if let (fit, worst) = ShapeConformance.sections(mesh), !worst.isEmpty {
                text += String(format: "\n\nPieza de revolución (%.0f %% de la altura circular). Secciones menos redondas:\n", fit.circularFraction * 100)
                    + worst.map { String(format: "a %.0f mm de altura: se hunde %.2f mm respecto al radio sano %.2f (en %.1f, %.1f, %.1f)",
                                         $0.height, $0.dent, $0.radius, $0.at[0], $0.at[1], $0.at[2]) }.joined(separator: "\n")
                    + "\n(edit_mesh round en esa zona las devuelve a la redondez)"
            }
            var parts: [ContentPart] = [.text(text)]
            if let view = args["view"]?.string.flatMap(ViewRenderer.View.init) {
                var scene = ViewRenderer.Scene(mesh: mesh)
                scene.vertexDeviation = deviation
                parts.append(.image(try Self.png(try ViewRenderer.render(scene, view: view, mode: .deviation)), mediaType: "image/png"))
            }
            return parts

        case "render_region":
            guard let c = args["center"]?.array?.compactMap(\.double), c.count == 3, let r = args["radius"]?.double, r > 0 else {
                throw ToolError.badArguments("center [x, y, z] y radius en mm")
            }
            let (_, mesh) = try AssistantEditLog.snapshot(folder: folder)
            var scene = ViewRenderer.Scene(mesh: mesh)
            let mode: ViewRenderer.Mode = args["mode"]?.string == "deviation" ? .deviation : .shaded
            if mode == .deviation { scene.vertexDeviation = SurfaceDefects.find(mesh).deviation }
            let center = SIMD3(c[0], c[1], c[2])
            let b = mesh.bounds
            let mid = SIMD3<Double>((b.min + b.max) / 2)
            // Desde fuera: del centro de la pieza hacia la zona (y algo desde arriba si cae en el eje).
            var dir = center - mid
            if simd_length(SIMD2(dir.x, dir.y)) < 1e-3 { dir = SIMD3(0.3, -0.3, 1) }
            let image = try ViewRenderer.render(scene, view: .iso, mode: mode, size: CGSize(width: 960, height: 960),
                                                focus: .init(center: center, radius: r * 1.4, direction: dir))
            return [.text(String(format: "Zona de Ø %.1f mm en (%.1f, %.1f, %.1f), modo %@.", 2 * r, c[0], c[1], c[2], mode.rawValue)),
                    .image(try Self.png(image), mediaType: "image/png")]

        case "list_edits":
            let edits = AssistantEditLog.load(folder)
            guard !edits.isEmpty else { return [.text("Aún no hay cambios en esta sesión.")] }
            return [.text(edits.map { e in
                "\(e.id) · \(e.title)\(e.undone ? " (DESHECHO)" : "") — \(e.reason)\n  antes: \(e.before?.text ?? "?")\n  después: \(e.after?.text ?? "?")"
            }.joined(separator: "\n"))]

        case "apply_print_fix", "clean_remnants", "set_crop", "edit_mesh", "perfect_shape":
            guard editsAllowed else {
                return [.text(MCPServer.notAllowed)]
            }
            return try await applyEdit(name, args, folder: folder)

        case "undo_edit":
            guard editsAllowed else { return [.text(MCPServer.notAllowed)] }
            let wanted = args["id"]?.string ?? "last"
            guard let edit = try AssistantEditLog.undo(wanted, folder: folder) else {
                throw ToolError.badArguments("no hay ningún cambio \(wanted) sin deshacer")
            }
            let (now, _) = try AssistantEditLog.snapshot(folder: folder)
            return [.text("Deshecho «\(edit.title)». Ahora: " + now.text)]

        default:
            return nil
        }
    }

    private func applyEdit(_ name: String, _ args: JSONValue, folder: SessionFolder) async throws -> [ContentPart] {
        AssistantEditLog.keepBefore(folder)
        let manifest = try folder.readManifest()
        let (before, _) = try AssistantEditLog.snapshot(folder: folder)
        // Retoque local: desviación máxima en la zona antes (y después, al final).
        var localZone: (center: [Double], radius: Double, before: Double)?
        var shapeBefore: (rms: Double, max: Double, count: Int)?
        var shapeEdit: MeshEdit?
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
            if let v = try flag("silhouette") { prep.silhouette = v }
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

        case "edit_mesh":
            guard let op = args["operation"]?.string.flatMap(MeshEdit.Operation.init(rawValue:)),
                  let size = args["size"]?.double, size > 0, size <= 500 else {
                throw ToolError.badArguments("operation flatten | smooth | fill_holes | round y size en mm")
            }
            let c = args["center"]?.array?.compactMap(\.double) ?? []
            guard op == .fillHoles || c.count == 3 else { throw ToolError.badArguments("center [x, y, z] en mm") }
            var retouch = MeshEdit(operation: op, center: c.count == 3 ? c : [0, 0, 0], size: size,
                                   strength: min(1, max(0.05, args["strength"]?.double ?? 1)))
            retouch.reconstruction = AssistantEditLog.reconstructionStamp(folder)
            if op != .fillHoles { localZone = (c, size, try Self.localDeviation(folder: folder, center: c, radius: size)) }
            let old = manifest.printPrep ?? PrintPrep()
            var prep = old
            prep.meshEdits.append(retouch)
            edit.previousPrep = old
            try folder.updateManifest { $0.printPrep = prep }
            if edit.title == name { edit.title = retouch.text }

        case "perfect_shape":
            guard let fid = args["feature"]?.string?.uppercased() else { throw ToolError.badArguments("feature (P* o C*)") }
            let (_, mesh) = try AssistantEditLog.snapshot(folder: folder)
            let (features, labels) = FeatureExtractor.extractLabeled(mesh)
            func extent(_ label: Int, from c: SIMD3<Double>) -> Double {
                var far = 0.0
                for (t, l) in labels.enumerated() where Int(l) == label {
                    for k in 0..<3 { far = max(far, simd_distance(SIMD3<Double>(mesh.positions[Int(mesh.indices[3 * t + k])]), c)) }
                }
                return far
            }
            var retouch: MeshEdit
            if let k = features.planes.firstIndex(where: { $0.id == fid }) {
                let p = features.planes[k], n = p.normal.simd, c = p.centroid.simd
                retouch = MeshEdit(operation: .flatten, center: [c.x, c.y, c.z], size: extent(k, from: c) + 0.5,
                                   plane: [n.x, n.y, n.z, p.offset])
                retouch.refit = true
            } else if let k = features.cylinders.firstIndex(where: { $0.id == fid }) {
                let cyl = features.cylinders[k], c = cyl.center.simd, a = simd_normalize(cyl.axis.simd)
                let wanted = args["diameter"]?.double ?? 0
                guard wanted == 0 || (wanted > 0 && abs(wanted / 2 - cyl.radius) < max(1.5, cyl.radius * 0.25)) else {
                    throw ToolError.badArguments(String(format: "el diámetro pedido (%.2f) está lejos del medido (%.2f): revisa que sea esa forma", wanted, cyl.diameter))
                }
                retouch = MeshEdit(operation: .cylinder, center: [c.x, c.y, c.z], size: extent(features.planes.count + k, from: c) + 0.5,
                                   axis: [c.x, c.y, c.z, a.x, a.y, a.z], radius: wanted > 0 ? wanted / 2 : cyl.radius)
                retouch.refit = true
                retouch.fixedRadius = wanted > 0
            } else {
                throw ToolError.badArguments("no hay ninguna forma \(fid) ahora (pide find_defects otra vez: los IDs cambian tras cada retoque)")
            }
            retouch.reconstruction = AssistantEditLog.reconstructionStamp(folder)
            shapeBefore = retouch.conformance(in: mesh)
            shapeEdit = retouch
            let old = manifest.printPrep ?? PrintPrep()
            var prep = old
            prep.meshEdits.append(retouch)
            edit.previousPrep = old
            try folder.updateManifest { $0.printPrep = prep }
            if edit.title == name { edit.title = "Forma exacta: \(fid)" }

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
        // Un retoque que no toca nada no es un cambio: se quita y se dice.
        if name == "edit_mesh", after.sameShape(as: before), let old = edit.previousPrep {
            try folder.updateManifest { $0.printPrep = old }
            return [.text("No ha cambiado nada (no se guarda): " + (old.exactModel == nil ? "ahí no hay nada que esa operación pueda arreglar; prueba otro centro, tamaño u operación."
                : "se imprime un modelo exacto, que se corrige con edit_model, no retocando la malla."))]
        }
        try AssistantEditLog.append(signed(edit), folder: folder)
        var local = ""
        if let zone = localZone, let now = try? Self.localDeviation(folder: folder, center: zone.center, radius: zone.radius) {
            local = String(format: "\nEn la zona: desviación máxima %.2f → %.2f mm.", zone.before, now)
        }
        if let shapeEdit, let b = shapeBefore, let mesh = try? AssistantEditLog.snapshot(folder: folder).1, let a = shapeEdit.conformance(in: mesh) {
            local = String(format: "\nForma: RMS %.3f → %.3f mm, máximo %.3f → %.3f mm (%d vértices).", b.rms, a.rms, b.max, a.max, a.count)
        }
        return [.text("Aplicado \(edit.id) «\(edit.title)».\nAntes: \(before.text)\nDespués: \(after.text)\(local)\nSi quedó peor, undo_edit \(edit.id).")]
    }

    /// Desviación máxima (mm) de la superficie suavizada dentro de una zona de la pieza que se imprime.
    static func localDeviation(folder: SessionFolder, center c: [Double], radius: Double) throws -> Double {
        let (_, mesh) = try AssistantEditLog.snapshot(folder: folder)
        return SurfaceDefects.worstDeviation(mesh, center: SIMD3(c[0], c[1], c[2]), radius: radius)
    }
}
