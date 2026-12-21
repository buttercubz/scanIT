import Foundation
import simd

// MARK: - Paredes finas

extension MeshRepair {
    /// Zona de pared más fina que el mínimo imprimible. Medidas en las unidades de la malla.
    public struct ThinRegion: Codable, Sendable, Equatable {
        /// `T1`, `T2`… de mayor a menor área.
        public var id: String
        public var centroid: Vector3
        /// Muestra más fina de la zona: donde apuntar la cámara.
        public var thinnestPoint: Vector3
        /// Normal media hacia fuera, para orientar el visor hacia la zona.
        public var normal: Vector3
        /// Superficie aproximada (muestras × área por muestra). Una pared fina suma sus dos caras.
        public var area: Double
        public var minThickness: Double
        public var medianThickness: Double
        public var sampleCount: Int
        public var boundsMin: Vector3
        public var boundsMax: Vector3
    }

    /// Grosor local por rayos: muestras repartidas por área (semilla fija → mismo resultado siempre), y desde cada una
    /// un rayo hacia dentro por la normal; el grosor es la distancia a la primera cara por la que sale del material,
    /// si esa cara es casi paralela a la de entrada (las esquinas no cuentan como pared fina).
    /// Las muestras por debajo de `minThickness` se agrupan por cercanía en zonas.
    ///
    /// Necesita la orientación coherente (pasar antes por `repair`): con normales mezcladas, el rayo de una cara
    /// invertida sale hacia fuera. Los rayos que no chocan (malla abierta) se ignoran.
    public static func thinWalls(_ mesh: TriangleMesh, minThickness: Double, samples: Int = 4000,
                                 seed: UInt64 = 0x7417) -> [ThinRegion] {
        guard (try? mesh.validate()) != nil, mesh.triangleCount > 0 else { return [] }
        return thinWalls(in: RayMesh(mesh: mesh), minThickness: minThickness, samples: samples, seed: seed)
    }

