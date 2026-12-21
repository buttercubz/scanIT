import Foundation
import simd

/// Measurable geometric features of the part: flat faces and cylindrical surfaces (holes and bosses). With stable IDs
/// (`P1`, `C1`…) so that the user and the assistant can refer to them unambiguously.
public struct MeshFeatures: Codable, Sendable, Equatable {
    public struct Plane: Codable, Sendable, Equatable {
        public var id: String
        /// Unit normal (pointing out of the material).
        public var normal: Vector3
        /// Plane: normal · x = offset.
        public var offset: Double
        public var centroid: Vector3
        public var area: Double
        /// RMS deviation of the vertices from the fitted plane (flatness).
        public var flatnessRMS: Double
        public var triangleCount: Int
    }

    public struct Cylinder: Codable, Sendable, Equatable {
        public var id: String
        public var axis: Vector3
        /// Point on the axis at the center of the surface.
        public var center: Vector3
        public var radius: Double
        public var diameter: Double { 2 * radius }
        /// Length of the surface along the axis.
        public var length: Double
        /// Fraction of the circumference covered by the surface (1 = full cylinder).
        public var arcCoverage: Double
        /// `true` = hole (the normals face the axis); `false` = boss or solid shaft.
        public var isHole: Bool
        public var residualRMS: Double
        public var area: Double
        public var triangleCount: Int
    }

    public var planes: [Plane]
    public var cylinders: [Cylinder]
}

public enum FeatureExtractor {
    public struct Options: Sendable {
        /// Distance tolerance to the feature surface (mesh units: mm in the report).
        public var distanceTolerance = 0.3
        /// Maximum angle between a triangle's normal and the feature's.
        public var angleToleranceDegrees = 15.0
        /// Minimum area of a flat face, relative to the total area (avoids "faces" on organic surfaces).
        public var minPlaneRelativeArea = 0.01
        /// A small hole is little surface but it matters: lower relative threshold and an absolute minimum.
        public var minCylinderRelativeArea = 0.002
        public var minCylinderArea = 15.0
        /// Minimum angular coverage to accept a cylinder (0.33 = 120°).
        public var minCylinderArc = 0.33
        public var maxCylinderRelativeResidual = 0.04
        public var maxFeatures = 40
        /// Random candidates per feature and sample triangles to score them.
        public var candidates = 600
        public var scoringSample = 4000
        public var seed: UInt64 = 0x5CA7

        public init() {}
    }

    /// RANSAC over triangles (centroid + normal + area): in each round, plane candidates (1 triangle) and cylinder
    /// candidates (2 triangles: axis = n₁ × n₂) compete by inlier area; the best one is refined, keeps its largest
    /// connected component and is removed. Deterministic (fixed seed) → stable IDs.
    public static func extract(_ input: TriangleMesh, options: Options = Options()) -> MeshFeatures {
        extractLabeled(input, options: options).features
    }

