import Foundation
import ScanCore
import simd

/// Cámara de la reconstrucción expresada en el sistema de la pieza (mm).
public struct PartCamera: Sendable {
    public var shotIndex: Int
    public var center: SIMD3<Double>
    /// Cámara → pieza.
    public var rotation: simd_double3x3
    public var fx: Double, fy: Double, cx: Double, cy: Double
    public var width: Double, height: Double
    public var convention: CameraAxisConvention

    /// Píxel de un punto de la pieza aunque caiga fuera del encuadre; `nil` solo si queda detrás de la cámara.
    func pixel(_ x: SIMD3<Double>) -> SIMD2<Double>? {
        let c = rotation.transpose * (x - center)
        switch convention {
        case .openGL:
            guard -c.z > 1e-9 else { return nil }
            return SIMD2(cx + fx * c.x / -c.z, cy - fy * c.y / -c.z)
        case .openCV:
            guard c.z > 1e-9 else { return nil }
            return SIMD2(cx + fx * c.x / c.z, cy + fy * c.y / c.z)
        }
    }

    /// Proyecta un punto de la pieza; `nil` si queda detrás o fuera del encuadre.
    func project(_ x: SIMD3<Double>) -> SIMD2<Double>? {
        let c = rotation.transpose * (x - center)
        let z: Double, px: Double, py: Double
        switch convention {
        case .openGL:
            z = -c.z
            guard z > 0 else { return nil }
            px = cx + fx * c.x / z
            py = cy - fy * c.y / z
        case .openCV:
            z = c.z
            guard z > 0 else { return nil }
            px = cx + fx * c.x / z
            py = cy + fy * c.y / z
        }
        guard px >= 0, py >= 0, px <= width, py <= height else { return nil }
        return SIMD2(px, py)
    }
}

public struct CoverageReport: Codable, Sendable, Equatable {
    public struct Region: Codable, Sendable, Equatable {
        public var id: String
        /// cm²
        public var areaSquareCentimeters: Double
        public var centroid: Vector3
        public var normal: Vector3
        /// Máximo de cámaras que ven algún punto de la zona.
        public var maxViews: Int
        /// "base (−Z)", "arriba (+Z)", "lado +X"…
        public var direction: String
    }

    public var cameras: Int
    public var sampledTriangles: Int
    /// Fracción del área vista por ≥ 3 cámaras con buen ángulo (≤ 60°).
    public var fractionWellSeen: Double
    /// Fracción del área vista por 0–1 cámaras.
    public var fractionWeak: Double
    public var fractionUnseen: Double
    public var regions: [Region]
    /// De dónde salió la focal usada: "conocida", "hoja", "exif" o "supuesta".
    public var focalSource: String
}

public enum CoverageAnalyzer {
    public struct Options: Sendable {
        public var maxSamples = 6000
        /// Ángulo máximo entre la normal y la dirección de la cámara para contar como vista (y para "buena" vista).
        public var maxViewAngleDegrees = 80.0
        public var goodViewAngleDegrees = 60.0
        public var minRegionRelativeArea = 0.01
        public var minRegionAreaMM2 = 25.0

        public init() {}
    }

    public struct Result: Sendable {
        public var report: CoverageReport
        /// Cámaras que ven cada triángulo (saturado a 255), para el mapa de cobertura.
        public var triangleViews: [UInt8]
    }

