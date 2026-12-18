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

        // Muestra determinista de triángulos (uno de cada k) para acotar el número de rayos.
        let step = max(1, n / options.maxSamples)
        let samples = Array(stride(from: 0, to: n, by: step))
        var sampleViews = [UInt8](repeating: 0, count: samples.count)
        var sampleGood = [UInt8](repeating: 0, count: samples.count)
        let results = UnsafeMutableBufferPointer<(UInt8, UInt8)>.allocate(capacity: samples.count)
        _ = results.initialize(from: repeatElement((0, 0), count: samples.count))
        defer { results.deallocate() }
        nonisolated(unsafe) let out = results
        let frozenCentroids = centroids, frozenNormals = normals // copias inmutables para el bucle concurrente
        DispatchQueue.concurrentPerform(iterations: samples.count) { k in
            let t = samples[k]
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
            out[k] = (UInt8(min(views, 255)), UInt8(min(good, 255)))
        }
        for k in samples.indices { (sampleViews[k], sampleGood[k]) = results[k] }

        // Cada triángulo hereda el valor de la muestra más cercana (rejilla espacial).
        let cell = max(sqrt(totalArea / Double(samples.count)) * 2, 1e-6)
        func key(_ x: SIMD3<Double>) -> SIMD3<Int64> { SIMD3<Int64>((x / cell).rounded(.down)) }
        var grid: [SIMD3<Int64>: [Int]] = [:]
        for (k, t) in samples.enumerated() { grid[key(centroids[t]), default: []].append(k) }
        var triangleViews = [UInt8](repeating: 0, count: n)
        var triangleGood = [UInt8](repeating: 0, count: n)
        for t in 0..<n {
            let kc = key(centroids[t])
            var best = -1, bestD = Double.infinity
            for dx in -1...1 { for dy in -1...1 { for dz in -1...1 {
                for k in grid[kc &+ SIMD3(Int64(dx), Int64(dy), Int64(dz))] ?? [] {
                    let d = simd_distance_squared(centroids[samples[k]], centroids[t])
                    if d < bestD { bestD = d; best = k }
                }
            } } }
            if best >= 0 { triangleViews[t] = sampleViews[best]; triangleGood[t] = sampleGood[best] }
        }

        var wellSeen = 0.0, weak = 0.0, unseen = 0.0
        for t in 0..<n {
            if triangleGood[t] >= 3 { wellSeen += areas[t] }
            if triangleViews[t] <= 1 { weak += areas[t] }
            if triangleViews[t] == 0 { unseen += areas[t] }
        }

        // Zonas débiles: componentes conexas de triángulos con 0–1 vistas.
        let welded = MeshAnalyzer.welded(partMesh, tolerance: max(sqrt(totalArea) * 1e-5, 1e-9))
        let adjacency = FeatureExtractor.triangleAdjacency(welded)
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
