import CoreGraphics
import Foundation
import ImageIO
import ScanCore
import simd
import UniformTypeIdentifiers

// MARK: - Tools to recreate the part as faithfully as possible to the real one

/// Segmented photos, comparison of the mesh with the real silhouette in each photo, free views of the part that gets
/// printed (thickness, fidelity, marks), topology and dimensions.
extension AssistantToolbox {
    static var fidelitySpecs: [ToolSpec] {
        let views = JSONValue.array((["none"] + ViewRenderer.View.allCases.map(\.rawValue)).map { .string($0) })
        return [
            ToolSpec(name: "get_part_photos",
                     description: "Real photos of the part cropped to it (at higher resolution than get_photos), up to 6 per call. view: cutout (the part with the background dimmed according to its mask: to see shape, edges, holes and real details), outline (the photo with the part outline in green: to check that the mask is good), compare (real outline in green and silhouette of the part that gets printed in magenta; magenta fill = the mesh has excess, cyan = the mesh is missing material). Use compare_with_photos to know which photos to look at.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["indices", "view"],
                                   "properties": ["indices": ["type": "array", "items": ["type": "integer"], "maxItems": 6],
                                                  "view": ["type": "string", "enum": .array(PartFidelity.PhotoView.allCases.map { .string($0.rawValue) })]]]),
            ToolSpec(name: "compare_with_photos",
                     description: "MEASURES how closely the part that gets printed resembles the real part: projects its mesh into each photo with the camera pose and compares it with the part silhouette in that photo. Returns, per photo, the overlap (IoU) and how many mm are excess or missing (95th percentile), the worst photos, and F* areas of the mesh that stick out of the real silhouette in many photos (material the part does not have: remnants, bumps, swollen surface) with their center in mm (STL system, that of edit_mesh). What is missing (holes covered too much, eaten edges) comes out per photo with the nearest mesh point. With view other than none, a map of the part: magenta = sticks out of the real silhouette. The masks can fail in some photo: confirm with get_part_photos compare before touching up.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["view"],
                                   "properties": ["mesh": ["type": "string", "enum": ["print", "draft"], "description": "print (default): what gets printed; draft: the exact model draft, to check it before applying it"], "view": ["type": "string", "enum": views]]]),
            ToolSpec(name: "compare_with_depth",
                     description: "SECOND OPINION on the shape, independent of the photos: compares the part that gets printed with the points measured by the depth sensor (front camera TrueDepth or LiDAR) in all the photos that carry them. Returns how much surface matches and the R* areas where they repeatedly disagree by 2 mm or more (center in mm, STL system; how many photos; whether the mesh protrudes or is missing material), separating the unreliable ones (corners, contact with the sheet). The sensor is off by 0.5–0.7 mm: use it to confirm or rule out a bump, dent or hole of several mm that you already saw in the photos, NOT to fine-tune or to move the surface to the points. With view other than none, a map: red = the mesh protrudes, blue = the sensor sees surface outside, gray = they match or no measurement. Read-only.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["view"],
                                   "properties": ["mesh": ["type": "string", "enum": ["print", "draft"], "description": "print (default): what gets printed; draft: the exact model draft, to check it before applying it"], "view": ["type": "string", "enum": views]]]),
            ToolSpec(name: "view_part",
                     description: "View the part from any angle. mesh: print (the part as it would be printed, STL system), draft (the exact model draft) or scan (the reconstruction). mode: shaded (shape), texture (real color; scan and print), features (planes and cylinders with IDs), coverage (cameras that saw each area; scan only), deviation (red bumps, blue dents; print only), thickness (wall thickness: red below the minimum printable wall of 0.8 mm, orange up to 1.6, yellow up to 3.2; print only), fidelity (magenta where it sticks out of the real silhouette of the photos; print only). direction: a fixed view or custom with azimuth_deg (0 = front −Y, 90 = right +X, 180 = back, 270 = left) and elevation_deg (−90 below … 90 above). markers: none, holes (holes H*), thin (thin walls T*), defects (bumps/dents S*), fidelity (areas F*) or all; only with print.",
                     inputSchema: ["type": "object", "additionalProperties": false,
                                   "required": ["mesh", "mode", "direction", "azimuth_deg", "elevation_deg", "markers"],
                                   "properties": ["mesh": ["type": "string", "enum": ["print", "scan", "draft"]],
                                                  "mode": ["type": "string", "enum": ["shaded", "texture", "features", "coverage", "deviation", "thickness", "fidelity"]],
                                                  "direction": ["type": "string", "enum": .array((ViewRenderer.View.allCases.map(\.rawValue) + ["custom"]).map { .string($0) })],
                                                  "azimuth_deg": ["type": "number"], "elevation_deg": ["type": "number"],
                                                  "markers": ["type": "string", "enum": ["none", "holes", "thin", "defects", "fidelity", "all"]]]]),
            ToolSpec(name: "request_photos",
                     description: "Asks the user, on their iPhone, for the missing photos of this part: they arrive with an image of how each one should look, and once taken they are added to this scan and ReconStudio processes it again (what you have already done is kept). Use it when something important is not visible in the photos and you cannot measure or infer it: the base, a hole, the back. It is work for a person: ask for few views (1–3 better than 6) and group everything into one request. zones: Z* ids from get_diagnostics; views: views by hand, with the angle to look from (azimuth 0° = front, 90° = from +X; elevation 90° = from above, negative = from below: the part is laid down). at points to a spot (mm). Then wait with processing_status (wait_minutes).",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["reason"],
                                   "properties": ["zones": ["type": "array", "items": ["type": "string"], "maxItems": 6],
                                                  "views": ["type": "array", "maxItems": 6, "items": [
                                                      "type": "object", "additionalProperties": false, "required": ["title", "azimuth_deg", "elevation_deg"],
                                                      "properties": ["title": ["type": "string", "description": "What is seen, for someone who knows nothing about 3D: “The connector, from the front”"],
                                                                     "how": ["type": "string", "description": "How to take it, if it is not obvious"],
                                                                     "azimuth_deg": ["type": "number"], "elevation_deg": ["type": "number"],
                                                                     "at": ["type": "array", "items": ["type": "number"], "minItems": 3, "maxItems": 3]]]],
                                                  "reason": ["type": "string", "description": "What for, in one sentence the user reads on the iPhone"]]]),
            ToolSpec(name: "inspect_topology",
                     description: "Topology and print check of the part as it would be printed: vertices and triangles, boundary and non-manifold edges, holes H* (perimeter and center), components K* (loose pieces), whether it is closed, through holes (genus: a hole that goes through the part counts 1; compare with those of the real part in the photos), volume and area, and walls thinner than the minimum printable T* (minimum and median thickness, where). With view other than none, a thickness map with the marks.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["view"],
                                   "properties": ["mesh": ["type": "string", "enum": ["print", "draft"], "description": "print (default): what gets printed; draft: the exact model draft, to check it before applying it"], "view": ["type": "string", "enum": views]]]),
            ToolSpec(name: "add_known_dimension",
                     description: "APPLIES: saves a real dimension of the part that you know for certain (the user gave it to you, or it is a clear standard measurement) so that the app checks it and, with fit_to_dimensions, fits the part to it. kind: distance (between two features), diameter (of a C* cylinder), thickness (between two parallel P* planes) or overall (total length along the x, y or z axis). feature_ids: IDs from get_diagnostics (those of the reconstruction, not those of find_defects); empty for overall. axis: x, y, z or none. Returns what the part measures now. Undone with undo_edit.",
                     inputSchema: ["type": "object", "additionalProperties": false,
                                   "required": ["name", "kind", "nominal_mm", "tolerance_mm", "feature_ids", "axis", "reason"],
                                   "properties": ["name": ["type": "string"],
                                                  "kind": ["type": "string", "enum": .array(KnownDimension.Kind.allCases.map { .string($0.rawValue) })],
                                                  "nominal_mm": ["type": "number"], "tolerance_mm": ["type": "number"],
                                                  "feature_ids": ["type": "array", "items": ["type": "string"]],
                                                  "axis": ["type": "string", "enum": ["x", "y", "z", "none"]],
                                                  "reason": ["type": "string"]]]),
        ]
    }

    /// `nil` if the tool is not from this group.
    func runFidelity(_ name: String, _ args: JSONValue) async throws -> [ContentPart]? {
        let folder = context.folder
        switch name {
        case "get_part_photos":
            guard photosAllowed else {
                return [.text("The user does not allow sending photos from the capture. Use compare_with_photos (numbers only) and view_part.")]
            }
            let view = args["view"]?.string.flatMap(PartFidelity.PhotoView.init) ?? .cutout
            let indices = try Self.photoIndices(args)
            let printed = view == .compare ? try PartFidelity.printed(folder: folder, context: current) : nil
            var parts: [ContentPart] = []
            for i in indices {
                do {
                    let image = try PartFidelity.photo(folder: folder, context: current, index: i, view: view, printed: printed)
                    parts.append(.text("Photo #\(i), \(view.rawValue):"))
                    parts.append(.image(try Self.jpeg(image), mediaType: "image/jpeg"))
                } catch {
                    parts.append(.text("Photo #\(i): \(error.localizedDescription)"))
                }
            }
            if view == .compare {
                parts.append(.text("Green = real part outline; magenta = silhouette of the part that gets printed. Magenta fill: excess mesh; cyan: missing."))
            }
            return parts

        case "compare_with_photos":
            guard let check = try PartFidelity.check(folder: folder, context: current) else {
                return [.text("Cannot compare: camera poses are missing or no photo has a mask of the part alone (clean_remnants generates them).")]
            }
            func median(_ v: [Double]) -> Double { let s = v.sorted(); return s.isEmpty ? 0 : s[s.count / 2] }
            let px = median(check.photos.map(\.millimetersPerPixel))
            let exMean = median(check.photos.map(\.excessMeanMillimeters)), miMean = median(check.photos.map(\.missingMeanMillimeters))
            let ex95 = median(check.photos.map(\.excessMillimeters)), mi95 = median(check.photos.map(\.missingMillimeters))
            var text = String(format: "Compared with %d photos with a part mask (1 pixel ≈ %.2f mm: below that is mask noise). Mean overlap (IoU) %.3f (1 = identical silhouette).\n",
                              check.masksUsed, px, check.meanIoU)
            text += String(format: "In the typical photo: %.2f mm of excess on average along the outline (up to %.2f) and %.2f mm missing (up to %.2f).\n",
                           exMean, ex95, miMean, mi95)
            // A photo much worse than the others is usually a bad mask (it ate a cable, the hand, the shadow).
            let worst = check.photos.prefix(8)
            text += "Worst photos (look at them with get_part_photos compare):\n" + worst.map { p in
                let odd = p.missingMillimeters > max(3, 4 * mi95) || p.excessMillimeters > max(3, 4 * ex95)
                return String(format: "#%d IoU %.3f · excess %.2f mm (up to %.2f) · missing %.2f mm (up to %.2f)", p.index, p.iou,
                              p.excessMeanMillimeters, p.excessMillimeters, p.missingMeanMillimeters, p.missingMillimeters)
                    + (p.missingNear.map { String(format: " · missing mostly near (%.1f, %.1f, %.1f)", $0.x, $0.y, $0.z) } ?? "")
                    + (odd ? " · BAD MASK? much worse than the others: check it before touching the mesh" : "")
            }.joined(separator: "\n")
            text += check.zones.isEmpty ? "\nNo area of the mesh repeatedly sticks out of the real silhouette."
                : "\nAreas that stick out of the real silhouette (excess material):\n" + check.zones.map(\.text).joined(separator: "\n")
                    + "\n(If it is a table or sheet remnant: clean_remnants. If it is swollen surface: apply_print_fix surface. If it is a bump: edit_mesh smooth or flatten.)"
            var parts: [ContentPart] = [.text(text)]
            if let view = args["view"]?.string.flatMap(ViewRenderer.View.init) {
                let (_, mesh) = try AssistantEditLog.snapshot(folder: folder)
                var scene = ViewRenderer.Scene(mesh: mesh)
                if check.vertexOutside.count == mesh.positions.count { scene.vertexOutside = check.vertexOutside }
                scene.markers = check.zones.map { .init(label: $0.id, position: $0.center) }
                parts.append(.image(try Self.png(try ViewRenderer.render(scene, view: view, mode: .fidelity)), mediaType: "image/png"))
            }
            return parts

        case "compare_with_depth":
            let manifest = try folder.readManifest()
            guard manifest.hasDepth else {
                return [.text("This scan has no photos with depth (TrueDepth or LiDAR): use compare_with_photos.")]
            }
            guard let check = try DepthFidelity.check(folder: folder, context: current) else {
                return [.text("There is depth, but very few measurements fall on the part (photos not aligned or too far): use compare_with_photos.")]
            }
            var parts: [ContentPart] = [.text(DepthFidelity.report(check, manifest: manifest))]
            if let view = args["view"]?.string.flatMap(ViewRenderer.View.init) {
                let (_, mesh) = try AssistantEditLog.snapshot(folder: folder)
                var scene = ViewRenderer.Scene(mesh: mesh)
                // The map saturates at ±1: here gray up to 1 mm (sensor noise) and full color at 3 mm.
                if check.vertexDeviation.count == mesh.positions.count {
                    scene.vertexDeviation = check.vertexDeviation.map { abs($0) < 1 ? 0 : $0 / 3 }
                }
                scene.markers = check.zones.filter { $0.caution == nil }.map { .init(label: $0.id, position: $0.center) }
                parts.append(.image(try Self.png(try ViewRenderer.render(scene, view: view, mode: .deviation)), mediaType: "image/png"))
            }
            return parts

        case "view_part":
            return try viewPart(args, folder: folder)

        case "request_photos":
            guard editsAllowed else { return [.text(MCPServer.notAllowed)] }
            return [.text(try requestPhotos(args))]

        case "inspect_topology":
            let (_, mesh) = try AssistantEditLog.snapshot(folder: folder)
            let a = MeshAnalyzer.analyze(mesh)
            let minWall = 0.8
            let (_, check) = MeshRepair.printCheck(mesh, minWallThickness: minWall)
            var lines: [String] = []
            lines.append("\(a.vertexCount) vertices (\(a.weldedVertexCount) welded), \(a.triangleCount) triangles, \(a.degenerateTriangles) degenerate.")
            lines.append("Boundary edges: \(a.boundaryEdges) · non-manifold: \(a.nonManifoldEdges) · " + (a.isWatertight ? "CLOSED (watertight)" : a.boundaryEdges == 0 ? "CLOSED (touches itself at \(a.nonManifoldEdges) edges: walls closer together than can be printed)" : "OPEN"))
            if a.isWatertight, a.components.count == 1 {
                // χ = V − E + F; closed: E = 3F/2. Genus = through holes.
                let chi = a.weldedVertexCount - a.triangleCount * 3 / 2 + a.triangleCount
                lines.append("Through holes (genus): \(max(0, (2 - chi) / 2))")
            }
            lines.append(String(format: "Area %.0f mm²", a.surfaceArea) + (a.volume.map { String(format: " · volume %.2f cm³", $0 / 1000) } ?? ""))
            let size = a.boundsMax.simd - a.boundsMin.simd
            lines.append(String(format: "Box: %.2f × %.2f × %.2f mm", size.x, size.y, size.z))
            if !a.holes.isEmpty {
                lines.append("Holes:\n" + a.holes.prefix(12).map {
                    String(format: "%@ perimeter %.1f mm, area %.1f mm², at (%.1f, %.1f, %.1f)", $0.id, $0.perimeter, $0.area, $0.centroid.x, $0.centroid.y, $0.centroid.z)
                }.joined(separator: "\n"))
            }
            if a.components.count > 1 {
                lines.append("Components:\n" + a.components.prefix(10).map { c in
                    let s = c.boundsMax.simd - c.boundsMin.simd, m = (c.boundsMax.simd + c.boundsMin.simd) / 2
                    return String(format: "%@ %d triangles, %.1f × %.1f × %.1f mm at (%.1f, %.1f, %.1f)%@", c.id, c.triangleCount,
                                  s.x, s.y, s.z, m.x, m.y, m.z, c.isMain ? " (principal)" : c.isFloater ? " (loose)" : "")
                }.joined(separator: "\n"))
            }
            if check.thinRegions.isEmpty {
                lines.append(String(format: "No walls below %.1f mm.", minWall))
            } else {
                lines.append(String(format: "Walls thinner than %.1f mm:\n", minWall) + check.thinRegions.prefix(10).map {
                    String(format: "%@ minimum %.2f mm, median %.2f mm, %.0f mm², thinnest at (%.1f, %.1f, %.1f)", $0.id, $0.minThickness,
                           $0.medianThickness, $0.area, $0.thinnestPoint.x, $0.thinnestPoint.y, $0.thinnestPoint.z)
                }.joined(separator: "\n"))
            }
            if !check.issues.isEmpty { lines.append("For printing: " + check.issues.map(\.message).joined(separator: " · ")) }
            var parts: [ContentPart] = [.text(lines.joined(separator: "\n"))]
            if let view = args["view"]?.string.flatMap(ViewRenderer.View.init) {
                var scene = ViewRenderer.Scene(mesh: mesh)
                scene.vertexThickness = PartFidelity.wallThickness(mesh)
                scene.thicknessLimit = minWall
                scene.markers = a.holes.prefix(12).map { .init(label: $0.id, position: $0.centroid.simd) }
                    + check.thinRegions.prefix(10).map { .init(label: $0.id, position: $0.thinnestPoint.simd) }
                parts.append(.image(try Self.png(try ViewRenderer.render(scene, view: view, mode: .thickness)), mediaType: "image/png"))
            }
            return parts

        case "add_known_dimension":
            guard editsAllowed else { return [.text(MCPServer.notAllowed)] }
            return try addKnownDimension(args, folder: folder)

        default:
            return nil
        }
    }

    private func viewPart(_ args: JSONValue, folder: SessionFolder) throws -> [ContentPart] {
        let print = args["mesh"]?.string != "scan"
        var mode = args["mode"]?.string.flatMap(ViewRenderer.Mode.init) ?? .shaded
        var note = ""
        // The printed part in color: the photos', or its own if it was imported with them.
        let painted = print && mode == .texture && args["mesh"]?.string != "draft" ? ViewerLayers.printedViews(folder: folder) : nil
        if print, (mode == .texture && painted?.textured == nil) || mode == .coverage {
            note = " (\(mode.rawValue) only exists in the reconstruction: the shape is shown)"
            mode = .shaded
        }
        if !print, [.deviation, .thickness, .fidelity].contains(mode) {
            note = " (\(mode.rawValue) only exists in the part that gets printed: the shape is shown)"
            mode = .shaded
        }
        var scene: ViewRenderer.Scene
        if print {
            let (_, mesh) = try AssistantEditLog.snapshot(folder: folder)
            scene = ViewRenderer.Scene(mesh: mesh)
            switch mode {
            case .texture:
                if let painted {
                    var frame = painted.frame
                    frame.translation.z -= painted.bedShift
                    (scene.textured, scene.frame) = (painted.textured, frame)
                }
            case .features:
                let (features, labels) = FeatureExtractor.extractLabeled(mesh)
                scene.features = features
                scene.featureLabels = labels
            case .deviation: scene.vertexDeviation = SurfaceDefects.find(mesh).deviation
            case .thickness: scene.vertexThickness = PartFidelity.wallThickness(mesh)
            case .fidelity:
                if let check = try PartFidelity.check(folder: folder, context: current), check.vertexOutside.count == mesh.positions.count {
                    scene.vertexOutside = check.vertexOutside
                } else {
                    note += " (without part masks there is no fidelity map)"
                }
            default: break
            }
            let wanted = args["markers"]?.string ?? "none"
            let all = wanted == "all"
            if all || wanted == "holes" {
                scene.markers += MeshAnalyzer.analyze(mesh).holes.prefix(12).map { .init(label: $0.id, position: $0.centroid.simd) }
            }
            if all || wanted == "thin" {
                scene.markers += MeshRepair.printCheck(mesh).1.thinRegions.prefix(10).map { .init(label: $0.id, position: $0.thinnestPoint.simd) }
            }
            if all || wanted == "defects" {
                scene.markers += SurfaceDefects.find(mesh).defects.prefix(12).map { .init(label: $0.id, position: SIMD3($0.center[0], $0.center[1], $0.center[2])) }
            }
            if all || wanted == "fidelity", let check = try PartFidelity.check(folder: folder, context: current) {
                scene.markers += check.zones.map { .init(label: $0.id, position: $0.center) }
            }
        } else {
            scene = context.scene
        }
        let b = scene.mesh.bounds
        let lo = SIMD3<Double>(b.min), hi = SIMD3<Double>(b.max)
        var view = ViewRenderer.View.iso
        var focus: ViewRenderer.Focus?
        var label: String
        if args["direction"]?.string == "custom" {
            let az = (args["azimuth_deg"]?.double ?? 0) * .pi / 180
            let el = max(-89.9, min(89.9, args["elevation_deg"]?.double ?? 0)) * .pi / 180
            let dir = SIMD3(sin(az) * cos(el), -cos(az) * cos(el), sin(el))
            focus = .init(center: (lo + hi) / 2, radius: max(simd_length(hi - lo) / 2, 1), direction: dir)
            label = String(format: "azimuth %.0f°, elevation %.0f°", az * 180 / .pi, el * 180 / .pi)
        } else {
            view = args["direction"]?.string.flatMap(ViewRenderer.View.init) ?? .iso
            label = view.displayName
        }
        let image = try ViewRenderer.render(scene, view: view, mode: mode, focus: focus)
        return [.text("\(print ? "Part that gets printed" : "Reconstruction"), view \(label), mode \(mode.rawValue)\(note)."
                      + (scene.markers.isEmpty ? "" : " Marks: " + scene.markers.map(\.label).joined(separator: ", "))),
                .image(try Self.png(image), mediaType: "image/png")]
    }

    private func requestPhotos(_ args: JSONValue) throws -> String {
        let regions = context.report.coverage?.regions ?? []
        let ids = (args["zones"]?.array ?? []).compactMap(\.string).map { $0.uppercased() }
        guard ids.allSatisfy({ id in regions.contains { $0.id == id } }) else {
            throw ToolError.badArguments("zones: \(ids.filter { id in !regions.contains { $0.id == id } }) do not exist (get_diagnostics: \(regions.map(\.id).joined(separator: ", ")))")
        }
        let zones = ids.compactMap { id in regions.first { $0.id == id } }.map(PhotoRequests.spot)
        var views = PhotoRequests.views(for: zones), marks: [Int: SIMD3<Double>] = [:]
        for (v, z) in zip(views, zones) { marks[v.id] = z.center }
        for v in args["views"]?.array ?? [] {
            guard let title = v["title"]?.string, !title.isEmpty, let az = v["azimuth_deg"]?.double, let el = v["elevation_deg"]?.double, az.isFinite, el.isFinite else {
                throw ToolError.badArguments("views: each with title, azimuth_deg and elevation_deg")
            }
            let id = views.count + 1
            views.append(.init(id: id, title: title, how: PhotoRequests.howTo(v["how"]?.string, elevation: el), azimuthDegrees: az, elevationDegrees: max(-90, min(90, el))))
            if let at = v["at"]?.array?.compactMap(\.double), at.count == 3 { marks[id] = SIMD3(at[0], at[1], at[2]) }
        }
        guard !views.isEmpty else { throw ToolError.badArguments("say what is left to see: zones or views") }
        guard views.count <= PhotoRequest.maximumViews else { throw ToolError.badArguments("at most \(PhotoRequest.maximumViews) views: choose the ones that matter most") }
        let r = try PhotoRequests.create(context: context, views: views, marks: marks, author: author, reason: args["reason"]?.string ?? "")
        tell("Asks for \(views.count) more \(views.count == 1 ? "view" : "views"): \(views.map(\.title).joined(separator: ", "))")
        return "Asked the user for \(r.views.count) views (\(r.shotsWanted) photos): \(views.map(\.title).joined(separator: ", ")). "
            + (MCPServer.reconStudioRunning ? "They will appear on the iPhone with scanIT open. Tell the user, and wait with processing_status (wait_minutes: 20)."
                : "ReconStudio is closed: ask the user to open it, and scanIT on the iPhone.")
    }

    private func addKnownDimension(_ args: JSONValue, folder: SessionFolder) throws -> [ContentPart] {
        guard let name = args["name"]?.string, !name.isEmpty,
              let kind = args["kind"]?.string.flatMap(KnownDimension.Kind.init(rawValue:)),
              let nominal = args["nominal_mm"]?.double, nominal > 0 else {
            throw ToolError.badArguments("name, kind and nominal_mm (> 0)")
        }
        let tolerance = max(0.01, args["tolerance_mm"]?.double ?? 0.2)
        let ids = (args["feature_ids"]?.array ?? []).compactMap(\.string).map { $0.uppercased() }
        let axis = args["axis"]?.string.flatMap { ["x", "y", "z"].contains($0) ? $0 : nil }
        let f = context.report.features
        let known = Set(f.planes.map(\.id) + f.cylinders.map(\.id))
        guard ids.allSatisfy(known.contains) else {
            throw ToolError.badArguments("unknown features \(ids.filter { !known.contains($0) }): use the IDs from get_diagnostics")
        }
        switch kind {
        case .overall: guard axis != nil else { throw ToolError.badArguments("overall needs axis x, y or z") }
        case .diameter: guard ids.count == 1, ids[0].hasPrefix("C") else { throw ToolError.badArguments("diameter needs a C* cylinder") }
        case .distance, .thickness: guard ids.count == 2 else { throw ToolError.badArguments("\(kind.rawValue) needs two features") }
        }
        let manifest = try folder.readManifest()
        let (before, _) = try AssistantEditLog.snapshot(folder: folder)
        let number = (manifest.knownDimensions.compactMap { Int($0.id.dropFirst()) }.max() ?? 0) + 1
        let id = "D\(number)"
        try folder.updateManifest { $0.knownDimensions.append(KnownDimension(id: id, name: name, kind: kind, nominalMillimeters: nominal,
                                                                              toleranceMillimeters: tolerance, axis: axis)) }
        if !ids.isEmpty {
            try DimensionMatcher.apply(dimension: id, features: ids, context: context)
        }
        let saved = try folder.readManifest().knownDimensions.filter { $0.id == id }
        let mesh = context.scene.mesh.bounds
        let result = KnownDimensionChecker.evaluate(saved, features: f, toPart: context.frame.apply, mmPerModelUnit: context.frame.scale,
                                                    partBounds: (SIMD3<Double>(mesh.min), SIMD3<Double>(mesh.max))).first
        // A feature that measures very differently is not that dimension (and with "fit to my dimensions" it would rescale
        // the whole part).
        if let measured = result?.measuredMillimeters, abs(measured - nominal) > 0.15 * nominal {
            try folder.updateManifest { $0.knownDimensions = manifest.knownDimensions }
            throw ToolError.badArguments(String(format: "%@ measures %.2f mm, far from %.2f: it does not look like that feature (not saved). Check the IDs with get_diagnostics or view_part features.",
                                                ids.isEmpty ? "the part" : ids.joined(separator: "–"), measured, nominal))
        }
        let (after, _) = try AssistantEditLog.snapshot(folder: folder)
        var edit = AssistantEdit(id: "E\(AssistantEditLog.load(folder).count + 1)", date: Date(), tool: "add_known_dimension",
                                 title: String(format: "Dimension %@ “%@” %.2f mm", id, name, nominal), reason: args["reason"]?.string ?? "",
                                 previousPrep: nil, previousCropEnabled: nil, previousSilhouette: nil, touchedSilhouette: false,
                                 before: before, after: after, undone: false)
        edit.previousDimensions = manifest.knownDimensions
        try AssistantEditLog.append(signed(edit), folder: folder)
        let measured = result?.measuredMillimeters.map { String(format: "The reconstruction measures %.3f mm (deviation %+.3f mm, %@).", $0, $0 - nominal,
                                                               result?.status.rawValue ?? "") } ?? "Cannot be measured yet: \(result?.note ?? "no references")."
        let fitting = (manifest.printPrep ?? PrintPrep()).fitToDimensions
        return [.text("Applied \(edit.id): dimension \(id) “\(name)” \(kind.rawValue) = \(nominal) ± \(tolerance) mm. \(measured)"
                      + (fitting ? " The preparation already fits the part to the dimensions: the STL changes; check it with inspect_print_mesh."
                         : " To have the part fit it: apply_print_fix fit_to_dimensions true.")
                      + " Undone with undo_edit \(edit.id).")]
    }

    static func jpeg(_ image: CGImage, quality: Double = 0.88) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { throw ToolError.badArguments("jpeg") }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw ToolError.badArguments("jpeg") }
        return data as Data
    }
}
