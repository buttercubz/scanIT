import Foundation
import simd

/// Offsets the whole mesh surface along its normal outward; `distance` < 0 shrinks it (erosion).
///
/// What for: RealityKit's photogrammetry mesh comes out "swollen": surfaces end up ~0.3–0.4 mm outside the real ones, so
/// outer dimensions come out ~0.6–0.8 mm large and holes ~0.6–0.8 mm small. With `distance = −0.3` that layer is removed:
/// parts shrink 0.6 mm and holes grow 0.6 mm in diameter.
///
/// It is a mitered offset: at each vertex the faces touching it are grouped by surface (normals within
/// `featureAngleDegrees`, averaged by the angle at the vertex) and the displacement `d` is found that moves each surface
/// exactly `distance` along its normal: least squares Σ w (n·d − distance)², regularized toward `distance` × vertex normal
/// in the directions the faces do not fix (that of an edge, or those fixed only by noise), so the 3×3 system is never
/// singular. At an edge or corner of a box each face moves exactly `distance` and the faces stay flat (a 20 mm cube with
/// −0.3 ends up 19.4 mm); in smooth areas the vertex moves `distance` along its normal (a sphere of radius 10 becomes 9.7).
///
/// Limits: it does not detect self-intersections. A wall thinner than 2 × |distance| crosses itself, and a convex curve of
/// radius smaller than |distance| folds; with −0.3 mm that is detail photogrammetry does not resolve.
///
/// It assumes the mesh is oriented outward (`MeshRepair` guarantees it). If it is closed and its volume comes out negative,
/// it is entirely inside out and is offset opposite to its normals (`Report.orientationInverted`). The topology does not
/// change: same indices in the same order; only positions move. Vertices repeated at the same position (UV seams, unindexed
/// STL) move together, without opening cracks. Deterministic.
public enum SurfaceOffset {
    public struct Options: Sendable {
        /// Cap on a vertex's displacement: |d| ≤ factor × |distance| (minimum 1). The miter of a knife edge grows without
        /// limit (distance / sin(θ/2)); above the cap it is clipped, keeping the direction.
        public var maxDisplacementFactor = 3.0
        /// Faces touching at a vertex with normals within this angle are the same surface (they are averaged and the vertex
        /// moves along the normal); above it, it is a sharp edge and the vertex moves mitered.
        public var featureAngleDegrees = 30.0
        /// Vertices on open borders move the same way, with the faces they have; `false` leaves them still.
        public var moveBoundaryVertices = true

        public init() {}
    }

    public struct Report: Codable, Sendable, Equatable {
        /// Requested distance, in mesh units (< 0 = into the material).
        public var distance: Double
        /// Mesh vertices that changed position.
        public var movedVertices: Int
        /// Vertices whose miter exceeded the cap and was clipped (knife edges, noise spikes).
        public var cappedVertices: Int
        /// Vertices on open borders. With `moveBoundaryVertices` (the default) they move the same way, but only with the
        /// faces that exist: next to a hole the result is less reliable. With `false`, they stay where they were.
        public var skippedBoundaryVertices: Int
        /// Volume before and after if the mesh is closed (every edge in two triangles); otherwise, `nil`.
        public var volumeBefore: Double?
        public var volumeAfter: Double?
        /// Largest displacement applied to a vertex.
        public var maxDisplacement: Double
        /// The mesh was closed with the normals inward (negative volume): it was offset opposite to its normals so that
        /// `distance` still counts outward from the material.
        public var orientationInverted: Bool
    }

    /// Minimum eigenvalue (the surface weights add up to 1) to solve a direction with the faces; below it, it is taken from
    /// the vertex normal. A 30° edge between two surfaces of similar weight gives 0.07; noise that splits a surface into
    /// nearly coplanar pieces, on the order of 1e-4.
    static let minEigenvalue = 0.01

