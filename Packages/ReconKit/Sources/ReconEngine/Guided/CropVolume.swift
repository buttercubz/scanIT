import Foundation
import ScanCore
import simd

/// Volumen de la pieza en el sistema del modelo, deducido de la captura guiada (centro, radio y altura que midió el
/// iPhone, y la mesa de cada pasada) y de la alineación ARKit ↔ modelo. Todo lo de fuera (mesa, suelo, objetos
/// vecinos, restos sueltos) se recorta antes del STL y del diagnóstico.
public struct CropVolume: Codable, Sendable, Equatable {
    /// Plano de mesa: se conserva `normal · x ≥ offset`.
    public struct Plane: Codable, Sendable, Equatable {
        public var pass: Int
        public var normal: [Double]
        public var offset: Double
        /// El corte en este plano es la base de la pieza: el hueco se cierra con una tapa plana.
        public var capsBase: Bool
        /// Tras tapar, la base baja esto (unidades del modelo, contra la normal) hasta el papel tal como se reconstruyó:
        /// el corte va por encima de la capa de hoja que deja RealityKit y la pieza conserva su altura.
        public var baseDrop: Double?
        /// mm por unidad del modelo (con la hoja medida): para quitar las solapas de hoja pegadas al pie.
        public var millimetersPerUnit: Double?

        public var n: SIMD3<Double> { SIMD3(normal[0], normal[1], normal[2]) }
        public func distance(_ p: SIMD3<Double>) -> Double { simd_dot(n, p) - offset }
    }

    /// El usuario puede desactivarlo (se guarda en `exports/crop.json`).
    public var enabled: Bool
    /// Eje vertical de la pieza (pasada principal) en el modelo.
    public var axisPoint: [Double]
    public var axisDirection: [Double]
    /// Radio del cilindro y extremos a lo largo del eje, en unidades del modelo.
    public var radius: Double
    public var bottom: Double
    public var top: Double
    public var planes: [Plane]
    public var builtAt: Date

    public var axisP: SIMD3<Double> { SIMD3(axisPoint[0], axisPoint[1], axisPoint[2]) }
    public var axisD: SIMD3<Double> { SIMD3(axisDirection[0], axisDirection[1], axisDirection[2]) }

    public static func url(_ folder: SessionFolder) -> URL { folder.exportsDirectory.appending(path: "crop.json") }

    public static func load(_ folder: SessionFolder) -> CropVolume? {
        guard let data = try? Data(contentsOf: url(folder)) else { return nil }
        return try? ScanJSON.decoder().decode(CropVolume.self, from: data)
    }

    public func save(_ folder: SessionFolder) throws {
        try ScanJSON.encoder().encode(self).write(to: Self.url(folder), options: .atomic)
    }

    /// Dentro del cilindro y entre las alturas (los planos de mesa se aplican aparte, con corte exacto).
    public func containsLaterally(_ p: SIMD3<Double>) -> Bool {
        let v = p - axisP
        let h = simd_dot(v, axisD)
        guard h >= bottom, h <= top else { return false }
        return simd_length_squared(v - h * axisD) <= radius * radius
    }

