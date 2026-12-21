import Foundation
import ScanCore
import simd

/// A change to the part made by a connected AI (or by the user, when correcting a measurement). It only touches how the
/// part is prepared for printing (repair, compensate the surface, fit to the dimensions, straighten, part of revolution),
/// the crop and the remnant cleanup: the reconstructed mesh is never modified, so everything can be undone. Saved in
/// `exports/assistant_edits.json`.
public struct AssistantEdit: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var date: Date
    public var tool: String
    public var title: String
    public var reason: String
    /// What is needed to undo it.
    public var previousPrep: PrintPrep?
    public var previousCropEnabled: Bool?
    public var previousSilhouette: SilhouetteCarve?
    public var touchedSilhouette: Bool
    public var before: PrintSnapshot?
    public var after: PrintSnapshot?
    public var undone: Bool
    /// Dimensions before adding one (`add_known_dimension`).
    public var previousDimensions: [KnownDimension]? = nil
    /// Who did it: "Claude", "Codex", "You"…
    public var author: String? = nil
    /// Typical error of the part against its outline in the photos after the change (mm), if it was measured.
    public var photoError: Double? = nil
    /// Scale before changing it (`set_scale`).
    public var previousScale: ScaleState? = nil
    /// In a reprocessing that kept the part: the settings the new scan would be printed with.
    public var scanPrep: PrintPrep? = nil

    public struct ScaleState: Codable, Sendable, Equatable {
        var markerScale: MarkerScaleEstimate?
        var calibrationSheet: CalibrationSheetInfo?
        var calibration: ScaleCalibration?
        var preferred: ScaleSource?
        init(_ m: SessionManifest) {
            (markerScale, calibrationSheet, calibration, preferred) = (m.markerScale, m.calibrationSheet, m.calibration, m.preferredScaleSource)
        }
        /// `rebuilt`: the reconstruction is a different one, and the sheet scale belonged to the mesh of that time. What
        /// was measured (the sheet, the calipers, already carried over) and what was chosen come back; the current sheet
        /// scale is corrected by however much the measurement changes.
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

/// What would be printed (the prepared mesh, in mm), summarized to compare before and after.
public struct PrintSnapshot: Codable, Sendable, Equatable {
    public var sizeMillimeters: [Double]
    public var triangles: Int
    public var watertight: Bool
    public var holes: Int
    public var largestHolePerimeter: Double?
    public var components: Int
    public var volumeCubicCentimeters: Double?
    /// Part of revolution: correction applied (or what fraction of its height is circular, even if not corrected).
    public var revolution: String?
    public var straightened: String?
    public var dimensions: [String: Double]
    public var notes: [String]

    /// Same part for practical purposes: a couple fewer degenerate triangles do not count.
    func sameShape(as o: Self) -> Bool {
        abs(triangles - o.triangles) <= max(4, triangles / 5000) && holes == o.holes && components == o.components && watertight == o.watertight
            && zip(sizeMillimeters, o.sizeMillimeters).allSatisfy { abs($0 - $1) < 0.01 }
            && abs((volumeCubicCentimeters ?? 0) - (o.volumeCubicCentimeters ?? 0)) < 0.002
    }

    public var text: String {
        var parts = [String(format: "%.2f × %.2f × %.2f mm", sizeMillimeters[0], sizeMillimeters[1], sizeMillimeters[2]),
                     "\(triangles) triangles", watertight ? "closed" : holes == 0 ? "closed, with walls touching" : "OPEN (\(holes) hole(s)\(largestHolePerimeter.map { String(format: ", the largest %.0f mm", $0) } ?? ""))",
                     "\(components) component(s)"]
        if let v = volumeCubicCentimeters { parts.append(String(format: "%.1f cm³", v)) }
        if let revolution { parts.append(revolution) }
        if let straightened { parts.append(straightened) }
        if !dimensions.isEmpty { parts.append("dimensions: " + dimensions.sorted { $0.key < $1.key }.map { String(format: "%@ %.2f", $0.key, $0.value) }.joined(separator: ", ")) }
        return parts.joined(separator: " · ") + (notes.isEmpty ? "" : "\nNotes: " + notes.joined(separator: " "))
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

    /// Adds a change and saves how the part ended up (and, with the first one, how it was): the app's timeline shows it at
    /// any point without redoing anything. It must be called with the change already applied.
    public static func append(_ edit: AssistantEdit, folder: SessionFolder) throws {
        let edits = try SessionFolder.exclusively(folder.exportsDirectory) {
            var edits = load(folder)
            edits.append(edit)
            try save(edits, folder: folder)
            return edits
        }
        keep(edit.id, folder: folder)
        // The oldest ones are dropped: they are a few MB each.
        for old in edits.dropLast(40) { ExactModel.remove(folder, id: old.id, in: .history) }
    }

    /// The part as it is before changing it ("E0", the scan, if nobody has changed it yet), if not already saved.
    public static func keepBefore(_ folder: SessionFolder) {
        let id = load(folder).last { !$0.undone }?.id ?? "E0"
        guard ExactModel.load(folder, id: id, in: .history) == nil else { return }
        keep(id, folder: folder)
    }

    /// The part being printed now, saved with its placement (still valid if processed again).
    private static func keep(_ id: String, folder: SessionFolder) {
        guard let prepared = try? PrintPart.prepare(folder: folder), var shape = try? current(folder, prepared: prepared) else { return }
        shape.id = id
        try? shape.save(folder, mesh: prepared.part.mesh, in: .history)
    }

    /// Undoes a change (`"last"`: the last one not undone) and, if it was not the last, first those that came after (each
    /// change saves the state from just before: undoing a middle one without the later ones would erase them without
    /// warning). Returns the requested change, or `nil` if there was none.
    @discardableResult
    public static func undo(_ id: String, folder: SessionFolder) throws -> AssistantEdit? {
        var edits = load(folder)
        guard let i = id == "last" ? edits.lastIndex(where: { !$0.undone }) : edits.firstIndex(where: { $0.id == id && !$0.undone }) else {
            return nil
        }
        // When going back to before a reprocessing that kept the part, the part from then is recovered with its shape.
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
        // It is marked over whatever is there now: the AI may have added a change meanwhile.
        try SessionFolder.exclusively(folder.exportsDirectory) {
            var now = load(folder)
            for j in now.indices where undone.contains(now[j].id) { now[j].undone = true }
            try save(now, folder: folder)
        }
        return edits[i]
    }

    /// Identifies the current reconstruction (OBJ date): touch-ups record which one they were made on.
    public static func reconstructionStamp(_ folder: SessionFolder) -> String? {
        guard let url = ReconOutputs.objURL(for: folder),
              let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return nil }
        return String(Int(date.timeIntervalSince1970))
    }

    /// The part as it would be printed now, summarized.
    public static func snapshot(folder: SessionFolder) throws -> (PrintSnapshot, TriangleMesh) {
        let prepared = try PrintPart.prepare(folder: folder)
        let mesh = prepared.part.mesh
        let a = MeshAnalyzer.analyze(mesh)
        let size = a.boundsMax.simd - a.boundsMin.simd
        let r = prepared.report
        var revolution: String?
        if let rev = r.revolution {
            revolution = String(format: "revolution: %.0f%% of the height circular, %d vertices corrected (mean %.2f mm, max %.2f mm), median Ø %.2f mm",
                                rev.circularFraction * 100, rev.verticesMoved, rev.meanCorrection, rev.maxCorrection, rev.medianDiameter)
        } else if r.prep.revolution != .off, let fit = RevolutionFit.detect(mesh) {
            revolution = String(format: "revolution: not corrected (%.0f%% of the height circular; automatic needs ≥ 60%%)", fit.circularFraction * 100)
        }
        let straightened = r.straighten.map { String(format: "straightened: %d features, %d vertices (max %.2f mm)", $0.changes.count, $0.movedVertices, $0.maxDisplacement) }
        var dims: [String: Double] = [:]
        for d in r.dimensions { if let v = d.after ?? d.before { dims[d.id] = v } }
        let snapshot = PrintSnapshot(sizeMillimeters: [size.x, size.y, size.z], triangles: a.triangleCount, watertight: a.isWatertight,
                                     holes: a.holes.count, largestHolePerimeter: a.holes.map(\.perimeter).max(),
                                     components: a.components.count, volumeCubicCentimeters: a.volume.map { $0 / 1000 },
                                     revolution: revolution, straightened: straightened, dimensions: dims, notes: r.notes)
        return (snapshot, mesh)
    }
}

// MARK: - Editing tools

extension AssistantToolbox {
    static var editSpecs: [ToolSpec] {
        let views = JSONValue.array(ViewRenderer.View.allCases.map { .string($0.rawValue) } + [.string("none")])
        let keepBool: JSONValue = ["type": "string", "enum": ["keep", "true", "false"]]
        return [
            ToolSpec(name: "inspect_print_mesh",
                     description: "The part AS IT WOULD BE PRINTED now (prepared mesh in mm, not the reconstruction): size, whether it is closed, holes, components, volume, part-of-revolution correction, straightening, dimensions and notes; with view other than none, also a shaded image of that mesh. Use it before and after each change to check it.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["view"],
                                   "properties": ["view": ["type": "string", "enum": views]]]),
            ToolSpec(name: "apply_print_fix",
                     description: "APPLIES (does not propose) a change in how the part is prepared for printing and returns before/after. The reconstruction is not touched and it can be undone (undo_edit). Each field: keep to leave it unchanged. repair: close holes, remove floating pieces, orient faces. surface: auto | off | mm inward (e.g. \"0.3\") to compensate for a swollen surface. fit_to_dimensions: fit scale and surface to the caliper dimensions. straighten: flatten faces and round holes (mechanical parts). revolution: auto | on | off: part of revolution (can, bottle, bushing): each circular section to its radius, removes dents from smooth areas; on forces it even if only part of the part is circular. silhouette: fit to the photo silhouettes (visual hull): fills smooth dents of up to 4 mm and pulls in what sticks out of the real part (on by default; turn it off if it fills a real recess).",
                     inputSchema: ["type": "object", "additionalProperties": false,
                                   "required": ["repair", "surface", "fit_to_dimensions", "straighten", "revolution", "silhouette", "title", "reason"],
                                   "properties": ["repair": keepBool, "surface": ["type": "string"], "fit_to_dimensions": keepBool,
                                                  "straighten": keepBool,
                                                  "revolution": ["type": "string", "enum": ["keep", "auto", "on", "off"]],
                                                  "silhouette": keepBool,
                                                  "title": ["type": "string"], "reason": ["type": "string"]]]),
            ToolSpec(name: "clean_remnants",
                     description: "APPLIES: recomputes in each photo the mask of the part alone (without sheet or table) and removes from the mesh the bits of sheet or table stuck to the base (what falls outside the part silhouette in most photos). It also enlarges the crop if the part stuck out of it. Takes a few seconds; returns before/after.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["title", "reason"],
                                   "properties": ["title": ["type": "string"], "reason": ["type": "string"]]]),
            ToolSpec(name: "set_crop",
                     description: "APPLIES: isolate the part from its surroundings with the guided capture volume (true) or use the whole mesh (false). Returns before/after.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["enabled", "reason"],
                                   "properties": ["enabled": ["type": "boolean"], "reason": ["type": "string"]]]),
            ToolSpec(name: "find_defects",
                     description: "Local defects of the part as it would be printed: bumps and dents with their height or depth in mm, size, center (mm, STL system) and whether they are on a flat face, and holes with their perimeter (IDs S*). The reference is the surface itself smoothed while preserving edges: very thin parts (a cable) or tight curves may show up as a bump; look at them with render_region before touching them. With view other than none, a color map of the whole part (red bump, blue dent, gray fine).",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["view", "scale_mm"],
                                   "properties": ["mesh": ["type": "string", "enum": ["print", "draft"], "description": "print (default): what gets printed; draft: the exact model draft, to check it before applying it"], "view": ["type": "string", "enum": views],
                                                  "scale_mm": ["type": "number", "description": "Reference radius (mm): defects up to ~half of it are seen: 8 for small bumps and dents; 20–40 for large dents."]]]),
            ToolSpec(name: "render_region",
                     description: "Close-up of an area of the part as it would be printed (center in mm, STL system, and radius in mm), viewed from outside. mode shaded (shape) or deviation (red bump, blue dent). To see a defect before and after fixing it.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["center", "radius", "mode"],
                                   "properties": ["center": ["type": "array", "items": ["type": "number"], "minItems": 3, "maxItems": 3],
                                                  "radius": ["type": "number"],
                                                  "mode": ["type": "string", "enum": ["shaded", "deviation"]]]]),
            ToolSpec(name: "edit_mesh",
                     description: "APPLIES a local touch-up to the part that gets printed (saved in the preparation, shows in the STL and the viewer, and is undone with undo_edit). operation: flatten (brings the area to the plane of the face around it: dents or bumps on flat faces), smooth (smooths the area without rounding sharp edges: bumps, dents or ripples on curved surfaces; strength 0–1), fill_holes (covers holes of up to size mm of perimeter across the whole part; center is ignored), round (part of revolution: restores a large dent to roundness by pushing what is sunken out to the radius of the healthy part of each section; for what smooth does not fill). center: mm, STL system (that of find_defects). size: area radius in mm (somewhat larger than the defect). Returns before/after, also the maximum deviation in the area (with round, judge it with render_region and find_defects at a large scale: filling changes the local curvature).",
                     inputSchema: ["type": "object", "additionalProperties": false,
                                   "required": ["operation", "center", "size", "strength", "title", "reason"],
                                   "properties": ["operation": ["type": "string", "enum": .array(MeshEdit.Operation.allCases.map { .string($0.rawValue) })],
                                                  "center": ["type": "array", "items": ["type": "number"], "minItems": 3, "maxItems": 3],
                                                  "size": ["type": "number"], "strength": ["type": "number"],
                                                  "title": ["type": "string"], "reason": ["type": "string"]]]),
            ToolSpec(name: "perfect_shape",
                     description: "APPLIES: makes a detected shape exact (IDs from find_defects or get_diagnostics, of the part as it is now: request them again after each change). A flat face P* goes exactly to its plane; a hole or boss C* goes exactly to a cylinder, with the diameter diameter (mm) if you know it (from a user dimension or because it is a standard measurement, e.g. not 8 for an M8 through hole: give it only if certain) or 0 for the measured one. Returns that shape's deviation before and after. Use it on shapes the part really has (what is seen in the images), not on freeform surfaces.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["feature", "diameter", "title", "reason"],
                                   "properties": ["feature": ["type": "string"], "diameter": ["type": "number"],
                                                  "title": ["type": "string"], "reason": ["type": "string"]]]),
            ToolSpec(name: "undo_edit",
                     description: "Undoes a change of yours (id from the list, or \"last\" for the last one); if it is not the last, it also undoes those that came after. Use it if the part ended up worse after a change.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["id"],
                                   "properties": ["id": ["type": "string"]]]),
            ToolSpec(name: "list_edits",
                     description: "Changes you have made in this session (yours and from earlier reviews), with before/after and whether they were undone.",
                     inputSchema: empty),
        ]
    }

    /// The change, with who made it.
    func signed(_ edit: AssistantEdit) -> AssistantEdit {
        var e = edit
        e.author = author
        return e
    }

    /// `nil` if the tool is not an editing one.
    func runEdit(_ name: String, _ args: JSONValue) async throws -> [ContentPart]? {
        let folder = context.folder
        switch name {
        case "inspect_print_mesh":
            let (snapshot, mesh) = try AssistantEditLog.snapshot(folder: folder)
            var parts: [ContentPart] = [.text("Part to print: " + snapshot.text)]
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
            var text = defects.isEmpty ? "No local defects: the surface is smooth and closed."
                : "Local defects (from most to least severe):\n" + defects.map(\.text).joined(separator: "\n")
            // Ideal shapes detected and how far they deviate (for perfect_shape).
            let shapes = ShapeConformance.shapes(mesh).shapes.prefix(12)
            if !shapes.isEmpty {
                text += "\n\nDetected shapes and their deviation from the ideal shape (perfect_shape makes them exact):\n"
                    + shapes.map(\.text).joined(separator: "\n")
            }
            if let (fit, worst) = ShapeConformance.sections(mesh), !worst.isEmpty {
                text += String(format: "\n\nPart of revolution (%.0f%% of the height circular). Least round sections:\n", fit.circularFraction * 100)
                    + worst.map { String(format: "at %.0f mm height: sinks %.2f mm below the healthy radius %.2f (at %.1f, %.1f, %.1f)",
                                         $0.height, $0.dent, $0.radius, $0.at[0], $0.at[1], $0.at[2]) }.joined(separator: "\n")
                    + "\n(edit_mesh round on that area restores them to roundness)"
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
                throw ToolError.badArguments("center [x, y, z] and radius in mm")
            }
            let (_, mesh) = try AssistantEditLog.snapshot(folder: folder)
            var scene = ViewRenderer.Scene(mesh: mesh)
            let mode: ViewRenderer.Mode = args["mode"]?.string == "deviation" ? .deviation : .shaded
            if mode == .deviation { scene.vertexDeviation = SurfaceDefects.find(mesh).deviation }
            let center = SIMD3(c[0], c[1], c[2])
            let b = mesh.bounds
            let mid = SIMD3<Double>((b.min + b.max) / 2)
            // From outside: from the part center toward the area (and somewhat from above if it falls on the axis).
            var dir = center - mid
            if simd_length(SIMD2(dir.x, dir.y)) < 1e-3 { dir = SIMD3(0.3, -0.3, 1) }
            let image = try ViewRenderer.render(scene, view: .iso, mode: mode, size: CGSize(width: 960, height: 960),
                                                focus: .init(center: center, radius: r * 1.4, direction: dir))
            return [.text(String(format: "Area of Ø %.1f mm at (%.1f, %.1f, %.1f), mode %@.", 2 * r, c[0], c[1], c[2], mode.rawValue)),
                    .image(try Self.png(image), mediaType: "image/png")]

        case "list_edits":
            let edits = AssistantEditLog.load(folder)
            guard !edits.isEmpty else { return [.text("There are no changes in this session yet.")] }
            return [.text(edits.map { e in
                "\(e.id) · \(e.title)\(e.undone ? " (UNDONE)" : "") — \(e.reason)\n  before: \(e.before?.text ?? "?")\n  after: \(e.after?.text ?? "?")"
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
                throw ToolError.badArguments("there is no change \(wanted) left to undo")
            }
            let (now, _) = try AssistantEditLog.snapshot(folder: folder)
            return [.text("Undone “\(edit.title)”. Now: " + now.text)]

        default:
            return nil
        }
    }

    private func applyEdit(_ name: String, _ args: JSONValue, folder: SessionFolder) async throws -> [ContentPart] {
        AssistantEditLog.keepBefore(folder)
        let manifest = try folder.readManifest()
        let (before, _) = try AssistantEditLog.snapshot(folder: folder)
        // Local touch-up: maximum deviation in the area before (and after, at the end).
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
                    throw ToolError.badArguments("surface: keep | auto | off | mm between −2 and 2")
                }
                prep.surface = .manual(mm)
            }
            if let r = args["revolution"]?.string, r != "keep" {
                guard let v = PrintPrep.Revolution(rawValue: r) else { throw ToolError.badArguments("revolution: keep | auto | on | off") }
                prep.revolution = v
            }
            guard prep != old else { return [.text("Nothing to change: the preparation was already that. Now: " + before.text)] }
            edit.previousPrep = old
            try folder.updateManifest { $0.printPrep = prep }

        case "clean_remnants":
            edit.touchedSilhouette = true
            edit.previousSilhouette = SilhouetteCarve.load(folder)
            let masks = try await PartMasks.regenerate(folder: folder)
            let carve = try? SilhouetteCarve.build(folder: folder)
            edit.reason += String(format: " [part masks in %d of %d photos; %@]", masks.shots.count,
                                  masks.shots.count + masks.failed.count,
                                  carve.map { "\($0.removedPartVertices) remnant vertices removed" + ($0.extent != nil ? ", crop fitted to the part" : "") }
                                    ?? "no remnants to remove")

        case "edit_mesh":
            guard let op = args["operation"]?.string.flatMap(MeshEdit.Operation.init(rawValue:)),
                  let size = args["size"]?.double, size > 0, size <= 500 else {
                throw ToolError.badArguments("operation flatten | smooth | fill_holes | round, and size in mm")
            }
            let c = args["center"]?.array?.compactMap(\.double) ?? []
            guard op == .fillHoles || c.count == 3 else { throw ToolError.badArguments("center [x, y, z] in mm") }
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
            guard let fid = args["feature"]?.string?.uppercased() else { throw ToolError.badArguments("feature (P* or C*)") }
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
                    throw ToolError.badArguments(String(format: "the requested diameter (%.2f) is far from the measured one (%.2f): check that it is that shape", wanted, cyl.diameter))
                }
                retouch = MeshEdit(operation: .cylinder, center: [c.x, c.y, c.z], size: extent(features.planes.count + k, from: c) + 0.5,
                                   axis: [c.x, c.y, c.z, a.x, a.y, a.z], radius: wanted > 0 ? wanted / 2 : cyl.radius)
                retouch.refit = true
                retouch.fixedRadius = wanted > 0
            } else {
                throw ToolError.badArguments("there is no shape \(fid) now (call find_defects again: IDs change after each touch-up)")
            }
            retouch.reconstruction = AssistantEditLog.reconstructionStamp(folder)
            shapeBefore = retouch.conformance(in: mesh)
            shapeEdit = retouch
            let old = manifest.printPrep ?? PrintPrep()
            var prep = old
            prep.meshEdits.append(retouch)
            edit.previousPrep = old
            try folder.updateManifest { $0.printPrep = prep }
            if edit.title == name { edit.title = "Exact shape: \(fid)" }

        case "set_crop":
            guard let enabled = args["enabled"]?.bool else { throw ToolError.badArguments("enabled") }
            let current = PartGeometry.currentCrop(folder: folder, manifest: manifest, alignment: ARKitAlignmentFile.load(folder))
            guard let current else { throw ToolError.badArguments("this session has no crop volume (it is not a guided capture)") }
            guard current.enabled != enabled else { return [.text("The crop was already \(enabled ? "on" : "off"). Now: " + before.text)] }
            edit.previousCropEnabled = current.enabled
            edit.title = enabled ? "Isolate the part" : "Use the whole mesh"
            try PartGeometry.setCropEnabled(enabled, folder: folder)

        default:
            throw ToolError.badArguments(name)
        }
        let (after, _) = try AssistantEditLog.snapshot(folder: folder)
        edit.after = after
        // A touch-up that touches nothing is not a change: it is removed and reported.
        if name == "edit_mesh", after.sameShape(as: before), let old = edit.previousPrep {
            try folder.updateManifest { $0.printPrep = old }
            return [.text("Nothing changed (not saved): " + (old.exactModel == nil ? "there is nothing there that this operation can fix; try another center, size or operation."
                : "an exact model is being printed, which is corrected with edit_model, not by touching up the mesh."))]
        }
        try AssistantEditLog.append(signed(edit), folder: folder)
        var local = ""
        if let zone = localZone, let now = try? Self.localDeviation(folder: folder, center: zone.center, radius: zone.radius) {
            local = String(format: "\nIn the area: maximum deviation %.2f → %.2f mm.", zone.before, now)
        }
        if let shapeEdit, let b = shapeBefore, let mesh = try? AssistantEditLog.snapshot(folder: folder).1, let a = shapeEdit.conformance(in: mesh) {
            local = String(format: "\nShape: RMS %.3f → %.3f mm, maximum %.3f → %.3f mm (%d vertices).", b.rms, a.rms, b.max, a.max, a.count)
        }
        return [.text("Applied \(edit.id) “\(edit.title)”.\nBefore: \(before.text)\nAfter: \(after.text)\(local)\nIf it got worse, undo_edit \(edit.id).")]
    }

    /// Maximum deviation (mm) of the smoothed surface within an area of the part that gets printed.
    static func localDeviation(folder: SessionFolder, center c: [Double], radius: Double) throws -> Double {
        let (_, mesh) = try AssistantEditLog.snapshot(folder: folder)
        return SurfaceDefects.worstDeviation(mesh, center: SIMD3(c[0], c[1], c[2]), radius: radius)
    }
}