    /// Igual, reutilizando un `RayMesh` ya construido (el BVH es lo caro con mallas grandes).
    public static func thinWalls(in rayMesh: RayMesh, minThickness: Double, samples: Int = 4000,
                                 seed: UInt64 = 0x7417) -> [ThinRegion] {
        let mesh = rayMesh.mesh
        let n = mesh.triangleCount
        guard n > 0, samples > 0, minThickness > 0, minThickness.isFinite else { return [] }

        // Área acumulada para muestrear por área, y normales. Si el volumen sale negativo la malla está del revés
        // entera: se invierten todas en vez de medir hacia fuera.
        let bounds = mesh.bounds
        let center = SIMD3<Double>((bounds.min + bounds.max) / 2)
        var cumulative = [Double](repeating: 0, count: n)
        var normals = [SIMD3<Float>](repeating: .zero, count: n)
        var total = 0.0, volume = 0.0
        for t in 0..<n {
            let (fa, fb, fc) = mesh.triangle(t)
            let a = SIMD3<Double>(fa) - center, b = SIMD3<Double>(fb) - center, c = SIMD3<Double>(fc) - center
            let cr = simd_cross(b - a, c - a)
            let length = simd_length(cr)
            total += length / 2
            cumulative[t] = total
            if length > 0 { normals[t] = SIMD3<Float>(cr / length) }
            volume += signedVolume(a, b, c)
        }
        guard total > 0 else { return [] }
        let outward: Float = volume < 0 ? -1 : 1
        let diagonal = Double(simd_length(bounds.max - bounds.min))
        // El origen entra un poco en el material para no chocar con su propio triángulo; se suma luego al grosor.
        let offset = Float(min(diagonal * 1e-4, minThickness * 0.01))

        struct Sample { var point: SIMD3<Double>; var normal: SIMD3<Double>; var thickness: Double }
        var thin: [Sample] = []
        var rng = SplitMix(seed: seed)
        for i in 0..<samples {
            // Estratificado sobre el área acumulada: reparte las muestras de forma pareja con pocas.
            let target = (Double(i) + rng.unit()) / Double(samples) * total
            var lo = 0, hi = n - 1
            while lo < hi {
                let mid = (lo + hi) / 2
                if cumulative[mid] > target { hi = mid } else { lo = mid + 1 }
            }
            let t = lo
            let r1 = rng.unit().squareRoot(), r2 = rng.unit()
            guard normals[t] != .zero else { continue }
            let (a, b, c) = mesh.triangle(t)
            let point = a * Float(1 - r1) + b * Float(r1 * (1 - r2)) + c * Float(r1 * r2)
            let direction = -normals[t] * outward
            guard let hit = rayMesh.intersect(origin: point + direction * offset, direction: direction) else { continue }
            // La cara de salida tiene que mirar casi al contrario que la de entrada (más de 120° entre normales). Si mira
            // de frente, el rayo empezó fuera (capas cruzadas); si es perpendicular, la muestra estaba pegada a una
            // arista viva y el rayo salió por la cara contigua: eso es una esquina, no una pared fina.
            guard simd_dot(normals[hit.triangle], normals[t]) < -0.5 else { continue }
            let thickness = Double(hit.distance + offset)
            if thickness < minThickness {
                thin.append(Sample(point: SIMD3<Double>(point), normal: SIMD3<Double>(-direction), thickness: thickness))
            }
        }
        guard !thin.isEmpty else { return [] }

        // Agrupar por cercanía (rejilla + unión-búsqueda). El radio cubre el hueco típico entre muestras y el grosor,
        // para que las dos caras de una misma pared caigan en la misma zona.
        let spacing = (total / Double(samples)).squareRoot()
        // Cota inferior para que coordenada / radio quepa en Int64 en la rejilla.
        let maxAbs = Double(max(simd_reduce_max(simd_abs(bounds.min)), simd_reduce_max(simd_abs(bounds.max))))
        let radius = max(2 * spacing, 1.5 * minThickness, maxAbs * 1e-9)
        var parent = Array(thin.indices)
        func find(_ x: Int) -> Int {
            var r = x
            while parent[r] != r { r = parent[r] }
            var y = x
            while parent[y] != r { let nx = parent[y]; parent[y] = r; y = nx }
            return r
        }
        var grid: [SIMD3<Int64>: [Int]] = [:]
        for (i, s) in thin.enumerated() {
            let cell = SIMD3<Int64>((s.point / radius).rounded(.down))
            for dx in -1...1 { for dy in -1...1 { for dz in -1...1 {
                for j in grid[cell &+ SIMD3(Int64(dx), Int64(dy), Int64(dz))] ?? []
                where simd_distance(thin[j].point, s.point) <= radius {
                    parent[find(j)] = find(i)
                }
            } } }
            grid[cell, default: []].append(i)
        }
        var groups: [Int: [Int]] = [:]
        var order: [Int] = []
        for i in thin.indices {
            let r = find(i)
            if groups[r] == nil { order.append(r) }
            groups[r, default: []].append(i)
        }

        let areaPerSample = total / Double(samples)
        var regions: [ThinRegion] = order.map { root in
            let members = groups[root]!.map { thin[$0] }
            var lo = SIMD3<Double>(repeating: .infinity), hi = -lo
            var sum = SIMD3<Double>.zero, normal = SIMD3<Double>.zero
            for m in members {
                sum += m.point
                normal += m.normal
                lo = simd_min(lo, m.point)
                hi = simd_max(hi, m.point)
            }
            let sorted = members.map(\.thickness).sorted()
            let median = sorted.count % 2 == 1 ? sorted[sorted.count / 2]
                : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
            let thinnest = members.min { $0.thickness < $1.thickness }!
            let nl = simd_length(normal)
            return ThinRegion(id: "", centroid: vector(sum / Double(members.count)), thinnestPoint: vector(thinnest.point),
                              normal: vector(nl > 0 ? normal / nl : .zero), area: Double(members.count) * areaPerSample,
                              minThickness: sorted[0], medianThickness: median, sampleCount: members.count,
                              boundsMin: vector(lo), boundsMax: vector(hi))
        }
        regions.sort {
            if $0.area != $1.area { return $0.area > $1.area }
            if $0.minThickness != $1.minThickness { return $0.minThickness < $1.minThickness }
            return ($0.centroid.x, $0.centroid.y, $0.centroid.z) < ($1.centroid.x, $1.centroid.y, $1.centroid.z)
        }
        for i in regions.indices { regions[i].id = "T\(i + 1)" }
        return regions
    }
}

// MARK: - Comprobación para imprimir

extension MeshRepair {
    /// Resumen para decidir si la pieza se puede mandar al laminador, con los avisos ya redactados.
    public struct PrintCheck: Codable, Sendable, Equatable {
        public enum Severity: String, Codable, Sendable, Comparable {
            case info, warning, blocker

            public static func < (l: Severity, r: Severity) -> Bool { l.rank < r.rank }
            private var rank: Int { switch self { case .info: 0; case .warning: 1; case .blocker: 2 } }
        }

