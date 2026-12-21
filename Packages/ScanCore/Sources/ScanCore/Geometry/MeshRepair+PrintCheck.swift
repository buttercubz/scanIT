import Foundation
import simd

// MARK: - Thin walls

extension MeshRepair {
    /// Wall area thinner than the printable minimum. Measurements in mesh units.
    public struct ThinRegion: Codable, Sendable, Equatable {
        /// `T1`, `T2`… from largest to smallest area.
        public var id: String
        public var centroid: Vector3
        /// Thinnest sample of the area: where to point the camera.
        public var thinnestPoint: Vector3
        /// Mean outward normal, to orient the viewer toward the area.
        public var normal: Vector3
        /// Approximate surface (samples × area per sample). A thin wall adds up both of its faces.
        public var area: Double
        public var minThickness: Double
        public var medianThickness: Double
        public var sampleCount: Int
        public var boundsMin: Vector3
        public var boundsMax: Vector3
    }

    /// Local thickness by rays: samples spread by area (fixed seed → always the same result), and from each one a ray
    /// inward along the normal; the thickness is the distance to the first face through which it leaves the material, if
    /// that face is nearly parallel to the entry one (corners do not count as thin walls). Samples below `minThickness` are
    /// grouped into areas by proximity.
    ///
    /// It needs coherent orientation (run `repair` first): with mixed normals, the ray from a flipped face goes outward.
    /// Rays that hit nothing (open mesh) are ignored.
    public static func thinWalls(_ mesh: TriangleMesh, minThickness: Double, samples: Int = 4000,
                                 seed: UInt64 = 0x7417) -> [ThinRegion] {
        guard (try? mesh.validate()) != nil, mesh.triangleCount > 0 else { return [] }
        return thinWalls(in: RayMesh(mesh: mesh), minThickness: minThickness, samples: samples, seed: seed)
    }

    /// Same, reusing an already built `RayMesh` (the BVH is the expensive part with large meshes).
    public static func thinWalls(in rayMesh: RayMesh, minThickness: Double, samples: Int = 4000,
                                 seed: UInt64 = 0x7417) -> [ThinRegion] {
        let mesh = rayMesh.mesh
        let n = mesh.triangleCount
        guard n > 0, samples > 0, minThickness > 0, minThickness.isFinite else { return [] }

        // Cumulative area to sample by area, and normals. If the volume comes out negative the whole mesh is inside out:
        // all are flipped instead of measuring outward.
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
        // The origin goes slightly into the material so as not to hit its own triangle; it is added to the thickness
        // afterward.
        let offset = Float(min(diagonal * 1e-4, minThickness * 0.01))

        struct Sample { var point: SIMD3<Double>; var normal: SIMD3<Double>; var thickness: Double }
        var thin: [Sample] = []
        var rng = SplitMix(seed: seed)
        for i in 0..<samples {
            // Stratified over the cumulative area: spreads the samples evenly with few of them.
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
            // The exit face has to face nearly opposite to the entry one (more than 120° between normals). If it faces the
            // same way, the ray started outside (crossed layers); if it is perpendicular, the sample was right next to a
            // sharp edge and the ray left through the adjacent face: that is a corner, not a thin wall.
            guard simd_dot(normals[hit.triangle], normals[t]) < -0.5 else { continue }
            let thickness = Double(hit.distance + offset)
            if thickness < minThickness {
                thin.append(Sample(point: SIMD3<Double>(point), normal: SIMD3<Double>(-direction), thickness: thickness))
            }
        }
        guard !thin.isEmpty else { return [] }

        // Group by proximity (grid + union-find). The radius covers the typical gap between samples and the thickness, so
        // that both faces of the same wall fall in the same area.
        let spacing = (total / Double(samples)).squareRoot()
        // Lower bound so that coordinate / radius fits in Int64 in the grid.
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

// MARK: - Print check

extension MeshRepair {
    /// Summary to decide whether the part can be sent to the slicer, with the warnings already worded.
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
            /// One line for the user.
            public var message: String
        }

        public var report: Report
        public var thinRegions: [ThinRegion]
        public var minWallThickness: Double
        /// From most to least severe.
        public var issues: [Issue]

        /// No blockers: the repaired mesh is closed and has something to print.
        public var isPrintReady: Bool { !issues.contains { $0.severity == .blocker } }
    }

    /// Repairs the mesh and looks for thin walls in the result. `minWallThickness` is in mesh units: 0.8 mm is two
    /// perimeters with a 0.4 nozzle, the minimum that usually comes out solid.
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
            add(.empty, .blocker, "There is no mesh left to print.")
        }
        if let largest = report.holesLeft.first {
            let count = report.holesLeft.count
            add(.openHoles, .blocker, count == 1
                ? "1 hole remains uncapped (\(mm(largest.perimeter)) perimeter): in a scan, photos of that area are missing."
                : "\(count) holes remain uncapped (the largest, \(mm(largest.perimeter)) perimeter): coverage is missing.")
        }
        if report.after.nonManifoldEdges > 0 {
            add(.nonManifoldEdges, .warning,
                "\(report.after.nonManifoldEdges) edges shared by more than two faces: the slicer may misinterpret them.")
        }
        if report.orientationConflicts > 0 {
            add(.orientationConflicts, .warning,
                "\(report.orientationConflicts) edges without coherent orientation: there are crossed layers or twisted surface.")
        }
        if let thinnest = thin.min(by: { $0.minThickness < $1.minThickness }) {
            add(.thinWalls, .warning, thin.count == 1
                ? "1 area with a wall thinner than \(mm(minWallThickness)) (minimum \(mm(thinnest.minThickness)))."
                : "\(thin.count) areas with a wall thinner than \(mm(minWallThickness)) (minimum \(mm(thinnest.minThickness))).")
        }
        if !report.filledHoles.isEmpty {
            add(.patchedHoles, .info, report.filledHoles.count == 1
                ? "1 hole was capped (\(area(report.filledArea))): it is invented geometry, check it."
                : "\(report.filledHoles.count) holes were capped (\(area(report.filledArea))): it is invented geometry, check it.")
        }
        if !report.removedFloaters.isEmpty {
            add(.removedFloaters, .info, report.removedFloaters.count == 1
                ? "1 loose piece was removed (\(report.floaterTrianglesRemoved) triangles)."
                : "\(report.removedFloaters.count) loose pieces were removed (\(report.floaterTrianglesRemoved) triangles).")
        }
        // Stable order: by severity and, within that, by the order in which they were added.
        let ranked = issues.enumerated().sorted { l, r in
            l.element.severity != r.element.severity ? l.element.severity > r.element.severity : l.offset < r.offset
        }.map(\.element)
        let check = PrintCheck(report: report, thinRegions: thin, minWallThickness: minWallThickness, issues: ranked)
        return (repaired, check)
    }

    private static func area(_ v: Double) -> String {
        String(format: v < 10 ? "%.1f" : "%.0f", v) + " mm²"
    }
}
