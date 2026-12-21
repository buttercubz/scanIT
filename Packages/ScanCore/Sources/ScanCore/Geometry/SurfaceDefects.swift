import Foundation
import simd

/// Local surface defects: bumps, dents and holes, with where they are and how big they are, so that the assistant (or
/// whoever) sees them and fixes them one by one with `MeshEdit`.
///
/// The reference is the mesh itself smoothed while respecting sharp edges (neighbors are only averaged if their normals are
/// similar): a bump or a dent of a few millimeters goes away with smoothing and remains as a difference; an edge or a flat
/// face does not. Very thin parts (a cable) also shrink when smoothed and may come out as a "bump": they need a look.
public enum SurfaceDefects {
    public enum Kind: String, Codable, Sendable {
        case bump, pit, hole

        public var displayName: String {
            switch self {
            case .bump: "bump"
            case .pit: "dent"
            case .hole: "hole"
            }
        }
    }

    public struct Defect: Codable, Sendable, Equatable {
        public var id: String
        public var kind: Kind
        /// Center (mm, mesh frame).
        public var center: [Double]
        /// Approximate radius of the area (mm).
        public var radius: Double
        /// Maximum height (+, bump) or depth (−, dent) relative to the smoothed surface (mm); perimeter for holes.
        public var height: Double
        public var area: Double
        /// Mean normal of the area.
        public var normal: [Double]
        /// The surrounding surface is flat: it is fixed by flattening against it.
        public var onFlatFace: Bool

        public var text: String {
            let c = center.map { String(format: "%.1f", $0) }.joined(separator: ", ")
            if kind == .hole {
                return String(format: "%@ hole: perimeter %.1f mm, center (%@)", id, height, c)
            }
            return String(format: "%@ %@ of %.2f mm, Ø %.1f mm (%.0f mm²), center (%@)%@", id, kind.displayName, abs(height),
                          2 * radius, area, c, onFlatFace ? ", on a flat face" : "")
        }
    }

    public struct Options: Sendable {
        /// Radius of the reference (mm): defects up to ~half this size show up well.
        public var scale = 8.0
        /// Minimum deviation to count (mm), besides 4 times the mesh's typical noise.
        public var minHeight = 0.25
        public var minArea = 2.0
        /// Angle between normals beyond which two neighbors are not averaged (sharp edge).
        public var featureAngleDegrees = 35.0
        public var maxDefects = 20

        public init() {}
    }

    /// Defects sorted from most to least severe, and the deviation of each vertex (mm, + outward).
    public static func find(_ mesh: TriangleMesh, options: Options = Options()) -> (defects: [Defect], deviation: [Double]) {
        let topo = Topology(mesh)
        guard topo.count > 0 else { return ([], []) }
        let normals = topo.vertexNormals
        // Deviation of each vertex from the surface its neighbors form (robust fit: the defect does not count).
        let deviation = topo.robustDeviation(radius: options.scale, featureAngle: options.featureAngleDegrees)
        let sorted = deviation.map(abs).sorted()
        let mad = sorted[sorted.count / 2]
        let threshold = max(options.minHeight, 4 * 1.4826 * mad)

        var defects: [Defect] = []
        var seen = [Bool](repeating: false, count: topo.count)
        // The base cap (lowest flat face, looking down) is added by the crop: it is not scanned surface.
        if let lowest = topo.positions.map(\.z).min() {
            for i in 0..<topo.count where topo.positions[i].z - lowest < 0.05 && topo.normal(at: i).z < -0.5 { seen[i] = true }
        }
        let area = topo.vertexAreas()
        for start in 0..<topo.count where !seen[start] && abs(deviation[start]) > threshold {
            let sign = deviation[start] > 0
            var stack = [start], region: [Int] = []
            seen[start] = true
            while let v = stack.popLast() {
                region.append(v)
                // The area goes on as long as the deviation has the same sign and exceeds half the threshold.
                for w in topo.neighbors[v] where !seen[w] && (deviation[w] > 0) == sign && abs(deviation[w]) > threshold / 2 {
                    seen[w] = true
                    stack.append(w)
                }
            }
            let a = region.map { area[$0] }.reduce(0, +)
            let peak = region.map { abs(deviation[$0]) }.max() ?? 0
            guard a >= options.minArea, peak > threshold else { continue }
            let weights = region.map { abs(deviation[$0]) }
            let total = weights.reduce(0, +)
            let center = zip(region, weights).map { topo.positions[$0.0] * $0.1 }.reduce(.zero, +) / max(total, 1e-12)
            let radius = max(0.5, region.map { simd_distance(topo.positions[$0], center) }.max() ?? 0)
            let n = simd_normalize(region.map { normals[$0] }.reduce(.zero, +))
            defects.append(Defect(id: "", kind: sign ? .bump : .pit, center: [center.x, center.y, center.z], radius: radius,
                                  height: sign ? peak : -peak, area: a, normal: [n.x, n.y, n.z],
                                  onFlatFace: topo.isFlat(around: center, normal: n, inner: radius, outer: radius * 1.8 + 1)))
        }
        defects.sort { abs($0.height) * $0.area.squareRoot() > abs($1.height) * $1.area.squareRoot() }
        defects = Array(defects.prefix(options.maxDefects))
        // Holes (open borders).
        for hole in MeshAnalyzer.analyze(mesh).holes {
            defects.append(Defect(id: "", kind: .hole, center: [hole.centroid.x, hole.centroid.y, hole.centroid.z],
                                  radius: hole.perimeter / (2 * .pi), height: hole.perimeter, area: hole.area,
                                  normal: [hole.normal.x, hole.normal.y, hole.normal.z], onFlatFace: false))
        }
        for i in defects.indices { defects[i].id = "S\(i + 1)" }
        // Deviation per original vertex (for the color map).
        return (defects, topo.original.map { deviation[$0] })
    }
}

