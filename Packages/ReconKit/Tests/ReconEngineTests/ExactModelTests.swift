import CoreGraphics
import Foundation
import ImageIO
import ScanCore
import simd
import Testing
import UniformTypeIdentifiers
@testable import ReconEngine

@Suite("Modelo exacto ajustado a las fotos")
struct ExactModelTests {
    static let truth: [String: Double] = ["largo": 60, "ancho": 34, "alto": 18, "torre": 9]
    static func model(_ v: [String: Double], yaw: Double = 20, extra: String = "") throws -> ShapeModel {
        try ShapeModel.parse(Data("""
        {"frame":{"origin":[2,-1,0],"yaw":\(yaw)},
         "params":{"largo":{"value":\(v["largo"]!),"sigma":4,"note":"largo de la base"},"ancho":{"value":\(v["ancho"]!),"sigma":4},"alto":{"value":\(v["alto"]!),"sigma":3},"torre":{"value":\(v["torre"]!),"sigma":2},
                   "fijo":{"value":3,"fit":false}},
         "parts":[{"id":"base","shape":"prism","plane":"xy","range":[0,"alto"],"profile":{"rect":[0,0,"largo","ancho"],"round":"fijo"}},
                  {"id":"torre","shape":"cylinder","from":["largo/2-14",0,0],"to":["largo/2-14",0,40],"r":"torre"}\(extra)]}
        """.utf8))
    }

    /// Cámaras alrededor de la pieza, a unos 20 cm.
    static func cameras(_ n: Int = 24) -> [PartCamera] {
        (0..<n).map { k in
            let a = Double(k) / Double(n) * 2 * .pi, e = [0.25, 0.7, 1.1][k % 3]
            let center = SIMD3(cos(a) * cos(e), sin(a) * cos(e), sin(e)) * 200 + SIMD3(0, 0, 15)
            let z = simd_normalize(center - SIMD3(0, 0, 15)), x = simd_normalize(simd_cross([0, 0, 1], z)), y = simd_cross(z, x)
            return PartCamera(shotIndex: k + 1, center: center, rotation: simd_double3x3(columns: (x, y, z)), fx: 2400, fy: 2400, cx: 1512, cy: 2016,
                              width: 3024, height: 4032, convention: .openGL)
        }
    }

    /// Contorno exacto de una pieza en una cámara: en cada dirección desde el centro, el último píxel que la toca.
    static func contour(_ solid: ShapeSolid, _ camera: PartCamera, noise: Double = 0, count: Int = 160) throws -> PhotoContour {
        let c = try #require(camera.pixel(solid.center))
        var g = SystemRandomNumberGenerator()
        let points = (0..<count).map { i -> PhotoContour.Point in
            let t = Double(i) / Double(count) * 2 * .pi, d = SIMD2(cos(t), sin(t))
            // De fuera hacia dentro: el primer píxel que la toca es el contorno de verdad.
            var r = 1400.0
            while r > 0, PhotoFit.closest(solid, PhotoFit.ray(camera, c + d * r)).value > 0 { r -= 12 }
            var lo = max(0, r), hi = r + 12
            for _ in 0..<14 {
                let m = (lo + hi) / 2
                if PhotoFit.closest(solid, PhotoFit.ray(camera, c + d * m)).value > 0 { hi = m } else { lo = m }
            }
            return .init(pixel: c + d * ((lo + hi) / 2 + .random(in: -noise...noise, using: &g) + 1e-12), normal: d, weight: 1)
        }
        return PhotoContour(index: camera.shotIndex, points: points, maskShift: 0, sharpFraction: 1)
    }