    public static func analyze(partMesh: TriangleMesh, cameras: [PartCamera], focalSource: String,
                               options: Options = Options()) -> Result {
        let n = partMesh.triangleCount
        guard n > 0 else {
            return Result(report: CoverageReport(cameras: cameras.count, sampledTriangles: 0, fractionWellSeen: 0, fractionWeak: 1,
                                                 fractionUnseen: 1, regions: [], focalSource: focalSource), triangleViews: [])
        }
        let p = partMesh.positions.map { SIMD3<Double>($0) }
        var centroids = [SIMD3<Double>](repeating: .zero, count: n)
        var normals = [SIMD3<Double>](repeating: .zero, count: n)
        var areas = [Double](repeating: 0, count: n)
        for t in 0..<n {
            let a = p[Int(partMesh.indices[3 * t])], b = p[Int(partMesh.indices[3 * t + 1])], c = p[Int(partMesh.indices[3 * t + 2])]
            let cr = simd_cross(b - a, c - a)
            let l = simd_length(cr)
            areas[t] = l / 2
            normals[t] = l > 0 ? cr / l : .zero
            centroids[t] = (a + b + c) / 3
        }
        let totalArea = areas.reduce(0, +)
        let rays = RayMesh(mesh: partMesh)
        let cosMax = cos(options.maxViewAngleDegrees * .pi / 180), cosGood = cos(options.goodViewAngleDegrees * .pi / 180)

        /// Cámaras que ven el triángulo `t` de frente, dentro del encuadre y sin nada delante (total, con buen ángulo).
        let frozenCentroids = centroids, frozenNormals = normals // copias inmutables para el bucle concurrente
        @Sendable func evaluate(_ t: Int) -> (UInt8, UInt8) {
            let c = frozenCentroids[t], nrm = frozenNormals[t]
            var views = 0, good = 0
            for cam in cameras {
                let v = c - cam.center
                let dist = simd_length(v)
                guard dist > 1e-9 else { continue }
                let dir = v / dist
                let cosAngle = -simd_dot(nrm, dir)
                guard cosAngle >= cosMax, cam.project(c) != nil else { continue }
                // Oclusión: el primer impacto del rayo debe ser este triángulo (o estar a la misma distancia).
                if let hit = rays.intersect(origin: SIMD3<Float>(cam.center), direction: SIMD3<Float>(dir), maxDistance: Float(dist + 1)),
                   hit.triangle != t, Double(hit.distance) < dist - max(0.5, dist * 0.002) { continue }
                views += 1
                if cosAngle >= cosGood { good += 1 }
            }
            return (UInt8(min(views, 255)), UInt8(min(good, 255)))
        }

        // Muestra determinista repartida por ÁREA (no por número de triángulos): una cara con triángulos grandes
        // recibe tantas muestras como otra igual de extensa con triángulos pequeños.
        var samples: [Int] = []
        let areaStep = totalArea / Double(max(1, options.maxSamples))
        var accumulated = 0.0, nextMark = areaStep / 2
        for t in 0..<n where areas[t] > 0 {
            accumulated += areas[t]
            if accumulated >= nextMark {
                samples.append(t)
                nextMark += areaStep * max(1, ((accumulated - nextMark) / areaStep).rounded(.down) + 1)
            }
        }
        if samples.isEmpty, let first = (0..<n).first(where: { areas[$0] > 0 }) { samples = [first] }
        let results = UnsafeMutableBufferPointer<(UInt8, UInt8)>.allocate(capacity: samples.count)
        _ = results.initialize(from: repeatElement((0, 0), count: samples.count))
        defer { results.deallocate() }
        nonisolated(unsafe) let out = results
        let frozenSamples = samples
        DispatchQueue.concurrentPerform(iterations: samples.count) { k in out[k] = evaluate(frozenSamples[k]) }

        // Cada triángulo hereda el valor de la muestra más cercana SOBRE LA SUPERFICIE (búsqueda en anchura por
        // triángulos vecinos). Por distancia en el espacio, la cara de arriba de una pared fina heredaba el valor
        // de la de abajo: zonas nunca fotografiadas salían como vistas y al revés.
        let welded = MeshAnalyzer.welded(partMesh, tolerance: max(sqrt(totalArea) * 1e-5, 1e-9))
        let adjacency = FeatureExtractor.triangleAdjacency(welded)
        var triangleViews = [UInt8](repeating: 0, count: n)
        var triangleGood = [UInt8](repeating: 0, count: n)
        var assigned = [Bool](repeating: false, count: n)
        var queue: [Int] = []
        queue.reserveCapacity(n)
        for (k, t) in samples.enumerated() where !assigned[t] {
            assigned[t] = true
            (triangleViews[t], triangleGood[t]) = results[k]
            queue.append(t)
        }
        var head = 0
        func flood() {
            while head < queue.count {
                let t = queue[head]
                head += 1
                for u in adjacency[t] where !assigned[u] {
                    assigned[u] = true
                    triangleViews[u] = triangleViews[t]
                    triangleGood[u] = triangleGood[t]
                    queue.append(u)
                }
            }
        }
        flood()
        // Trozos sueltos sin ninguna muestra (flotantes): se mide uno de sus triángulos, nunca se asume "sin ver".
        for t in 0..<n where !assigned[t] && areas[t] > 0 {
            assigned[t] = true
            (triangleViews[t], triangleGood[t]) = evaluate(t)
            queue.append(t)
            flood()
        }

        var wellSeen = 0.0, weak = 0.0, unseen = 0.0
        for t in 0..<n {
            if triangleGood[t] >= 3 { wellSeen += areas[t] }
            if triangleViews[t] <= 1 { weak += areas[t] }
            if triangleViews[t] == 0 { unseen += areas[t] }
        }

        // Zonas débiles: componentes conexas de triángulos con 0–1 vistas.
        var visited = [Bool](repeating: false, count: n)
        var regions: [CoverageReport.Region] = []
        let minArea = max(options.minRegionAreaMM2, options.minRegionRelativeArea * totalArea)
        for start in 0..<n where !visited[start] && triangleViews[start] <= 1 && areas[start] > 0 {
            var comp = [start]
            visited[start] = true
            var head = 0
            while head < comp.count {
                let t = comp[head]; head += 1
                for u in adjacency[t] where !visited[u] && triangleViews[u] <= 1 {
                    visited[u] = true
                    comp.append(u)
                }
            }
            let area = comp.reduce(0) { $0 + areas[$1] }
            guard area >= minArea else { continue }
            let centroid = comp.reduce(SIMD3<Double>.zero) { $0 + centroids[$1] * areas[$1] } / area
            let nsum = comp.reduce(SIMD3<Double>.zero) { $0 + normals[$1] * areas[$1] }
            let normal = simd_length(nsum) > 0 ? simd_normalize(nsum) : SIMD3<Double>(0, 0, 0)
            regions.append(CoverageReport.Region(
                id: "", areaSquareCentimeters: area / 100,
                centroid: Vector3(x: centroid.x, y: centroid.y, z: centroid.z), normal: Vector3(x: normal.x, y: normal.y, z: normal.z),
                maxViews: Int(comp.map { triangleViews[$0] }.max() ?? 0), direction: describe(normal)))
        }
        regions.sort { $0.areaSquareCentimeters > $1.areaSquareCentimeters }
        for i in regions.indices { regions[i].id = "Z\(i + 1)" }

        let report = CoverageReport(cameras: cameras.count, sampledTriangles: samples.count,
                                    fractionWellSeen: wellSeen / totalArea, fractionWeak: weak / totalArea,
                                    fractionUnseen: unseen / totalArea, regions: regions, focalSource: focalSource)
        return Result(report: report, triangleViews: triangleViews)
    }

    /// Orientación legible de una normal en el sistema de impresión (Z arriba).
    public static func describe(_ n: SIMD3<Double>) -> String {
        if n.z <= -0.7 { return "base (−Z)" }
        if n.z >= 0.7 { return "arriba (+Z)" }
        if abs(n.x) >= abs(n.y) { return n.x >= 0 ? "lado +X" : "lado −X" }
        return n.y >= 0 ? "lado +Y" : "lado −Y"
    }
}