extension SurfaceDefects {
    /// Maximum deviation (mm) within an area: only its vertices are computed (fast, for before and after).
    public static func worstDeviation(_ mesh: TriangleMesh, center c: SIMD3<Double>, radius: Double, options: Options = Options()) -> Double {
        let topo = Topology(mesh)
        let dev = topo.robustDeviation(radius: options.scale, featureAngle: options.featureAngleDegrees,
                                       only: { simd_distance(topo.positions[$0], c) <= radius })
        return (0..<topo.count).filter { simd_distance(topo.positions[$0], c) <= radius }.map { abs(dev[$0]) }.max() ?? 0
    }
}

/// A local touch-up of the printed mesh, stored in the preparation (`PrintPrep.meshEdits`) so that the STL, the viewer and
/// the 3MF always come out the same and it can be undone. Coordinates in mm, in the STL frame.
public struct MeshEdit: Codable, Sendable, Hashable {
    public enum Operation: String, Codable, Sendable, CaseIterable {
        /// Smooth the area without rounding sharp edges (bumps and dents on curved surfaces, ripples).
        case smooth
        /// Take the area to the plane of the surrounding face (a dent or a bump on a flat face).
        case flatten
        /// Cap holes of up to `size` mm of perimeter (across the whole part).
        case fillHoles = "fill_holes"
        /// Part of revolution: bring a large dent back to roundness, taking what is sunk outward up to the radius of the
        /// healthy part of each section (85th percentile of the radius at that height).
        case round
        /// Take the area exactly to a cylinder (`axis`, `radius`): a perfect hole or boss.
        case cylinder
    }

    public var operation: Operation
    public var center: [Double]
    /// Radius of the area (mm); in `fillHoles`, maximum perimeter.
    public var size: Double
    /// 0…1: how much is smoothed.
    public var strength: Double
    /// `flatten` against an exact plane (normal x, y, z and offset: n · p = d), e.g. that of a detected face.
    public var plane: [Double]?
    /// `cylinder`: point and direction of the axis (6 values) and radius (mm).
    public var axis: [Double]?
    public var radius: Double?
    /// Exact shape that is refitted to the mesh when applied (flat face or cylinder): if the reconstruction changes
    /// (processing again leaves it half a millimeter different), the plane or the cylinder is measured again on the new
    /// mesh instead of imposing the old position. `fixedRadius`: the radius is a dimension (it is not refitted).
    public var refit: Bool?
    public var fixedRadius: Bool?
    /// Reconstruction it was made on (to warn if it is now a different one).
    public var reconstruction: String?

    /// Maximum distance to a face's exact plane to count as part of it (mm).
    public static let facePlaneTolerance = 1.5