    /// Eigenvalues and eigenvectors of a symmetric 3×3 (cyclic Jacobi, without allocating memory).
    static func symmetricEigen(_ matrix: simd_double3x3) -> (values: SIMD3<Double>, vectors: simd_double3x3) {
        var a = matrix
        var v = matrix_identity_double3x3
        let scale = max(abs(a[0][0]) + abs(a[1][1]) + abs(a[2][2]), 1e-300)
        for _ in 0..<16 {
            let off = abs(a[1][0]) + abs(a[2][0]) + abs(a[2][1])
            if off <= 1e-15 * scale { break }
            for (p, q) in [(0, 1), (0, 2), (1, 2)] {
                let apq = a[q][p]
                guard abs(apq) > 1e-300 else { continue }
                let theta = (a[q][q] - a[p][p]) / (2 * apq)
                let t = (theta >= 0 ? 1.0 : -1.0) / (abs(theta) + (theta * theta + 1).squareRoot())
                let c = 1 / (t * t + 1).squareRoot(), s = t * c
                // Rotation P, with r[column][row]: P_pp = P_qq = c, P_pq = s, P_qp = −s (Numerical Recipes).
                var r = matrix_identity_double3x3
                r[p][p] = c
                r[q][q] = c
                r[q][p] = s
                r[p][q] = -s
                a = r.transpose * a * r
                v = v * r
            }
        }
        return (SIMD3(a[0][0], a[1][1], a[2][2]), v)
    }

