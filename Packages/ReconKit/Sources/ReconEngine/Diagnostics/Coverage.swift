import Foundation
import ScanCore
import simd

/// Reconstruction camera expressed in the part coordinate system (mm).
public struct PartCamera: Sendable {
    public var shotIndex: Int
    public var center: SIMD3<Double>
    /// Camera → part.
    public var rotation: simd_double3x3
    public var fx: Double, fy: Double, cx: Double, cy: Double
    public var width: Double, height: Double
    public var convention: CameraAxisConvention

    /// Pixel of a part point even if it falls outside the frame; `nil` only if it is behind the camera.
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

    /// Projects a part point; `nil` if it is behind or outside the frame.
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
        /// Maximum number of cameras that see any point of the zone.
        public var maxViews: Int
        /// "base (−Z)", "top (+Z)", "side +X"…
        public var direction: String
    }

    public var cameras: Int
    public var sampledTriangles: Int
    /// Fraction of the area seen by ≥ 3 cameras at a good angle (≤ 60°).
    public var fractionWellSeen: Double
    /// Fraction of the area seen by 0–1 cameras.
    public var fractionWeak: Double
    public var fractionUnseen: Double
    public var regions: [Region]
    /// Where the focal length used came from: "known", "sheet", "exif" or "assumed".
    public var focalSource: String
}

public enum CoverageAnalyzer {
    public struct Options: Sendable {
        public var maxSamples = 6000
        /// Maximum angle between the normal and the camera direction to count as a view (and as a "good" view).
        public var maxViewAngleDegrees = 80.0
        public var goodViewAngleDegrees = 60.0
        public var minRegionRelativeArea = 0.01
        public var minRegionAreaMM2 = 25.0

        public init() {}
    }

    public struct Result: Sendable {
        public var report: CoverageReport
        /// Cameras that see each triangle (saturated at 255), for the coverage map.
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

        /// Cameras that see triangle `t` head-on, within the frame and with nothing in front (total, at a good angle).
        let frozenCentroids = centroids, frozenNormals = normals // immutable copies for the concurrent loop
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
                // Occlusion: the ray's first hit must be this triangle (or be at the same distance).
                if let hit = rays.intersect(origin: SIMD3<Float>(cam.center), direction: SIMD3<Float>(dir), maxDistance: Float(dist + 1)),
                   hit.triangle != t, Double(hit.distance) < dist - max(0.5, dist * 0.002) { continue }
                views += 1
                if cosAngle >= cosGood { good += 1 }
            }
            return (UInt8(min(views, 255)), UInt8(min(good, 255)))
        }

        // Deterministic sample spread by AREA (not by triangle count): a face with large triangles gets as many samples as
        // another equally extensive one with small triangles.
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

        // Each triangle inherits the value of the closest sample ALONG THE SURFACE (breadth-first search over neighboring
        // triangles). By distance in space, the top face of a thin wall inherited the value of the bottom one: zones never
        // photographed came out as seen and vice versa.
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
        // Loose chunks without any sample (floaters): one of their triangles is measured, "unseen" is never assumed.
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

        // Weak zones: connected components of triangles with 0–1 views.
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

    /// Readable orientation of a normal in the print coordinate system (Z up).
    public static func describe(_ n: SIMD3<Double>) -> String {
        if n.z <= -0.7 { return "base (−Z)" }
        if n.z >= 0.7 { return "top (+Z)" }
        if abs(n.x) >= abs(n.y) { return n.x >= 0 ? "side +X" : "side −X" }
        return n.y >= 0 ? "side +Y" : "side −Y"
    }
}