    public init(operation: Operation, center: [Double], size: Double, strength: Double = 1, plane: [Double]? = nil,
                axis: [Double]? = nil, radius: Double? = nil) {
        self.operation = operation
        self.center = center
        self.size = size
        self.strength = strength
        self.plane = plane
        self.axis = axis
        self.radius = radius
    }

    public var text: String {
        let c = center.map { String(format: "%.1f", $0) }.joined(separator: ", ")
        switch operation {
        case .smooth: return String(format: "smooth Ø %.1f mm at (%@)", 2 * size, c)
        case .flatten: return String(format: "flatten Ø %.1f mm at (%@)", 2 * size, c)
        case .fillHoles: return String(format: "cap holes of up to %.0f mm of perimeter", size)
        case .round: return String(format: "round Ø %.1f mm at (%@)", 2 * size, c)
        case .cylinder: return String(format: "exact cylinder of Ø %.2f mm at (%@)", 2 * (radius ?? 0), c)
        }
    }

    /// Applies the touch-up. Returns the mesh and how many vertices were moved (or holes capped).
    public func apply(to mesh: TriangleMesh) -> (mesh: TriangleMesh, changed: Int) {
        switch operation {
        case .fillHoles:
            var o = MeshRepair.Options()
            o.maxHolePerimeter = max(1, size)
            let r = MeshRepair.repair(mesh, options: o)
            return (r.mesh, r.report.filledHoles.count)
        case .round:
            return round(mesh)
        case .cylinder:
            return exactCylinder(mesh)
        case .smooth, .flatten:
            guard center.count == 3, size > 0 else { return (mesh, 0) }
            let c = SIMD3(center[0], center[1], center[2])
            let topo = Topology(mesh)
            // Weight 1 up to 60% of the radius, falling smoothly to 0 at the border (no step).
            @Sendable func weight(_ p: SIMD3<Double>) -> Double {
                let d = simd_distance(p, c) / size
                if d >= 1 { return 0 }
                if d <= 0.6 { return 1 }
                let t = (1 - d) / 0.4
                return t * t * (3 - 2 * t)
            }
            var target = topo.positions
            if operation == .smooth {
                // To the surface the neighbors form (robust fit that does not count the defect); two passes.
                let s = min(1, max(0.05, strength))
                let scale = max(3 * topo.medianEdge, size)
                var current = topo
                for _ in 0..<2 {
                    let dev = current.robustDeviation(radius: scale, featureAngle: 35, only: { weight(topo.positions[$0]) > 0 })
                    for i in 0..<current.count where weight(topo.positions[i]) > 0 {
                        current.positions[i] -= dev[i] * s * current.normal(at: i)
                    }
                }
                target = current.positions
            } else {
                var exact = plane.flatMap { q -> (point: SIMD3<Double>, normal: SIMD3<Double>)? in
                    guard q.count == 4 else { return nil }
                    let n = simd_normalize(SIMD3(q[0], q[1], q[2]))
                    return (n * q[3], n)
                }
                if refit == true, let e = exact { exact = Self.refitPlane(topo, near: c, size: size, guess: e) ?? e }
                guard let plane = exact ?? topo.surroundingPlane(center: c, inner: size, outer: size * 1.8 + 1) else { return (mesh, 0) }
                // Only what is ON that face: it faces the same way and is close to its plane. Another parallel face (the
                // cap of a boss 14 mm higher) is not touched: flattening it against this one deformed the part.
                let tolerance = exact != nil ? Self.facePlaneTolerance : max(2.0, 0.5 * size)
                for i in 0..<topo.count where weight(topo.positions[i]) > 0 {
                    let p = topo.positions[i]
                    let d = simd_dot(p - plane.point, plane.normal)
                    guard simd_dot(topo.normal(at: i), plane.normal) > 0.5, abs(d) <= tolerance else { continue }
                    target[i] = p - d * plane.normal
                }
            }
            var out = mesh
            var changed = 0
            for (k, rep) in topo.original.enumerated() {
                let w = weight(topo.positions[rep])
                guard w > 0 else { continue }
                let p = topo.positions[rep] + (target[rep] - topo.positions[rep]) * w
                if simd_distance(p, topo.positions[rep]) > 1e-6 {
                    out.positions[k] = SIMD3<Float>(p)
                    changed += 1
                }
            }
            return (out, changed)
        }
    }
}