    public static func apply(_ mesh: TriangleMesh, distance: Double, options: Options = Options())
        -> (mesh: TriangleMesh, report: Report) {
        let stars = VertexStars(mesh)
        let (boundary, closed) = stars.boundaryFlags()
        let signedBefore = closed ? stars.signedVolume(stars.positions) : nil
        let inverted = (signedBefore ?? 0) < 0
        var report = Report(distance: distance, movedVertices: 0, cappedVertices: 0, skippedBoundaryVertices: 0,
                            volumeBefore: signedBefore.map(abs), volumeAfter: signedBefore.map(abs), maxDisplacement: 0,
                            orientationInverted: inverted)
        for v in mesh.positions.indices where boundary[Int(stars.weld[v])] { report.skippedBoundaryVertices += 1 }
        guard distance.isFinite, distance != 0, mesh.triangleCount > 0 else { return (mesh, report) }

        let target = inverted ? -distance : distance
        let cap = max(options.maxDisplacementFactor.isFinite ? options.maxDisplacementFactor : 3, 1) * abs(distance)
        let featureAngle = min(max(options.featureAngleDegrees.isFinite ? options.featureAngleDegrees : 30, 0), 180)
        let cosFeature = cos(featureAngle * .pi / 180)

        var displacement = [SIMD3<Double>](repeating: .zero, count: stars.count)
        var capped = [Bool](repeating: false, count: stars.count)
        var faces: [(normal: SIMD3<Double>, weight: Double)] = []
        var clusters: [(sum: SIMD3<Double>, mean: SIMD3<Double>, weight: Double)] = []
        for v in 0..<stars.count {
            let corners = stars.cornerRange(v)
            guard !corners.isEmpty, options.moveBoundaryVertices || !boundary[v] else { continue }
            // Normal and angle of each face at the vertex. Weighting by angle (and not by area) makes the normal
            // independent of how each surface is triangulated.
            faces.removeAll(keepingCapacity: true)
            var vertexNormal = SIMD3<Double>.zero
            for c in corners {
                let h = Int(stars.corners[c]), tri = stars.tris[h / 3], k = h % 3
                let a = SIMD3<Double>(stars.positions[Int(tri[k])])
                let e1 = SIMD3<Double>(stars.positions[Int(tri[(k + 1) % 3])]) - a
                let e2 = SIMD3<Double>(stars.positions[Int(tri[(k + 2) % 3])]) - a
                let cross = simd_cross(e1, e2)
                let length = simd_length(cross)
                guard length > 0 else { continue }
                let angle = atan2(length, simd_dot(e1, e2))
                faces.append((cross / length, angle))
                vertexNormal += cross / length * angle
            }
            guard !faces.isEmpty else { continue }
            let normalLength = simd_length(vertexNormal)
            vertexNormal = normalLength > 1e-12 ? vertexNormal / normalLength : .zero

            // Surfaces: each face joins the surface with the most similar mean normal if it is within the angle.
            clusters.removeAll(keepingCapacity: true)
            for f in faces {
                var best = -1, bestDot = cosFeature
                for i in clusters.indices {
                    let d = simd_dot(clusters[i].mean, f.normal)
                    if d >= bestDot { bestDot = d; best = i }
                }
                if best < 0 {
                    clusters.append((f.normal * f.weight, f.normal, f.weight))
                } else {
                    clusters[best].sum += f.normal * f.weight
                    clusters[best].weight += f.weight
                    let l = simd_length(clusters[best].sum)
                    if l > 0 { clusters[best].mean = clusters[best].sum / l }
                }
            }

            var d: SIMD3<Double>
            if clusters.count == 1 {
                d = target * clusters[0].mean
            } else {
                // M = Σ w m mᵀ, b = Σ w distance m (weights that add up to 1). Each eigendirection of M that the surfaces
                // fix well is solved exactly; those they barely fix (small eigenvalue: the direction of an edge, or normals
                // nearly coplanar because of noise) take the solution along the vertex normal.
                let total = clusters.reduce(0) { $0 + $1.weight }
                var m = simd_double3x3(0)
                var b = SIMD3<Double>.zero
                for c in clusters {
                    let w = c.weight / total
                    m += simd_double3x3(columns: (c.mean * (w * c.mean.x), c.mean * (w * c.mean.y), c.mean * (w * c.mean.z)))
                    b += (w * target) * c.mean
                }
                let (values, vectors) = symmetricEigen(m)
                let fallback = target * vertexNormal
                d = .zero
                for i in 0..<3 {
                    let e = vectors[i]
                    d += (values[i] >= minEigenvalue ? simd_dot(e, b) / values[i] : simd_dot(e, fallback)) * e
                }
                if !(d.x.isFinite && d.y.isFinite && d.z.isFinite) { d = fallback }
            }
            let length = simd_length(d)
            if length > cap {
                d *= cap / length
                capped[v] = true
            }
            displacement[v] = d
        }

        var out = mesh.positions
        for v in mesh.positions.indices {
            let w = Int(stars.weld[v])
            let d = displacement[w]
            guard d != .zero else { continue }
            out[v] = SIMD3<Float>(SIMD3<Double>(mesh.positions[v]) + d)
            report.movedVertices += 1
            if capped[w] { report.cappedVertices += 1 }
            report.maxDisplacement = max(report.maxDisplacement, simd_length(d))
        }
        if closed {
            let moved = stars.positions.indices.map { v in
                displacement[v] == .zero ? stars.positions[v] : SIMD3<Float>(SIMD3<Double>(stars.positions[v]) + displacement[v])
            }
            report.volumeAfter = abs(stars.signedVolume(moved))
        }
        return (TriangleMesh(positions: out, indices: mesh.indices), report)
    }
}

// MARK: - Features after offsetting or scaling

extension MeshFeatures {
    /// The same features after `SurfaceOffset.apply(…, distance:)`: each plane moves `distance` along its normal; holes
    /// lose `distance` of radius and bosses gain it (with `distance` < 0, holes grow). Keeps the IDs, so the dimensions and
    /// `FeatureSnap`'s `diameterTargets` remain valid without extracting again (another extraction could number them
    /// differently). Areas, flatness and lengths are not recomputed.
    public func offset(by distance: Double) -> MeshFeatures {
        var f = self
        for i in f.planes.indices {
            let n = f.planes[i].normal.simd
            f.planes[i].offset += distance
            f.planes[i].centroid = vector3(f.planes[i].centroid.simd + n * distance)
        }
        for i in f.cylinders.indices {
            let r = f.cylinders[i].radius
            let newRadius = max(r + (f.cylinders[i].isHole ? -distance : distance), 0)
            if r > 0 { f.cylinders[i].area *= newRadius / r }
            f.cylinders[i].radius = newRadius
        }
        return f
    }