    /// Same as `extract`, plus the feature of each triangle (−1 = none; 0…P−1 planes `P1…`; P… cylinders `C1…`), to color
    /// the mesh in renders.
    public static func extractLabeled(_ input: TriangleMesh, options: Options = Options()) -> (features: MeshFeatures, labels: [Int32]) {
        let b = input.bounds
        let mesh = MeshAnalyzer.welded(input, tolerance: max(Double(simd_length(b.max - b.min)) * 1e-5, 1e-9))
        let n = mesh.triangleCount
        guard n > 0 else { return (MeshFeatures(planes: [], cylinders: []), []) }
        let p = mesh.positions.map { SIMD3<Double>($0) }
        var normals = [SIMD3<Double>](repeating: .zero, count: n)
        var areas = [Double](repeating: 0, count: n)
        var centroids = [SIMD3<Double>](repeating: .zero, count: n)
        for t in 0..<n {
            let a = p[Int(mesh.indices[3 * t])], bb = p[Int(mesh.indices[3 * t + 1])], c = p[Int(mesh.indices[3 * t + 2])]
            let cr = simd_cross(bb - a, c - a)
            let l = simd_length(cr)
            areas[t] = l / 2
            normals[t] = l > 0 ? cr / l : .zero
            centroids[t] = (a + bb + c) / 3
        }
        let totalArea = areas.reduce(0, +)
        let minPlaneArea = totalArea * options.minPlaneRelativeArea
        let minCylinderArea = max(totalArea * options.minCylinderRelativeArea, options.minCylinderArea)
        let minArea = min(minPlaneArea, minCylinderArea)
        let adjacency = triangleAdjacency(mesh)
        var planeRegions: [[Int]] = []
        var cylinderRegions: [[Int]] = []
        let cosTol = cos(options.angleToleranceDegrees * .pi / 180)
        let sinTol = sin(options.angleToleranceDegrees * .pi / 180)
        let eps = options.distanceTolerance
        var rng = SplitMix(seed: options.seed)

        enum Candidate {
            case plane(normal: SIMD3<Double>, point: SIMD3<Double>)
            case cylinder(axis: SIMD3<Double>, point: SIMD3<Double>, radius: Double)
        }
        func isInlier(_ t: Int, _ c: Candidate) -> Bool {
            switch c {
            case .plane(let nn, let pt):
                return simd_dot(normals[t], nn) >= cosTol && abs(simd_dot(centroids[t] - pt, nn)) <= eps
            case .cylinder(let axis, let pt, let r):
                let d = centroids[t] - pt
                let radial = d - simd_dot(d, axis) * axis
                let dist = simd_length(radial)
                guard dist > 1e-12, abs(dist - r) <= eps, abs(simd_dot(normals[t], axis)) <= sinTol else { return false }
                return abs(simd_dot(normals[t], radial / dist)) >= cosTol
            }
        }

        var alive = [Bool](repeating: true, count: n)
        for t in 0..<n where areas[t] <= 0 { alive[t] = false }
        var planes: [MeshFeatures.Plane] = []
        var cylinders: [MeshFeatures.Cylinder] = []
        var failures = 0
        while planes.count + cylinders.count < options.maxFeatures, failures < 3 {
            let remaining = (0..<n).filter { alive[$0] }
            let remainingArea = remaining.reduce(0) { $0 + areas[$1] }
            guard remainingArea >= minArea, remaining.count >= 3 else { break }
            // Area-weighted sampling for seeds and for scoring.
            var cumulative: [Double] = []
            cumulative.reserveCapacity(remaining.count)
            var acc = 0.0
            for t in remaining { acc += areas[t]; cumulative.append(acc) }
            func pick() -> Int {
                let x = rng.unit() * acc
                var lo = 0, hi = cumulative.count - 1
                while lo < hi { let mid = (lo + hi) / 2; if cumulative[mid] < x { lo = mid + 1 } else { hi = mid } }
                return remaining[lo]
            }
            let sample = (0..<min(options.scoringSample, remaining.count * 2)).map { _ in pick() }

            /// Second triangle for a cylinder candidate, taken from around the first one (bounded BFS). With two seeds
            /// picked at random over the whole mesh, a small hole almost never gets both at once.
            func neighbor(of t1: Int) -> Int? {
                var queue = [t1]
                var seen: Set<Int> = [t1]
                var head = 0
                while head < queue.count, queue.count < 160 {
                    let t = queue[head]
                    head += 1
                    for u in adjacency[t] where alive[u] && !seen.contains(u) {
                        seen.insert(u)
                        queue.append(u)
                    }
                }
                let usable = queue.dropFirst().filter { simd_length(simd_cross(normals[t1], normals[$0])) > 0.3 }
                guard !usable.isEmpty else { return nil }
                return usable[usable.startIndex + min(usable.count - 1, Int(rng.unit() * Double(usable.count)))]
            }

            var scored: [(candidate: Candidate, score: Double)] = []
            for k in 0..<options.candidates {
                let t1 = pick()
                let candidate: Candidate
                if k % 2 == 0 {
                    candidate = .plane(normal: normals[t1], point: centroids[t1])
                } else {
                    // Alternates a global seed (large cylinders) and a local one (small holes and bosses).
                    guard let t2 = k % 4 == 1 ? pick() : neighbor(of: t1) else { continue }
                    let axisRaw = simd_cross(normals[t1], normals[t2])
                    let la = simd_length(axisRaw)
                    guard la > 0.2 else { continue }
                    let axis = axisRaw / la
                    // Intersection of the normal lines projected onto the plane perpendicular to the axis.
                    func proj(_ v: SIMD3<Double>) -> SIMD3<Double> { v - simd_dot(v, axis) * axis }
                    let c1 = proj(centroids[t1]), c2 = proj(centroids[t2])
                    let n1 = simd_normalize(proj(normals[t1])), n2 = simd_normalize(proj(normals[t2]))
                    // c1 + s·n1 = c2 + u·n2  → least squares in 3D (the lines are coplanar).
                    let w0 = c1 - c2
                    let bdot = simd_dot(n1, n2), d1 = simd_dot(n1, w0), e1 = simd_dot(n2, w0)
                    let den = 1 - bdot * bdot
                    guard den > 1e-6 else { continue }
                    let sParam = (bdot * e1 - d1) / den
                    let center = c1 + sParam * n1
                    let r = (simd_distance(c1, center) + simd_distance(c2, center)) / 2
                    guard r > eps, r < Double(simd_length(b.max - b.min)) else { continue }
                    candidate = .cylinder(axis: axis, point: center, radius: r)
                }
                // The sample is already weighted by area: each hit counts as 1 (adding the area would count it twice, and
                // the region with the largest triangles would win, not the one with the most surface).
                let score = sample.reduce(0.0) { isInlier($1, candidate) ? $0 + 1 : $0 }
                if score > 0 { scored.append((candidate, score)) }
            }
            // They are validated from best to worst: the favorite failing validation does not prevent finding the next one.
            let ranked = scored.indices.sorted { scored[$0].score != scored[$1].score ? scored[$0].score > scored[$1].score : $0 < $1 }

            // Inliers over the whole mesh → largest connected component → refit → another inlier pass.
            func component(_ c: Candidate) -> [Int] {
                largestComponent(remaining.filter { isInlier($0, c) }, adjacency: adjacency)
            }
            var region: [Int] = []
            var accepted = false
            for index in ranked.prefix(12) {
                let (winner, score) = scored[index]
                // Area estimated from the sample: below half the minimum it is not worth the full validation.
                if score / Double(sample.count) * remainingArea < 0.5 * minArea { break }
                region = component(winner)
                switch winner {
            case .plane:
                guard region.reduce(0, { $0 + areas[$1] }) >= minPlaneArea else { break }
                let fit = fitPlane(region, mesh: mesh, p: p, normals: normals, areas: areas)
                region = component(.plane(normal: fit.normal.simd, point: fit.centroid.simd))
                if region.reduce(0, { $0 + areas[$1] }) >= minPlaneArea {
                    planes.append(fitPlane(region, mesh: mesh, p: p, normals: normals, areas: areas))
                    planeRegions.append(region)
                    accepted = true
                }
            case .cylinder:
                guard region.count >= 6, region.reduce(0, { $0 + areas[$1] }) >= minCylinderArea,
                      let fit = fitCylinder(region, mesh: mesh, p: p, normals: normals, areas: areas, options: options) else { break }
                region = component(.cylinder(axis: fit.axis.simd, point: fit.center.simd, radius: fit.radius))
                if region.count >= 6, region.reduce(0, { $0 + areas[$1] }) >= minCylinderArea,
                   let refit = fitCylinder(region, mesh: mesh, p: p, normals: normals, areas: areas, options: options) {
                    cylinders.append(refit)
                    cylinderRegions.append(region)
                    accepted = true
                }
                }
                if accepted { break }
            }
            if accepted {
                for t in region { alive[t] = false }
                failures = 0
            } else {
                failures += 1
            }
        }

        let planeOrder = planes.indices.sorted { planes[$0].area > planes[$1].area }
        let cylinderOrder = cylinders.indices.sorted { cylinders[$0].area > cylinders[$1].area }
        var labels = [Int32](repeating: -1, count: n)
        for (rank, i) in planeOrder.enumerated() { for t in planeRegions[i] { labels[t] = Int32(rank) } }
        for (rank, i) in cylinderOrder.enumerated() { for t in cylinderRegions[i] { labels[t] = Int32(planes.count + rank) } }
        var sortedPlanes = planeOrder.map { planes[$0] }
        for i in sortedPlanes.indices { sortedPlanes[i].id = "P\(i + 1)" }
        var sortedCylinders = cylinderOrder.map { cylinders[$0] }
        for i in sortedCylinders.indices { sortedCylinders[i].id = "C\(i + 1)" }
        return (MeshFeatures(planes: sortedPlanes, cylinders: sortedCylinders), labels)
    }