extension MeshEdit {
    /// How far what this touch-up touches is from the ideal shape (exact plane or cylinder): RMS and maximum in mm.
    public func conformance(in mesh: TriangleMesh) -> (rms: Double, max: Double, count: Int)? {
        guard center.count == 3 else { return nil }
        let c = SIMD3(center[0], center[1], center[2])
        let topo = Topology(mesh)
        var d: [Double] = []
        for i in 0..<topo.count where simd_distance(topo.positions[i], c) <= size {
            let q = topo.positions[i]
            if operation == .flatten, let pl = plane, pl.count == 4 {
                let n = simd_normalize(SIMD3(pl[0], pl[1], pl[2]))
                let e = simd_dot(n, q) - pl[3]
                guard simd_dot(topo.normal(at: i), n) > 0.5, abs(e) <= Self.facePlaneTolerance else { continue }
                d.append(e)
            } else if operation == .cylinder, let a = axis, a.count == 6, let radius {
                let point = SIMD3(a[0], a[1], a[2]), dir = simd_normalize(SIMD3(a[3], a[4], a[5]))
                let w = q - point
                let r = simd_length(w - simd_dot(w, dir) * dir)
                guard abs(simd_dot(topo.normal(at: i), dir)) < 0.75, abs(r - radius) < max(1.5, radius * 0.25) else { continue }
                d.append(r - radius)
            } else {
                return nil
            }
        }
        guard !d.isEmpty else { return nil }
        return ((d.map { $0 * $0 }.reduce(0, +) / Double(d.count)).squareRoot(), d.map(abs).max() ?? 0, d.count)
    }

    /// The face's plane on this mesh, starting from the stored one: the nearby vertices that face the same way (less than 3
    /// mm away, in case the reconstruction moved), and the median of their distance as the new offset.
    static func refitPlane(_ topo: Topology, near c: SIMD3<Double>, size: Double,
                           guess: (point: SIMD3<Double>, normal: SIMD3<Double>)) -> (point: SIMD3<Double>, normal: SIMD3<Double>)? {
        var d: [Double] = []
        for i in 0..<topo.count where simd_distance(topo.positions[i], c) <= size && simd_dot(topo.normal(at: i), guess.normal) > 0.8 {
            let e = simd_dot(topo.positions[i] - guess.point, guess.normal)
            if abs(e) < 3 { d.append(e) }
        }
        guard d.count >= 12 else { return nil }
        d.sort()
        return (guess.point + d[d.count / 2] * guess.normal, guess.normal)
    }

    /// `cylinder`: the vertices of the area whose normal is radial (not the caps or neighboring faces) go to the exact
    /// radius.
    func exactCylinder(_ mesh: TriangleMesh) -> (mesh: TriangleMesh, changed: Int) {
        guard let a = axis, a.count == 6, var radius, radius > 0, center.count == 3, size > 0 else { return (mesh, 0) }
        var point = SIMD3(a[0], a[1], a[2])
        let dir = simd_normalize(SIMD3(a[3], a[4], a[5]))
        let c = SIMD3(center[0], center[1], center[2])
        let topo = Topology(mesh)
        // Refit to this mesh: center of the axis (least-squares circle in the perpendicular plane) and, if the radius is
        // not a dimension, the radius too (median).
        if refit == true {
            let helper: SIMD3<Double> = abs(dir.x) < 0.9 ? [1, 0, 0] : [0, 1, 0]
            let u = simd_normalize(simd_cross(helper, dir)), v = simd_cross(dir, u)
            var pts: [SIMD2<Double>] = []
            for i in 0..<topo.count where simd_distance(topo.positions[i], c) <= size {
                let q = topo.positions[i] - point
                let r = simd_length(q - simd_dot(q, dir) * dir)
                guard abs(simd_dot(topo.normal(at: i), dir)) < 0.75, abs(r - radius) < max(2, radius * 0.3) else { continue }
                pts.append(SIMD2(simd_dot(q, u), simd_dot(q, v)))
            }
            if pts.count >= 12, let center2 = RevolutionFit.circleCenter(pts) {
                point += center2.x * u + center2.y * v
                if fixedRadius != true {
                    let rs = pts.map { simd_length($0 - center2) }.sorted()
                    radius = rs[rs.count / 2]
                }
            }
        }
        var out = mesh
        var changed = 0
        for (k, rep) in topo.original.enumerated() {
            let p = topo.positions[rep]
            guard simd_distance(p, c) <= size else { continue }
            let v = p - point
            let radial = v - simd_dot(v, dir) * dir
            let r = simd_length(radial)
            guard r > 1e-9, abs(simd_dot(topo.normal(at: rep), dir)) < 0.75, abs(r - radius) < max(1.5, radius * 0.25) else { continue }
            out.positions[k] = SIMD3<Float>(p + radial / r * (radius - r))
            changed += 1
        }
        return (out, changed)
    }