    /// The same features after scaling the mesh by `factor` about `center` (same IDs).
    public func scaled(by factor: Double, about center: SIMD3<Double>) -> MeshFeatures {
        var f = self
        for i in f.planes.indices {
            let c = center + (f.planes[i].centroid.simd - center) * factor
            f.planes[i].centroid = vector3(c)
            f.planes[i].offset = simd_dot(f.planes[i].normal.simd, c)
            f.planes[i].area *= factor * factor
            f.planes[i].flatnessRMS *= abs(factor)
        }
        for i in f.cylinders.indices {
            f.cylinders[i].center = vector3(center + (f.cylinders[i].center.simd - center) * factor)
            f.cylinders[i].radius *= abs(factor)
            f.cylinders[i].length *= abs(factor)
            f.cylinders[i].area *= factor * factor
            f.cylinders[i].residualRMS *= abs(factor)
        }
        return f
    }
}

@inline(__always) func vector3(_ v: SIMD3<Double>) -> Vector3 { Vector3(x: v.x, y: v.y, z: v.z) }

// MARK: - Vertex stars

/// Vertices welded by identical position (UV seams, unindexed STL) and, for each one, the triangle corners touching it, in
/// flat arrays (CSR). Shared by `SurfaceOffset` and `FeatureSnap`: with 2 M triangles there are no dictionaries or arrays
/// of arrays, and everything is O(n).
struct VertexStars {
    /// Welded vertex of each original vertex (non-finite ones stay alone).
    let weld: [Int32]
    /// Position of each welded vertex.
    let positions: [SIMD3<Float>]
    /// One triangle per mesh triangle, in the same order, with welded indices (invalid ones, zeroed).
    let tris: [SIMD3<UInt32>]
    /// Indices in range, finite vertices and three distinct welded vertices. Only these go into the stars.
    let usable: [Bool]
    /// Corners `3·t + k` of welded vertex `v`: `corners[first[v]..<first[v + 1]]`.
    let first: [Int32]
    let corners: [Int32]

    var count: Int { positions.count }

    @inline(__always) func cornerRange(_ v: Int) -> Range<Int> { Int(first[v])..<Int(first[v + 1]) }

    init(_ mesh: TriangleMesh) {
        let n = mesh.positions.count
        // Open-addressing hash table over the positions (−0 and +0 count as the same).
        var capacity = 16
        while capacity < 2 * n { capacity <<= 1 }
        let mask = capacity - 1
        var table = [Int32](repeating: -1, count: capacity)
        var weld = [Int32](repeating: 0, count: n)
        var positions: [SIMD3<Float>] = []
        positions.reserveCapacity(n)
        var finite: [Bool] = []
        finite.reserveCapacity(n)
        for v in 0..<n {
            let p = mesh.positions[v]
            guard p.x.isFinite, p.y.isFinite, p.z.isFinite else {
                weld[v] = Int32(positions.count)
                positions.append(p)
                finite.append(false)
                continue
            }
            var slot = Int(truncatingIfNeeded: Self.hash(p)) & mask
            while true {
                let id = table[slot]
                if id < 0 {
                    table[slot] = Int32(positions.count)
                    weld[v] = Int32(positions.count)
                    positions.append(p)
                    finite.append(true)
                    break
                }
                if positions[Int(id)] == p {
                    weld[v] = id
                    break
                }
                slot = (slot + 1) & mask
            }
        }

        let triangleCount = mesh.indices.count / 3
        var tris = [SIMD3<UInt32>](repeating: .zero, count: triangleCount)
        var usable = [Bool](repeating: false, count: triangleCount)
        var first = [Int32](repeating: 0, count: positions.count + 1)
        for t in 0..<triangleCount {
            let i0 = Int(mesh.indices[3 * t]), i1 = Int(mesh.indices[3 * t + 1]), i2 = Int(mesh.indices[3 * t + 2])
            guard i0 < n, i1 < n, i2 < n else { continue }
            let a = weld[i0], b = weld[i1], c = weld[i2]
            tris[t] = SIMD3(UInt32(a), UInt32(b), UInt32(c))
            guard a != b, b != c, a != c, finite[Int(a)], finite[Int(b)], finite[Int(c)] else { continue }
            usable[t] = true
            first[Int(a) + 1] += 1
            first[Int(b) + 1] += 1
            first[Int(c) + 1] += 1
        }
        for v in 0..<positions.count { first[v + 1] += first[v] }
        var fill = first
        var corners = [Int32](repeating: 0, count: Int(first[positions.count]))
        for t in 0..<triangleCount where usable[t] {
            for k in 0..<3 {
                let v = Int(tris[t][k])
                corners[Int(fill[v])] = Int32(3 * t + k)
                fill[v] += 1
            }
        }
        self.weld = weld
        self.positions = positions
        self.tris = tris
        self.usable = usable
        self.first = first
        self.corners = corners
    }