    static func largestComponent(_ tris: [Int], adjacency: [[Int]]) -> [Int] {
        let set = Set(tris)
        var seen = Set<Int>()
        var best: [Int] = []
        for start in tris where !seen.contains(start) {
            var comp = [start]
            seen.insert(start)
            var head = 0
            while head < comp.count {
                let t = comp[head]; head += 1
                for u in adjacency[t] where set.contains(u) && !seen.contains(u) {
                    seen.insert(u)
                    comp.append(u)
                }
            }
            if comp.count > best.count { best = comp }
        }
        return best
    }

    // MARK: - Measurements between features

    /// Distance between two nearly parallel flat faces (thickness). `nil` if they are more than `maxAngle` degrees apart.
    public static func distance(between a: MeshFeatures.Plane, and b: MeshFeatures.Plane, maxAngleDegrees: Double = 5) -> Double? {
        let na = a.normal.simd, nb = b.normal.simd
        let c = abs(simd_dot(na, nb))
        guard c >= cos(maxAngleDegrees * .pi / 180) else { return nil }
        // Distance between the centroids measured along the mean normal (robust to small tilts).
        let n = simd_normalize(simd_dot(na, nb) >= 0 ? na + nb : na - nb)
        return abs(simd_dot(a.centroid.simd - b.centroid.simd, n))
    }