    @Test("Recupera las medidas con las cámaras movidas, la óptica descentrada y máscaras malas")
    func fitRecoversMeasures() throws {
        let real = try ShapeSolid(Self.model(Self.truth)), clean = Self.cameras()
        var contours = try clean.map { try Self.contour(real, $0, noise: 0.8) }
        // Dos fotos con un trozo de máscara que no es la pieza.
        for k in [3, 11] { for i in 0..<30 { contours[k].points[i].pixel += contours[k].points[i].normal * 150 } }
        // Las cámaras que da la reconstrucción: cada una a ~1 mm y ~0,3° de su sitio, y el centro óptico sin corregir.
        var g = SystemRandomNumberGenerator()
        let given = clean.map { c -> PartCamera in
            var c = c
            func r(_ s: Double) -> SIMD3<Double> { SIMD3(.random(in: -s...s, using: &g), .random(in: -s...s, using: &g), .random(in: -s...s, using: &g)) }
            let w = r(0.006)
            c.rotation = simd_double3x3(simd_quatd(angle: simd_length(w), axis: simd_normalize(w))) * c.rotation
            c.center += r(1.2)
            c.cx -= 24; c.cy += 10
            return c
        }
        let start = try Self.model(["largo": 57, "ancho": 36.5, "alto": 16.5, "torre": 10.2], yaw: 18)
        var slots = start
        let pose = try ModelWorkshop.PoseSlots(&slots), names = start.fittable
        #expect(names == ["alto", "ancho", "largo", "torre"])
        let keys = names + pose.keys, all = slots.values, frozen = slots
        let parameters = names.map { slots.params[$0]! } + pose.parameters
        let r = try PhotoFit.solve(contours: contours, cameras: given, initial: parameters.map(\.value), spreads: parameters.map(\.spread),
                                   placement: Set(names.count..<keys.count)) { v in
            var values = all
            for (n, x) in zip(keys, v) { values[n] = x }
            return try ModelSurface(frozen, names: keys, values: values)
        }
        for (n, v) in zip(names, r.values) { #expect(abs(v - Self.truth[n]!) < 0.25, "\(n): \(v) en vez de \(Self.truth[n]!)") }
        #expect(r.after.median < 0.12 && r.after.median < r.before.median / 3, "\(r.before.median) → \(r.after.median)")
        #expect(r.sigmas.prefix(names.count).allSatisfy { $0 > 0 && $0 < 1 })
        let lens = try #require(r.moves.values.first).lens
        #expect(abs(lens.x - 24) < 10, "centro óptico: \(lens.x)")
    }

    @Test("La pieza se apoya en la hoja, y repetir el ajuste no mueve las medidas")
    func restsOnTheSheetAndStaysPut() throws {
        // La base real está en la hoja; junto a ella la sombra se come el contorno.
        func model(_ suelo: Double, _ v: [String: Double]) throws -> ShapeModel {
            var m = try Self.model(v)
            m.params["suelo"] = .init(suelo, sigma: 3)
            m.parts[0].range = ["suelo", "alto"].map { ShapeNumber.expression($0) }
            m.parts[1].from = [.expression("largo/2-14"), 0, .expression("suelo+2")]
            return m
        }
        let real = try ShapeSolid(model(0, Self.truth)), clean = Self.cameras()
        let contours = try clean.map { c -> PhotoContour in
            var k = try Self.contour(real, c, noise: 0.5)
            for i in k.points.indices {
                let ray = PhotoFit.ray(c, k.points[i].pixel), hit = PhotoFit.closest(real, ray)
                if (ray.origin + ray.direction * hit.t).z < 2 { k.points[i].pixel += k.points[i].normal * 12 }
            }
            return k
        }
        let codes: [SIMD2<Double>] = [[-70, -60], [50, -60], [-70, 45], [50, 45]], square: [SIMD2<Double>] = [[0, 0], [16, 0], [16, 16], [0, 16]]
        let corners = codes.flatMap { c in square.map { c + $0 } }
        let sheet = PhotoFit.Sheet(rotation: simd_quatd(ix: 0, iy: 0, iz: 0, r: 1), translation: .zero, views: clean.map { c in
            var seen: [(sheet: SIMD2<Double>, pixel: SIMD2<Double>)] = []
            for q in corners { if let x = c.pixel(SIMD3(q.x, q.y, 0)) { seen.append((q, x)) } }
            return PhotoFit.SheetView(index: c.shotIndex, corners: seen)
        })
        var slots = try model(3, ["largo": 58, "ancho": 35.5, "alto": 17, "torre": 9.8])
        let pose = try ModelWorkshop.PoseSlots(&slots), names = slots.params.filter { $0.value.fit != false }.keys.sorted().filter { !$0.hasPrefix("_") }
        let keys = names + pose.keys, all = slots.values, frozen = slots
        let parameters = names.map { slots.params[$0]! } + pose.parameters
        func fit(_ v: [Double], _ moves: [Int: PhotoFit.Move], _ sheetMove: PhotoFit.Move?) throws -> PhotoFit.Result {
            try PhotoFit.solve(contours: contours, cameras: clean, sheet: sheet, initial: v, spreads: parameters.map(\.spread),
                               placement: Set(names.count..<keys.count), moves: moves, sheetMove: sheetMove) { v in
                var values = all
                for (n, x) in zip(keys, v) { values[n] = x }
                return try ModelSurface(frozen, names: keys, values: values)
            }
        }
        let first = try fit(parameters.map(\.value), [:], nil)
        let floor = try #require(names.firstIndex(of: "suelo"))
// Todo a la vez puede quedar un poco más arriba o más abajo: lo que cuenta es la pieza respecto a la hoja.
        let height = try #require(first.sheetHeight), base = first.values[floor] + first.values[names.count + 2] - height
        let top = first.values[try #require(names.firstIndex(of: "alto"))] + first.values[names.count + 2] - height
        #expect(abs(base) < 0.2 && abs(top - 18) < 0.25, "base a \(base) de la hoja, alto \(top)")
        for (n, v) in zip(names, first.values) where n != "suelo" && n != "alto" { #expect(abs(v - Self.truth[n]!) < 0.25, "\(n): \(v)") }
        var last = first
        for _ in 0..<3 { last = try fit(last.values, last.moves, last.sheetMove) }
        for (i, n) in names.enumerated() { #expect(abs(last.values[i] - first.values[i]) < 0.08, "\(n): \(first.values[i]) → \(last.values[i])") }
    }

    @Test("La malla para imprimir sale limpia, y se dice qué partes han quedado sueltas")
    func cleanMeshAndSeparateParts() throws {
        // Rejilla con paredes de 0,1 mm: más finas que una celda.
        let grille = try ShapeModel.parse(Data(#"""
        {"parts":[{"id":"placa","shape":"box","center":[0,0,2],"size":[24,24,4]},
                  {"id":"rejilla","op":"cut","shape":"cylinder","from":[0,0,1],"to":[0,0,9],"r":0.95,
                   "repeat":{"count":[9,9],"step":[[2,0,0],[0.9,1.8,0]],"max_radius":9}}]}
        """#.utf8))
        let mesh = try grille.printMesh(), a = MeshAnalyzer.analyze(mesh)
        #expect(a.boundaryEdges == 0 && a.components.count == 1, "\(a.boundaryEdges) · \(a.components.map(\.triangleCount))")
        #expect(mesh.selfTouchingEdges().count <= 2)
        #expect(try ModelWorkshop.health(mesh, grille) == "Malla cerrada, de una pieza.")
        // Dos partes que no llegan a tocarse: se dice cuál y no se borra.
        let apart = try ShapeModel.parse(Data(#"{"parts":[{"id":"cuerpo","shape":"box","center":[0,0,10],"size":[20,20,20]},{"id":"tapa","shape":"cylinder","from":[0,0,20.6],"to":[0,0,24],"r":6}]}"#.utf8))
        let text = try ModelWorkshop.health(apart.printMesh(), apart)
        #expect(text.contains("SEPARADAS") && text.contains("«tapa»"), "\(text)")
    }

    @Test("Las comprobaciones miran el borrador antes de aplicarlo, y un retoque que no hace nada no se guarda")
    func checkTheDraft() async throws {
        let folder = try Self.session()
        defer { try? FileManager.default.removeItem(at: folder.root) }
        try ModelWorkshop.setDraft(try ShapeModel.parse(Data(#"{"parts":[{"id":"c","shape":"cylinder","from":[0,0,0],"to":[0,0,24],"r":6}]}"#.utf8)), folder: folder)
        let box = AssistantToolbox(context: try Diagnostics.run(folder: folder, renderImages: false), photosAllowed: true)
        func call(_ name: String, _ json: String) async -> String {
            let out = await box.execute(ToolCall(id: "1", name: name, argumentsJSON: Data(json.utf8)))
            return out.parts.compactMap { if case .text(let t) = $0 { t } else { nil } }.joined(separator: "\n")
        }
        let draft = await call("inspect_topology", #"{"mesh":"draft","view":"none"}"#), printed = await call("inspect_topology", #"{"view":"none"}"#)
        #expect(draft.contains("BORRADOR") && draft.contains("Caja: 12.0") && draft.contains("CERRADA (estanca)"), "\(draft)")
        #expect(!printed.contains("BORRADOR") && !printed.contains("Caja: 12.0"))
        #expect(try folder.readManifest().printPrep?.exactModel == nil) // mirar no aplica nada

        _ = await call("apply_model", #"{"title":"Cilindro","reason":"r"}"#)
        let edits = AssistantEditLog.load(folder).count
        let nothing = await call("edit_mesh", #"{"operation":"fill_holes","center":[0,0,12],"size":5,"title":"t","reason":"r"}"#)
        #expect(nothing.contains("No ha cambiado nada"), "\(nothing)")
        #expect(AssistantEditLog.load(folder).count == edits)
        #expect(try folder.readManifest().printPrep?.exactModel == "M1")
    }

    @Test("Cada borrador y cada cambio queda como un momento que se puede ver, en orden y sin lo deshecho")
    func evolution() async throws {
        let folder = try Self.session()
        defer { try? FileManager.default.removeItem(at: folder.root) }
        let box = AssistantToolbox(context: try Diagnostics.run(folder: folder, renderImages: false), photosAllowed: true)
        box.author = "Claude"
        func call(_ name: String, _ json: String) async { _ = await box.execute(ToolCall(id: "1", name: name, argumentsJSON: Data(json.utf8))) }
        func steps() -> [EvolutionStep] { Evolution.steps(folder, edits: AssistantEditLog.load(folder)) }
        #expect(steps().isEmpty)
        await call("build_model", #"{"view":"none","model":{"params":{"d":{"value":12,"note":"diámetro"}},"parts":[{"id":"cuerpo","shape":"cylinder","from":[0,0,0],"to":[0,0,24],"r":"d/2"}]}}"#)
        await call("edit_model", #"{"view":"none","set_parts":[{"id":"tapa_superior","shape":"cylinder","from":[0,0,23],"to":[0,0,30],"r":4}]}"#)
        await call("edit_model", #"{"view":"none","set_params":{"d":14}}"#)
        await call("apply_model", #"{"title":"Bote exacto","reason":"r"}"#)
        await call("edit_model", #"{"view":"none","remove_parts":["tapa_superior"]}"#)
        await call("apply_model", #"{"title":"Sin tapa","reason":"r"}"#)
        #expect(steps().map(\.id) == ["E0", "D1", "D2", "D3", "E1", "D4", "E2"])
        #expect(steps().map(\.title) == ["Escaneo original", "Primer modelo (1 parte)", "Añade tapa superior", "Cambia diámetro", "Bote exacto", "Quita tapa superior", "Sin tapa"])
        #expect(steps()[2].author == "Claude" && steps()[2].isDraft && steps()[2].sizeMillimeters.map { abs($0[2] - 30) < 0.05 } == true)

        // De un momento a otro: la tapa es nueva, y el resto sigue igual.
        let d = try #require(Evolution.difference(folder, from: "D1", to: "D2"))
        #expect(d.distances.count == d.mesh.triangleCount && d.changedFraction > 0.1 && d.changedFraction < 0.35 && abs(d.largest - 6) < 0.3)
        #expect(d.distances.allSatisfy { $0 > -0.15 }) // nada quitado
        let back = try #require(Evolution.difference(folder, from: "D3", to: "D2"))
        #expect(back.distances.contains { abs($0 + 1) < 0.1 } && !back.distances.contains { $0 > 0.15 }) // 1 mm menos de radio
        #expect(try #require(Evolution.difference(folder, from: "D2", to: "D2")).changedFraction == 0)

        // Lo deshecho deja de ser parte del camino, y el siguiente cambio sale de donde se volvió.
        await call("undo_edit", #"{"id":"last"}"#)
        #expect(steps().map(\.id) == ["E0", "D1", "D2", "D3", "E1", "D4"])
    }

    @Test("Un modelo exacto se pinta con los colores del escaneo, sin huecos ni triángulos que crucen de un recorte a otro")
    func paintsTheExactMesh() throws {
        // Escaneo: un plano de 20 × 20 mm en dos recortes de la textura (x < 10 y x > 10), algo ondulado.
        var scan = TriangleMesh(positions: [], indices: []), uvs: [SIMD2<Float>] = []
        func image(_ x: Double, _ y: Double, _ right: Bool) -> SIMD2<Float> { SIMD2(Float((right ? 0.6 : 0) + (x - (right ? 10 : 0)) / 10 * 0.4), Float(y / 20)) }
        for i in 0..<20 { for j in 0..<20 {
            let right = i >= 10, base = UInt32(scan.positions.count)
            for (x, y) in [(i, j), (i + 1, j), (i + 1, j + 1), (i, j + 1)] {
                scan.positions.append([Float(x), Float(y), 0.2 * Float(sin(Double(x + y)))])
                uvs.append(image(Double(x), Double(y), right))
            }
            scan.indices += [0, 1, 2, 0, 2, 3].map { base + $0 }
        } }
        let obj = OBJModel(mesh: scan, uvs: uvs, cornerUVIndices: scan.indices, triangleMaterials: Array(repeating: 0, count: scan.triangleCount), materials: [])
        // Modelo: dos triángulos enormes, y otro lejos que no sale en ninguna foto.
        let exact: [SIMD3<Double>] = [[0, 0, 0.1], [20, 0, 0.1], [20, 20, 0.1], [0, 20, 0.1], [50, 0, 0], [60, 0, 0], [50, 10, 0]]
        let frame = PartFrame(rotation: simd_quatd(ix: 0, iy: 0, iz: 0, r: 1), scale: 1, translation: .zero, factor: 1, source: .markers, alignedToSheet: true)
        let painted = try #require(ViewerLayers.painted(exact, [0, 1, 2, 0, 2, 3, 4, 5, 6], with: obj, at: scan.positions.map { SIMD3<Double>($0) }, frame: frame))
        var area = 0.0, wrong = 0.0
        for t in 0..<painted.mesh.triangleCount {
            let (a, b, c) = painted.mesh.triangle(t), size = Double(simd_length(simd_cross(b - a, c - a))) / 2
            area += size
            #expect(max(a.x, b.x, c.x) <= 20)
            let u = (0..<3).map { painted.uvs[Int(painted.cornerUVIndices[3 * t + $0])] }
            #expect(max(simd_distance(u[0], u[1]), simd_distance(u[1], u[2]), simd_distance(u[2], u[0])) < 0.1) // ninguno cruza la imagen
            let m = (a + b + c) / 3, expected = image(Double(m.x), Double(m.y), m.x > 10)
            if simd_distance((u[0] + u[1] + u[2]) / 3, expected) > 0.01 { wrong += size }
        }
        #expect(abs(area - 400) < 0.5) // la cara entera, sin huecos
        #expect(wrong < 4, "\(wrong) mm² con otro color") // solo pegado a la costura
    }

    @Test("Dice dónde falta algo que se ve en las fotos y el modelo no tiene")
    func missingPartIsReported() throws {
        let real = try ShapeSolid(Self.model(Self.truth, extra: #",{"id":"asa","shape":"box","center":[-34,0,9],"size":[12,8,8]}"#)), cameras = Self.cameras()
        let contours = try cameras.map { try Self.contour(real, $0) }
        let r = try PhotoFit.solve(contours: contours, cameras: cameras) { _ in RigidSurface(try ShapeSolid(Self.model(Self.truth))) }
        let zone = try #require(r.zones.first)
        #expect(zone.error > 2 && zone.photos.count >= 8, "\(zone.text)")
        #expect(simd_distance(zone.center, real.world([-36, 0, 9])) < 9, "\(zone.center) frente a \(real.world([-36, 0, 9]))")
        // Con el modelo completo, ninguna.
        let whole = try PhotoFit.solve(contours: contours, cameras: cameras) { _ in RigidSurface(real) }
        #expect(whole.zones.isEmpty && whole.after.median < 0.05)
    }

    @Test("El borde se encuentra a fracción de píxel en la foto, y no se inventa donde no lo hay")
    func subpixelEdge() {
        // Pieza oscura a la izquierda, borde en x = 60,3, emborronado y con ruido.
        var g = SystemRandomNumberGenerator()
        var values = [UInt8](repeating: 0, count: 120 * 80)
        for y in 0..<80 { for x in 0..<120 {
            let t = (Double(x) + 0.5 - 60.3) / 3
            values[y * 120 + x] = UInt8(max(0, min(255, 30 + 180 / (1 + exp(-t * 1.7)) + Double.random(in: -6...6, using: &g))))
        } }
        let photo = GrayPhoto(width: 120, height: 80, values: values)
        for start in [56.0, 60, 65] {
            let d = photo.edge(at: SIMD2(start, 40), normal: SIMD2(1, 0))
            #expect(d.map { abs(start + $0 - 60.3) < 0.4 } == true, "desde \(start): \(d ?? .nan)")
        }
        let flat = GrayPhoto(width: 120, height: 80, values: (0..<(120 * 80)).map { _ in UInt8.random(in: 95...105, using: &g) })
        #expect(flat.edge(at: SIMD2(60, 40), normal: SIMD2(1, 0)) == nil)
    }

    @Test("Un corte da el polígono y el círculo en mm, y los puntos se sitúan entre fotos")
    func sectionsAndPoints() throws {
        let m = try Self.model(Self.truth), mesh = try m.printMesh(finest: 0.6), place = try ShapePlacement(m.frame, values: m.values)
        let low = try PhotoTools.section(mesh, place: place, plane: .xy, at: 9), high = try PhotoTools.section(mesh, place: place, plane: .xy, at: 30)
        #expect(low.count == 1 && low[0].closed && abs(low[0].area - (60 * 34 - (4 - .pi) * 9)) < 8)
        let lo = low[0].points.reduce(SIMD2(repeating: 99.0), simd_min), hi = low[0].points.reduce(SIMD2(repeating: -99.0), simd_max)
        #expect(simd_distance(hi - lo, [60, 34]) < 0.1 && low[0].circle == nil)
        let circle = try #require(high.first?.circle)
        #expect(high.count == 1 && abs(circle.radius - 9) < 0.05 && simd_distance(circle.center, [16, 0]) < 0.05)
        // Una malla escaneada trae vértices repetidos y triángulos girados: el contorno sale entero igual.
        var messy = TriangleMesh(positions: mesh.indices.map { mesh.positions[Int($0)] }, indices: (0..<UInt32(mesh.indices.count)).map { $0 })
        for t in stride(from: 0, to: messy.indices.count, by: 15) { messy.indices.swapAt(t, t + 1) }
        let again = try PhotoTools.section(messy, place: place, plane: .xy, at: 9)
        #expect(again.count == 1 && again[0].closed && abs(again[0].area - low[0].area) < 0.5)
    }

    // MARK: - En una sesión

    /// Sesión con la malla de una caja y poses, sin fotos.
    static func session() throws -> SessionFolder { try AssistantToolsTests.makeSession() }

    static func size(_ m: TriangleMesh) -> SIMD3<Float> { m.bounds.max - m.bounds.min }

    @Test("Aplicar imprime el modelo exacto, deshacer vuelve al escaneo, y la escala y otra reconstrucción lo llevan consigo")
    func applyUndoScaleAndReprocess() async throws {
        let folder = try Self.session()
        defer { try? FileManager.default.removeItem(at: folder.root) }
        let scan = Self.size(try PrintPart.prepare(folder: folder).part.mesh)
        let model = try ShapeModel.parse(Data(#"{"frame":{"origin":[1,2,0.5]},"params":{"d":{"value":12,"note":"diámetro"}},"parts":[{"id":"c","shape":"cylinder","from":[0,0,0],"to":[0,0,"d*2"],"r":"d/2"}]}"#.utf8))
        try ModelWorkshop.setDraft(model, folder: folder)
        #expect(try Self.size(PrintPart.prepare(folder: folder).part.mesh) == scan) // el borrador no se imprime

        let box = AssistantToolbox(context: try Diagnostics.run(folder: folder, renderImages: false), photosAllowed: true)
        func call(_ name: String, _ json: String) async -> String {
            let out = await box.execute(ToolCall(id: "1", name: name, argumentsJSON: Data(json.utf8)))
            return out.parts.compactMap { if case .text(let t) = $0 { t } else { nil } }.joined(separator: "\n")
        }
        let applied = await call("apply_model", #"{"title":"Cilindro exacto","reason":"prueba"}"#)
        #expect(applied.contains("Aplicado E1") && applied.contains("SIN ajustar"), "\(applied)")
        var printed = try PrintPart.prepare(folder: folder)
        #expect(printed.report.exactModel == "M1" && simd_distance(Self.size(printed.part.mesh), [12, 12, 24]) < 0.05)
        #expect(abs(printed.part.mesh.bounds.min.z) < 1e-3)
        // Antes y después quedan guardados para la línea de tiempo.
        func history(_ id: String) -> SIMD3<Float>? { ExactModel.load(folder, id: id, in: .history)?.mesh(folder, in: .history).map(Self.size) }
        #expect(history("E0").map { simd_distance($0, scan) < 0.01 } == true)
        #expect(history("E1").map { simd_distance($0, [12, 12, 24]) < 0.05 } == true)

        // El borrador sigue a la pieza, que se apoyó en la cama (0,5 mm más abajo), sin campos raros.
        let moved = try #require(try ModelWorkshop.current(folder: folder)?.model)
        let movedCenter = try ShapeSolid(moved).center
        #expect(moved.base == nil && abs(movedCenter.z - 12) < 0.02)

        // Con otra escala, la pieza y el modelo crecen juntos; deshacer devuelve la de antes.
        let scaled = await call("set_scale", #"{"mode":"reference","real_mm":13.2,"measured_mm":12,"reason":"medido con calibre"}"#)
        #expect(scaled.contains("+10.00 %"), "\(scaled)")
        printed = try PrintPart.prepare(folder: folder)
        #expect(simd_distance(Self.size(printed.part.mesh), [13.2, 13.2, 26.4]) < 0.06)
        let grown = try #require(try ModelWorkshop.current(folder: folder)?.model)
        let grownCenter = try ShapeSolid(grown).center
        #expect(abs((grown.base?.scale ?? 1) - 1.1) < 1e-6 && abs(grownCenter.z - 13.2) < 0.03)
        _ = await call("undo_edit", #"{"id":"last"}"#)
        #expect(try simd_distance(Self.size(PrintPart.prepare(folder: folder).part.mesh), [12, 12, 24]) < 0.05)

        // Se vuelve a reconstruir: otro origen, otro giro y otro tamaño en las unidades del modelo. El modelo exacto sigue en su
        // sitio respecto a las cámaras.
        func reach() throws -> Double {
            let p = try PrintPart.prepare(folder: folder), b = p.part.mesh.bounds, c = try #require(try Self.firstCenter(folder))
            return simd_distance(p.part.frame.apply(c), SIMD3<Double>((b.min + b.max) / 2) + SIMD3(0, 0, p.bedShift))
        }
        let distance = try reach()
        let s: Float = 1.25, q = simd_quatf(angle: 0.7, axis: simd_normalize([0.2, 1, 0.1])), t = SIMD3<Float>(0.3, -0.1, 0.2)
        var poses = try ScanJSON.decoder().decode(PoseFile.self, from: Data(contentsOf: folder.posesURL))
        poses.entries = poses.entries.map { e in .init(id: e.id, pose: CameraPose(translation: s * q.act(e.pose.translation) + t, rotation: q * e.pose.quaternion)) }
        try ScanJSON.encoder().encode(poses).write(to: folder.posesURL)
        let d2 = try reach()
        #expect(abs(d2 / distance - Double(s)) < 0.02, "\(d2) / \(distance)") // misma escena, 1,25 veces mayor

        let undone = await call("undo_edit", #"{"id":"E1"}"#)
        #expect(undone.contains("Deshecho"))
        #expect(try simd_distance(Self.size(PrintPart.prepare(folder: folder).part.mesh), scan) < 0.01)
    }

    static func firstCenter(_ folder: SessionFolder) throws -> SIMD3<Double>? {
        try ScanJSON.decoder().decode(PoseFile.self, from: Data(contentsOf: folder.posesURL)).entries.first.map { SIMD3<Double>($0.pose.translation) }
    }

    @Test("Una persona corrige una medida: versión nueva, fija para el próximo ajuste, firmada y con vuelta atrás")
    func correctAMeasureByHand() async throws {
        let folder = try Self.session()
        defer { try? FileManager.default.removeItem(at: folder.root) }
        #expect(throws: ShapeError.self) { try ModelWorkshop.setMeasures(["d": 5], folder: folder) } // aún se imprime el escaneo
        try ModelWorkshop.setDraft(try Self.model(Self.truth), folder: folder)
        let box = AssistantToolbox(context: try Diagnostics.run(folder: folder, renderImages: false), photosAllowed: true)
        _ = await box.execute(ToolCall(id: "1", name: "apply_model", argumentsJSON: Data(#"{"title":"Soporte","reason":"x"}"#.utf8)))
        let fixed = try ModelWorkshop.setMeasures(["alto": 20.5, "no_existe": 3], folder: folder)
        #expect(fixed.id == "M2" && fixed.model?.params["alto"]?.value == 20.5 && fixed.model?.params["alto"]?.fit == false)
        #expect(try ModelWorkshop.current(folder: folder)?.model?.fittable == ["ancho", "largo", "torre"]) // el borrador también la respeta
        let log = AssistantEditLog.load(folder)
        #expect(log.map(\.author) == ["La IA", "Tú"] && log[1].title.contains("18.00 → 20.50"), "\(log.map(\.title))")
        #expect(try AssistantEditLog.undo("last", folder: folder)?.id == "E2")
        #expect(try PrintPart.prepare(folder: folder).report.exactModel == "M1")
    }

    @Test("Cambiar una medida o una parte del borrador sin reescribirlo")
    func editDraft() async throws {
        let folder = try Self.session()
        defer { try? FileManager.default.removeItem(at: folder.root) }
        try ModelWorkshop.setDraft(try Self.model(Self.truth), folder: folder)
        let box = AssistantToolbox(context: try Diagnostics.run(folder: folder, renderImages: false), photosAllowed: true)
        _ = await box.execute(ToolCall(id: "1", name: "edit_model", argumentsJSON: Data(#"{"set_params":{"largo":70,"ch":{"value":2,"note":"nuevo"}},"set_parts":[{"id":"taladro","op":"cut","shape":"cylinder","from":[0,0,-1],"to":[0,0,50],"r":"ch"}],"remove_parts":["torre"],"after":"base","view":"none"}"#.utf8)))
        // Sin fotos no se puede comparar, pero el cambio queda guardado.
        let m = try #require(try ModelWorkshop.current(folder: folder)?.model)
        #expect(m.params["largo"]?.value == 70 && m.params["largo"]?.note == "largo de la base" && m.params["ch"]?.value == 2)
        #expect(m.parts.map(\.id) == ["base", "taladro"])
    }
}

@Suite("Base del recorte")
struct CleanBaseTests {
    /// Una pieza con la base ya limpia que el corte apenas roza: no se baja el milímetro que se baja cuando hay papel.
    @Test func aCleanBaseIsNotLowered() throws {
        func height(bottom: Double) throws -> Float {
            let json = "{\"parts\":[{\"shape\":\"box\",\"center\":[0,0,\((20 + bottom) / 2)],\"size\":[20,20,\(20 - bottom)]}]}"
            let mesh = try ShapeMesher.mesh(ShapeSolid(try ShapeModel.parse(Data(json.utf8))), options: .init(cell: 1))
            let plane = CropVolume.Plane(pass: 0, normal: [0, 0, 1], offset: 0, capsBase: true, baseDrop: 1, millimetersPerUnit: 1)
            let volume = CropVolume(enabled: true, axisPoint: [0, 0, 0], axisDirection: [0, 0, 1], radius: 40, bottom: -10, top: 40, planes: [plane], builtAt: Date())
            let b = MeshCrop.apply(volume, to: mesh).0.bounds
            return b.max.z - b.min.z
        }
        #expect(try abs(height(bottom: -0.05) - 20.05) < 0.02) // acababa 0,05 mm por debajo del corte
        #expect(try abs(height(bottom: -1.2) - 21) < 0.02) // seguía hacia el papel: base 1 mm bajo el corte
    }
}

@Suite("Distancia a una malla")
struct MeshDistanceFieldTests {
    @Test func matchesTheExactShape() throws {
        let m = try ShapeModel.parse(Data(#"{"parts":[{"shape":"box","center":[0,0,10],"size":[40,30,20]},{"op":"cut","shape":"cylinder","from":[0,0,-30],"to":[0,0,50],"r":6}]}"#.utf8))
        let solid = try ShapeSolid(m), field = try #require(MeshDistanceField(try m.printMesh(finest: 0.8)))
        var g = SystemRandomNumberGenerator(), worst = 0.0
        for _ in 0..<4000 {
            let p = SIMD3(Double.random(in: -24...24, using: &g), Double.random(in: -19...19, using: &g), Double.random(in: -4...24, using: &g))
            let d = solid.value(p)
            // Justo encima del agujero la distancia del modelo es solo una cota (la superficie está en su borde).
            let overHole = simd_length(SIMD2(p.x, p.y)) < 6 && (p.z < 0 || p.z > 20)
            if abs(d) < 1.2, !overHole { worst = max(worst, abs(field.value(p) - d)) }
            if abs(d) > 0.4 { #expect((field.value(p) < 0) == (d < 0)) }
        }
        #expect(worst < 0.25, "\(worst)")
    }
}