        public struct Issue: Codable, Sendable, Equatable {
            public enum Kind: String, Codable, Sendable {
                case empty, openHoles, nonManifoldEdges, orientationConflicts, thinWalls, patchedHoles, removedFloaters
            }

            public var kind: Kind
            public var severity: Severity
            /// Una línea para el usuario.
            public var message: String
        }

        public var report: Report
        public var thinRegions: [ThinRegion]
        public var minWallThickness: Double
        /// De más a menos grave.
        public var issues: [Issue]

        /// Sin bloqueos: la malla reparada es cerrada y tiene algo que imprimir.
        public var isPrintReady: Bool { !issues.contains { $0.severity == .blocker } }
    }

    /// Repara la malla y busca paredes finas en el resultado. `minWallThickness` va en unidades de la malla:
    /// 0,8 mm son dos perímetros con boquilla de 0,4, lo mínimo que suele salir sólido.
    public static func printCheck(_ mesh: TriangleMesh, minWallThickness: Double = 0.8, options: Options = Options(),
                                  samples: Int = 4000) -> (repaired: Result, check: PrintCheck) {
        let repaired = repair(mesh, options: options)
        let report = repaired.report
        let thin = repaired.mesh.triangleCount > 0
            ? thinWalls(repaired.mesh, minThickness: minWallThickness, samples: samples) : []
        var issues: [PrintCheck.Issue] = []
        func add(_ kind: PrintCheck.Issue.Kind, _ severity: PrintCheck.Severity, _ message: String) {
            issues.append(PrintCheck.Issue(kind: kind, severity: severity, message: message))
        }
        let mm = { (v: Double) in ScalePrecision.mm(v) }

        if repaired.mesh.triangleCount == 0 {
            add(.empty, .blocker, "No queda malla que imprimir.")
        }
        if let largest = report.holesLeft.first {
            let count = report.holesLeft.count
            add(.openHoles, .blocker, count == 1
                ? "Queda 1 hueco sin tapar (\(mm(largest.perimeter)) de perímetro): en un escaneo, faltan fotos de esa zona."
                : "Quedan \(count) huecos sin tapar (el mayor, \(mm(largest.perimeter)) de perímetro): falta cobertura.")
        }
        if report.after.nonManifoldEdges > 0 {
            add(.nonManifoldEdges, .warning,
                "\(report.after.nonManifoldEdges) aristas compartidas por más de dos caras: el laminador puede interpretarlas mal.")
        }
        if report.orientationConflicts > 0 {
            add(.orientationConflicts, .warning,
                "\(report.orientationConflicts) aristas sin orientación coherente: hay capas cruzadas o superficie retorcida.")
        }
        if let thinnest = thin.min(by: { $0.minThickness < $1.minThickness }) {
            add(.thinWalls, .warning, thin.count == 1
                ? "1 zona con pared más fina de \(mm(minWallThickness)) (mínimo \(mm(thinnest.minThickness)))."
                : "\(thin.count) zonas con pared más fina de \(mm(minWallThickness)) (mínimo \(mm(thinnest.minThickness))).")
        }
        if !report.filledHoles.isEmpty {
            add(.patchedHoles, .info, report.filledHoles.count == 1
                ? "Se tapó 1 hueco (\(area(report.filledArea))): es geometría inventada, revísala."
                : "Se taparon \(report.filledHoles.count) huecos (\(area(report.filledArea))): es geometría inventada, revísala.")
        }
        if !report.removedFloaters.isEmpty {
            add(.removedFloaters, .info, report.removedFloaters.count == 1
                ? "Se quitó 1 pieza suelta (\(report.floaterTrianglesRemoved) triángulos)."
                : "Se quitaron \(report.removedFloaters.count) piezas sueltas (\(report.floaterTrianglesRemoved) triángulos).")
        }
        // Orden estable: por gravedad y, dentro, por el orden en que se añadieron.
        let ranked = issues.enumerated().sorted { l, r in
            l.element.severity != r.element.severity ? l.element.severity > r.element.severity : l.offset < r.offset
        }.map(\.element)
        let check = PrintCheck(report: report, thinRegions: thin, minWallThickness: minWallThickness, issues: ranked)
        return (repaired, check)
    }

    private static func area(_ v: Double) -> String {
        String(format: v < 10 ? "%.1f" : "%.0f", v).replacingOccurrences(of: ".", with: ",") + " mm²"
    }
}
