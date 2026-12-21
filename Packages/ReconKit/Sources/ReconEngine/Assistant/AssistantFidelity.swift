import CoreGraphics
import Foundation
import ImageIO
import ScanCore
import simd
import UniformTypeIdentifiers

// MARK: - Herramientas para recrear la pieza lo más fiel posible a la real

/// Fotos segmentadas, comparación de la malla con la silueta real en cada foto, vistas libres de la pieza que se imprime
/// (espesor, fidelidad, marcas), topología y cotas.
extension AssistantToolbox {
    static var fidelitySpecs: [ToolSpec] {
        let views = JSONValue.array((["none"] + ViewRenderer.View.allCases.map(\.rawValue)).map { .string($0) })
        return [
            ToolSpec(name: "get_part_photos",
                     description: "Fotos reales de la pieza recortadas a ella (a más resolución que get_photos), hasta 6 por llamada. view: cutout (la pieza con el fondo apagado según su máscara: para ver forma, aristas, agujeros y detalles reales), outline (la foto con el contorno de la pieza en verde: para comprobar que la máscara es buena), compare (contorno real en verde y silueta de la pieza que se imprime en magenta; relleno magenta = la malla sobra, cian = a la malla le falta). Usa compare_with_photos para saber qué fotos mirar.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["indices", "view"],
                                   "properties": ["indices": ["type": "array", "items": ["type": "integer"], "maxItems": 6],
                                                  "view": ["type": "string", "enum": .array(PartFidelity.PhotoView.allCases.map { .string($0.rawValue) })]]]),
            ToolSpec(name: "compare_with_photos",
                     description: "MIDE cuánto se parece la pieza que se imprime a la pieza real: proyecta su malla en cada foto con la pose de la cámara y la compara con la silueta de la pieza en esa foto. Devuelve, por foto, el solape (IoU) y cuántos mm sobra o falta (percentil 95), las fotos peores, y zonas F* de la malla que se salen de la silueta real en muchas fotos (material que la pieza no tiene: restos, bultos, superficie inflada) con su centro en mm (sistema del STL, el de edit_mesh). Lo que falta (agujeros tapados de más, aristas comidas) sale por foto con el punto de la malla más cercano. Con view distinto de none, mapa de la pieza: magenta = se sale de la silueta real. Las máscaras pueden fallar en alguna foto: confírmalo con get_part_photos compare antes de retocar.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["view"],
                                   "properties": ["mesh": ["type": "string", "enum": ["print", "draft"], "description": "print (por defecto): lo que se imprime; draft: el borrador del modelo exacto, para comprobarlo antes de aplicarlo"], "view": ["type": "string", "enum": views]]]),
            ToolSpec(name: "compare_with_depth",
                     description: "SEGUNDA OPINIÓN sobre la forma, independiente de las fotos: compara la pieza que se imprime con los puntos que midió el sensor de profundidad (TrueDepth de la cámara frontal o LiDAR) en todas las fotos que lo traen. Devuelve cuánta superficie coincide y las zonas R* donde discrepan 2 mm o más de forma repetida (centro en mm, sistema del STL; cuántas fotos; si la malla sobresale o le falta), separando las poco fiables (rincones, contacto con la hoja). El sensor se equivoca 0,5–0,7 mm: úsalo para confirmar o descartar un bulto, hoyo o hueco de varios mm que ya viste en las fotos, NO para afinar ni para mover la superficie hasta los puntos. Con view distinto de none, mapa: rojo = la malla sobresale, azul = el sensor ve superficie por fuera, gris = coinciden o sin medida. Solo lectura.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["view"],
                                   "properties": ["mesh": ["type": "string", "enum": ["print", "draft"], "description": "print (por defecto): lo que se imprime; draft: el borrador del modelo exacto, para comprobarlo antes de aplicarlo"], "view": ["type": "string", "enum": views]]]),
            ToolSpec(name: "view_part",
                     description: "Mira la pieza desde cualquier ángulo. mesh: print (la pieza tal como se imprimiría, sistema del STL), draft (el borrador del modelo exacto) o scan (la reconstrucción). mode: shaded (forma), texture (color real; solo scan), features (planos y cilindros con IDs), coverage (cámaras que vieron cada zona; solo scan), deviation (bultos rojos, hoyos azules; solo print), thickness (espesor de pared: rojo por debajo de la pared mínima imprimible de 0,8 mm, naranja hasta 1,6, amarillo hasta 3,2; solo print), fidelity (magenta donde se sale de la silueta real de las fotos; solo print). direction: una vista fija o custom con azimuth_deg (0 = frente −Y, 90 = derecha +X, 180 = detrás, 270 = izquierda) y elevation_deg (−90 abajo … 90 arriba). markers: none, holes (huecos H*), thin (paredes finas T*), defects (bultos/hoyos S*), fidelity (zonas F*) o all; solo con print.",
                     inputSchema: ["type": "object", "additionalProperties": false,
                                   "required": ["mesh", "mode", "direction", "azimuth_deg", "elevation_deg", "markers"],
                                   "properties": ["mesh": ["type": "string", "enum": ["print", "scan", "draft"]],
                                                  "mode": ["type": "string", "enum": ["shaded", "texture", "features", "coverage", "deviation", "thickness", "fidelity"]],
                                                  "direction": ["type": "string", "enum": .array((ViewRenderer.View.allCases.map(\.rawValue) + ["custom"]).map { .string($0) })],
                                                  "azimuth_deg": ["type": "number"], "elevation_deg": ["type": "number"],
                                                  "markers": ["type": "string", "enum": ["none", "holes", "thin", "defects", "fidelity", "all"]]]]),
            ToolSpec(name: "request_photos",
                     description: "Pide al usuario, en su iPhone, las fotos que faltan de esta pieza: le llegan con una imagen de cómo se tiene que ver cada una, y al hacerlas se suman a este escaneo y ReconStudio lo vuelve a procesar (lo que ya has hecho se conserva). Úsala cuando algo importante no se ve en las fotos y no lo puedes medir ni deducir: la base, un hueco, la parte de atrás. Es trabajo para una persona: pide pocas vistas (1–3 mejor que 6) y agrupa todo en una petición. zones: ids Z* de get_diagnostics; views: vistas a mano, con el ángulo desde el que mirar (azimut 0° = de frente, 90° = desde +X; elevación 90° = desde arriba, negativa = desde abajo: la pieza se tumba). at señala un punto (mm). Después espera con processing_status (wait_minutes).",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["reason"],
                                   "properties": ["zones": ["type": "array", "items": ["type": "string"], "maxItems": 6],
                                                  "views": ["type": "array", "maxItems": 6, "items": [
                                                      "type": "object", "additionalProperties": false, "required": ["title", "azimuth_deg", "elevation_deg"],
                                                      "properties": ["title": ["type": "string", "description": "Qué se ve, para alguien que no sabe de 3D: «El conector, de frente»"],
                                                                     "how": ["type": "string", "description": "Cómo hacerla, si no es evidente"],
                                                                     "azimuth_deg": ["type": "number"], "elevation_deg": ["type": "number"],
                                                                     "at": ["type": "array", "items": ["type": "number"], "minItems": 3, "maxItems": 3]]]],
                                                  "reason": ["type": "string", "description": "Para qué, en una frase que el usuario lee en el iPhone"]]]),
            ToolSpec(name: "inspect_topology",
                     description: "Topología y comprobación para imprimir de la pieza tal como se imprimiría: vértices y triángulos, aristas de borde y no-manifold, huecos H* (perímetro y centro), componentes K* (piezas sueltas), si es cerrada, agujeros pasantes (género: un agujero que atraviesa la pieza cuenta 1; compáralo con los que tiene la pieza real en las fotos), volumen y área, y paredes más finas que la mínima imprimible T* (espesor mínimo y mediano, dónde). Con view distinto de none, mapa de espesor con las marcas.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["view"],
                                   "properties": ["mesh": ["type": "string", "enum": ["print", "draft"], "description": "print (por defecto): lo que se imprime; draft: el borrador del modelo exacto, para comprobarlo antes de aplicarlo"], "view": ["type": "string", "enum": views]]]),
            ToolSpec(name: "add_known_dimension",
                     description: "APLICA: guarda una cota real de la pieza que conoces con seguridad (te la dio el usuario, o es una medida estándar clara) para que la app la compruebe y, con fit_to_dimensions, ajuste la pieza a ella. kind: distance (entre dos rasgos), diameter (de un cilindro C*), thickness (entre dos planos P* paralelos) u overall (longitud total en el eje x, y o z). feature_ids: IDs de get_diagnostics (los de la reconstrucción, no los de find_defects); vacío para overall. axis: x, y, z o none. Devuelve lo que mide ahora la pieza. Se deshace con undo_edit.",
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

    /// `nil` si la herramienta no es de este grupo.
    func runFidelity(_ name: String, _ args: JSONValue) async throws -> [ContentPart]? {
        let folder = context.folder
        switch name {
        case "get_part_photos":
            guard photosAllowed else {
                return [.text("El usuario no permite enviar fotos de la captura. Usa compare_with_photos (solo números) y view_part.")]
            }
            let view = args["view"]?.string.flatMap(PartFidelity.PhotoView.init) ?? .cutout
            let indices = try Self.photoIndices(args)
            let printed = view == .compare ? try PartFidelity.printed(folder: folder, context: current) : nil
            var parts: [ContentPart] = []
            for i in indices {
                do {
                    let image = try PartFidelity.photo(folder: folder, context: current, index: i, view: view, printed: printed)
                    parts.append(.text("Foto #\(i), \(view.rawValue):"))
                    parts.append(.image(try Self.jpeg(image), mediaType: "image/jpeg"))
                } catch {
                    parts.append(.text("Foto #\(i): \(error.localizedDescription)"))
                }
            }
            if view == .compare {
                parts.append(.text("Verde = contorno real de la pieza; magenta = silueta de la pieza que se imprime. Relleno magenta: sobra malla; cian: falta."))
            }
            return parts

        case "compare_with_photos":
            guard let check = try PartFidelity.check(folder: folder, context: current) else {
                return [.text("No se puede comparar: faltan las poses de las cámaras o ninguna foto tiene máscara de la pieza sola (clean_remnants las genera).")]
            }
            func median(_ v: [Double]) -> Double { let s = v.sorted(); return s.isEmpty ? 0 : s[s.count / 2] }
            let px = median(check.photos.map(\.millimetersPerPixel))
            let exMean = median(check.photos.map(\.excessMeanMillimeters)), miMean = median(check.photos.map(\.missingMeanMillimeters))
            let ex95 = median(check.photos.map(\.excessMillimeters)), mi95 = median(check.photos.map(\.missingMillimeters))
            var text = String(format: "Comparado con %d fotos con máscara de la pieza (1 píxel ≈ %.2f mm: por debajo es ruido de las máscaras). Solape medio (IoU) %.3f (1 = idéntica silueta).\n",
                              check.masksUsed, px, check.meanIoU)
            text += String(format: "En la foto típica: sobra %.2f mm de media a lo largo del contorno (hasta %.2f) y falta %.2f mm (hasta %.2f).\n",
                           exMean, ex95, miMean, mi95)
            // Una foto mucho peor que las demás suele ser una máscara mala (se comió un cable, la mano, la sombra).
            let worst = check.photos.prefix(8)
            text += "Fotos peores (míralas con get_part_photos compare):\n" + worst.map { p in
                let odd = p.missingMillimeters > max(3, 4 * mi95) || p.excessMillimeters > max(3, 4 * ex95)
                return String(format: "#%d IoU %.3f · sobra %.2f mm (hasta %.2f) · falta %.2f mm (hasta %.2f)", p.index, p.iou,
                              p.excessMeanMillimeters, p.excessMillimeters, p.missingMeanMillimeters, p.missingMillimeters)
                    + (p.missingNear.map { String(format: " · falta sobre todo cerca de (%.1f, %.1f, %.1f)", $0.x, $0.y, $0.z) } ?? "")
                    + (odd ? " · ¿MÁSCARA MALA? mucho peor que las demás: compruébalo antes de tocar la malla" : "")
            }.joined(separator: "\n")
            text += check.zones.isEmpty ? "\nNinguna zona de la malla se sale de forma repetida de la silueta real."
                : "\nZonas que se salen de la silueta real (sobra material):\n" + check.zones.map(\.text).joined(separator: "\n")
                    + "\n(Si es un resto de mesa u hoja: clean_remnants. Si es superficie inflada: apply_print_fix surface. Si es un bulto: edit_mesh smooth o flatten.)"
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
                return [.text("Este escaneo no tiene fotos con profundidad (TrueDepth o LiDAR): usa compare_with_photos.")]
            }
            guard let check = try DepthFidelity.check(folder: folder, context: current) else {
                return [.text("Hay profundidad, pero muy pocas medidas caen sobre la pieza (fotos sin alinear o demasiado lejos): usa compare_with_photos.")]
            }
            var parts: [ContentPart] = [.text(DepthFidelity.report(check, manifest: manifest))]
            if let view = args["view"]?.string.flatMap(ViewRenderer.View.init) {
                let (_, mesh) = try AssistantEditLog.snapshot(folder: folder)
                var scene = ViewRenderer.Scene(mesh: mesh)
                // El mapa satura en ±1: aquí gris hasta 1 mm (ruido del sensor) y color pleno a 3 mm.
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
            lines.append("\(a.vertexCount) vértices (\(a.weldedVertexCount) soldados), \(a.triangleCount) triángulos, \(a.degenerateTriangles) degenerados.")
            lines.append("Aristas de borde: \(a.boundaryEdges) · no-manifold: \(a.nonManifoldEdges) · " + (a.isWatertight ? "CERRADA (estanca)" : a.boundaryEdges == 0 ? "CERRADA (se toca a sí misma en \(a.nonManifoldEdges) aristas: paredes más juntas de lo que se puede imprimir)" : "ABIERTA"))
            if a.isWatertight, a.components.count == 1 {
                // χ = V − A + C; cerrada: A = 3C/2. Género = agujeros pasantes.
                let chi = a.weldedVertexCount - a.triangleCount * 3 / 2 + a.triangleCount
                lines.append("Agujeros pasantes (género): \(max(0, (2 - chi) / 2))")
            }
            lines.append(String(format: "Área %.0f mm²", a.surfaceArea) + (a.volume.map { String(format: " · volumen %.2f cm³", $0 / 1000) } ?? ""))
            let size = a.boundsMax.simd - a.boundsMin.simd
            lines.append(String(format: "Caja: %.2f × %.2f × %.2f mm", size.x, size.y, size.z))
            if !a.holes.isEmpty {
                lines.append("Huecos:\n" + a.holes.prefix(12).map {
                    String(format: "%@ perímetro %.1f mm, área %.1f mm², en (%.1f, %.1f, %.1f)", $0.id, $0.perimeter, $0.area, $0.centroid.x, $0.centroid.y, $0.centroid.z)
                }.joined(separator: "\n"))
            }
            if a.components.count > 1 {
                lines.append("Componentes:\n" + a.components.prefix(10).map { c in
                    let s = c.boundsMax.simd - c.boundsMin.simd, m = (c.boundsMax.simd + c.boundsMin.simd) / 2
                    return String(format: "%@ %d triángulos, %.1f × %.1f × %.1f mm en (%.1f, %.1f, %.1f)%@", c.id, c.triangleCount,
                                  s.x, s.y, s.z, m.x, m.y, m.z, c.isMain ? " (principal)" : c.isFloater ? " (suelta)" : "")
                }.joined(separator: "\n"))
            }
            if check.thinRegions.isEmpty {
                lines.append(String(format: "Sin paredes por debajo de %.1f mm.", minWall))
            } else {
                lines.append(String(format: "Paredes más finas que %.1f mm:\n", minWall) + check.thinRegions.prefix(10).map {
                    String(format: "%@ mínimo %.2f mm, mediana %.2f mm, %.0f mm², lo más fino en (%.1f, %.1f, %.1f)", $0.id, $0.minThickness,
                           $0.medianThickness, $0.area, $0.thinnestPoint.x, $0.thinnestPoint.y, $0.thinnestPoint.z)
                }.joined(separator: "\n"))
            }
            if !check.issues.isEmpty { lines.append("Para imprimir: " + check.issues.map(\.message).joined(separator: " · ")) }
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
        if print, mode == .texture || mode == .coverage {
            note = " (\(mode.rawValue) solo existe en la reconstrucción: se muestra la forma)"
            mode = .shaded
        }
        if !print, [.deviation, .thickness, .fidelity].contains(mode) {
            note = " (\(mode.rawValue) solo existe en la pieza que se imprime: se muestra la forma)"
            mode = .shaded
        }
        var scene: ViewRenderer.Scene
        if print {
            let (_, mesh) = try AssistantEditLog.snapshot(folder: folder)
            scene = ViewRenderer.Scene(mesh: mesh)
            switch mode {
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
                    note += " (sin máscaras de la pieza no hay mapa de fidelidad)"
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
            label = String(format: "azimut %.0f°, elevación %.0f°", az * 180 / .pi, el * 180 / .pi)
        } else {
            view = args["direction"]?.string.flatMap(ViewRenderer.View.init) ?? .iso
            label = view.displayName
        }
        let image = try ViewRenderer.render(scene, view: view, mode: mode, focus: focus)
        return [.text("\(print ? "Pieza que se imprime" : "Reconstrucción"), vista \(label), modo \(mode.rawValue)\(note)."
                      + (scene.markers.isEmpty ? "" : " Marcas: " + scene.markers.map(\.label).joined(separator: ", "))),
                .image(try Self.png(image), mediaType: "image/png")]
    }

    private func requestPhotos(_ args: JSONValue) throws -> String {
        let regions = context.report.coverage?.regions ?? []
        let ids = (args["zones"]?.array ?? []).compactMap(\.string).map { $0.uppercased() }
        guard ids.allSatisfy({ id in regions.contains { $0.id == id } }) else {
            throw ToolError.badArguments("zones: no existen \(ids.filter { id in !regions.contains { $0.id == id } }) (get_diagnostics: \(regions.map(\.id).joined(separator: ", ")))")
        }
        let zones = ids.compactMap { id in regions.first { $0.id == id } }.map(PhotoRequests.spot)
        var views = PhotoRequests.views(for: zones), marks: [Int: SIMD3<Double>] = [:]
        for (v, z) in zip(views, zones) { marks[v.id] = z.center }
        for v in args["views"]?.array ?? [] {
            guard let title = v["title"]?.string, !title.isEmpty, let az = v["azimuth_deg"]?.double, let el = v["elevation_deg"]?.double, az.isFinite, el.isFinite else {
                throw ToolError.badArguments("views: cada una con title, azimuth_deg y elevation_deg")
            }
            let id = views.count + 1
            views.append(.init(id: id, title: title, how: PhotoRequests.howTo(v["how"]?.string, elevation: el), azimuthDegrees: az, elevationDegrees: max(-90, min(90, el))))
            if let at = v["at"]?.array?.compactMap(\.double), at.count == 3 { marks[id] = SIMD3(at[0], at[1], at[2]) }
        }
        guard !views.isEmpty else { throw ToolError.badArguments("di qué falta por ver: zones o views") }
        guard views.count <= PhotoRequest.maximumViews else { throw ToolError.badArguments("como mucho \(PhotoRequest.maximumViews) vistas: elige las que más importan") }
        let r = try PhotoRequests.create(context: context, views: views, marks: marks, author: author, reason: args["reason"]?.string ?? "")
        tell("Pide \(views.count) \(views.count == 1 ? "vista" : "vistas") más: \(views.map(\.title).joined(separator: ", "))")
        return "Pedidas al usuario \(r.views.count) vistas (\(r.shotsWanted) fotos): \(views.map(\.title).joined(separator: ", ")). "
            + (MCPServer.reconStudioRunning ? "Le saldrán en el iPhone con scanIT abierto. Díselo, y espera con processing_status (wait_minutes: 20)."
                : "ReconStudio está cerrado: pídele que lo abra, y scanIT en el iPhone.")
    }

    private func addKnownDimension(_ args: JSONValue, folder: SessionFolder) throws -> [ContentPart] {
        guard let name = args["name"]?.string, !name.isEmpty,
              let kind = args["kind"]?.string.flatMap(KnownDimension.Kind.init(rawValue:)),
              let nominal = args["nominal_mm"]?.double, nominal > 0 else {
            throw ToolError.badArguments("name, kind y nominal_mm (> 0)")
        }
        let tolerance = max(0.01, args["tolerance_mm"]?.double ?? 0.2)
        let ids = (args["feature_ids"]?.array ?? []).compactMap(\.string).map { $0.uppercased() }
        let axis = args["axis"]?.string.flatMap { ["x", "y", "z"].contains($0) ? $0 : nil }
        let f = context.report.features
        let known = Set(f.planes.map(\.id) + f.cylinders.map(\.id))
        guard ids.allSatisfy(known.contains) else {
            throw ToolError.badArguments("rasgos desconocidos \(ids.filter { !known.contains($0) }): usa los IDs de get_diagnostics")
        }
        switch kind {
        case .overall: guard axis != nil else { throw ToolError.badArguments("overall necesita axis x, y o z") }
        case .diameter: guard ids.count == 1, ids[0].hasPrefix("C") else { throw ToolError.badArguments("diameter necesita un cilindro C*") }
        case .distance, .thickness: guard ids.count == 2 else { throw ToolError.badArguments("\(kind.rawValue) necesita dos rasgos") }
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
        // Un rasgo que mide muy distinto no es esa cota (y con «ajustar a mis cotas» reescalaría toda la pieza).
        if let measured = result?.measuredMillimeters, abs(measured - nominal) > 0.15 * nominal {
            try folder.updateManifest { $0.knownDimensions = manifest.knownDimensions }
            throw ToolError.badArguments(String(format: "%@ mide %.2f mm, lejos de %.2f: no parece ese rasgo (no se guardó). Revisa los IDs con get_diagnostics o view_part features.",
                                                ids.isEmpty ? "la pieza" : ids.joined(separator: "–"), measured, nominal))
        }
        let (after, _) = try AssistantEditLog.snapshot(folder: folder)
        var edit = AssistantEdit(id: "E\(AssistantEditLog.load(folder).count + 1)", date: Date(), tool: "add_known_dimension",
                                 title: String(format: "Cota %@ «%@» %.2f mm", id, name, nominal), reason: args["reason"]?.string ?? "",
                                 previousPrep: nil, previousCropEnabled: nil, previousSilhouette: nil, touchedSilhouette: false,
                                 before: before, after: after, undone: false)
        edit.previousDimensions = manifest.knownDimensions
        try AssistantEditLog.append(signed(edit), folder: folder)
        let measured = result?.measuredMillimeters.map { String(format: "La reconstrucción mide %.3f mm (desvío %+.3f mm, %@).", $0, $0 - nominal,
                                                               result?.status.rawValue ?? "") } ?? "Aún no se puede medir: \(result?.note ?? "sin referencias")."
        let fitting = (manifest.printPrep ?? PrintPrep()).fitToDimensions
        return [.text("Aplicado \(edit.id): cota \(id) «\(name)» \(kind.rawValue) = \(nominal) ± \(tolerance) mm. \(measured)"
                      + (fitting ? " La preparación ya ajusta la pieza a las cotas: el STL cambia; compruébalo con inspect_print_mesh."
                         : " Para que la pieza se ajuste a ella: apply_print_fix fit_to_dimensions true.")
                      + " Se deshace con undo_edit \(edit.id).")]
    }

    static func jpeg(_ image: CGImage, quality: Double = 0.88) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { throw ToolError.badArguments("jpeg") }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw ToolError.badArguments("jpeg") }
        return data as Data
    }
}