    /// Construye el volumen. `nil` si no hay datos de la captura guiada o de la alineación de su pasada principal.
    ///
    /// - Parameter sheet: escala por la hoja de calibración. Su plano (que se conoce con precisión por los códigos) es
    ///   la superficie en la que se apoya la pieza: se usa para cortar la base de la pasada sin voltear en vez de la
    ///   mesa de ARKit, y sobre todo cuando el iPhone no llegó a medir la mesa (pieza lisa o con poca luz). Sin él, la
    ///   hoja entera acababa dentro del STL.
    /// - Parameter paper: altura del papel reconstruido sobre el plano de los códigos (`SurfaceBias`). RealityKit deja una
    ///   capa de hoja algo por encima del papel real (+1 mm en capturas con poca luz): sin esto el corte la dejaba entera.
    public static func make(guided: GuidedCaptureInfo, alignments: ARKitAlignmentFile, sheet: MarkerScaleEstimate? = nil,
                            paper: SurfaceBias.Measurement? = nil) -> CropVolume? {
        guard let primary = guided.passes.first(where: { !$0.flipped }) ?? guided.passes.first,
              let a = alignments.alignment(pass: primary.id) else { return nil }
        let s = a.scale // unidades del modelo por metro
        let multiPass = guided.passes.contains { $0.flipped && alignments.alignment(pass: $0.id) != nil }
        let center = primary.center.simd
        let up = a.upInModel
        // Márgenes generosos: el radio y la altura del iPhone son aproximados (máscara + puntos de ARKit).
        let radius = (max(primary.radius, 0.005) * 1.35 + 0.012) * s
        let height = max(primary.height, 0.01)
        let tableY = primary.tableHeight ?? (center.y - height / 2)
        let bottom = (tableY - center.y - 0.004) * s
        let top = (tableY + height * 1.35 + 0.015 - center.y) * s

        let sheetPlane = sheet.flatMap { Self.sheetPlane($0) }
        var planes: [Plane] = []
        for pass in guided.passes {
            // La pasada sin voltear se apoya en la hoja: su plano manda (ver más abajo).
            if sheetPlane != nil, !pass.flipped { continue }
            guard let table = pass.tableHeight, let ap = alignments.alignment(pass: pass.id) else { continue }
            let n = ap.upInModel
            let onTable = ap.toModel(SIMD3(pass.center.x, table, pass.center.z))
            // Con una sola pasada la base no se fotografió: se corta justo por encima de la mesa y se tapa plana.
            // Con pieza volteada, la cara que tocaba la mesa sí está: se corta un poco por debajo para conservarla.
            let epsilon = (multiPass ? -0.001 : 0.0006) * s
            planes.append(Plane(pass: pass.id, normal: [n.x, n.y, n.z], offset: simd_dot(n, onTable) + epsilon,
                                capsBase: !multiPass))
        }
        let p = a.toModel(center)
        var bottomOnAxis = bottom, topOnAxis = top
        if let (n, offsetMM, k) = sheetPlane {
            // Mismo criterio que con la mesa: una sola pasada → corte 0,6 mm por encima y tapa; volteada → 1 mm por
            // debajo para conservar la cara de apoyo, que sí se fotografió.
            var epsilon = (multiPass ? -1.0 : 0.6) / k
            var drop: Double?
            if !multiPass, let paper, paper.spreadMillimeters < 0.6, abs(paper.millimeters) < 3 {
                // Corte por encima de la capa de hoja reconstruida (mediana + 3σ + 0,4 mm) y base al nivel de esa hoja.
                let cut = max(paper.millimeters + 3 * paper.spreadMillimeters + 0.4, 0.6)
                epsilon = cut / k
                drop = (cut - paper.millimeters) / k
            }
            planes.append(Plane(pass: guided.passes.first { !$0.flipped }?.id ?? primary.id, normal: [n.x, n.y, n.z],
                                offset: offsetMM / k + epsilon, capsBase: !multiPass, baseDrop: drop,
                                millimetersPerUnit: drop == nil ? nil : k))
            // El cilindro empieza en la hoja (si el iPhone situó la pieza a ojo, su «mesa» supuesta podía quedar
            // por encima de la base real y recortarla).
            let along = simd_dot(n, up)
            if abs(along) > 0.5 {
                let h = (offsetMM / k - simd_dot(n, p)) / along
                bottomOnAxis = min(bottom, h - 0.004 * s)
                topOnAxis = max(top, h + (height * 1.35 + 0.015) * s)
            }
        }
        return CropVolume(enabled: true, axisPoint: [p.x, p.y, p.z], axisDirection: [up.x, up.y, up.z], radius: radius,
                          bottom: bottomOnAxis, top: topOnAxis, planes: planes, builtAt: Date())
    }

    /// Plano de la hoja en el modelo: normal (unitaria, hacia el lado de la pieza), desplazamiento en mm del modelo
    /// escalado y la escala (mm por unidad del modelo). De p_hoja = R · (k · p) + t, el plano z_hoja = 0 es
    /// n · p = −t_z / k con n = R⁻¹ · ẑ.
    static func sheetPlane(_ e: MarkerScaleEstimate) -> (SIMD3<Double>, Double, Double)? {
        let k = 1000 * e.factor
        guard k > 0, e.sheetTranslationMillimeters.count == 3, e.sheetRotation.count == 4,
              e.residualRMSMillimeters < 3 else { return nil }
        let n = simd_normalize(e.rotation.inverse.act(SIMD3(0, 0, 1)))
        return (n, -e.sheetTranslationMillimeters[2], k)
    }

    /// Mismo volumen salvo la fecha y el interruptor del usuario.
    public func hasSameGeometry(as other: CropVolume) -> Bool {
        var a = self, b = other
        a.builtAt = .distantPast; b.builtAt = .distantPast
        a.enabled = true; b.enabled = true
        return a == b
    }
}