    /// `round`: the part's axis (`RevolutionFit`), and in each 1 mm slice the radius of its healthy part (85th percentile:
    /// dents sink in). What is sunk inside the area comes out to that radius, with a smooth falloff at the border.
    func round(_ mesh: TriangleMesh) -> (mesh: TriangleMesh, changed: Int) {
        guard center.count == 3, size > 0, let fit = RevolutionFit.detect(mesh) else { return (mesh, 0) }
        let c = SIMD3(center[0], center[1], center[2])
        let d = fit.direction
        let p = mesh.positions.map { SIMD3<Double>($0) }
        let h = p.map { simd_dot($0 - fit.point, d) }
        let radial = zip(p, h).map { $0 - fit.point - $1 * d }
        let r = radial.map { simd_length($0) }
        guard let lo = h.min(), let hi = h.max(), hi > lo else { return (mesh, 0) }
        let slice = 2.0
        let n = max(1, Int(((hi - lo) / slice).rounded(.up)))
        func bin(_ x: Double) -> Int { min(n - 1, max(0, Int((x - lo) / slice))) }
        var bins = [[Double]](repeating: [], count: n)
        for i in p.indices { bins[bin(h[i])].append(r[i]) }
        let envelope: [Double?] = bins.map { b in
            guard b.count >= 12 else { return nil }
            let s = b.sorted()
            return s[Int(Double(s.count - 1) * 0.85)]
        }
        // Smooth outline along the axis (median of 7 slices, 14 mm).
        let target: [Double?] = (0..<n).map { i in
            let w = (max(0, i - 3)...min(n - 1, i + 3)).compactMap { envelope[$0] }.sorted()
            return w.isEmpty ? nil : w[w.count / 2]
        }
        func weight(_ q: SIMD3<Double>) -> Double {
            let x = simd_distance(q, c) / size
            if x >= 1 { return 0 }
            if x <= 0.6 { return 1 }
            let t = (1 - x) / 0.4
            return t * t * (3 - 2 * t)
        }
        var out = mesh
        var changed = 0
        for i in p.indices {
            let w = weight(p[i])
            guard w > 0, r[i] > 1e-9, let t = target[bin(h[i])], t > r[i] else { continue }
            // What sinks more than half the radius is not a dent (a hole, a cavity of the part).
            guard t - r[i] < t / 2 else { continue }
            let newR = r[i] + (t - r[i]) * w * min(1, max(0.05, strength))
            out.positions[i] = SIMD3<Float>(fit.point + h[i] * d + radial[i] / r[i] * newR)
            changed += 1
        }
        // What was filled in is left with stretched and wrinkled faces: a gentle smoothing of the area leaves it clean.
        guard changed > 0 else { return (out, 0) }
        return (MeshEdit(operation: .smooth, center: center, size: size, strength: 0.08).apply(to: out).mesh, changed)
    }
}

// MARK: - Welded topology

/// Welded vertices (those that coincide) with their neighbors: meshes with UV seams or unindexed have copies.
struct Topology {
    var positions: [SIMD3<Double>]
    var neighbors: [[Int]]
    /// Welded vertex of each original vertex.
    var original: [Int]
    var triangles: [SIMD3<Int>]
    var count: Int { positions.count }