    // MARK: - Fits

    private static func regionVertices(_ region: [Int], mesh: TriangleMesh) -> [Int] {
        var set = Set<Int>()
        for t in region { for k in 0..<3 { set.insert(Int(mesh.indices[3 * t + k])) } }
        return set.sorted() // fixed order: a Set's order varies between processes and would change the floating-point sums
    }

    static func fitPlane(_ region: [Int], mesh: TriangleMesh, p: [SIMD3<Double>], normals: [SIMD3<Double>],
                         areas: [Double]) -> MeshFeatures.Plane {
        let verts = regionVertices(region, mesh: mesh).map { p[$0] }
        let c = verts.reduce(.zero, +) / Double(verts.count)
        var cov = simd_double3x3(0)
        for v in verts { let d = v - c; cov += simd_double3x3(columns: (d * d.x, d * d.y, d * d.z)) }
        let (values, vectors) = symmetricEigen3(cov)
        var normal = vectors[values.indices.min { values[$0] < values[$1] }!]
        let meanN = region.reduce(SIMD3<Double>.zero) { $0 + normals[$1] * areas[$1] }
        if simd_dot(normal, meanN) < 0 { normal = -normal }
        let offset = simd_dot(normal, c)
        let rms = sqrt(verts.reduce(0) { $0 + pow(simd_dot($1, normal) - offset, 2) } / Double(verts.count))
        return MeshFeatures.Plane(id: "", normal: Vector3(x: normal.x, y: normal.y, z: normal.z), offset: offset,
                                  centroid: Vector3(x: c.x, y: c.y, z: c.z), area: region.reduce(0) { $0 + areas[$1] },
                                  flatnessRMS: rms, triangleCount: region.count)
    }