/// Recorte de mallas con un `CropVolume`.
public enum MeshCrop {
    public struct Report: Codable, Sendable, Equatable {
        public var trianglesBefore: Int
        public var trianglesAfter: Int
        public var componentsRemoved: Int
        public var capTriangles: Int
    }

    /// Recorta: corte exacto por los planos de mesa, fuera lo que queda fuera del cilindro, fuera los trozos sueltos
    /// pequeños y, si el corte es la base de la pieza, tapa plana.
    public static func apply(_ volume: CropVolume, to mesh: TriangleMesh, minComponentFraction: Double = 0.03) -> (TriangleMesh, Report) {
        var positions = mesh.positions.map { SIMD3<Double>($0) }
        var triangles: [SIMD3<UInt32>] = stride(from: 0, to: mesh.indices.count - 2, by: 3).map {
            SIMD3(mesh.indices[$0], mesh.indices[$0 + 1], mesh.indices[$0 + 2])
        }
        let before = triangles.count

        for plane in volume.planes { triangles = clip(triangles, positions: &positions, plane: plane) }

        // Lateral y altura: por el centro del triángulo (lo de fuera es entorno, lejos de la pieza).
        triangles = triangles.filter { t in
            volume.containsLaterally((positions[Int(t.x)] + positions[Int(t.y)] + positions[Int(t.z)]) / 3)
        }

        // Solapas de hoja que se quedan pegadas al pie de la pieza (por encima del corte, fuera de su huella).
        for plane in volume.planes where plane.capsBase && plane.baseDrop != nil {
            if let k = plane.millimetersPerUnit { triangles = removeSkirt(triangles, positions: &positions, plane: plane, millimetersPerUnit: k) }
        }

        let (kept, removed) = dropSmallComponents(triangles, positions: positions, minFraction: minComponentFraction)
        triangles = kept

        var capTriangles = 0
        for plane in volume.planes where plane.capsBase {
            let cap = capHoles(triangles, positions: &positions, plane: plane)
            capTriangles += cap.count
            triangles += cap
            // Base al nivel del papel reconstruido: baja el borde del corte y la tapa (la franja más baja se estira).
            if let drop = plane.baseDrop, drop > 0, !cap.isEmpty {
                let tolerance = max(volume.radius, 1e-9) * 1e-6
                var onPlane = Set<UInt32>()
                for t in triangles { for v in [t.x, t.y, t.z] where abs(plane.distance(positions[Int(v)])) <= tolerance { onPlane.insert(v) } }
                for v in onPlane { positions[Int(v)] -= drop * plane.n }
            }
        }

        // Compacta: fuera los vértices que ya no usa ningún triángulo.
        var remap = [UInt32](repeating: .max, count: positions.count)
        var out: [SIMD3<Float>] = []
        var indices: [UInt32] = []
        indices.reserveCapacity(triangles.count * 3)
        for t in triangles {
            for v in [t.x, t.y, t.z] {
                if remap[Int(v)] == .max {
                    remap[Int(v)] = UInt32(out.count)
                    out.append(SIMD3<Float>(positions[Int(v)]))
                }
                indices.append(remap[Int(v)])
            }
        }
        return (TriangleMesh(positions: out, indices: indices),
                Report(trianglesBefore: before, trianglesAfter: triangles.count, componentsRemoved: removed, capTriangles: capTriangles))
    }