    init(_ mesh: TriangleMesh) {
        var index: [SIMD3<Int64>: Int] = [:]
        var positions: [SIMD3<Double>] = []
        var original = [Int](repeating: 0, count: mesh.positions.count)
        for (k, p) in mesh.positions.enumerated() {
            let key = SIMD3<Int64>(Int64((Double(p.x) * 1e5).rounded()), Int64((Double(p.y) * 1e5).rounded()), Int64((Double(p.z) * 1e5).rounded()))
            if let i = index[key] { original[k] = i } else {
                index[key] = positions.count
                original[k] = positions.count
                positions.append(SIMD3<Double>(p))
            }
        }
        var sets = [Set<Int>](repeating: [], count: positions.count)
        var triangles: [SIMD3<Int>] = []
        for t in stride(from: 0, to: mesh.indices.count - 2, by: 3) {
            let a = original[Int(mesh.indices[t])], b = original[Int(mesh.indices[t + 1])], c = original[Int(mesh.indices[t + 2])]
            guard a != b, b != c, a != c else { continue }
            triangles.append(SIMD3(a, b, c))
            sets[a].formUnion([b, c]); sets[b].formUnion([a, c]); sets[c].formUnion([a, b])
        }
        self.positions = positions
        self.neighbors = sets.map { Array($0) }
        self.original = original
        self.triangles = triangles
        self.vertexNormals = normals(positions)
    }

    func normals(_ p: [SIMD3<Double>]) -> [SIMD3<Double>] {
        var n = [SIMD3<Double>](repeating: .zero, count: p.count)
        for t in triangles {
            let f = simd_cross(p[t.y] - p[t.x], p[t.z] - p[t.x])
            n[t.x] += f; n[t.y] += f; n[t.z] += f
        }
        return n.map { simd_length($0) > 1e-12 ? simd_normalize($0) : [0, 0, 1] }
    }

    func normal(at i: Int) -> SIMD3<Double> { vertexNormals[i] }
    /// Normals of the starting mesh (computed once).
    private(set) var vertexNormals: [SIMD3<Double>] = []

    func vertexAreas() -> [Double] {
        var a = [Double](repeating: 0, count: count)
        for t in triangles {
            let area = simd_length(simd_cross(positions[t.y] - positions[t.x], positions[t.z] - positions[t.x])) / 6
            a[t.x] += area; a[t.y] += area; a[t.z] += area
        }
        return a
    }

    /// Median edge length.
    var medianEdge: Double {
        var lengths: [Double] = []
        for t in triangles.prefix(30000) {
            lengths.append(simd_distance(positions[t.x], positions[t.y]))
            lengths.append(simd_distance(positions[t.y], positions[t.z]))
            lengths.append(simd_distance(positions[t.z], positions[t.x]))
        }
        guard !lengths.isEmpty else { return 1 }
        lengths.sort()
        return lengths[lengths.count / 2]
    }

    var meanEdge: Double {
        var sum = 0.0, n = 0
        for t in triangles.prefix(20000) {
            sum += simd_distance(positions[t.x], positions[t.y]) + simd_distance(positions[t.y], positions[t.z])
                + simd_distance(positions[t.z], positions[t.x])
            n += 3
        }
        return n > 0 ? sum / Double(n) : 1
    }

    /// Smoothing iterations to reach about `radius` mm (diffusion advances ~√n edges).
    func iterations(forRadius radius: Double) -> Int {
        let e = max(1e-3, meanEdge)
        return min(250, max(4, Int(((radius / e) * (radius / e)).rounded())))
    }

    /// Taubin smoothing (without shrinking) that does not average across sharp edges. `only`: vertices that move.
    func smoothed(iterations: Int, featureAngle: Double, only: ((Int) -> Bool)? = nil) -> [SIMD3<Double>] {
        let cosLimit = cos(featureAngle * .pi / 180)
        let n = vertexNormals
        // Fixed weights (normals of the original mesh): that way a sharp edge stays sharp in every pass.
        let weights: [[Double]] = neighbors.enumerated().map { i, ns in
            ns.map { j in simd_dot(n[i], n[j]) >= cosLimit ? 1.0 : 0.0 }
        }
        // Only nearby neighbors: caps (the base one, the capped holes) have long edges from side to side and, when
        // averaged, they shrank the border toward the center (the whole border came out as a "bump").
        let limit = 3 * medianEdge
        let weights2: [[Double]] = weights.enumerated().map { i, ws in
            ws.enumerated().map { k, w in w > 0 && simd_distance(positions[i], positions[neighbors[i][k]]) <= limit ? 1.0 : 0.0 }
        }
        let movable = only.map { f in (0..<count).map(f) } ?? [Bool](repeating: true, count: count)
        var p = positions
        func step(_ factor: Double) {
            var next = p
            for i in 0..<count where movable[i] {
                var sum = SIMD3<Double>.zero, w = 0.0
                for (k, j) in neighbors[i].enumerated() where weights2[i][k] > 0 { sum += p[j]; w += 1 }
                guard w > 0 else { continue }
                next[i] = p[i] + factor * (sum / w - p[i])
            }
            p = next
        }
        for _ in 0..<iterations { step(0.5); step(-0.53) }
        return p
    }