    static func fitCylinder(_ region: [Int], mesh: TriangleMesh, p: [SIMD3<Double>], normals: [SIMD3<Double>],
                            areas: [Double], options: Options) -> MeshFeatures.Cylinder? {
        // Axis: a cylinder's normals are perpendicular to the axis → direction of minimum variance of the normals.
        var cov = simd_double3x3(0)
        for t in region { let nn = normals[t] * sqrt(areas[t]); cov += simd_double3x3(columns: (nn * nn.x, nn * nn.y, nn * nn.z)) }
        let (values, vectors) = symmetricEigen3(cov)
        let order = values.indices.sorted { values[$0] < values[$1] }
        // A truly curved surface has normals spread in two directions (not nearly constant).
        guard values[order[1]] > 0.05 * values[order[2]] else { return nil }
        let axis = simd_normalize(vectors[order[0]])
        // Orthonormal basis of the plane perpendicular to the axis.
        let helper: SIMD3<Double> = abs(axis.x) < 0.9 ? [1, 0, 0] : [0, 1, 0]
        let u = simd_normalize(simd_cross(axis, helper)), w = simd_cross(axis, u)
        let verts = regionVertices(region, mesh: mesh).map { p[$0] }
        let pts2 = verts.map { SIMD2(simd_dot($0, u), simd_dot($0, w)) }
        guard var (center, radius) = fitCircle(pts2), radius > 0 else { return nil }
        (center, radius) = refineCircle(pts2, center: center, radius: radius)
        let residuals = pts2.map { simd_distance($0, center) - radius }
        let rms = sqrt(residuals.reduce(0) { $0 + $1 * $1 } / Double(residuals.count))
        guard rms <= max(0.05, options.maxCylinderRelativeResidual * radius) else { return nil }

        // Angular coverage (36 sectors) and direction of the normals. Each triangle marks every sector its vertices span:
        // counting only the centroid, a full 12-facet cylinder gave 67% of arc.
        var sectorHit = [Bool](repeating: false, count: 36)
        var towardAxis = 0.0, total = 0.0
        // Area-weighted regression of the normal's tilt relative to the axis against the axial position.
        var sh = 0.0, sn = 0.0, shh = 0.0, shn = 0.0, snn = 0.0
        for t in region {
            let corners = (0..<3).map { p[Int(mesh.indices[3 * t + $0])] }
            let c3 = corners.reduce(.zero, +) / 3
            let c2 = SIMD2(simd_dot(c3, u), simd_dot(c3, w)) - center
            let angle = atan2(c2.y, c2.x)
            var lo = 0.0, hi = 0.0
            for v in corners {
                let q = SIMD2(simd_dot(v, u), simd_dot(v, w)) - center
                var d = atan2(q.y, q.x) - angle
                while d > .pi { d -= 2 * .pi }
                while d <= -.pi { d += 2 * .pi }
                lo = min(lo, d)
                hi = max(hi, d)
            }
            let first = Int(((angle + lo + .pi) / (2 * .pi) * 36).rounded(.down))
            let last = Int(((angle + hi + .pi) / (2 * .pi) * 36).rounded(.down))
            for s in first...max(first, last) { sectorHit[((s % 36) + 36) % 36] = true }
            let radial = simd_normalize(c2.x * u + c2.y * w)
            towardAxis += -simd_dot(normals[t], radial) * areas[t]
            total += areas[t]
            let h = simd_dot(c3, axis), tilt = simd_dot(normals[t], axis), wgt = areas[t]
            sh += wgt * h; sn += wgt * tilt; shh += wgt * h * h; shn += wgt * h * tilt; snn += wgt * tilt * tilt
        }
        let arc = Double(sectorHit.filter { $0 }.count) / 36
        guard arc >= options.minCylinderArc else { return nil }
        let heights = verts.map { simd_dot($0, axis) }
        let hMin = heights.min()!, hMax = heights.max()!
        // A band of a sphere (or a torus) also fits as a short cylinder, but its normals tilt toward the axis
        // systematically along it. In a cylinder that tilt is noise with no trend.
        if total > 0 {
            let varH = shh / total - pow(sh / total, 2), varN = snn / total - pow(sn / total, 2)
            let cov = shn / total - (sh / total) * (sn / total)
            if varH > 1e-12, varN > 1e-12, abs(cov / varH) * (hMax - hMin) > 0.15, cov * cov / (varH * varN) > 0.6 { return nil }
        }
        let centerPoint = center.x * u + center.y * w + axis * ((hMin + hMax) / 2)
        return MeshFeatures.Cylinder(
            id: "", axis: Vector3(x: axis.x, y: axis.y, z: axis.z),
            center: Vector3(x: centerPoint.x, y: centerPoint.y, z: centerPoint.z),
            radius: radius, length: hMax - hMin, arcCoverage: arc, isHole: towardAxis > 0,
            residualRMS: rms, area: total, triangleCount: region.count)
    }