    /// Recorte aproximado del OBJ texturizado (por triángulos enteros, sin cortar): para las imágenes con textura y
    /// el visor. La geometría que se exporta sale de `apply`.
    public static func applyTextured(_ volume: CropVolume, to obj: OBJModel, minComponentFraction: Double = 0.03) -> OBJModel {
        let p = obj.mesh.positions.map { SIMD3<Double>($0) }
        let n = obj.mesh.triangleCount
        var keep = [Bool](repeating: false, count: n)
        var triangles: [SIMD3<UInt32>] = []
        var original: [Int] = []
        for t in 0..<n {
            let i = SIMD3(obj.mesh.indices[3 * t], obj.mesh.indices[3 * t + 1], obj.mesh.indices[3 * t + 2])
            let c = (p[Int(i.x)] + p[Int(i.y)] + p[Int(i.z)]) / 3
            guard volume.containsLaterally(c), volume.planes.allSatisfy({ $0.distance(c) >= 0 }) else { continue }
            triangles.append(i)
            original.append(t)
        }
        let (kept, _) = dropSmallComponents(triangles, positions: p, minFraction: minComponentFraction)
        let keptSet = Set(kept.map { UInt64($0.x) << 42 | UInt64($0.y) << 21 | UInt64($0.z) })
        for (k, t) in zip(triangles, original) where keptSet.contains(UInt64(k.x) << 42 | UInt64(k.y) << 21 | UInt64(k.z)) {
            keep[t] = true
        }
        var out = obj
        var indices: [UInt32] = [], corners: [UInt32] = [], materials: [UInt16] = []
        let hasCorners = obj.cornerUVIndices.count == obj.mesh.indices.count
        let hasMaterials = obj.triangleMaterials.count == n
        for t in 0..<n where keep[t] {
            indices += obj.mesh.indices[(3 * t)..<(3 * t + 3)]
            if hasCorners { corners += obj.cornerUVIndices[(3 * t)..<(3 * t + 3)] }
            if hasMaterials { materials.append(obj.triangleMaterials[t]) }
        }
        out.mesh = TriangleMesh(positions: obj.mesh.positions, indices: indices)
        if hasCorners { out.cornerUVIndices = corners }
        if hasMaterials { out.triangleMaterials = materials }
        return out
    }

    // MARK: - Corte por un plano

    /// Sutherland–Hodgman de cada triángulo contra el plano; los vértices nuevos se comparten por arista, así el borde
    /// del corte queda cerrado (sin grietas) y se puede tapar.
    static func clip(_ triangles: [SIMD3<UInt32>], positions: inout [SIMD3<Double>], plane: CropVolume.Plane) -> [SIMD3<UInt32>] {
        var d = positions.map { plane.distance($0) }
        var edgeVertex: [UInt64: UInt32] = [:]
        func cut(_ a: UInt32, _ b: UInt32) -> UInt32 {
            let key = a < b ? UInt64(a) << 32 | UInt64(b) : UInt64(b) << 32 | UInt64(a)
            if let v = edgeVertex[key] { return v }
            let da = d[Int(a)], db = d[Int(b)]
            let t = da / (da - db)
            let p = positions[Int(a)] + (positions[Int(b)] - positions[Int(a)]) * t
            let v = UInt32(positions.count)
            positions.append(p)
            d.append(0)
            edgeVertex[key] = v
            return v
        }
        var out: [SIMD3<UInt32>] = []
        out.reserveCapacity(triangles.count)
        for t in triangles {
            let vs = [t.x, t.y, t.z]
            let inside = vs.map { d[Int($0)] >= 0 }
            let count = inside.filter { $0 }.count
            if count == 3 { out.append(t); continue }
            if count == 0 { continue }
            var poly: [UInt32] = []
            for i in 0..<3 {
                let a = vs[i], b = vs[(i + 1) % 3]
                let ina = inside[i], inb = inside[(i + 1) % 3]
                if ina { poly.append(a) }
                if ina != inb { poly.append(cut(a, b)) }
            }
            for k in 1..<(poly.count - 1) { out.append(SIMD3(poly[0], poly[k], poly[k + 1])) }
        }
        return out
    }

    // MARK: - Componentes

    static func dropSmallComponents(_ triangles: [SIMD3<UInt32>], positions: [SIMD3<Double>], minFraction: Double)
        -> ([SIMD3<UInt32>], Int) {
        guard !triangles.isEmpty else { return (triangles, 0) }
        var parent = Array(0..<positions.count)
        func find(_ x: Int) -> Int {
            var x = x
            while parent[x] != x { parent[x] = parent[parent[x]]; x = parent[x] }
            return x
        }
        func union(_ a: Int, _ b: Int) {
            let ra = find(a), rb = find(b)
            if ra != rb { parent[ra] = rb }
        }
        for t in triangles {
            union(Int(t.x), Int(t.y))
            union(Int(t.y), Int(t.z))
        }
        var area: [Int: Double] = [:]
        for t in triangles {
            let a = positions[Int(t.x)], b = positions[Int(t.y)], c = positions[Int(t.z)]
            area[find(Int(t.x)), default: 0] += simd_length(simd_cross(b - a, c - a)) / 2
        }
        let largest = area.values.max() ?? 0
        let keep = Set(area.filter { $0.value >= minFraction * largest }.keys)
        return (triangles.filter { keep.contains(find(Int($0.x))) }, area.count - keep.count)
    }

    // MARK: - Tapa plana