    /// Spatial grid to search for neighbors by distance.
    func grid(cell: Double) -> [SIMD3<Int32>: [Int]] {
        var g: [SIMD3<Int32>: [Int]] = [:]
        for (i, p) in positions.enumerated() { g[Self.key(p, cell), default: []].append(i) }
        return g
    }

    static func key(_ p: SIMD3<Double>, _ cell: Double) -> SIMD3<Int32> {
        SIMD3(Int32((p.x / cell).rounded(.down)), Int32((p.y / cell).rounded(.down)), Int32((p.z / cell).rounded(.down)))
    }

    /// Deviation (mm, + outward) of each vertex from a quadratic surface fitted to its neighbors within `radius` with a
    /// similar normal (faces across a sharp edge are not mixed), by weighted, robust least squares (Tukey, two rounds): the
    /// bump or dent itself is left out of the fit and its deviation shows in full.
    ///
    /// The fit uses only the ring of neighbors between `inner`·radius and the radius, and is extrapolated to the center: a
    /// defect smaller than the inner disk does not enter the reference (a quadratic fitted to everything bent toward it).
    func robustDeviation(radius: Double, featureAngle: Double, inner: Double = 0.45, only: (@Sendable (Int) -> Bool)? = nil) -> [Double] {
        let cosLimit = cos(featureAngle * .pi / 180)
        let g = grid(cell: radius)
        let r2 = radius * radius, in2 = inner * inner * r2
        @Sendable func deviation(_ i: Int) -> Double {
            if let only, !only(i) { return 0 }
            let pi = positions[i]
            let ni = vertexNormals[i]
            let k = Self.key(pi, radius)
            var near: [Int] = []
            for dx in Int32(-1)...1 { for dy in Int32(-1)...1 { for dz in Int32(-1)...1 {
                for j in g[k &+ SIMD3(dx, dy, dz)] ?? [] {
                    let d2 = simd_distance_squared(positions[j], pi)
                    if d2 <= r2, d2 >= in2, simd_dot(vertexNormals[j], ni) >= cosLimit { near.append(j) }
                }
            } } }
            guard near.count >= 10 else { return 0 }
            // The ring has to surround the vertex (at a border, a corner or a tight curve it does not surround it and the
            // extrapolation is no good): at least 9 of 12 sectors of 30° with neighbors.
            do {
                let h0: SIMD3<Double> = abs(ni.x) < 0.9 ? [1, 0, 0] : [0, 1, 0]
                let u0 = simd_normalize(simd_cross(h0, ni)), v0 = simd_cross(ni, u0)
                var sectors = Set<Int>()
                for j in near {
                    let d = positions[j] - pi
                    sectors.insert(Int(((atan2(simd_dot(d, v0), simd_dot(d, u0)) + .pi) / (2 * .pi) * 12).rounded(.down)) % 12)
                }
                if sectors.count < 9 { return 0 }
            }
            // At most ~240 neighbors (large scales): they are taken spread out.
            if near.count > 240 { let step = near.count / 240 + 1; near = stride(from: 0, to: near.count, by: step).map { near[$0] } }
            let helper: SIMD3<Double> = abs(ni.x) < 0.9 ? [1, 0, 0] : [0, 1, 0]
            let u = simd_normalize(simd_cross(helper, ni)), v = simd_cross(ni, u)
            let local = near.map { j -> SIMD3<Double> in let d = positions[j] - pi; return SIMD3(simd_dot(d, u), simd_dot(d, v), simd_dot(d, ni)) }
            var robust = [Double](repeating: 1, count: local.count)
            var c0 = 0.0
            for pass in 0..<3 {
                // z = c0 + c1 x + c2 y + c3 x² + c4 xy + c5 y², Gaussian distance weights × robust ones.
                var ata = [[Double]](repeating: [Double](repeating: 0, count: 6), count: 6), atb = [Double](repeating: 0, count: 6)
                for (q, w0) in zip(local, robust) where w0 > 0 {
                    let w = w0
                    let f = [1, q.x, q.y, q.x * q.x, q.x * q.y, q.y * q.y]
                    for a in 0..<6 { atb[a] += w * f[a] * q.z; for b in 0..<6 { ata[a][b] += w * f[a] * f[b] } }
                }
                guard let c = Self.solve(ata, atb) else { break }
                c0 = c[0]
                guard pass < 2 else { break }
                let residuals = local.map { q in q.z - (c[0] + c[1] * q.x + c[2] * q.y + c[3] * q.x * q.x + c[4] * q.x * q.y + c[5] * q.y * q.y) }
                let mad = residuals.map(abs).sorted()[residuals.count / 2]
                let t = max(0.03, 4.685 * 1.4826 * mad)
                robust = residuals.map { e in let x = e / t; return abs(x) < 1 ? (1 - x * x) * (1 - x * x) : 0 }
            }
            // More than a third of the reference radius is not a defect that can be measured this way (strong curvature).
            return abs(c0) <= radius / 3 ? -c0 : 0
        }
        // Each vertex on its own: spread across the cores (it was almost all of the time `find_defects` took).
        var out = [Double](repeating: 0, count: count)
        let n = count, chunk = 256
        out.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let o = buffer
            DispatchQueue.concurrentPerform(iterations: (n + chunk - 1) / chunk) { c in
                for i in (c * chunk)..<min(n, (c + 1) * chunk) { o[i] = deviation(i) }
            }
        }
        return out
    }

    /// Small linear system by Gaussian elimination with pivoting (with a little regularization).
    static func solve(_ a0: [[Double]], _ b0: [Double]) -> [Double]? {
        var a = a0, b = b0
        let n = b.count
        for i in 0..<n { a[i][i] += 1e-9 }
        for col in 0..<n {
            guard let piv = (col..<n).max(by: { abs(a[$0][col]) < abs(a[$1][col]) }), abs(a[piv][col]) > 1e-12 else { return nil }
            a.swapAt(col, piv); b.swapAt(col, piv)
            for r in 0..<n where r != col {
                let f = a[r][col] / a[col][col]
                if f == 0 { continue }
                for c in col..<n { a[r][c] -= f * a[col][c] }
                b[r] -= f * b[col]
            }
        }
        return (0..<n).map { b[$0] / a[$0][$0] }
    }

    /// Plane of the surface around an area (ring between `inner` and `outer`), by least squares; `nil` if there is not
    /// enough or it is not flat.
    func surroundingPlane(center: SIMD3<Double>, inner: Double, outer: Double) -> (point: SIMD3<Double>, normal: SIMD3<Double>)? {
        let ring = (0..<count).filter { let d = simd_distance(positions[$0], center); return d >= inner && d <= outer }
        guard ring.count >= 8 else { return nil }
        // The dominant face of the ring: normals similar to the mean (not the adjacent edge face).
        let n0 = simd_normalize(ring.map { normal(at: $0) }.reduce(.zero, +))
        let face = ring.filter { simd_dot(normal(at: $0), n0) > 0.8 }
        guard face.count >= 8 else { return nil }
        let pts = face.map { positions[$0] }
        let c = pts.reduce(.zero, +) / Double(pts.count)
        var cov = simd_double3x3(0)
        for p in pts { let v = p - c; cov += simd_double3x3(columns: (v * v.x, v * v.y, v * v.z)) }
        // Normal = smallest eigenvector: power iteration on (trace·I − cov).
        let shifted = simd_double3x3(diagonal: SIMD3(repeating: cov[0][0] + cov[1][1] + cov[2][2])) - cov
        var x = n0
        for _ in 0..<60 { let y = shifted * x; let l = simd_length(y); guard l > 1e-15 else { break }; x = y / l }
        if simd_dot(x, n0) < 0 { x = -x }
        let rms = (pts.map { pow(simd_dot($0 - c, x), 2) }.reduce(0, +) / Double(pts.count)).squareRoot()
        guard rms < max(0.15, 0.02 * outer) else { return nil }
        return (c, x)
    }

    func isFlat(around center: SIMD3<Double>, normal: SIMD3<Double>, inner: Double, outer: Double) -> Bool {
        surroundingPlane(center: center, inner: inner, outer: outer).map { abs(simd_dot($0.normal, normal)) > 0.8 } ?? false
    }
}
