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
            planes.append(sheetBase(normal: n, offsetMillimeters: offsetMM, millimetersPerUnit: k, paper: paper,
                                    multiPass: multiPass, pass: guided.passes.first { !$0.flipped }?.id ?? primary.id))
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

    /// Corte por el plano de la hoja. Mismo criterio que con la mesa: una sola pasada → corte por encima de la capa de
    /// hoja y tapa; con la pieza volteada → 1 mm por debajo para conservar la cara de apoyo, que sí se fotografió.
    static func sheetBase(normal n: SIMD3<Double>, offsetMillimeters offsetMM: Double, millimetersPerUnit k: Double,
                          paper: SurfaceBias.Measurement?, multiPass: Bool, pass: Int) -> Plane {
        var epsilon = (multiPass ? -1.0 : 0.6) / k
        var drop: Double?
        if !multiPass, let paper, paper.spreadMillimeters < 0.6, abs(paper.millimeters) < 3 {
            // Corte por encima de la capa de hoja reconstruida (mediana + 3σ + 0,4 mm) y base al nivel de esa hoja.
            let cut = max(paper.millimeters + 3 * paper.spreadMillimeters + 0.4, 0.6)
            epsilon = cut / k
            drop = (cut - paper.millimeters) / k
        } else if !multiPass {
            // Sin una medida fiable del papel (poca hoja reconstruida, o lisa y ruidosa junto a la pieza): corte a 1 mm
            // y base en el plano de los códigos. Sin bajarla, la pieza perdía ese milímetro de altura.
            epsilon = 1.0 / k
            drop = 1.0 / k
        }
        return Plane(pass: pass, normal: [n.x, n.y, n.z], offset: offsetMM / k + epsilon, capsBase: !multiPass,
                     baseDrop: drop, millimetersPerUnit: drop == nil ? nil : k)
    }

    /// Modo manual con la hoja: sin ARKit no hay volumen medido por el iPhone, pero la hoja da el plano en el que se
    /// apoya la pieza con precisión. Volumen: un cilindro vertical a la hoja que envuelve todo lo que queda por encima
    /// (la malla ya viene aislada por las máscaras o acotada a la pieza), con el corte de la base del modo guiado. Sin
    /// esto la hoja (o un trozo de ella bajo la pieza) acababa en el STL.
    /// - Parameter multiPass: hay fotos de la pieza volteada (su base sí se fotografió: no se tapa).
    public static func make(sheet: MarkerScaleEstimate, mesh: TriangleMesh, paper: SurfaceBias.Measurement?,
                            multiPass: Bool) -> CropVolume? {
        guard let (n, offsetMM, k) = sheetPlane(sheet) else { return nil }
        let plane = offsetMM / k
        // Lo que está más de 1,5 mm por encima de la hoja.
        let above = mesh.positions.map(SIMD3<Double>.init).filter { (simd_dot(n, $0) - plane) * k > 1.5 }
        guard above.count >= 100 else { return nil }
        // Eje por el centro de la huella (mediana por coordenada: unos restos no lo desplazan).
        let onPlane = above.map { $0 - (simd_dot(n, $0) - plane) * n }
        func median(_ v: [Double]) -> Double { let s = v.sorted(); return s[s.count / 2] }
        let center = SIMD3(median(onPlane.map(\.x)), median(onPlane.map(\.y)), median(onPlane.map(\.z)))
        let radius = onPlane.map { simd_distance($0, center) }.max()! * 1.02 + 2 / k
        let top = above.map { simd_dot(n, $0) - plane }.max()! * 1.02 + 2 / k
        let base = sheetBase(normal: n, offsetMillimeters: offsetMM, millimetersPerUnit: k, paper: paper, multiPass: multiPass, pass: 0)
        return CropVolume(enabled: true, axisPoint: [center.x, center.y, center.z], axisDirection: [n.x, n.y, n.z],
                          radius: radius, bottom: -5 / k, top: top, planes: [base], builtAt: Date())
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

    /// El volumen agrandado hasta donde llega la pieza según las fotos (`SilhouetteCarve`) y, si no tenía base, con la
    /// que salió de ellas. Nunca se encoge: la estimación del iPhone puede quedarse corta, no sobrar.
    public func extended(extent: SilhouetteCarve.Extent?, basePlane: Plane?) -> CropVolume {
        var c = self
        if let e = extent {
            c.bottom = min(bottom, e.bottom)
            c.top = max(top, e.top)
            c.radius = max(radius, e.radius)
        }
        if let basePlane {
            // Sustituye a la mesa de ARKit (la de la hoja no llega aquí: es precisa).
            c.planes.removeAll { $0.capsBase && $0.millimetersPerUnit == nil }
            if !c.planes.contains(where: \.capsBase) { c.planes.append(basePlane) }
        }
        return c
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
    /// `carved` (por vértice de `mesh`): restos que caen fuera de la silueta de la pieza en las fotos (`SilhouetteCarve`).
    public static func apply(_ volume: CropVolume, to mesh: TriangleMesh, minComponentFraction: Double = 0.03,
                             carved: [Bool]? = nil) -> (TriangleMesh, Report) {
        var positions = mesh.positions.map { SIMD3<Double>($0) }
        var triangles: [SIMD3<UInt32>] = stride(from: 0, to: mesh.indices.count - 2, by: 3).map {
            SIMD3(mesh.indices[$0], mesh.indices[$0 + 1], mesh.indices[$0 + 2])
        }
        let before = triangles.count

        // Cuánto seguía la malla por debajo de cada corte (papel, o la base de verdad).
        let below = volume.planes.map { plane in
            -(positions.lazy.filter { volume.containsLaterally($0) }.map { plane.distance($0) }.min() ?? 0)
        }

        for plane in volume.planes { triangles = clip(triangles, positions: &positions, plane: plane) }

        // Lateral y altura: por el centro del triángulo (lo de fuera es entorno, lejos de la pieza).
        triangles = triangles.filter { t in
            volume.containsLaterally((positions[Int(t.x)] + positions[Int(t.y)] + positions[Int(t.z)]) / 3)
        }

        // Solapas de hoja que se quedan pegadas al pie de la pieza (por encima del corte, fuera de su huella).
        // Con `carved`, también los restos (un trozo de hoja levantado, más alto que una solapa) que caen fuera de la
        // silueta de la pieza en las fotos y fuera de su huella.
        for plane in volume.planes where plane.capsBase && plane.baseDrop != nil {
            if let k = plane.millimetersPerUnit {
                triangles = removeSkirt(triangles, positions: &positions, plane: plane, millimetersPerUnit: k, carved: carved)
            }
        }

        let (kept, removed) = dropSmallComponents(triangles, positions: positions, minFraction: minComponentFraction)
        triangles = kept

        // Triángulos que quedaron tumbados en el plano del corte: los cubre la tapa (si no, capas dobles en la base).
        for plane in volume.planes where plane.capsBase {
            let tolerance = planeTolerance(plane)
            triangles.removeAll { t in
                abs(plane.distance(positions[Int(t.x)])) <= tolerance && abs(plane.distance(positions[Int(t.y)])) <= tolerance
                    && abs(plane.distance(positions[Int(t.z)])) <= tolerance
            }
        }

        var capTriangles = 0
        for (plane, below) in zip(volume.planes, below) where plane.capsBase {
            let cap = capHoles(triangles, positions: &positions, plane: plane)
            capTriangles += cap.count
            triangles += cap
            // Base al nivel del papel reconstruido: baja el borde del corte y la tapa (la franja más baja se estira).
            // Si la malla acababa justo ahí (una base ya limpia, sin papel debajo), no se baja más de lo que había: al cambiar
            // la escala, el corte la rozaba y la pieza crecía 1 mm de altura.
            if let full = plane.baseDrop, case let drop = below < full / 2 ? max(0, below) : full, drop > 0, !cap.isEmpty {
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

    /// Triángulo de un resto: dos o tres de sus vértices caen fuera de la silueta (los vértices que crea el corte no
    /// están en `carved` y cuentan como dentro).
    static func isCarved(_ t: SIMD3<UInt32>, _ carved: [Bool]) -> Bool {
        func c(_ v: UInt32) -> Int { Int(v) < carved.count && carved[Int(v)] ? 1 : 0 }
        return c(t.x) + c(t.y) + c(t.z) >= 2
    }

    /// Recorte aproximado del OBJ texturizado (por triángulos enteros, sin cortar): para las imágenes con textura y
    /// el visor. La geometría que se exporta sale de `apply`.
    public static func applyTextured(_ volume: CropVolume, to obj: OBJModel, minComponentFraction: Double = 0.03,
                                     carved: [Bool]? = nil) -> OBJModel {
        let p = obj.mesh.positions.map { SIMD3<Double>($0) }
        let n = obj.mesh.triangleCount
        var keep = [Bool](repeating: false, count: n)
        var triangles: [SIMD3<UInt32>] = []
        var original: [Int] = []
        for t in 0..<n {
            let i = SIMD3(obj.mesh.indices[3 * t], obj.mesh.indices[3 * t + 1], obj.mesh.indices[3 * t + 2])
            if let carved, carved.count == p.count, isCarved(i, carved), volume.planes.contains(where: { plane in
                guard plane.capsBase, let k = plane.millimetersPerUnit else { return false }
                return max(plane.distance(p[Int(i.x)]), plane.distance(p[Int(i.y)]), plane.distance(p[Int(i.z)])) < SilhouetteCarve.baseBandMillimeters / k
            }) { continue }
            let c = (p[Int(i.x)] + p[Int(i.y)] + p[Int(i.z)]) / 3
            guard volume.containsLaterally(c), volume.planes.allSatisfy({ $0.distance(c) >= 0 }) else { continue }
            triangles.append(i)
            original.append(t)
        }
        let candidates = triangles
        // Las mismas solapas y restos de hoja o mesa junto al pie que se le quitan a la malla que se imprime (aquí sin
        // mover vértices: la textura no se deforma).
        for plane in volume.planes where plane.capsBase && plane.baseDrop != nil {
            if let k = plane.millimetersPerUnit {
                var scratch = p
                triangles = removeSkirt(triangles, positions: &scratch, plane: plane, millimetersPerUnit: k, carved: carved)
            }
        }
        // Cada triángulo que queda vuelve a su posición en el OBJ (la limpieza de solapas filtra la lista).
        func key(_ k: SIMD3<UInt32>) -> UInt64 { UInt64(k.x) << 42 | UInt64(k.y) << 21 | UInt64(k.z) }
        let (kept, _) = dropSmallComponents(triangles, positions: p, minFraction: minComponentFraction)
        let keptSet = Set(kept.map(key))
        for (k, t) in zip(candidates, original) where keptSet.contains(key(k)) {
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
    ///
    /// Con `carved` (vértices fuera de la silueta de la pieza en las fotos, `SilhouetteCarve`), los restos no cuentan para
    /// la huella y se quitan si quedan fuera de ella hasta `SilhouetteCarve.baseBandMillimeters` sobre el corte; su borde
    /// también baja al plano.
    static func removeSkirt(_ triangles: [SIMD3<UInt32>], positions: inout [SIMD3<Double>], plane: CropVolume.Plane,
                            millimetersPerUnit k: Double, carved: [Bool]? = nil) -> [SIMD3<UInt32>] {
        guard k > 0 else { return triangles }
        // Para la huella basta con que un vértice caiga fuera de la silueta (un borde de resto no la agranda); fuera
        // de la huella, lejos de la pieza, también basta uno para quitarlo.
        func touchesRemnant(_ t: SIMD3<UInt32>) -> Bool {
            guard let carved else { return false }
            return [t.x, t.y, t.z].contains { Int($0) < carved.count && carved[Int($0)] }
        }
        let n = simd_normalize(plane.n)
        let helper: SIMD3<Double> = abs(n.x) < 0.9 ? [1, 0, 0] : [0, 1, 0]
        let u = simd_normalize(simd_cross(helper, n)), v = simd_cross(n, u)
        let cell = 1 / k, band = 1.5 / k, upper = 3 / k
        // Solo la sección de la pieza junto a la base (de 3 a 15 mm): la sombra de una parte en voladizo (la cabeza de
        // un soplador, el asa de una taza) no es huella, y la hoja que queda debajo es resto.
        let footprintTop = 15 / k
        func key(_ p: SIMD3<Double>) -> SIMD2<Int32> {
            SIMD2(Int32((simd_dot(p, u) / cell).rounded(.down)), Int32((simd_dot(p, v) / cell).rounded(.down)))
        }
        // Huella de lo que sube de 3 mm: los triángulos enteros rasterizados (una malla diezmada tiene caras grandes y
        // pocos vértices; con solo los vértices quedarían huecos en la huella).
        var footprint = Set<SIMD2<Int32>>()
        for t in triangles where !touchesRemnant(t) {
            let a = positions[Int(t.x)], b = positions[Int(t.y)], c = positions[Int(t.z)]
            guard max(plane.distance(a), plane.distance(b), plane.distance(c)) > upper,
                  min(plane.distance(a), plane.distance(b), plane.distance(c)) < footprintTop else { continue }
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
        // Las paredes verticales solo dan el contorno de la sección: su interior también es huella (lo que no se alcanza
        // desde fuera sin cruzar el contorno).
        let interior = Self.enclosed(by: dilated)
        footprint.formUnion(interior)
        dilated.formUnion(interior)
        let remnantBand = SilhouetteCarve.baseBandMillimeters / k
        var kept: [SIMD3<UInt32>] = []
        kept.reserveCapacity(triangles.count)
        var removed = 0
        // Vértices de los restos quitados: su borde puede quedar más alto que una solapa y también se baja al plano.
        var remnantVertices = Set<UInt32>()
        for t in triangles {
            let a = positions[Int(t.x)], b = positions[Int(t.y)], c = positions[Int(t.z)]
            let centroid = key((a + b + c) / 3)
            let outside = !dilated.contains(centroid)
            if outside, max(plane.distance(a), plane.distance(b), plane.distance(c)) < band {
                removed += 1
                continue
            }
            // Un resto ya está marcado fuera de la silueta en las fotos: basta con que quede fuera de la huella sin margen.
            // Solo junto a la base: lo que queda de hoja está ahí, y más arriba una pieza fina (un cable) puede caer fuera
            // de una máscara que no la recoge entera.
            if !footprint.contains(centroid), touchesRemnant(t), max(plane.distance(a), plane.distance(b), plane.distance(c)) < remnantBand {
                removed += 1
                remnantVertices.formUnion([t.x, t.y, t.z])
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
                let limit = remnantVertices.contains(i) ? remnantBand : band * 1.001
                if d > 0, d < limit { positions[Int(i)] -= d * n }
            }
        }
        return kept
    }

    /// Celdas rodeadas por `cells` (no se llega a ellas desde fuera de su caja sin pasar por una celda de `cells`).
    static func enclosed(by cells: Set<SIMD2<Int32>>) -> Set<SIMD2<Int32>> {
        guard let first = cells.first else { return [] }
        var lo = first, hi = first
        for c in cells { lo = simd_min(lo, c); hi = simd_max(hi, c) }
        lo &-= 1; hi &+= 1
        let w = Int(hi.x - lo.x + 1), h = Int(hi.y - lo.y + 1)
        guard w * h <= 4_000_000 else { return [] }
        var outside = [Bool](repeating: false, count: w * h)
        var stack = [SIMD2<Int32>(lo.x, lo.y)]
        outside[0] = true
        while let c = stack.popLast() {
            for d in [SIMD2<Int32>(1, 0), SIMD2(-1, 0), SIMD2(0, 1), SIMD2(0, -1)] {
                let n = c &+ d
                guard n.x >= lo.x, n.y >= lo.y, n.x <= hi.x, n.y <= hi.y else { continue }
                let i = Int(n.y - lo.y) * w + Int(n.x - lo.x)
                guard !outside[i], !cells.contains(n) else { continue }
                outside[i] = true
                stack.append(n)
            }
        }
        var inside = Set<SIMD2<Int32>>()
        for y in 0..<h { for x in 0..<w where !outside[y * w + x] {
            let c = SIMD2<Int32>(lo.x + Int32(x), lo.y + Int32(y))
            if !cells.contains(c) { inside.insert(c) }
        } }
        return inside
    }

    /// Tapa la base: los bordes que deja el corte sobre el plano, como polígonos con agujeros. Un bucle dentro de otro es
    /// un agujero pasante (no se tapa: antes la base cerraba los agujeros por abajo y quedaban ciegos); dentro de un
    /// agujero, otra isla vuelve a ser tapa. Los bucles que se tocan en un vértice se separan.
    static func capHoles(_ triangles: [SIMD3<UInt32>], positions: inout [SIMD3<Double>], plane: CropVolume.Plane) -> [SIMD3<UInt32>] {
        // Aristas dirigidas de borde: las que no tienen su gemela inversa.
        var directed = Set<UInt64>()
        for t in triangles {
            for (a, b) in [(t.x, t.y), (t.y, t.z), (t.z, t.x)] { directed.insert(UInt64(a) << 32 | UInt64(b)) }
        }
        let tolerance = Self.planeTolerance(plane)
        var outgoing: [UInt32: [UInt32]] = [:]
        for key in directed.sorted() {
            let a = UInt32(key >> 32), b = UInt32(key & 0xFFFF_FFFF)
            guard !directed.contains(UInt64(b) << 32 | UInt64(a)) else { continue }
            guard abs(plane.distance(positions[Int(a)])) <= tolerance, abs(plane.distance(positions[Int(b)])) <= tolerance else { continue }
            outgoing[a, default: []].append(b)
        }
        // Base del plano para pasar a 2D.
        let n = simd_normalize(plane.n)
        let helper: SIMD3<Double> = abs(n.x) < 0.9 ? [1, 0, 0] : [0, 1, 0]
        let u = simd_normalize(simd_cross(helper, n)), v = simd_cross(n, u)

        // Recorridos cerrados por aristas sin usar, partidos en ciclos simples donde repiten vértice.
        var loops: [[UInt32]] = []
        for start in outgoing.keys.sorted() {
            while let first = outgoing[start]?.popLast() {
                var walk: [UInt32] = [start]
                var cur = first
                var steps = 0
                while cur != start, steps < 5_000_000, let nxt = outgoing[cur]?.popLast() {
                    walk.append(cur)
                    cur = nxt
                    steps += 1
                }
                guard cur == start else { continue } // cadena abierta: no se puede tapar
                var stack: [UInt32] = []
                var at: [UInt32: Int] = [:]
                for w in walk {
                    if let i = at[w] {
                        if stack.count - i >= 3 { loops.append(Array(stack[i...])) }
                        for x in stack[(i + 1)...] { at[x] = nil }
                        stack.removeSubrange((i + 1)...)
                    } else {
                        at[w] = stack.count
                        stack.append(w)
                    }
                }
                if stack.count >= 3 { loops.append(stack) }
            }
        }
        let polys = loops.map { $0.map { SIMD2(simd_dot(positions[Int($0)], u), simd_dot(positions[Int($0)], v)) } }
        let areas = polys.map { abs(signedArea($0)) }

        // Anidamiento: cuántos bucles mayores contienen a cada uno (par = tapa, impar = agujero) y cuál es su padre.
        var depth = [Int](repeating: 0, count: loops.count)
        var parent = [Int?](repeating: nil, count: loops.count)
        for i in loops.indices where areas[i] > 0 {
            let q = (polys[i][0] + polys[i][1]) / 2
            let containing = loops.indices.filter { $0 != i && areas[$0] > areas[i] && Self.contains(polys[$0], q) }
            depth[i] = containing.count
            parent[i] = containing.min { areas[$0] < areas[$1] }
        }

        var out: [SIMD3<UInt32>] = []
        for o in loops.indices where depth[o] % 2 == 0 && areas[o] > 0 {
            var ringIdx = loops[o], ringPts = polys[o]
            if signedArea(ringPts) < 0 { ringIdx.reverse(); ringPts.reverse() }
            let holes = loops.indices.filter { depth[$0] % 2 == 1 && parent[$0] == o && areas[$0] > 0 }
            // Bordes enormes sin agujeros (mallas raw de millones de caras): abanico desde el centro, lineal.
            if holes.isEmpty, ringIdx.count > 6000 {
                var centroid = SIMD3<Double>.zero
                for i in ringIdx { centroid += positions[Int(i)] }
                let c = UInt32(positions.count)
                positions.append(centroid / Double(ringIdx.count))
                for k in 0..<ringIdx.count { out.append(SIMD3(c, ringIdx[(k + 1) % ringIdx.count], ringIdx[k])) }
                continue
            }
            // Cada agujero se une al contorno con un «puente» desde su vértice más a la derecha al vértice del contorno
            // más cercano que se vea sin cruzar ningún borde; queda un único polígono que el recorte de orejas acepta.
            var pending = holes.map { h -> (idx: [UInt32], pts: [SIMD2<Double>]) in
                var idx = loops[h], pts = polys[h]
                if signedArea(pts) > 0 { idx.reverse(); pts.reverse() }
                return (idx, pts)
            }
            pending.sort { ($0.pts.map(\.x).max() ?? 0) > ($1.pts.map(\.x).max() ?? 0) }
            for (h, hole) in pending.enumerated() {
                guard let m = hole.pts.indices.max(by: { hole.pts[$0].x < hole.pts[$1].x }) else { continue }
                let mp = hole.pts[m]
                let others = pending[(h + 1)...].map(\.pts)
                let candidates = ringPts.indices.sorted { simd_distance_squared(ringPts[$0], mp) < simd_distance_squared(ringPts[$1], mp) }
                guard let k = candidates.prefix(500).first(where: {
                    Self.segmentIsClear(mp, ringPts[$0], rings: [ringPts, hole.pts] + others)
                }) else { continue } // sin puente posible: el agujero queda tapado (como antes)
                let hIdx = Array(hole.idx[m...] + hole.idx[..<m]), hPts = Array(hole.pts[m...] + hole.pts[..<m])
                ringIdx = Array(ringIdx[...k]) + hIdx + [hole.idx[m], ringIdx[k]] + Array(ringIdx[(k + 1)...])
                ringPts = Array(ringPts[...k]) + hPts + [mp, ringPts[k]] + Array(ringPts[(k + 1)...])
            }
            for e in earClip(ringPts) {
                // CCW en (u, v) es normal +n; la tapa mira hacia −n (fuera de la pieza, hacia la mesa).
                out.append(SIMD3(ringIdx[e.0], ringIdx[e.2], ringIdx[e.1]))
            }
        }
        return out
    }

    static func planeTolerance(_ plane: CropVolume.Plane) -> Double { 1e-6 * max(1e-9, plane.offset.magnitude + 1) }

    /// Punto dentro de un polígono (regla par-impar).
    static func contains(_ poly: [SIMD2<Double>], _ q: SIMD2<Double>) -> Bool {
        var inside = false
        var j = poly.count - 1
        for i in 0..<poly.count {
            let a = poly[i], b = poly[j]
            if (a.y > q.y) != (b.y > q.y), q.x < (b.x - a.x) * (q.y - a.y) / (b.y - a.y) + a.x { inside.toggle() }
            j = i
        }
        return inside
    }

    /// El segmento a–b no cruza ningún borde (los que tocan a o b en un extremo no cuentan).
    static func segmentIsClear(_ a: SIMD2<Double>, _ b: SIMD2<Double>, rings: [[SIMD2<Double>]]) -> Bool {
        func orient(_ p: SIMD2<Double>, _ q: SIMD2<Double>, _ r: SIMD2<Double>) -> Double {
            (q.x - p.x) * (r.y - p.y) - (q.y - p.y) * (r.x - p.x)
        }
        for ring in rings {
            for i in 0..<ring.count {
                let c = ring[i], d = ring[(i + 1) % ring.count]
                if c == a || c == b || d == a || d == b { continue }
                let o1 = orient(a, b, c), o2 = orient(a, b, d), o3 = orient(c, d, a), o4 = orient(c, d, b)
                if (o1 > 0) != (o2 > 0), (o3 > 0) != (o4 > 0), o1 != 0, o2 != 0, o3 != 0, o4 != 0 { return false }
            }
        }
        return true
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