    /// Bucles de aristas de borde que están en el plano → triangulación por recorte de orejas, orientada hacia fuera
    /// de la pieza (−normal del plano).
    /// Solapas de hoja pegadas al pie: triángulos que no suben más de 1,5 mm sobre el corte y caen fuera de la huella
    /// (con 2 mm de margen) de lo que hay a más de 3 mm. Se quitan y el borde que dejan baja al plano del corte para que
    /// la tapa lo cierre. Si no hay nada por encima (pieza plana y fina), no se toca.
    static func removeSkirt(_ triangles: [SIMD3<UInt32>], positions: inout [SIMD3<Double>], plane: CropVolume.Plane,
                            millimetersPerUnit k: Double) -> [SIMD3<UInt32>] {
        guard k > 0 else { return triangles }
        let n = simd_normalize(plane.n)
        let helper: SIMD3<Double> = abs(n.x) < 0.9 ? [1, 0, 0] : [0, 1, 0]
        let u = simd_normalize(simd_cross(helper, n)), v = simd_cross(n, u)
        let cell = 1 / k, band = 1.5 / k, upper = 3 / k
        func key(_ p: SIMD3<Double>) -> SIMD2<Int32> {
            SIMD2(Int32((simd_dot(p, u) / cell).rounded(.down)), Int32((simd_dot(p, v) / cell).rounded(.down)))
        }
        // Huella de lo que sube de 3 mm: los triángulos enteros rasterizados (una malla diezmada tiene caras grandes y
        // pocos vértices; con solo los vértices quedarían huecos en la huella).
        var footprint = Set<SIMD2<Int32>>()
        for t in triangles {
            let a = positions[Int(t.x)], b = positions[Int(t.y)], c = positions[Int(t.z)]
            guard max(plane.distance(a), plane.distance(b), plane.distance(c)) > upper else { continue }
            let longest = max(simd_distance(a, b), simd_distance(b, c), simd_distance(c, a))
            let m = min(200, max(1, Int((longest / (0.5 * cell)).rounded(.up))))
            for i in 0...m { for j in 0...(m - i) {
                let wa = Double(i) / Double(m), wb = Double(j) / Double(m)
                footprint.insert(key(a * wa + b * wb + c * (1 - wa - wb)))
            } }
        }
        guard !footprint.isEmpty else { return triangles }
        var dilated = footprint
        for c in footprint {
            for dx in Int32(-2)...2 { for dy in Int32(-2)...2 where dx * dx + dy * dy <= 4 { dilated.insert(c &+ SIMD2(dx, dy)) } }
        }
        var kept: [SIMD3<UInt32>] = []
        kept.reserveCapacity(triangles.count)
        var removed = 0
        for t in triangles {
            let a = positions[Int(t.x)], b = positions[Int(t.y)], c = positions[Int(t.z)]
            if max(plane.distance(a), plane.distance(b), plane.distance(c)) < band, !dilated.contains(key((a + b + c) / 3)) {
                removed += 1
                continue
            }
            kept.append(t)
        }
        guard removed > 0 else { return triangles }
        var directed = Set<UInt64>()
        for t in kept { for (p, q) in [(t.x, t.y), (t.y, t.z), (t.z, t.x)] { directed.insert(UInt64(p) << 32 | UInt64(q)) } }
        for e in directed {
            let p = UInt32(e >> 32), q = UInt32(e & 0xFFFF_FFFF)
            guard !directed.contains(UInt64(q) << 32 | UInt64(p)) else { continue }
            for i in [p, q] {
                let d = plane.distance(positions[Int(i)])
                if d > 0, d < band * 1.001 { positions[Int(i)] -= d * n }
            }
        }
        return kept
    }