    @inline(__always) static func hash(_ p: SIMD3<Float>) -> UInt64 {
        @inline(__always) func bits(_ f: Float) -> UInt64 { f == 0 ? 0 : UInt64(f.bitPattern) }
        var h = bits(p.x) &* 0x9E37_79B9_7F4A_7C15
        h = (h ^ (h >> 29) ^ bits(p.y)) &* 0xBF58_476D_1CE4_E5B9
        h = (h ^ (h >> 32) ^ bits(p.z)) &* 0x94D0_49BB_1331_11EB
        return h ^ (h >> 31)
    }

    /// Vertices on an open border and whether the mesh is closed. Each interior edge appears in exactly two triangles of
    /// the star of each end: a neighbor that comes up once is a border; three or more, a non-manifold edge.
    func boundaryFlags() -> (boundary: [Bool], closed: Bool) {
        var boundary = [Bool](repeating: false, count: count)
        var closed = true, any = false
        var neighbours: [UInt32] = []
        for v in 0..<count {
            let range = cornerRange(v)
            guard !range.isEmpty else { continue }
            any = true
            neighbours.removeAll(keepingCapacity: true)
            for c in range {
                let h = Int(corners[c]), tri = tris[h / 3], k = h % 3
                neighbours.append(tri[(k + 1) % 3])
                neighbours.append(tri[(k + 2) % 3])
            }
            neighbours.sort()
            var i = 0
            while i < neighbours.count {
                var j = i + 1
                while j < neighbours.count, neighbours[j] == neighbours[i] { j += 1 }
                if j - i == 1 {
                    boundary[v] = true
                    closed = false
                } else if j - i > 2 {
                    closed = false
                }
                i = j
            }
        }
        return (boundary, closed && any)
    }

    /// Signed volume of the usable triangles with the welded positions `p`, relative to the center of their box.
    func signedVolume(_ p: [SIMD3<Float>]) -> Double {
        var lo = SIMD3<Double>(repeating: .infinity), hi = -lo
        for t in tris.indices where usable[t] {
            for k in 0..<3 {
                let q = SIMD3<Double>(p[Int(tris[t][k])])
                lo = simd_min(lo, q)
                hi = simd_max(hi, q)
            }
        }
        guard lo.x.isFinite else { return 0 }
        let ref = (lo + hi) / 2
        var volume = 0.0
        for t in tris.indices where usable[t] {
            let tri = tris[t]
            let a = SIMD3<Double>(p[Int(tri.x)]) - ref, b = SIMD3<Double>(p[Int(tri.y)]) - ref
            let c = SIMD3<Double>(p[Int(tri.z)]) - ref
            volume += simd_dot(a, simd_cross(b, c)) / 6
        }
        return volume
    }
}
