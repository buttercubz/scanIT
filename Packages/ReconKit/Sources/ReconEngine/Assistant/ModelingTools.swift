import CoreGraphics
import Foundation
import ScanCore
import simd

// MARK: - Herramientas para reconstruir la pieza con formas exactas

/// Lo que necesita un LLM para dejar una pieza exacta: verla de cerca y medirla en las fotos, describirla con formas y
/// medidas con nombre, ajustarla a las fotos, comprobarla y ponerla en el lugar de la malla escaneada.
extension AssistantToolbox {
    static let vector3: JSONValue = ["type": "array", "items": ["type": "number"], "minItems": 3, "maxItems": 3]

    static var modelingSpecs: [ToolSpec] {
        let plane: JSONValue = ["type": "string", "enum": ["xy", "xz", "yz"]]
        let view: JSONValue = ["type": "string", "enum": .array(ViewRenderer.View.allCases.map { .string($0.rawValue) } + ["none"])]
        return [
            ToolSpec(name: "modeling_guide",
                     description: "Cómo rehacer la pieza con FORMAS EXACTAS (caras planas, aristas vivas, agujeros redondos, grabados, texto) y medidas con nombre: el lenguaje del modelo, un ejemplo y el orden de trabajo. Léela antes de build_model. Es lo que más acerca la pieza a la real cuando está hecha de caras planas, cilindros, conos o formas de revolución; para formas orgánicas, retoca la malla (edit_mesh, clean_remnants).",
                     inputSchema: empty),
            ToolSpec(name: "face_photo",
                     description: "Una cara de la pieza vista DE FRENTE en la foto que mejor la enseña, enderezada y con una regla en mm encima: lee ahí directamente las coordenadas de líneas grabadas, ranuras, botones y letras. plane y at: el plano de la cara (xy a z = at, xz a y = at, yz a x = at) en el sistema del modelo si hay borrador o versión en uso (si no, en el del STL). rect: [u0, v0, u1, v1] en mm (sin él, la cara entera). side: + si se mira desde el lado positivo de la normal, − desde el negativo. photo: 0 = la mejor. La imagen se proyecta sobre la superficie del modelo, así que también vale para caras a varios niveles (flat true: sobre el plano). Para una cara inclinada (chaflán, cono), frame gira el sistema: {yaw, pitch, roll, origin: [x, y, z]}. edges: dibuja encima las aristas de la pieza (para comprobar que los detalles del modelo caen en su sitio).",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["plane", "at", "side"],
                                   "properties": ["plane": plane, "at": ["type": "number"],
                                                  "rect": ["type": "array", "items": ["type": "number"], "minItems": 4, "maxItems": 4],
                                                  "side": ["type": "string", "enum": ["+", "-"]], "photo": ["type": "integer"],
                                                  "enhance": ["type": "boolean", "description": "Realzar el contraste (por defecto sí)"],
                                                  "relief": ["type": "boolean", "description": "Mapa de relieve: junta varias fotos y saca en oscuro todas las líneas, ranuras y letras (lo mejor para piezas oscuras o lisas)"],
                                                  "flat": ["type": "boolean"], "frame": ["type": "object"],
                                                  "edges": ["type": "boolean"]]]),
            ToolSpec(name: "zoom_photo",
                     description: "Un detalle ampliado a la resolución completa de la foto (mucho más que get_part_photos), con el contraste realzado y los píxeles de la foto marcados en los bordes. center: punto de la pieza (mm, sistema del STL); radius: mm. photo: índice, o 0 para la que mejor lo ve. edges: con las aristas de la pieza encima.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["photo", "center", "radius"],
                                   "properties": ["photo": ["type": "integer"], "center": vector3, "radius": ["type": "number"],
                                                  "enhance": ["type": "boolean"], "edges": ["type": "boolean"]]]),
            ToolSpec(name: "locate_points",
                     description: "MIDE en las fotos: sitúa en 3D puntos que señalas en dos o más fotos separadas, y da la distancia entre ellos (así se mide también cuánto se hunde o sobresale algo). Cada vista es {photo, x, y} con los píxeles de los bordes de zoom_photo, o {photo, plane, at, side, u, v} con las coordenadas leídas en un face_photo de esa foto (léelas en cada foto por separado: repetir los mismos números no mide nada). Con una sola foto, el punto de la superficie que se ve ahí. Devuelve coordenadas en mm (STL y sistema del modelo) y el error. Para medir lo que la malla no recoge.",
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
                     description: "Corta la pieza por un plano y devuelve el contorno con sus puntos en mm (ya simplificado) y los círculos que encuentra, con un dibujo a escala: de ahí salen los polígonos y radios del modelo. mesh: scan (malla escaneada), print (la que se imprime), draft (borrador) o both (escaneada en negro y borrador en magenta). plane y at como en face_photo.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["mesh", "plane", "at"],
                                   "properties": ["mesh": ["type": "string", "enum": ["scan", "print", "draft", "both"]], "plane": plane,
                                                  "at": ["type": "number"],
                                                  "tolerance": ["type": "number", "description": "mm al simplificar el contorno (por defecto 0,25)"]]]),
            ToolSpec(name: "build_model",
                     description: "Escribe (o sustituye) el BORRADOR del modelo exacto y dice cuánto se parece a las fotos: error en mm frente al contorno real, y las zonas M* donde le falta o le sobra algo. No cambia lo que se imprime: ReconStudio lo enseña en vivo. model: el JSON que explica modeling_guide.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["model"],
                                   "properties": ["model": ["type": "object"], "view": view]]),
            ToolSpec(name: "edit_model",
                     description: "Cambia parte del borrador sin reescribirlo: set_params (valores o parámetros nuevos), set_parts (partes completas: sustituyen a la que tenga el mismo id, o se añaden al final o detrás de after), remove_parts (ids) y set_frame. Devuelve lo mismo que build_model.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": [],
                                   "properties": ["set_params": ["type": "object"], "set_parts": ["type": "array", "items": ["type": "object"]],
                                                  "after": ["type": "string"], "remove_parts": ["type": "array", "items": ["type": "string"]],
                                                  "remove_params": ["type": "array", "items": ["type": "string"]],
                                                  "set_frame": ["type": "object"], "view": view]]),
            ToolSpec(name: "get_model",
                     description: "El modelo exacto en JSON con la incertidumbre de cada medida ajustada, y las versiones guardadas. which: borrador (por defecto) o el id de una versión (M1, M2…).",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": [], "properties": ["which": ["type": "string"]]]),
            ToolSpec(name: "fit_model",
                     description: "AJUSTA a las fotos las medidas del borrador: mueve a la vez los parámetros (dentro de su sigma y sus límites) y un poco cada cámara hasta que el contorno del modelo coincide con el borde real de la pieza en todas las fotos, a décimas de mm. Tarda unos segundos. params: cuáles (vacío = todos los que no lleven fit false). Devuelve cada medida con su incertidumbre, el error y las zonas M* que siguen sin cuadrar. Las medidas que dio el usuario ponlas con fit false.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["params"],
                                   "properties": ["params": ["type": "array", "items": ["type": "string"]],
                                                  "on_sheet": ["type": "boolean", "description": "La pieza estaba apoyada en la hoja de calibración (por defecto sí): su punto más bajo se pone en ella. false si se fotografió sobre otra cosa"],
                                                  "view": view]]),
            ToolSpec(name: "apply_model",
                     description: "APLICA el borrador: la pieza que se imprime pasa a ser el modelo exacto (malla cerrada, con aristas vivas), en lugar de la malla escaneada, que no se toca. Se deshace con undo_edit. Hazlo cuando el error sea menor que el de la malla escaneada y hayas mirado los detalles con face_photo edges.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["title", "reason"],
                                   "properties": ["title": ["type": "string"], "reason": ["type": "string"]]]),
            ToolSpec(name: "use_model",
                     description: "APLICA: imprime otra versión guardada del modelo exacto (M1, M2…) o vuelve a la malla escaneada (scan). Se deshace con undo_edit.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["version", "reason"],
                                   "properties": ["version": ["type": "string"], "reason": ["type": "string"]]]),
            ToolSpec(name: "import_model",
                     description: "APLICA una malla hecha por ti fuera (OpenSCAD, Blender, CadQuery…): .stl binario u .obj en mm, en el mismo sistema que exports/part_scaled_mm.stl. Sustituye a la malla escaneada sin tocarla (undo_edit la quita) y se compara con las fotos.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["path", "title", "reason"],
                                   "properties": ["path": ["type": "string"], "title": ["type": "string"], "reason": ["type": "string"]]]),
            ToolSpec(name: "set_scale",
                     description: "APLICA la escala (el tamaño real de toda la pieza). mode sheet: con lo que miden de verdad con regla A–B y C–D en la hoja impresa (nominal 140 mm; si se imprimió reducida, todo sale grande). mode reference: con una medida real de la pieza (real_mm) y lo que mide ahora (measured_mm). mode source: usar otra fuente que ya esté calculada (markers, lidar, arkit, caliper). Solo con medidas que te dé el usuario: no las inventes. El modelo exacto se reescala con todo. Se deshace con undo_edit.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["mode", "reason"],
                                   "properties": ["mode": ["type": "string", "enum": ["sheet", "reference", "source"]], "ab_mm": ["type": "number"], "cd_mm": ["type": "number"],
                                                  "real_mm": ["type": "number"], "measured_mm": ["type": "number"],
                                                  "source": ["type": "string", "enum": ["markers", "lidar", "arkit", "caliper"]], "reason": ["type": "string"]]]),
            ToolSpec(name: "export_part",
                     description: "Escribe la pieza lista para el laminador (3mf o stl, en mm) y estima gramos, tiempo y filamento. Devuelve la ruta.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["format", "material"],
                                   "properties": ["format": ["type": "string", "enum": ["3mf", "stl"]],
                                                  "material": ["type": "string", "enum": .array(PrintMaterial.allCases.map { .string($0.rawValue) })]]]),
        ]
    }

    static let modelingEdits: Set<String> = ["apply_model", "use_model", "import_model", "set_scale"]

    // MARK: - Ejecutar

    /// `nil` si la herramienta no es de este grupo.
    func runModeling(_ name: String, _ args: JSONValue) async throws -> [ContentPart]? {
        let folder = context.folder
        switch name {
        case "modeling_guide":
            return [.text(Self.modelingGuide)]

        case "face_photo", "zoom_photo", "locate_points":
            guard photosAllowed else { return [.text("El usuario no permite enviar fotos de la captura.")] }
            let (place, local) = try workingPlace(folder)
            let bench = try PhotoTools.Bench(folder: folder, draft: local == "del borrador")
            if name == "locate_points" { return try locatePoints(args, bench: bench, place: place, local: local) }
            let picture: PhotoTools.Picture
            if name == "face_photo" {
                var o = PhotoTools.FaceOptions()
                o.place = place
                guard let plane = args["plane"]?.string.flatMap(ShapeModel.Plane.init), let at = args["at"]?.double else { throw ToolError.badArguments("plane y at") }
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
                    // Sin rect, la cara entera.
                    var lo = SIMD2<Double>(repeating: .infinity), hi = -lo
                    for p in bench.mesh.positions { let q = plane.split(o.place.local(SIMD3<Double>(p))).0; lo = simd_min(lo, q); hi = simd_max(hi, q) }
                    (o.lo, o.hi) = (lo - 2, hi + 2)
                }
                o.edges = args["edges"]?.bool ?? false
                picture = try PhotoTools.face(bench, o)
            } else {
                guard let c = args["center"]?.array?.compactMap(\.double), c.count == 3, let radius = args["radius"]?.double else { throw ToolError.badArguments("center [x, y, z] y radius") }
                let p = SIMD3(c[0], c[1], c[2]), best = PhotoTools.bestPhotos(bench, for: p)
                let index = args["photo"]?.int ?? 0
                guard index > 0 || !best.isEmpty else { throw ToolError.badArguments("ninguna foto ve ese punto") }
                var z = try PhotoTools.zoom(bench, index: index > 0 ? index : best[0], center: p, radius: radius, enhance: args["enhance"]?.bool ?? true,
                                            edges: args["edges"]?.bool ?? false)
                if !best.isEmpty { z.text += " Fotos que mejor lo ven: " + best.map { "#\($0)" }.joined(separator: ", ") + "." }
                picture = z
            }
            look(photo: picture.photo, center: picture.center, radius: picture.radius)
            return [.text(picture.text + (name == "face_photo" ? " Coordenadas en el sistema \(local)\(args["frame"]?.object?.isEmpty == false ? ", girado con frame" : "")." : "")), .image(try Self.jpeg(picture.image), mediaType: "image/jpeg")]

        case "section_part":
            guard let plane = args["plane"]?.string.flatMap(ShapeModel.Plane.init), let at = args["at"]?.double else { throw ToolError.badArguments("plane y at") }
            let which = args["mesh"]?.string ?? "print", (place, local) = try workingPlace(folder)
            func scan() throws -> TriangleMesh { try PrintPart.prepare(folder: folder, prep: { var p = (try? folder.readManifest())?.printPrep ?? PrintPrep(); p.exactModel = nil; return p }()).part.mesh }
            func draft() throws -> TriangleMesh {
                guard let exact = try ModelWorkshop.current(folder: folder), let mesh = exact.mesh(folder) else { throw ToolError.badArguments("no hay borrador (build_model)") }
                return mesh
            }
            let meshes: [(String, TriangleMesh)] = switch which {
            case "scan": [("malla escaneada", try scan())]
            case "draft": [("borrador", try draft())]
            case "both": [("malla escaneada (negro)", try scan()), ("borrador (magenta)", try draft())]
            default: [("pieza que se imprime", try AssistantEditLog.snapshot(folder: folder).1)]
            }
            let sets = try meshes.map { try PhotoTools.section($0.1, place: place, plane: plane, at: at, tolerance: max(0.02, args["tolerance"]?.double ?? 0.25)) }
            var text = "Corte \(plane.rawValue) a \(String(format: "%.2f", at)) mm, sistema \(local):\n"
            for (m, loops) in zip(meshes, sets) {
                text += "· \(m.0): " + (loops.isEmpty ? "no la corta\n" : "\(loops.count) contorno(s)\n")
                for (i, l) in loops.prefix(8).enumerated() {
                    let lo = l.points.reduce(l.points[0], simd_min), hi = l.points.reduce(l.points[0], simd_max)
                    text += String(format: "  %d) %.2f × %.2f mm, área %.1f mm²%@", i + 1, hi.x - lo.x, hi.y - lo.y, l.area, l.closed ? "" : ", ABIERTO")
                    if let c = l.circle { text += String(format: " · CÍRCULO centro (%.2f, %.2f) r %.3f (se aparta %.2f mm)", c.center.x, c.center.y, c.radius, c.error) }
                    else { text += " · puntos " + l.points.prefix(60).map { String(format: "[%.2f,%.2f]", $0.x, $0.y) }.joined() + (l.points.count > 60 ? "… (\(l.points.count))" : "") }
                    text += "\n"
                }
            }
            guard sets.contains(where: { !$0.isEmpty }) else { return [.text(text)] }
            return [.text(text), .image(try Self.png(try PhotoTools.drawSections(sets, plane: plane)), mediaType: "image/png")]

        case "build_model":
            guard let raw = args["model"] else { throw ToolError.badArguments("model") }
            // Algunos clientes mandan el objeto como texto.
            var model = try ShapeModel.parse(raw.string.map { Data($0.utf8) } ?? raw.data())
            // Sus coordenadas son las de ahora mismo, salvo que venga de get_model con su base puesta.
            if let base = model.base, base.isIdentity { model.base = nil }
            let first = ExactModel.load(folder, id: ExactModel.draftID) == nil
            let out = try await present(try ModelWorkshop.setDraft(model, folder: folder), args)
            keepStep((first ? "Primer modelo" : "Modelo rehecho") + " (\(model.parts.count == 1 ? "1 parte" : "\(model.parts.count) partes"))", name, folder: folder)
            return out

        case "edit_model":
            guard let exact = try ModelWorkshop.current(folder: folder), let model = exact.model else { throw ToolError.badArguments("no hay borrador: usa build_model") }
            var json = try JSONValue.parse(model.json(pretty: false)).object ?? [:]
            var params = json["params"]?.object ?? [:]
            for (k, v) in args["set_params"]?.object ?? [:] {
                // Un número suelto cambia el valor y conserva lo demás.
                if v.double != nil, var old = params[k]?.object { old["value"] = v; params[k] = .object(old) } else { params[k] = v }
            }
            for k in (args["remove_params"]?.array ?? []).compactMap(\.string) { params[k] = nil }
            var parts = json["parts"]?.array ?? []
            let gone = Set((args["remove_parts"]?.array ?? []).compactMap(\.string)), known = Set(parts.compactMap { $0["id"]?.string })
            if let missing = gone.first(where: { !known.contains($0) }) { throw ToolError.badArguments("no hay ninguna parte «\(missing)» (hay \(known.sorted().joined(separator: ", ")))") }
            parts.removeAll { $0["id"]?.string.map(gone.contains) == true }
            var place = args["after"]?.string.flatMap { a in parts.firstIndex { $0["id"]?.string == a }.map { $0 + 1 } } ?? parts.count
            for p in args["set_parts"]?.array ?? [] {
                if let id = p["id"]?.string, let i = parts.firstIndex(where: { $0["id"]?.string == id }) { parts[i] = p } else { parts.insert(p, at: place); place += 1 }
            }
            json["params"] = .object(params)
            json["parts"] = .array(parts)
            if let f = args["set_frame"] { json["frame"] = f }
            var saved = try ModelWorkshop.setDraft(ShapeModel.parse(JSONValue.object(json).data()), folder: folder)
            // Las medidas que no cambiaron siguen siendo las ajustadas.
            saved.exact.sigmas = exact.sigmas.filter { saved.exact.model?.params[$0.key]?.value == model.params[$0.key]?.value }
            // Añadir detalles no deshace el ajuste.
            saved.exact.fittedAt = saved.exact.sigmas.isEmpty ? nil : exact.fittedAt
            try saved.exact.save(folder, mesh: saved.mesh)
            let out = try await present(saved, args)
            keepStep(saved.exact.model.map { Self.summary(from: model, to: $0) } ?? "Retoque del modelo", name, folder: folder)
            return out

        case "get_model":
            let which = args["which"]?.string ?? ExactModel.draftID
            let versions = ExactModel.versions(folder), using = (try? folder.readManifest())?.printPrep?.exactModel
            let list = "Versiones: " + (versions.isEmpty ? "ninguna" : versions.map { v in
                v.id + (v.id == using ? " (en uso)" : "") + (v.importedFrom.map { " importada de \($0)" } ?? "") + (v.kept == true ? " la pieza de antes de volver a procesar" : "") + (v.medianError.map { String(format: ", error %.2f mm", $0) } ?? "")
            }.joined(separator: " · ")) + (using == nil ? " · se imprime la malla escaneada" : "")
            guard let exact = try ModelWorkshop.current(["draft", ""].contains(which) ? ExactModel.draftID : which, folder: folder) else { return [.text("No hay \(which). " + list)] }
            guard let model = exact.model else { return [.text("\(exact.id) es \(exact.kept == true ? "la pieza de antes de volver a procesar" : "una malla importada (\(exact.importedFrom ?? "?"))"): no tiene medidas que cambiar. " + list)] }
            return [.text(list + Self.sigmaText(exact) + Self.baseText(model) + "\n" + String(decoding: try model.json(pretty: false), as: UTF8.self))]

        case "fit_model":
            let wanted = (args["params"]?.array ?? []).compactMap(\.string)
            let report = try ModelWorkshop.fit(names: wanted, folder: folder, onSheet: args["on_sheet"]?.bool ?? true) { [onProgress] i, stats in
                onProgress?(String(format: "Vuelta %d: error %.2f mm", i, stats.median))
            }
            tell(String(format: "Encaja con las fotos a %.2f mm", report.result.after.median))
            keepStep("Medidas ajustadas a \(report.result.after.photos) fotos", name, folder: folder)
            var text = String(format: "Ajustado en %.1f s con %d fotos y las cámaras recolocadas.\n", report.seconds, report.result.after.photos)
            text += (report.previousError.map { String(format: "Antes: error típico %.2f mm. ", $0) } ?? "") + "Ahora: " + Self.statsText(report.result.after) + scanReference(folder) + "\n"
            for (i, n) in report.names.enumerated() {
                text += String(format: "  %@: %.3f → %.3f ± %.2f", n, report.before[i], report.exact.model!.params[n]!.value, report.result.sigmas[i])
                    + (report.atLimit.contains(n) ? " ← EN EL LÍMITE de min/max" : "") + (report.exact.model!.params[n]!.note.map { " (\($0))" } ?? "") + "\n"
            }
            if !report.undetermined.isEmpty {
                text += "Las fotos NO determinan \(report.undetermined.joined(separator: ", ")): o casi no se ve, o dos parámetros hacen lo mismo (p. ej. mover el origen y todas las caras a la vez): deja uno fijo con fit false.\n"
            }
            if !report.atLimit.isEmpty { text += "Las que están en el límite no salen de las fotos: amplía min/max, o el modelo no puede encajar así.\n" }
            if let z = report.sheetZ { text += String(format: "La hoja (la mesa) está a z = %.2f del modelo, inclinada %.1f°. Junto a ella el contorno no es fiable (sombra): la altura de la base sale de que la pieza se apoya ahí.\n", z, report.result.sheetTilt ?? 0) }
            let moved = report.names.indices.filter { abs(report.exact.model!.params[report.names[$0]]!.value - report.before[$0]) > 0.4 }.map { report.names[$0] }
            if !moved.isEmpty, report.exact.model!.parts.contains(where: { $0.shape == .engrave || $0.shape == .emboss }) {
                text += "Se han movido más de 0,4 mm \(moved.joined(separator: ", ")): los detalles escritos con números fijos no las siguen; revísalos con face_photo edges.\n"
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
                String(format: "%.0f g, %.1f cm³, %d capas, ~%.1f h", r.grams, r.printedVolumeMM3 / 1000, r.layerCount, r.seconds / 3600)
                    + (r.filamentMeters.map { String(format: ", %.1f m de filamento", $0) } ?? "") + ". " + PrintEstimate.disclaimer
            } ?? "no se puede estimar: la malla no está cerrada"
            let path: String
            if args["format"]?.string == "stl" {
                path = try STLExport.export(folder: folder).url.path
            } else {
                _ = try PrintPart.export3MF(folder: folder)
                path = PrintPart.threeMFURL(for: folder).path
            }
            return [.text("Escrita en \(path) (\(analysis.boundaryEdges == 0 ? "cerrada" : "ABIERTA")).\nEstimación en \(material.displayName): \(estimate)")]

        default:
            return nil
        }
    }

    /// Sistema en el que se habla: el del borrador, el de la versión que se imprime o el del STL.
    private func workingPlace(_ folder: SessionFolder) throws -> (ShapePlacement, String) {
        if let m = try ModelWorkshop.current(folder: folder)?.model { return (try ShapePlacement(m.frame, values: m.values, base: m.base), "del borrador") }
        if let id = try folder.readManifest().printPrep?.exactModel, let m = try ModelWorkshop.current(id, folder: folder)?.model {
            return (try ShapePlacement(m.frame, values: m.values, base: m.base), "del modelo \(id)")
        }
        return (try ShapePlacement(), "del STL")
    }

    private func locatePoints(_ args: JSONValue, bench: PhotoTools.Bench, place: ShapePlacement, local: String) throws -> [ContentPart] {
        var found: [PhotoTools.Located] = [], lines: [String] = []
        for p in args["points"]?.array ?? [] {
            let name = p["name"]?.string ?? "P\(found.count + 1)"
            let views = (p["views"]?.array ?? []).compactMap { v -> (photo: Int, pixel: SIMD2<Double>)? in
                guard let i = v["photo"]?.int else { return nil }
                if let x = v["x"]?.double, let y = v["y"]?.double { return (i, SIMD2(x, y)) }
                // Leído en un face_photo de esa foto: el mismo camino, al revés.
                guard let plane = v["plane"]?.string.flatMap(ShapeModel.Plane.init), let at = v["at"]?.double, let u = v["u"]?.double, let w = v["v"]?.double,
                      let camera = bench.cameras.first(where: { $0.shotIndex == i }) else { return nil }
                let spot = PhotoTools.point(bench, place, plane, at, v["side"]?.string == "-" ? -1 : 1, SIMD2(u, w), onSurface: bench.refined && !(v["flat"]?.bool ?? false))
                return camera.pixel(spot).map { (i, $0) }
            }
            do {
                let l = try PhotoTools.locate(bench, name: name, views: views), q = place.local(l.point)
                found.append(l)
                lines.append(String(format: "%@: STL (%.2f, %.2f, %.2f)", name, l.point.x, l.point.y, l.point.z)
                    + (local == "del STL" ? "" : String(format: " · %@ (%.2f, %.2f, %.2f)", local, q.x, q.y, q.z))
                    + (l.error.map { String(format: " · error %.2f mm, vistas a %.0f°%@", $0, l.angle, $0 > 0.6 ? " → POCO FIABLE: revisa los píxeles" : "") }
                       ?? " · sobre la superficie de la pieza, con una sola foto"))
            } catch { lines.append(error.localizedDescription) }
        }
        guard !lines.isEmpty else { throw ToolError.badArguments("points: [{name, views: [{photo, x, y}, …]}]") }
        for i in found.indices { for j in 0..<i {
            lines.append(String(format: "%@–%@: %.2f mm", found[j].name, found[i].name, simd_distance(found[i].point, found[j].point)))
        } }
        if let f = found.first { look(photo: nil, center: f.point, radius: 8) }
        return [.text(lines.joined(separator: "\n"))]
    }

    // MARK: Textos

    static func statsText(_ s: PhotoFit.Stats) -> String {
        String(format: "error típico %.2f mm, 9 de cada 10 puntos a ≤ %.2f mm, %@; %.0f %% de puntos descartados (máscaras malas o partes que faltan)", s.median, s.p90,
               abs(s.bias) < 0.03 ? "sin sesgo" : String(format: s.bias > 0 ? "le falta %.2f mm" : "le sobra %.2f mm", abs(s.bias)), s.discarded * 100)
    }
    static func zonesText(_ zones: [PhotoFit.Zone]) -> String {
        zones.isEmpty ? "Ninguna zona discrepa de forma repetida.\n"
            : "Zonas que no cuadran (míralas con zoom_photo en sus fotos: puede faltar una parte, sobrar o ser una máscara mala):\n" + zones.prefix(8).map(\.text).joined(separator: "\n") + "\n"
    }
    static func photosText(_ worst: [(index: Int, median: Double, discarded: Double)]) -> String {
        let bad = worst.filter { $0.discarded > 0.35 }.prefix(8)
        return bad.isEmpty ? "" : "Fotos con la máscara sospechosa: " + bad.map { "#\($0.index)" }.joined(separator: ", ") + "\n"
    }
    static func sigmaText(_ exact: ExactModel) -> String {
        guard let date = exact.fittedAt, !exact.sigmas.isEmpty else { return "\n\(exact.id): sin ajustar a las fotos." }
        return "\n\(exact.id): ajustado el \(date.formatted(date: .abbreviated, time: .shortened))" + (exact.medianError.map { String(format: ", error %.2f mm", $0) } ?? "")
            + ". Incertidumbre (mm o grados): " + exact.sigmas.sorted { $0.key < $1.key }.map { String(format: "%@ ±%.2f", $0.key, $0.value) }.joined(separator: ", ")
    }
    static func baseText(_ m: ShapeModel) -> String {
        guard let b = m.base, abs(b.scale - 1) > 1e-6 else { return "" }
        return String(format: "\nOJO: la escala cambió después de escribir el modelo: 1 mm escrito son %.5f mm reales (campo base; no lo toques).", b.scale)
    }

    private func scanReference(_ folder: SessionFolder) -> String {
        scanError(folder).map { String(format: " (la malla escaneada: %.2f mm)", $0) } ?? ""
    }
    private func scanError(_ folder: SessionFolder) -> Double? {
        let key = (AssistantEditLog.reconstructionStamp(folder) ?? "")
        if let hit = Self.scanLock.withLock({ Self.scanCache[folder.root.path + key] }) { return hit }
        guard let c = try? ModelWorkshop.compareScan(folder: folder) else { return nil }
        Self.scanLock.withLock { Self.scanCache[folder.root.path + key] = c.stats.median }
        return c.stats.median
    }

    /// El borrador, tal como ha quedado, es un paso más en la evolución que enseña la app.
    private func keepStep(_ title: String, _ tool: String, folder: SessionFolder) {
        Evolution.keepDraft(folder, title: title, tool: tool, author: author, scanError: scanError(folder))
    }

    /// Qué cambia de un modelo a otro, para el título de su paso.
    static func summary(from old: ShapeModel, to new: ShapeModel) -> String {
        func names(_ v: [String]) -> String { v.count <= 3 ? v.formatted(.list(type: .and).locale(Locale(identifier: "es"))) : v.prefix(2).joined(separator: ", ") + " y \(v.count - 2) más" }
        func label(_ p: ShapeModel.Node, _ i: Int) -> String { p.id?.replacingOccurrences(of: "_", with: " ") ?? "\(p.shape.rawValue) \(i + 1)" }
        let before = Dictionary(old.parts.enumerated().map { (label($1, $0), $1) }, uniquingKeysWith: { a, _ in a })
        let after = new.parts.enumerated().map { (label($1, $0), $1) }, kept = Set(after.map(\.0))
        var out: [String] = []
        let added = after.filter { before[$0.0] == nil }.map(\.0), changed = after.filter { a in before[a.0].map { $0 != a.1 } ?? false }.map(\.0)
        let gone = old.parts.enumerated().map { label($1, $0) }.filter { !kept.contains($0) }
        if !added.isEmpty { out.append("añade " + names(added)) }
        if !changed.isEmpty { out.append("rehace " + names(changed)) }
        if !gone.isEmpty { out.append("quita " + names(gone)) }
        let moved = new.params.keys.sorted().filter { k in old.params[k].map { $0.value != new.params[k]!.value } == true }
        if out.isEmpty, !moved.isEmpty { out.append("cambia " + names(moved.map { new.params[$0]!.note ?? $0 })) }
        let text = out.joined(separator: "; ")
        return text.isEmpty ? "Retoque del modelo" : text.prefix(1).uppercased() + text.dropFirst()
    }

    nonisolated(unsafe) private static var scanCache: [String: Double] = [:]
    private static let scanLock = NSLock()

    private func draftImage(_ mesh: TriangleMesh, _ args: JSONValue) throws -> [ContentPart] {
        guard let view = (args["view"]?.string ?? "iso") == "none" ? nil : ViewRenderer.View(rawValue: args["view"]?.string ?? "iso") else { return [] }
        return [.image(try Self.png(try ViewRenderer.render(ViewRenderer.Scene(mesh: mesh), view: view, mode: .shaded)), mediaType: "image/png")]
    }

    private func present(_ saved: (exact: ExactModel, mesh: TriangleMesh), _ args: JSONValue) async throws -> [ContentPart] {
        let b = saved.mesh.bounds, s = b.max - b.min
        var text = String(format: "Borrador guardado: %.2f × %.2f × %.2f mm, base en z = %.2f (STL). Aún no se imprime (apply_model). ", s.x, s.y, s.z, b.min.z) + (try ModelWorkshop.health(saved.mesh, saved.exact.model!)) + "\n"
        do {
            let c = try ModelWorkshop.compareDraft(saved.exact, folder: context.folder)
            var measured = saved.exact
            measured.medianError = c.stats.median
            try measured.save(context.folder, mesh: saved.mesh)
            tell(String(format: "A %.2f mm de las fotos, antes de ajustar", c.stats.median))
            text += "Frente a las fotos: " + Self.statsText(c.stats) + scanReference(context.folder) + "\n" + Self.zonesText(c.zones)
        } catch { text += "No se pudo comparar con las fotos: \(error.localizedDescription).\n" }
        if saved.exact.sigmas.isEmpty, !saved.exact.model!.fittable.isEmpty { text += "Siguiente: fit_model para que las medidas salgan de las fotos." }
        return [.text(text)] + (try draftImage(saved.mesh, args))
    }

    // MARK: Aplicar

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
            if health.hasPrefix("OJO") { notes.append(health) }
            if exact.fittedAt == nil { notes.append("Aplicado SIN ajustar a las fotos (fit_model).") }
            let assumed = exact.model?.assumedParts ?? []
            if !assumed.isEmpty { notes.append("Supuesto, no visto en las fotos (dilo al usuario para que lo revise): " + assumed.joined(separator: ", ")) }
        case "import_model":
            let path = (args["path"]?.string ?? "") as NSString
            let r = try ModelWorkshop.importMesh(URL(fileURLWithPath: path.expandingTildeInPath), folder: folder)
            prep.exactModel = r.exact.id
            if let c = r.comparison { notes.append("Frente a las fotos: " + Self.statsText(c.stats) + scanReference(folder) + "\n" + Self.zonesText(c.zones)) }
        default:
            let wanted = args["version"]?.string ?? ""
            if ["scan", "escaneo", ""].contains(wanted.lowercased()) {
                // Conservada de antes de volver a procesar: sus ajustes no son los del escaneo.
                if old.exactModel.flatMap({ ExactModel.load(folder, id: $0) })?.kept == true { prep = AssistantEditLog.scanPrep(folder) }
                prep.exactModel = nil
                title = "Volver a la malla escaneada"
            } else {
                guard ExactModel.versions(folder).contains(where: { $0.id == wanted }) else {
                    throw ToolError.badArguments("no hay versión \(wanted) (hay \(ExactModel.versions(folder).map(\.id).joined(separator: ", ")))")
                }
                prep.exactModel = wanted
                title = "Imprimir la versión \(wanted)"
            }
        }
        let bedBefore = try PrintPart.prepare(folder: folder)
        // Los retoques de zona eran de la otra malla.
        if prep.exactModel != old.exactModel, !old.meshEdits.isEmpty {
            prep.meshEdits = []
            notes.append("Los \(old.meshEdits.count) retoques de la malla anterior no se aplican a esta (vuelven al deshacer).")
        }
        guard prep != old else { return [.text("Ya se imprimía eso. Ahora: " + before.text)] }
        try folder.updateManifest { $0.printPrep = prep }
        let after: PrintSnapshot
        do {
            let r = try AssistantEditLog.snapshot(folder: folder)
            guard prep.exactModel == nil || r.0.notes.allSatisfy({ !$0.hasPrefix("Se imprime la malla escaneada") }) else { throw ShapeError(r.0.notes.first ?? "") }
            after = r.0
        } catch {
            try folder.updateManifest { $0.printPrep = old }
            throw error
        }
        var edit = AssistantEdit(id: "E\(AssistantEditLog.load(folder).count + 1)", date: Date(), tool: name, title: title, reason: args["reason"]?.string ?? "",
                                 previousPrep: old, previousCropEnabled: nil, previousSilhouette: nil, touchedSilhouette: false, before: before, after: after, undone: false)
        edit.photoError = prep.exactModel.flatMap { ExactModel.load(folder, id: $0)?.medianError }
        try AssistantEditLog.append(signed(edit), folder: folder)
        if after.sizeMillimeters.count == 3 { tell(String(format: "Ahora mide %.1f × %.1f × %.1f mm", after.sizeMillimeters[0], after.sizeMillimeters[1], after.sizeMillimeters[2])) }
        let bedNow = try PrintPart.prepare(folder: folder), drop = bedNow.bedShift - bedBefore.bedShift
        if abs(drop) > 0.05 {
            notes.append(String(format: "Para apoyarla en la cama, todo se ha movido %+.2f mm en z: las coordenadas del STL cambian (el origen del borrador ya lo lleva; sus medidas, no).", -drop))
        }
        return [.text("Aplicado \(edit.id) «\(title)»\(prep.exactModel.map { " (versión \($0))" } ?? "").\nAntes: \(before.text)\nDespués: \(after.text)\n"
                      + notes.joined(separator: "\n") + "\nLa malla escaneada sigue intacta. undo_edit \(edit.id) vuelve a lo de antes; use_model scan, al escaneo.")]
    }

    private func setScale(_ args: JSONValue, folder: SessionFolder) async throws -> [ContentPart] {
        AssistantEditLog.keepBefore(folder)
        let manifest = try folder.readManifest(), old = manifest.effectiveScale
        let (before, _) = try AssistantEditLog.snapshot(folder: folder)
        let saved = AssistantEdit.ScaleState(manifest)
        var title = ""
        switch args["mode"]?.string {
        case "sheet":
            guard let ab = args["ab_mm"]?.double, let cd = args["cd_mm"]?.double else { throw ToolError.badArguments("ab_mm y cd_mm: lo que miden A–B y C–D en la hoja, con regla") }
            let sheet = CalibrationSheetInfo(measuredHorizontalMillimeters: ab, measuredVerticalMillimeters: cd)
            try sheet.validate()
            try await MarkerFusion.estimateAndStore(folder: folder, sheet: sheet)
            try folder.updateManifest { $0.preferredScaleSource = .markers }
            title = String(format: "Hoja medida: A–B %.2f, C–D %.2f mm", ab, cd)
        case "reference":
            guard let real = args["real_mm"]?.double, let measured = args["measured_mm"]?.double, real > 0, measured > 0 else {
                throw ToolError.badArguments("real_mm (medida real) y measured_mm (lo que mide ahora en el STL)")
            }
            guard old.factor > 0 else { throw ToolError.badArguments("esta pieza no tiene escala de partida") }
            guard abs(real / measured - 1) < 0.35 else { throw ToolError.badArguments(String(format: "eso cambiaría el tamaño un %.0f %%: revisa que las dos medidas sean de lo mismo", (real / measured - 1) * 100)) }
            // Dos puntos del modelo a esa distancia: así lo guarda también el calibre de la app.
            let units = measured / (1000 * old.factor)
            let c = try Calibration.make(pointA: .zero, pointB: SIMD3<Float>(Float(units), 0, 0), measuredMillimeters: real)
            try folder.updateManifest { $0.calibration = c; $0.preferredScaleSource = .caliper }
            title = String(format: "Escala con una medida real: %.2f mm (medía %.2f)", real, measured)
        case "source":
            guard let source = args["source"]?.string.flatMap(ScaleSource.init(rawValue:)), manifest.availableScales.contains(where: { $0.source == source }) else {
                throw ToolError.badArguments("source: una de " + manifest.availableScales.map { $0.source.rawValue }.joined(separator: ", "))
            }
            try folder.updateManifest { $0.preferredScaleSource = source }
            title = "Escala según \(source.rawValue)"
        default: throw ToolError.badArguments("mode: sheet | reference | source")
        }
        let now = try folder.readManifest().effectiveScale, (after, _) = try AssistantEditLog.snapshot(folder: folder)
        var edit = AssistantEdit(id: "E\(AssistantEditLog.load(folder).count + 1)", date: Date(), tool: "set_scale", title: title, reason: args["reason"]?.string ?? "",
                                 previousPrep: nil, previousCropEnabled: nil, previousSilhouette: nil, touchedSilhouette: false, before: before, after: after, undone: false)
        edit.previousScale = saved
        try AssistantEditLog.append(signed(edit), folder: folder)
        tell(String(format: "La pieza cambia de tamaño un %+.1f %%", (now.factor / old.factor - 1) * 100))
        return [.text("Aplicado \(edit.id) «\(title)»: " + String(format: "la pieza cambia de tamaño un %+.2f %%.", (now.factor / old.factor - 1) * 100)
                      + "\nAntes: \(before.text)\nDespués: \(after.text)\nSe deshace con undo_edit \(edit.id).")]
    }
}