    static func capHoles(_ triangles: [SIMD3<UInt32>], positions: inout [SIMD3<Double>], plane: CropVolume.Plane) -> [SIMD3<UInt32>] {
        // Aristas dirigidas de borde: las que no tienen su gemela inversa.
        var directed = Set<UInt64>()
        for t in triangles {
            for (a, b) in [(t.x, t.y), (t.y, t.z), (t.z, t.x)] { directed.insert(UInt64(a) << 32 | UInt64(b)) }
        }
        let scale = max(1e-9, positions.isEmpty ? 1 : plane.offset.magnitude + 1)
        let tolerance = 1e-6 * scale
        var next: [UInt32: UInt32] = [:]
        for key in directed {
            let a = UInt32(key >> 32), b = UInt32(key & 0xFFFF_FFFF)
            guard !directed.contains(UInt64(b) << 32 | UInt64(a)) else { continue }
            guard abs(plane.distance(positions[Int(a)])) <= tolerance, abs(plane.distance(positions[Int(b)])) <= tolerance else { continue }
            next[a] = b
        }
        // Base del plano para pasar a 2D.
        let n = simd_normalize(plane.n)
        let helper: SIMD3<Double> = abs(n.x) < 0.9 ? [1, 0, 0] : [0, 1, 0]
        let u = simd_normalize(simd_cross(helper, n)), v = simd_cross(n, u)

        var out: [SIMD3<UInt32>] = []
        var visited = Set<UInt32>()
        for start in next.keys.sorted() where !visited.contains(start) {
            var loop: [UInt32] = []
            var cur = start
            while !visited.contains(cur), let nxt = next[cur] {
                visited.insert(cur)
                loop.append(cur)
                cur = nxt
            }
            guard cur == start, loop.count >= 3 else { continue }
            let pts = loop.map { SIMD2(simd_dot(positions[Int($0)], u), simd_dot(positions[Int($0)], v)) }
            // Bordes enormes (mallas raw de millones de caras): abanico desde un vértice central, lineal en vez de cúbico.
            if loop.count > 6000 {
                var centroid = SIMD3<Double>.zero
                for i in loop { centroid += positions[Int(i)] }
                let c = UInt32(positions.count)
                positions.append(centroid / Double(loop.count))
                let ccw = signedArea(pts) > 0
                for k in 0..<loop.count {
                    let a = loop[k], b = loop[(k + 1) % loop.count]
                    out.append(ccw ? SIMD3(c, b, a) : SIMD3(c, a, b))
                }
                continue
            }
            // Las aristas de borde van en el sentido de sus triángulos (normal +n hacia el lado que se conserva…
            // o no, según la malla): se triangula en CCW y luego se orienta la tapa hacia −n.
            var order = Array(0..<loop.count)
            if signedArea(pts) < 0 { order.reverse() }
            let ears = earClip(order.map { pts[$0] })
            for e in ears {
                let a = loop[order[e.0]], b = loop[order[e.1]], c = loop[order[e.2]]
                // CCW en (u, v) es normal +n; la tapa mira hacia −n (fuera de la pieza, hacia la mesa).
                out.append(SIMD3(a, c, b))
            }
        }
        return out
    }

    static func signedArea(_ p: [SIMD2<Double>]) -> Double {
        var s = 0.0
        for i in 0..<p.count {
            let a = p[i], b = p[(i + 1) % p.count]
            s += a.x * b.y - b.x * a.y
        }
        return s / 2
    }

    /// Recorte de orejas de un polígono simple en CCW. Devuelve índices locales.
    static func earClip(_ p: [SIMD2<Double>]) -> [(Int, Int, Int)] {
        var idx = Array(0..<p.count)
        var out: [(Int, Int, Int)] = []
        func cross(_ o: SIMD2<Double>, _ a: SIMD2<Double>, _ b: SIMD2<Double>) -> Double {
            (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x)
        }
        func inside(_ q: SIMD2<Double>, _ a: SIMD2<Double>, _ b: SIMD2<Double>, _ c: SIMD2<Double>) -> Bool {
            cross(a, b, q) >= 0 && cross(b, c, q) >= 0 && cross(c, a, q) >= 0
        }
        var guardCount = 0
        var i = 0
        while idx.count > 3, guardCount < idx.count * 2 + 16 {
            let n = idx.count
            let ia = idx[(i + n - 1) % n], ib = idx[i % n], ic = idx[(i + 1) % n]
            let a = p[ia], b = p[ib], c = p[ic]
            var isEar = cross(a, b, c) > 0
            if isEar {
                for k in idx where k != ia && k != ib && k != ic {
                    // Solo los vértices reflejos pueden quedar dentro de una oreja convexa.
                    if inside(p[k], a, b, c), p[k] != a, p[k] != b, p[k] != c { isEar = false; break }
                }
            }
            if isEar {
                out.append((ia, ib, ic))
                idx.remove(at: i % n)
                guardCount = 0
                i = max(0, (i % n) - 1)
            } else {
                i = (i + 1) % n
                guardCount += 1
            }
        }
        if idx.count == 3 {
            out.append((idx[0], idx[1], idx[2]))
        } else if idx.count > 3 {
            // Polígono degenerado (bucle que se toca a sí mismo): abanico con lo que queda, mejor que un agujero.
            for k in 1..<(idx.count - 1) { out.append((idx[0], idx[k], idx[k + 1])) }
        }
        return out
    }
}