    /// Algebraic circle fit (Kåsa): x² + y² + D x + E y + F = 0.
    static func fitCircle(_ pts: [SIMD2<Double>]) -> (SIMD2<Double>, Double)? {
        guard pts.count >= 3 else { return nil }
        var a = [[Double]](repeating: [0, 0, 0], count: 3)
        var b = [Double](repeating: 0, count: 3)
        for q in pts {
            let row = [q.x, q.y, 1.0], rhs = -(q.x * q.x + q.y * q.y)
            for i in 0..<3 { b[i] += row[i] * rhs; for j in 0..<3 { a[i][j] += row[i] * row[j] } }
        }
        guard let s = MarkerScaleEstimator.solve(a, b) else { return nil }
        let c = SIMD2(-s[0] / 2, -s[1] / 2)
        let r2 = simd_length_squared(c) - s[2]
        return r2 > 0 ? (c, sqrt(r2)) : nil
    }

    /// Geometric refinement (Gauss–Newton) of the circle: the algebraic fit biases the radius with noise or short arcs.
    static func refineCircle(_ pts: [SIMD2<Double>], center: SIMD2<Double>, radius: Double) -> (SIMD2<Double>, Double) {
        var c = center, r = radius
        for _ in 0..<20 {
            var jtj = [[Double]](repeating: [0, 0, 0], count: 3)
            var jtr = [Double](repeating: 0, count: 3)
            for q in pts {
                let d = q - c
                let dist = simd_length(d)
                guard dist > 1e-12 else { continue }
                let res = dist - r
                let j = [-d.x / dist, -d.y / dist, -1.0]
                for i in 0..<3 { jtr[i] += j[i] * res; for k in 0..<3 { jtj[i][k] += j[i] * j[k] } }
            }
            guard let step = MarkerScaleEstimator.solve(jtj, jtr.map { -$0 }) else { break }
            c += SIMD2(step[0], step[1])
            r += step[2]
            if abs(step[0]) + abs(step[1]) + abs(step[2]) < 1e-12 { break }
        }
        return (c, r)
    }

    /// Eigenvalues/eigenvectors of a symmetric 3×3 matrix (Jacobi).
    static func symmetricEigen3(_ m: simd_double3x3) -> ([Double], [SIMD3<Double>]) {
        let rows = (0..<3).map { i in (0..<3).map { j in m[j][i] } }
        let (values, vectors) = MarkerScaleEstimator.jacobiEigen(rows)
        return (values, vectors.map { SIMD3($0[0], $0[1], $0[2]) })
    }

    /// Neighboring triangles by shared edge.
    public static func triangleAdjacency(_ mesh: TriangleMesh) -> [[Int]] {
        var byEdge: [UInt64: [Int]] = [:]
        for t in 0..<mesh.triangleCount {
            for k in 0..<3 {
                let a = mesh.indices[3 * t + k], b = mesh.indices[3 * t + (k + 1) % 3]
                byEdge[MeshAnalyzer.key(a, b), default: []].append(t)
            }
        }
        var adjacency = [[Int]](repeating: [], count: mesh.triangleCount)
        for tris in byEdge.values where tris.count >= 2 {
            for a in tris { for b in tris where a != b { adjacency[a].append(b) } }
        }
        // A Dictionary's order varies between processes: it is sorted so that the result is deterministic.
        return adjacency.map { $0.sorted() }
    }
}

/// Reproducible pseudorandom generator (SplitMix64).
struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
}
