import CoreGraphics
import Foundation
import ScanCore
import simd

// MARK: - Tools for rebuilding the part with exact shapes

/// What an LLM needs to make an exact part: see it up close and measure it in the photos, describe it with shapes and named
/// measurements, fit it to the photos, check it and put it in place of the scanned mesh.
extension AssistantToolbox {
    static let vector3: JSONValue = ["type": "array", "items": ["type": "number"], "minItems": 3, "maxItems": 3]

    static var modelingSpecs: [ToolSpec] {
        let plane: JSONValue = ["type": "string", "enum": ["xy", "xz", "yz"]]
        let view: JSONValue = ["type": "string", "enum": .array(ViewRenderer.View.allCases.map { .string($0.rawValue) } + ["none"])]
        return [
            ToolSpec(name: "modeling_guide",
                     description: "How to remake the part with EXACT SHAPES (flat faces, sharp edges, round holes, engravings, text) and named measurements: the model language, an example and the order of work. Read it before build_model. It is what brings the part closest to the real one when it is made of flat faces, cylinders, cones or shapes of revolution; for organic shapes, touch up the mesh (edit_mesh, clean_remnants).",
                     inputSchema: empty),
            ToolSpec(name: "face_photo",
                     description: "A face of the part seen HEAD-ON in the photo that shows it best, rectified and with a mm ruler on top: read directly there the coordinates of engraved lines, slots, buttons and lettering. plane and at: the plane of the face (xy at z = at, xz at y = at, yz at x = at) in the model's coordinate system if there is a draft or version in use (otherwise, the STL's). rect: [u0, v0, u1, v1] in mm (without it, the whole face). side: + if looking from the positive side of the normal, − from the negative. photo: 0 = the best one. The image is projected onto the model surface, so it also works for faces at several levels (flat true: onto the plane). For a tilted face (chamfer, cone), frame rotates the coordinate system: {yaw, pitch, roll, origin: [x, y, z]}. edges: draws the part's edges on top (to check that the model details fall in the right place).",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["plane", "at", "side"],
                                   "properties": ["plane": plane, "at": ["type": "number"],
                                                  "rect": ["type": "array", "items": ["type": "number"], "minItems": 4, "maxItems": 4],
                                                  "side": ["type": "string", "enum": ["+", "-"]], "photo": ["type": "integer"],
                                                  "enhance": ["type": "boolean", "description": "Enhance contrast (on by default)"],
                                                  "relief": ["type": "boolean", "description": "Relief map: combines several photos and brings out in dark all the lines, slots and lettering (best for dark or smooth parts)"],
                                                  "flat": ["type": "boolean"], "frame": ["type": "object"],
                                                  "edges": ["type": "boolean"]]]),
            ToolSpec(name: "zoom_photo",
                     description: "A detail enlarged to the photo's full resolution (much more than get_part_photos), with enhanced contrast and the photo pixels marked on the borders. center: point on the part (mm, STL coordinate system); radius: mm. photo: index, or 0 for the one that sees it best. edges: with the part's edges on top.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["photo", "center", "radius"],
                                   "properties": ["photo": ["type": "integer"], "center": vector3, "radius": ["type": "number"],
                                                  "enhance": ["type": "boolean"], "edges": ["type": "boolean"]]]),
            ToolSpec(name: "locate_points",
                     description: "MEASURES in the photos: locates in 3D points you mark in two or more separate photos, and gives the distance between them (this also measures how deep something sinks or how far it protrudes). Each view is {photo, x, y} with the pixels from the zoom_photo borders, or {photo, plane, at, side, u, v} with the coordinates read on a face_photo of that photo (read them on each photo separately: repeating the same numbers measures nothing). With a single photo, the point of the surface seen there. Returns coordinates in mm (STL and model coordinate system) and the error. For measuring what the mesh does not capture.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["points"],
                                   "properties": ["points": ["type": "array", "maxItems": 20, "items": [
                                       "type": "object", "required": ["name", "views"],
                                       "properties": ["name": ["type": "string"],
                                                      "views": ["type": "array", "maxItems": 8, "items": [
                                                          "type": "object", "required": ["photo"],
                                                          "properties": ["photo": ["type": "integer"], "x": ["type": "number"], "y": ["type": "number"], "plane": plane,
                                                                         "at": ["type": "number"], "side": ["type": "string", "enum": ["+", "-"]], "u": ["type": "number"], "v": ["type": "number"],
                                                                         "flat": ["type": "boolean"]]]]]]]]]),
            ToolSpec(name: "section_part",
                     description: "Cuts the part by a plane and returns the outline with its points in mm (already simplified), the circles it finds and, if it is curved, the few points of a smooth curve that follows it, ready to copy; with a scale drawing: the model's polygons and radii come from there. mesh: scan (scanned mesh), print (the one printed), draft or both (scanned in black and draft in magenta). plane and at as in face_photo.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["mesh", "plane", "at"],
                                   "properties": ["mesh": ["type": "string", "enum": ["scan", "print", "draft", "both"]], "plane": plane,
                                                  "at": ["type": "number"],
                                                  "tolerance": ["type": "number", "description": "mm when simplifying the outline (0.25 by default)"]]]),
            ToolSpec(name: "build_model",
                     description: "Writes (or replaces) the DRAFT of the exact model and says how much it resembles the photos: error in mm against the real outline, and the M* zones where something is missing or in excess. It does not change what gets printed: ReconStudio shows it live. model: the JSON explained by modeling_guide.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["model"],
                                   "properties": ["model": ["type": "object"], "view": view]]),
            ToolSpec(name: "edit_model",
                     description: "Changes part of the draft without rewriting it: set_params (new values or parameters), set_parts (complete parts: they replace the one with the same id, or are added at the end or after after), remove_parts (ids) and set_frame. Returns the same as build_model.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": [],
                                   "properties": ["set_params": ["type": "object"], "set_parts": ["type": "array", "items": ["type": "object"]],
                                                  "after": ["type": "string"], "remove_parts": ["type": "array", "items": ["type": "string"]],
                                                  "remove_params": ["type": "array", "items": ["type": "string"]],
                                                  "set_frame": ["type": "object"], "view": view]]),
            ToolSpec(name: "get_model",
                     description: "The exact model as JSON with the uncertainty of each fitted measurement, and the saved versions. which: draft (default) or the id of a version (M1, M2…).",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": [], "properties": ["which": ["type": "string"]]]),
            ToolSpec(name: "fit_model",
                     description: "FITS the draft's measurements to the photos: moves at once the parameters (within their sigma and limits) and each camera slightly until the model outline matches the real edge of the part in all photos, to tenths of a mm. Takes a few seconds. params: which ones (empty = all that do not have fit false). Returns each measurement with its uncertainty, the error and the M* zones that still do not match. Set the measurements given by the user with fit false.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["params"],
                                   "properties": ["params": ["type": "array", "items": ["type": "string"]],
                                                  "on_sheet": ["type": "boolean", "description": "The part was resting on the calibration sheet (yes by default): its lowest point is placed on it. false if it was photographed on something else"],
                                                  "view": view]]),
            ToolSpec(name: "apply_model",
                     description: "APPLIES the draft: the part that gets printed becomes the exact model (closed mesh, with sharp edges), instead of the scanned mesh, which is not touched. Undone with undo_edit. Do it when the error is smaller than the scanned mesh's and you have checked the details with face_photo edges.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["title", "reason"],
                                   "properties": ["title": ["type": "string"], "reason": ["type": "string"]]]),
            ToolSpec(name: "use_model",
                     description: "APPLIES: prints another saved version of the exact model (M1, M2…) or goes back to the scanned mesh (scan). Undone with undo_edit.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["version", "reason"],
                                   "properties": ["version": ["type": "string"], "reason": ["type": "string"]]]),
            ToolSpec(name: "import_model",
                     description: "APPLIES a mesh you made outside (OpenSCAD, Blender, CadQuery…): binary .stl or .obj in mm, in the same coordinate system as exports/part_scaled_mm.stl. An .obj can bring its own colors (textures or Kd in its .mtl, next to it, or vertex colors): colors file, the default, uses them; photos paints the mesh with the photos. It replaces the scanned mesh without touching it (undo_edit removes it) and is compared with the photos.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["path", "title", "reason"],
                                   "properties": ["path": ["type": "string"], "colors": ["type": "string", "enum": ["file", "photos"]], "title": ["type": "string"], "reason": ["type": "string"]]]),
            ToolSpec(name: "set_scale",
                     description: "APPLIES the scale (the real size of the whole part). mode sheet: with what A–B and C–D on the printed sheet really measure with a ruler (nominal 140 mm; if it was printed reduced, everything comes out large); how: what they were measured with. mode reference: with a real measurement of the part (real_mm) and what it measures now (measured_mm). mode source: use another source that is already computed (markers, lidar, arkit, caliper). Only with measurements the user gives you: do not make them up. The exact model is rescaled with everything. Undone with undo_edit.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["mode", "reason"],
                                   "properties": ["mode": ["type": "string", "enum": ["sheet", "reference", "source"]], "ab_mm": ["type": "number"], "cd_mm": ["type": "number"],
                                                  "how": ["type": "string", "enum": ["ruler", "calipers"]],
                                                  "real_mm": ["type": "number"], "measured_mm": ["type": "number"],
                                                  "source": ["type": "string", "enum": ["markers", "lidar", "arkit", "caliper"]], "reason": ["type": "string"]]]),
            ToolSpec(name: "export_part",
                     description: "Writes the part ready for the slicer (3mf or stl, in mm) and estimates grams, time and filament. Returns the path.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["format", "material"],
                                   "properties": ["format": ["type": "string", "enum": ["3mf", "stl"]],
                                                  "material": ["type": "string", "enum": .array(PrintMaterial.allCases.map { .string($0.rawValue) })]]]),
        ]
    }

    static let modelingEdits: Set<String> = ["apply_model", "use_model", "import_model", "set_scale"]

    // MARK: - Run

    /// `nil` if the tool does not belong to this group.
    func runModeling(_ name: String, _ args: JSONValue) async throws -> [ContentPart]? {
        let folder = context.folder
        switch name {
        case "modeling_guide":
            return [.text(Self.modelingGuide)]

        case "face_photo", "zoom_photo", "locate_points":
            guard photosAllowed else { return [.text("The user does not allow sending capture photos.")] }
            let (place, local) = try workingPlace(folder)
            let bench = try PhotoTools.Bench(folder: folder, draft: local == "of the draft")
            if name == "locate_points" { return try locatePoints(args, bench: bench, place: place, local: local) }
            let picture: PhotoTools.Picture
            if name == "face_photo" {
                var o = PhotoTools.FaceOptions()
                o.place = place
                guard let plane = args["plane"]?.string.flatMap(ShapeModel.Plane.init), let at = args["at"]?.double else { throw ToolError.badArguments("plane and at") }
                (o.plane, o.at) = (plane, at)
                if let r = args["rect"]?.array?.compactMap(\.double) {
                    guard r.count == 4 else { throw ToolError.badArguments("rect [u0, v0, u1, v1]") }
                    (o.lo, o.hi) = (SIMD2(min(r[0], r[2]), min(r[1], r[3])), SIMD2(max(r[0], r[2]), max(r[1], r[3])))
                }
                o.side = args["side"]?.string == "-" ? -1 : 1
                o.photo = args["photo"]?.int.flatMap { $0 > 0 ? $0 : nil }
                o.enhance = args["enhance"]?.bool ?? true
                o.relief = args["relief"]?.bool ?? false
                o.onSurface = !(args["flat"]?.bool ?? false)
                if let raw = args["frame"], raw.object?.isEmpty == false {
                    o.place = try place.inside(try JSONDecoder().decode(ShapeModel.Frame.self, from: raw.data()))
                }
                if args["rect"] == nil {
                    // Without rect, the whole face.
                    var lo = SIMD2<Double>(repeating: .infinity), hi = -lo
                    for p in bench.mesh.positions { let q = plane.split(o.place.local(SIMD3<Double>(p))).0; lo = simd_min(lo, q); hi = simd_max(hi, q) }
                    (o.lo, o.hi) = (lo - 2, hi + 2)
                }
                o.edges = args["edges"]?.bool ?? false
                picture = try PhotoTools.face(bench, o)
            } else {
                guard let c = args["center"]?.array?.compactMap(\.double), c.count == 3, let radius = args["radius"]?.double else { throw ToolError.badArguments("center [x, y, z] and radius") }
                let p = SIMD3(c[0], c[1], c[2]), best = PhotoTools.bestPhotos(bench, for: p)
                let index = args["photo"]?.int ?? 0
                guard index > 0 || !best.isEmpty else { throw ToolError.badArguments("no photo sees that point") }
                var z = try PhotoTools.zoom(bench, index: index > 0 ? index : best[0], center: p, radius: radius, enhance: args["enhance"]?.bool ?? true,
                                            edges: args["edges"]?.bool ?? false)
                if !best.isEmpty { z.text += " Photos that see it best: " + best.map { "#\($0)" }.joined(separator: ", ") + "." }
                picture = z
            }
            look(photo: picture.photo, center: picture.center, radius: picture.radius)
            return [.text(picture.text + (name == "face_photo" ? " Coordinates in the \(local) coordinate system\(args["frame"]?.object?.isEmpty == false ? ", rotated with frame" : "")." : "")), .image(try Self.jpeg(picture.image), mediaType: "image/jpeg")]

        case "section_part":
            guard let plane = args["plane"]?.string.flatMap(ShapeModel.Plane.init), let at = args["at"]?.double else { throw ToolError.badArguments("plane and at") }
            let which = args["mesh"]?.string ?? "print", (place, local) = try workingPlace(folder)
            func scan() throws -> TriangleMesh { try PrintPart.prepare(folder: folder, prep: { var p = (try? folder.readManifest())?.printPrep ?? PrintPrep(); p.exactModel = nil; return p }()).part.mesh }
            func draft() throws -> TriangleMesh {
                guard let exact = try ModelWorkshop.current(folder: folder), let mesh = exact.mesh(folder) else { throw ToolError.badArguments("there is no draft (build_model)") }
                return mesh
            }
            let meshes: [(String, TriangleMesh)] = switch which {
            case "scan": [("scanned mesh", try scan())]
            case "draft": [("draft", try draft())]
            case "both": [("scanned mesh (black)", try scan()), ("draft (magenta)", try draft())]
            default: [("part that gets printed", try AssistantEditLog.snapshot(folder: folder).1)]
            }
            let sets = try meshes.map { try PhotoTools.section($0.1, place: place, plane: plane, at: at, tolerance: max(0.02, args["tolerance"]?.double ?? 0.25)) }
            var text = "Section \(plane.rawValue) at \(String(format: "%.2f", at)) mm, \(local) coordinate system:\n"
            for (m, loops) in zip(meshes, sets) {
                text += "· \(m.0): " + (loops.isEmpty ? "does not cut it\n" : "\(loops.count) outline(s)\n")
                for (i, l) in loops.prefix(8).enumerated() {
                    let lo = l.points.reduce(l.points[0], simd_min), hi = l.points.reduce(l.points[0], simd_max)
                    text += String(format: "  %d) %.2f × %.2f mm, area %.1f mm²%@", i + 1, hi.x - lo.x, hi.y - lo.y, l.area, l.closed ? "" : ", OPEN")
                    if let c = l.circle { text += String(format: " · CIRCLE center (%.2f, %.2f) r %.3f (deviates %.2f mm)", c.center.x, c.center.y, c.radius, c.error) }
                    else {
                        text += " · points " + l.points.prefix(60).map { String(format: "[%.2f,%.2f]", $0.x, $0.y) }.joined() + (l.points.count > 60 ? "… (\(l.points.count))" : "")
                        if let c = l.curve {
                            let smooth = switch c.smooth { case .all: "true"; case .points(let p): "[" + p.map(String.init).joined(separator: ",") + "]" }
                            text += String(format: "\n     CURVE, deviates %.2f mm: \"polygon\": [", c.error) + c.points.map { String(format: "[%.2f,%.2f]", $0.x, $0.y) }.joined(separator: ",") + "], \"smooth\": \(smooth)"
                        }
                    }
                    text += "\n"
                }
            }
            guard sets.contains(where: { !$0.isEmpty }) else { return [.text(text)] }
            return [.text(text), .image(try Self.png(try PhotoTools.drawSections(sets, plane: plane)), mediaType: "image/png")]

        case "build_model":
            guard let raw = args["model"] else { throw ToolError.badArguments("model") }
            // Some clients send the object as text.
            var model = try ShapeModel.parse(raw.string.map { Data($0.utf8) } ?? raw.data())
            // Its coordinates are the current ones, unless it comes from get_model with its base set.
            if let base = model.base, base.isIdentity { model.base = nil }
            let first = ExactModel.load(folder, id: ExactModel.draftID) == nil
            let out = try await present(try ModelWorkshop.setDraft(model, folder: folder), args)
            keepStep((first ? "First model" : "Model remade") + " (\(model.parts.count == 1 ? "1 part" : "\(model.parts.count) parts"))", name, folder: folder)
            return out

        case "edit_model":
            guard let exact = try ModelWorkshop.current(folder: folder), let model = exact.model else { throw ToolError.badArguments("there is no draft: use build_model") }
            var json = try JSONValue.parse(model.json(pretty: false)).object ?? [:]
            var params = json["params"]?.object ?? [:]
            for (k, v) in args["set_params"]?.object ?? [:] {
                // A bare number changes the value and keeps the rest.
                if v.double != nil, var old = params[k]?.object { old["value"] = v; params[k] = .object(old) } else { params[k] = v }
            }
            for k in (args["remove_params"]?.array ?? []).compactMap(\.string) { params[k] = nil }
            var parts = json["parts"]?.array ?? []
            let gone = Set((args["remove_parts"]?.array ?? []).compactMap(\.string)), known = Set(parts.compactMap { $0["id"]?.string })
            if let missing = gone.first(where: { !known.contains($0) }) { throw ToolError.badArguments("there is no part “\(missing)” (there are \(known.sorted().joined(separator: ", ")))") }
            parts.removeAll { $0["id"]?.string.map(gone.contains) == true }
            var place = args["after"]?.string.flatMap { a in parts.firstIndex { $0["id"]?.string == a }.map { $0 + 1 } } ?? parts.count
            for p in args["set_parts"]?.array ?? [] {
                if let id = p["id"]?.string, let i = parts.firstIndex(where: { $0["id"]?.string == id }) { parts[i] = p } else { parts.insert(p, at: place); place += 1 }
            }
            json["params"] = .object(params)
            json["parts"] = .array(parts)
            if let f = args["set_frame"] { json["frame"] = f }
            var saved = try ModelWorkshop.setDraft(ShapeModel.parse(JSONValue.object(json).data()), folder: folder)
            // The measurements that did not change are still the fitted ones.
            saved.exact.sigmas = exact.sigmas.filter { saved.exact.model?.params[$0.key]?.value == model.params[$0.key]?.value }
            // Adding details does not undo the fit.
            saved.exact.fittedAt = saved.exact.sigmas.isEmpty ? nil : exact.fittedAt
            try saved.exact.save(folder, mesh: saved.mesh)
            let out = try await present(saved, args)
            keepStep(saved.exact.model.map { Self.summary(from: model, to: $0) } ?? "Model touch-up", name, folder: folder)
            return out

        case "get_model":
            let which = args["which"]?.string ?? ExactModel.draftID
            let versions = ExactModel.versions(folder), using = (try? folder.readManifest())?.printPrep?.exactModel
            let list = "Versions: " + (versions.isEmpty ? "none" : versions.map { v in
                v.id + (v.id == using ? " (in use)" : "") + (v.importedFrom.map { " imported from \($0)" } ?? "") + (v.kept == true ? " the part from before processing again" : "") + (v.medianError.map { String(format: ", error %.2f mm", $0) } ?? "")
            }.joined(separator: " · ")) + (using == nil ? " · the scanned mesh is printed" : "")
            guard let exact = try ModelWorkshop.current(["draft", ""].contains(which) ? ExactModel.draftID : which, folder: folder) else { return [.text("There is no \(which). " + list)] }
            guard let model = exact.model else { return [.text("\(exact.id) is \(exact.kept == true ? "the part from before processing again" : "an imported mesh (\(exact.importedFrom ?? "?"))"): it has no measurements to change. " + list)] }
            return [.text(list + Self.sigmaText(exact) + Self.baseText(model) + "\n" + String(decoding: try model.json(pretty: false), as: UTF8.self))]

        case "fit_model":
            let wanted = (args["params"]?.array ?? []).compactMap(\.string)
            let report = try ModelWorkshop.fit(names: wanted, folder: folder, onSheet: args["on_sheet"]?.bool ?? true) { [onProgress] i, stats in
                onProgress?(String(format: "Round %d: error %.2f mm", i, stats.median))
            }
            tell(String(format: "Matches the photos to %.2f mm", report.result.after.median))
            keepStep("Measurements fitted to \(report.result.after.photos) photos", name, folder: folder)
            var text = String(format: "Fitted in %.1f s with %d photos and the cameras repositioned.\n", report.seconds, report.result.after.photos)
            text += (report.previousError.map { String(format: "Before: typical error %.2f mm. ", $0) } ?? "") + "Now: " + Self.statsText(report.result.after) + scanReference(folder) + "\n"
            for (i, n) in report.names.enumerated() {
                text += String(format: "  %@: %.3f → %.3f ± %.2f", n, report.before[i], report.exact.model!.params[n]!.value, report.result.sigmas[i])
                    + (report.atLimit.contains(n) ? " ← AT THE min/max LIMIT" : "") + (report.exact.model!.params[n]!.note.map { " (\($0))" } ?? "") + "\n"
            }
            if !report.undetermined.isEmpty {
                text += "The photos do NOT determine \(report.undetermined.joined(separator: ", ")): either it is barely visible, or two parameters do the same thing (e.g. moving the origin and all the faces at once): keep one fixed with fit false.\n"
            }
            if !report.atLimit.isEmpty { text += "Those at the limit do not come out of the photos: widen min/max, or the model cannot fit this way.\n" }
            if let z = report.sheetZ { text += String(format: "The sheet (the table) is at z = %.2f of the model, tilted %.1f°. Next to it the outline is not reliable (shadow): the height of the base comes from the part resting there.\n", z, report.result.sheetTilt ?? 0) }
            let moved = report.names.indices.filter { abs(report.exact.model!.params[report.names[$0]]!.value - report.before[$0]) > 0.4 }.map { report.names[$0] }
            if !moved.isEmpty, report.exact.model!.parts.contains(where: { $0.shape == .engrave || $0.shape == .emboss }) {
                text += "\(moved.joined(separator: ", ")) moved more than 0.4 mm: details written with fixed numbers do not follow them; check them with face_photo edges.\n"
            }
            text += try ModelWorkshop.health(report.mesh, report.exact.model!) + "\n"
            text += Self.zonesText(report.result.zones) + Self.photosText(report.result.worstPhotos)
            return [.text(text)] + (try draftImage(report.mesh, args))

        case "apply_model", "use_model", "import_model":
            guard editsAllowed else { return [.text(MCPServer.notAllowed)] }
            return try applyModel(name, args, folder: folder)

        case "set_scale":
            guard editsAllowed else { return [.text(MCPServer.notAllowed)] }
            return try await setScale(args, folder: folder)

        case "export_part":
            let material = args["material"]?.string.flatMap(PrintMaterial.init(rawValue:)) ?? .pla
            let part = try PrintPart.prepare(folder: folder).part, analysis = MeshAnalyzer.analyze(part.mesh)
            let e = PrintEstimate.estimate(mesh: part.mesh, analysis: analysis, material: material)
            let estimate = e.map { r in
                String(format: "%.0f g, %.1f cm³, %d layers, ~%.1f h", r.grams, r.printedVolumeMM3 / 1000, r.layerCount, r.seconds / 3600)
                    + (r.filamentMeters.map { String(format: ", %.1f m of filament", $0) } ?? "") + ". " + PrintEstimate.disclaimer
            } ?? "cannot be estimated: the mesh is not closed"
            let path: String
            if args["format"]?.string == "stl" {
                path = try STLExport.export(folder: folder).url.path
            } else {
                _ = try PrintPart.export3MF(folder: folder)
                path = PrintPart.threeMFURL(for: folder).path
            }
            return [.text("Written to \(path) (\(analysis.boundaryEdges == 0 ? "closed" : "OPEN")).\nEstimate in \(material.displayName): \(estimate)")]

        default:
            return nil
        }
    }

    /// Coordinate system being used: the draft's, the printed version's or the STL's.
    private func workingPlace(_ folder: SessionFolder) throws -> (ShapePlacement, String) {
        if let m = try ModelWorkshop.current(folder: folder)?.model { return (try ShapePlacement(m.frame, values: m.values, base: m.base), "of the draft") }
        if let id = try folder.readManifest().printPrep?.exactModel, let m = try ModelWorkshop.current(id, folder: folder)?.model {
            return (try ShapePlacement(m.frame, values: m.values, base: m.base), "of model \(id)")
        }
        return (try ShapePlacement(), "of the STL")
    }

    private func locatePoints(_ args: JSONValue, bench: PhotoTools.Bench, place: ShapePlacement, local: String) throws -> [ContentPart] {
        var found: [PhotoTools.Located] = [], lines: [String] = []
        for p in args["points"]?.array ?? [] {
            let name = p["name"]?.string ?? "P\(found.count + 1)"
            let views = (p["views"]?.array ?? []).compactMap { v -> (photo: Int, pixel: SIMD2<Double>)? in
                guard let i = v["photo"]?.int else { return nil }
                if let x = v["x"]?.double, let y = v["y"]?.double { return (i, SIMD2(x, y)) }
                // Read on a face_photo of that photo: the same path, in reverse.
                guard let plane = v["plane"]?.string.flatMap(ShapeModel.Plane.init), let at = v["at"]?.double, let u = v["u"]?.double, let w = v["v"]?.double,
                      let camera = bench.cameras.first(where: { $0.shotIndex == i }) else { return nil }
                let spot = PhotoTools.point(bench, place, plane, at, v["side"]?.string == "-" ? -1 : 1, SIMD2(u, w), onSurface: bench.refined && !(v["flat"]?.bool ?? false))
                return camera.pixel(spot).map { (i, $0) }
            }
            do {
                let l = try PhotoTools.locate(bench, name: name, views: views), q = place.local(l.point)
                found.append(l)
                lines.append(String(format: "%@: STL (%.2f, %.2f, %.2f)", name, l.point.x, l.point.y, l.point.z)
                    + (local == "of the STL" ? "" : String(format: " · %@ (%.2f, %.2f, %.2f)", local, q.x, q.y, q.z))
                    + (l.error.map { String(format: " · error %.2f mm, views at %.0f°%@", $0, l.angle, $0 > 0.6 ? " → UNRELIABLE: check the pixels" : "") }
                       ?? " · on the part surface, with a single photo"))
            } catch { lines.append(error.localizedDescription) }
        }
        guard !lines.isEmpty else { throw ToolError.badArguments("points: [{name, views: [{photo, x, y}, …]}]") }
        for i in found.indices { for j in 0..<i {
            lines.append(String(format: "%@–%@: %.2f mm", found[j].name, found[i].name, simd_distance(found[i].point, found[j].point)))
        } }
        if let f = found.first { look(photo: nil, center: f.point, radius: 8) }
        return [.text(lines.joined(separator: "\n"))]
    }

    // MARK: Texts

    static func statsText(_ s: PhotoFit.Stats) -> String {
        String(format: "typical error %.2f mm, 9 out of 10 points at ≤ %.2f mm, %@; %.0f%% of points discarded (bad masks or missing portions)", s.median, s.p90,
               abs(s.bias) < 0.03 ? "no bias" : String(format: s.bias > 0 ? "short by %.2f mm" : "over by %.2f mm", abs(s.bias)), s.discarded * 100)
    }
    static func zonesText(_ zones: [PhotoFit.Zone]) -> String {
        zones.isEmpty ? "No zone disagrees repeatedly.\n"
            : "Zones that do not match (look at them with zoom_photo in their photos: a portion may be missing, be extra or it may be a bad mask):\n" + zones.prefix(8).map(\.text).joined(separator: "\n") + "\n"
    }
    static func photosText(_ worst: [(index: Int, median: Double, discarded: Double)]) -> String {
        let bad = worst.filter { $0.discarded > 0.35 }.prefix(8)
        return bad.isEmpty ? "" : "Photos with a suspicious mask: " + bad.map { "#\($0.index)" }.joined(separator: ", ") + "\n"
    }
    static func sigmaText(_ exact: ExactModel) -> String {
        guard let date = exact.fittedAt, !exact.sigmas.isEmpty else { return "\n\(exact.id): not fitted to the photos." }
        return "\n\(exact.id): fitted on \(date.formatted(date: .abbreviated, time: .shortened))" + (exact.medianError.map { String(format: ", error %.2f mm", $0) } ?? "")
            + ". Uncertainty (mm or degrees): " + exact.sigmas.sorted { $0.key < $1.key }.map { String(format: "%@ ±%.2f", $0.key, $0.value) }.joined(separator: ", ")
    }
    static func baseText(_ m: ShapeModel) -> String {
        guard let b = m.base, abs(b.scale - 1) > 1e-6 else { return "" }
        return String(format: "\nNOTE: the scale changed after the model was written: 1 written mm is %.5f real mm (base field; do not touch it).", b.scale)
    }

    private func scanReference(_ folder: SessionFolder) -> String {
        scanError(folder).map { String(format: " (the scanned mesh: %.2f mm)", $0) } ?? ""
    }
    private func scanError(_ folder: SessionFolder) -> Double? {
        let key = (AssistantEditLog.reconstructionStamp(folder) ?? "")
        if let hit = Self.scanLock.withLock({ Self.scanCache[folder.root.path + key] }) { return hit }
        guard let c = try? ModelWorkshop.compareScan(folder: folder) else { return nil }
        Self.scanLock.withLock { Self.scanCache[folder.root.path + key] = c.stats.median }
        return c.stats.median
    }

    /// The draft, as it ended up, is one more step in the evolution the app shows.
    private func keepStep(_ title: String, _ tool: String, folder: SessionFolder) {
        Evolution.keepDraft(folder, title: title, tool: tool, author: author, scanError: scanError(folder))
    }

    /// What changes from one model to another, for the title of its step.
    static func summary(from old: ShapeModel, to new: ShapeModel) -> String {
        func names(_ v: [String]) -> String { v.count <= 3 ? v.formatted(.list(type: .and).locale(Locale(identifier: "en"))) : v.prefix(2).joined(separator: ", ") + " and \(v.count - 2) more" }
        func label(_ p: ShapeModel.Node, _ i: Int) -> String { p.id?.replacingOccurrences(of: "_", with: " ") ?? "\(p.shape.rawValue) \(i + 1)" }
        let before = Dictionary(old.parts.enumerated().map { (label($1, $0), $1) }, uniquingKeysWith: { a, _ in a })
        let after = new.parts.enumerated().map { (label($1, $0), $1) }, kept = Set(after.map(\.0))
        var out: [String] = []
        let added = after.filter { before[$0.0] == nil }.map(\.0), changed = after.filter { a in before[a.0].map { $0 != a.1 } ?? false }.map(\.0)
        let gone = old.parts.enumerated().map { label($1, $0) }.filter { !kept.contains($0) }
        if !added.isEmpty { out.append("adds " + names(added)) }
        if !changed.isEmpty { out.append("remakes " + names(changed)) }
        if !gone.isEmpty { out.append("removes " + names(gone)) }
        let moved = new.params.keys.sorted().filter { k in old.params[k].map { $0.value != new.params[k]!.value } == true }
        if out.isEmpty, !moved.isEmpty { out.append("changes " + names(moved.map { new.params[$0]!.note ?? $0 })) }
        let text = out.joined(separator: "; ")
        return text.isEmpty ? "Model touch-up" : text.prefix(1).uppercased() + text.dropFirst()
    }

    nonisolated(unsafe) private static var scanCache: [String: Double] = [:]
    private static let scanLock = NSLock()

    private func draftImage(_ mesh: TriangleMesh, _ args: JSONValue) throws -> [ContentPart] {
        guard let view = (args["view"]?.string ?? "iso") == "none" ? nil : ViewRenderer.View(rawValue: args["view"]?.string ?? "iso") else { return [] }
        return [.image(try Self.png(try ViewRenderer.render(ViewRenderer.Scene(mesh: mesh), view: view, mode: .shaded)), mediaType: "image/png")]
    }

    private func present(_ saved: (exact: ExactModel, mesh: TriangleMesh), _ args: JSONValue) async throws -> [ContentPart] {
        let b = saved.mesh.bounds, s = b.max - b.min
        var text = String(format: "Draft saved: %.2f × %.2f × %.2f mm, base at z = %.2f (STL). It is not printed yet (apply_model). ", s.x, s.y, s.z, b.min.z) + (try ModelWorkshop.health(saved.mesh, saved.exact.model!)) + "\n"
        do {
            let c = try ModelWorkshop.compareDraft(saved.exact, folder: context.folder)
            var measured = saved.exact
            measured.medianError = c.stats.median
            try measured.save(context.folder, mesh: saved.mesh)
            tell(String(format: "%.2f mm from the photos, before fitting", c.stats.median))
            text += "Against the photos: " + Self.statsText(c.stats) + scanReference(context.folder) + "\n" + Self.zonesText(c.zones)
        } catch { text += "Could not compare with the photos: \(error.localizedDescription).\n" }
        if saved.exact.sigmas.isEmpty, !saved.exact.model!.fittable.isEmpty { text += "Next: fit_model so the measurements come from the photos." }
        return [.text(text)] + (try draftImage(saved.mesh, args))
    }

    // MARK: Apply

    private func applyModel(_ name: String, _ args: JSONValue, folder: SessionFolder) throws -> [ContentPart] {
        AssistantEditLog.keepBefore(folder)
        let old = try folder.readManifest().printPrep ?? PrintPrep()
        let (before, _) = try AssistantEditLog.snapshot(folder: folder)
        var prep = old, notes: [String] = [], title = args["title"]?.string ?? name
        switch name {
        case "apply_model":
            let (exact, mesh) = try ModelWorkshop.publish(folder: folder)
            prep.exactModel = exact.id
            let health = try ModelWorkshop.health(mesh, exact.model!)
            if health.hasPrefix("WARNING") { notes.append(health) }
            if exact.fittedAt == nil { notes.append("Applied WITHOUT fitting to the photos (fit_model).") }
            let assumed = exact.model?.assumedParts ?? []
            if !assumed.isEmpty { notes.append("Assumed, not seen in the photos (tell the user so they can check it): " + assumed.joined(separator: ", ")) }
        case "import_model":
            let path = (args["path"]?.string ?? "") as NSString
            let r = try ModelWorkshop.importMesh(URL(fileURLWithPath: path.expandingTildeInPath), folder: folder, ownColors: args["colors"]?.string != "photos")
            prep.exactModel = r.exact.id
            notes.append(r.colors + " See it with view_part mode texture.")
            if let c = r.comparison { notes.append("Against the photos: " + Self.statsText(c.stats) + scanReference(folder) + "\n" + Self.zonesText(c.zones)) }
        default:
            let wanted = args["version"]?.string ?? ""
            if ["scan", "scan", ""].contains(wanted.lowercased()) {
                // Kept from before processing again: its settings are not the scan's.
                if old.exactModel.flatMap({ ExactModel.load(folder, id: $0) })?.kept == true { prep = AssistantEditLog.scanPrep(folder) }
                prep.exactModel = nil
                title = "Go back to the scanned mesh"
            } else {
                guard ExactModel.versions(folder).contains(where: { $0.id == wanted }) else {
                    throw ToolError.badArguments("there is no version \(wanted) (there are \(ExactModel.versions(folder).map(\.id).joined(separator: ", ")))")
                }
                prep.exactModel = wanted
                title = "Print version \(wanted)"
            }
        }
        let bedBefore = try PrintPart.prepare(folder: folder)
        // The zone touch-ups belonged to the other mesh.
        if prep.exactModel != old.exactModel, !old.meshEdits.isEmpty {
            prep.meshEdits = []
            notes.append("The \(old.meshEdits.count) touch-ups of the previous mesh do not apply to this one (they come back on undo).")
        }
        guard prep != old else { return [.text("That was already being printed. Now: " + before.text)] }
        try folder.updateManifest { $0.printPrep = prep }
        let after: PrintSnapshot
        do {
            let r = try AssistantEditLog.snapshot(folder: folder)
            guard prep.exactModel == nil || r.0.notes.allSatisfy({ !$0.hasPrefix("Printing the scanned mesh") }) else { throw ShapeError(r.0.notes.first ?? "") }
            after = r.0
        } catch {
            try folder.updateManifest { $0.printPrep = old }
            throw error
        }
        var edit = AssistantEdit(id: "E\(AssistantEditLog.load(folder).count + 1)", date: Date(), tool: name, title: title, reason: args["reason"]?.string ?? "",
                                 previousPrep: old, previousCropEnabled: nil, previousSilhouette: nil, touchedSilhouette: false, before: before, after: after, undone: false)
        edit.photoError = prep.exactModel.flatMap { ExactModel.load(folder, id: $0)?.medianError }
        try AssistantEditLog.append(signed(edit), folder: folder)
        if after.sizeMillimeters.count == 3 { tell(String(format: "It now measures %.1f × %.1f × %.1f mm", after.sizeMillimeters[0], after.sizeMillimeters[1], after.sizeMillimeters[2])) }
        let bedNow = try PrintPart.prepare(folder: folder), drop = bedNow.bedShift - bedBefore.bedShift
        if abs(drop) > 0.05 {
            notes.append(String(format: "To rest it on the bed, everything moved %+.2f mm in z: the STL coordinates change (the draft's origin already accounts for it; its measurements do not).", -drop))
        }
        return [.text("Applied \(edit.id) “\(title)”\(prep.exactModel.map { " (version \($0))" } ?? "").\nBefore: \(before.text)\nAfter: \(after.text)\n"
                      + notes.joined(separator: "\n") + "\nThe scanned mesh is still intact. undo_edit \(edit.id) goes back to how it was; use_model scan, to the scan.")]
    }

    private func setScale(_ args: JSONValue, folder: SessionFolder) async throws -> [ContentPart] {
        AssistantEditLog.keepBefore(folder)
        let manifest = try folder.readManifest(), old = manifest.effectiveScale
        let (before, _) = try AssistantEditLog.snapshot(folder: folder)
        let saved = AssistantEdit.ScaleState(manifest)
        var title = ""
        switch args["mode"]?.string {
        case "sheet":
            guard let ab = args["ab_mm"]?.double, let cd = args["cd_mm"]?.double else { throw ToolError.badArguments("ab_mm and cd_mm: what A–B and C–D on the sheet measure, with a ruler") }
            let sheet = CalibrationSheetInfo(measuredHorizontalMillimeters: ab, measuredVerticalMillimeters: cd,
                                             method: args["how"]?.string == "calipers" ? .calipers : .ruler)
            try sheet.validate()
            try await MarkerFusion.estimateAndStore(folder: folder, sheet: sheet)
            try folder.updateManifest { $0.preferredScaleSource = .markers }
            title = String(format: "Sheet measured: A–B %.2f, C–D %.2f mm", ab, cd)
        case "reference":
            guard let real = args["real_mm"]?.double, let measured = args["measured_mm"]?.double, real > 0, measured > 0 else {
                throw ToolError.badArguments("real_mm (real measurement) and measured_mm (what it measures now in the STL)")
            }
            guard old.factor > 0 else { throw ToolError.badArguments("this part has no starting scale") }
            guard abs(real / measured - 1) < 0.35 else { throw ToolError.badArguments(String(format: "that would change the size by %.0f%%: check that both measurements are of the same thing", (real / measured - 1) * 100)) }
            // Two points of the model at that distance: that is also how the app's calipers store it.
            let units = measured / (1000 * old.factor)
            let c = try Calibration.make(pointA: .zero, pointB: SIMD3<Float>(Float(units), 0, 0), measuredMillimeters: real)
            try folder.updateManifest { $0.calibration = c; $0.preferredScaleSource = .caliper }
            title = String(format: "Scale from a real measurement: %.2f mm (measured %.2f)", real, measured)
        case "source":
            guard let source = args["source"]?.string.flatMap(ScaleSource.init(rawValue:)), manifest.availableScales.contains(where: { $0.source == source }) else {
                throw ToolError.badArguments("source: one of " + manifest.availableScales.map { $0.source.rawValue }.joined(separator: ", "))
            }
            try folder.updateManifest { $0.preferredScaleSource = source }
            title = "Scale according to \(source.rawValue)"
        default: throw ToolError.badArguments("mode: sheet | reference | source")
        }
        let now = try folder.readManifest().effectiveScale, (after, _) = try AssistantEditLog.snapshot(folder: folder)
        var edit = AssistantEdit(id: "E\(AssistantEditLog.load(folder).count + 1)", date: Date(), tool: "set_scale", title: title, reason: args["reason"]?.string ?? "",
                                 previousPrep: nil, previousCropEnabled: nil, previousSilhouette: nil, touchedSilhouette: false, before: before, after: after, undone: false)
        edit.previousScale = saved
        try AssistantEditLog.append(signed(edit), folder: folder)
        tell(String(format: "The part changes size by %+.1f%%", (now.factor / old.factor - 1) * 100))
        return [.text("Applied \(edit.id) “\(title)”: " + String(format: "the part changes size by %+.2f%%.", (now.factor / old.factor - 1) * 100)
                      + "\nBefore: \(before.text)\nAfter: \(after.text)\nUndone with undo_edit \(edit.id).")]
    }
}
