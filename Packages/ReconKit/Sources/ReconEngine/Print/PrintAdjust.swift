import Foundation
import ScanCore
import simd

/// Print adjustments on the mesh in mm (Z up, resting on the bed): material shrinkage compensation and XY compensation (the
/// slicers' "XY compensation" / "horizontal expansion").
///
/// It is for making the printed part fit like the real one: the scan gives the exact measurement, but plastic shrinks as it
/// cools and the line width makes outer walls grow and holes close up.
public enum PrintAdjust {
    public struct Options: Sendable, Equatable, Codable {
        /// Factor per axis (1.004 = +0.4%). Applied about the XY center and the base, so the part does not move off the
        /// bed.
        public var scale: SIMD3<Double>
        /// Horizontal offset of the walls, in mm. Positive: outer walls grow and holes close; negative, the reverse. Same
        /// as the slicers' XY compensation (here on the mesh).
        public var xyOffset: Double
        /// Cap on a vertex's displacement in multiples of `|xyOffset|` (like the "miter limit" of a 2D offset): a 90°
        /// corner needs √2; beyond that only very sharp edges get there, and they are clipped.
        public var miterLimit: Double

        public init(scale: SIMD3<Double> = .one, xyOffset: Double = 0, miterLimit: Double = 2) {
            self.scale = scale
            self.xyOffset = xyOffset
            self.miterLimit = miterLimit
        }

        public static let none = Options()

        /// From the material shrinkage in % (e.g. 0.4 in XY): scales by 1 / (1 − p/100), which is what slicers do with
        /// their "shrinkage", so that after shrinking the model's measurement remains.
        public static func compensatingShrinkage(xyPercent: Double, zPercent: Double = 0, xyOffset: Double = 0) -> Options {
            let xy = 1 / (1 - xyPercent / 100), z = 1 / (1 - zPercent / 100)
            return Options(scale: SIMD3(xy, xy, z), xyOffset: xyOffset)
        }

        public var isIdentity: Bool { scale == .one && xyOffset == 0 }
    }

    /// Returns the adjusted mesh with the same topology (same indices) and with the Z minimum at 0.
    ///
    /// XY compensation moves each vertex only horizontally, so that each non-horizontal neighboring face advances
    /// `xyOffset` along its normal projected onto XY: it is solved by least squares with the faces weighted by area (the
    /// right-hand side is the vertex normal weighted by area projected onto XY). On a flat wall it is exactly that normal ×
    /// offset; at a convex 90° corner the vertex moves √2 × offset diagonally, as in a slicer's 2D offset. It is
    /// approximate at sharp concave corners and on very thin edges (the displacement is limited with `miterLimit`), and
    /// with offsets larger than the mesh details small triangles can invert: it is meant for tenths of a millimeter.
    ///
    /// Almost horizontal areas (slope < ~20°) barely move: there the displacement would amount to less than one layer
    /// vertically, and on the border of an open mesh or on a noisy surface its direction is not defined (it would move
    /// loose vertices any which way).
    ///
    /// Vertices with the same position (the OBJ's UV seams) move together, so no cracks open. If the mesh is inside out
    /// (volume with a negative sign) the direction is inverted so that "grow" still means grow.
    public static func apply(_ mesh: TriangleMesh, options: Options) -> TriangleMesh {
        guard !mesh.positions.isEmpty else { return mesh }
        var p = mesh.positions.map { SIMD3<Double>($0) }

        // 1. Shrinkage: about the XY center of the bounding box and the base, so as not to lift it off the bed.
        if options.scale != .one {
            var lo = p[0], hi = p[0]
            for q in p { lo = simd_min(lo, q); hi = simd_max(hi, q) }
            let pivot = SIMD3((lo.x + hi.x) / 2, (lo.y + hi.y) / 2, lo.z)
            for i in p.indices { p[i] = pivot + (p[i] - pivot) * options.scale }
        }

        // 2. XY compensation on the already scaled geometry (the slicer also compensates after scaling).
        if options.xyOffset != 0, mesh.triangleCount > 0 {
            let shifts = xyShifts(positions: p, mesh: mesh, offset: options.xyOffset, miterLimit: options.miterLimit)
            for i in p.indices {
                p[i].x += shifts[i].x
                p[i].y += shifts[i].y
            }
        }

        // 3. Resting on the bed.
        let minZ = p.reduce(Double.infinity) { min($0, $1.z) }
        return TriangleMesh(positions: p.map { SIMD3<Float>(Float($0.x), Float($0.y), Float($0.z - minZ)) },
                            indices: mesh.indices)
    }

    /// XY displacement of each vertex (index into `positions`).
    static func xyShifts(positions p: [SIMD3<Double>], mesh: TriangleMesh, offset: Double, miterLimit: Double) -> [SIMD2<Double>] {
        // Vertices by exact position (in the original mesh): the copies at a seam share an accumulator.
        var groupOf = [Int](repeating: 0, count: p.count)
        var lookup: [SIMD3<Float>: Int] = [:]
        lookup.reserveCapacity(p.count)
        for (i, v) in mesh.positions.enumerated() {
            if let g = lookup[v] {
                groupOf[i] = g
            } else {
                groupOf[i] = lookup.count
                lookup[v] = lookup.count
            }
        }
        let groups = lookup.count

        // Per group: symmetric matrix [[a, b], [b, c]] = Σ c_xy c_xyᵀ / (2|c_xy|) and r = Σ c_xy / 2, with c the face cross
        // product (2 × area × normal). With m = c_xy/|c_xy| and weight w = area·|n_xy|, these are Σ w m mᵀ and Σ w m: the
        // normal equations of "m · u = offset" for each neighboring face.
        var a = [Double](repeating: 0, count: groups), b = a, c = a, rx = a, ry = a
        // Σ area·|n_xy|²: divided by the trace (Σ area·|n_xy|) it gives the mean slope, weighting steep faces more.
        var steep = a
        var signedVolume = 0.0
        for t in 0..<mesh.triangleCount {
            let i0 = Int(mesh.indices[3 * t]), i1 = Int(mesh.indices[3 * t + 1]), i2 = Int(mesh.indices[3 * t + 2])
            let p0 = p[i0], p1 = p[i1], p2 = p[i2]
            let cr = simd_cross(p1 - p0, p2 - p0)
            signedVolume += simd_dot(p0, simd_cross(p1, p2)) / 6
            let len = (cr.x * cr.x + cr.y * cr.y).squareRoot()
            // Horizontal faces (tops and bases) or degenerate ones: they have no outline to move. Almost horizontal ones do
            // count, but their weight (∝ |c_xy|) fades out on its own.
            guard len > 1e-9 * simd_length(cr) else { continue }
            let ka = cr.x * cr.x / (2 * len), kb = cr.x * cr.y / (2 * len), kc = cr.y * cr.y / (2 * len)
            let ks = len * len / (2 * simd_length(cr))
            for k in 0..<3 {
                let g = groupOf[k == 0 ? i0 : k == 1 ? i1 : i2]
                a[g] += ka; b[g] += kb; c[g] += kc; steep[g] += ks
                rx[g] += cr.x / 2; ry[g] += cr.y / 2
            }
        }
        // With normals pointing inward, "growing" would be shrinking: corrected with the sign of the volume.
        let d = signedVolume < 0 ? -offset : offset
        let maxShift = abs(offset) * max(miterLimit, 1)

        var shiftOfGroup = [SIMD2<Double>](repeating: .zero, count: groups)
        for g in 0..<groups {
            let r = SIMD2(rx[g], ry[g]) * d
            let tr = a[g] + c[g]
            let disc = (((a[g] - c[g]) / 2) * ((a[g] - c[g]) / 2) + b[g] * b[g]).squareRoot()
            let l1 = tr / 2 + disc, l2 = tr / 2 - disc
            guard l1 > 0 else { continue }
            var u: SIMD2<Double>
            if l2 > 1e-3 * l1 {
                // Faces in different directions (corner): exact solution of the 2 × 2 system.
                let det = a[g] * c[g] - b[g] * b[g]
                u = SIMD2(c[g] * r.x - b[g] * r.y, a[g] * r.y - b[g] * r.x) / det
            } else {
                // All faces point almost the same way (flat wall or gentle curve): advance only in that direction.
                let e: SIMD2<Double> = abs(b[g]) > 1e-12 * l1 ? simd_normalize(SIMD2(l1 - c[g], b[g]))
                    : a[g] >= c[g] ? SIMD2(1, 0) : SIMD2(0, 1)
                u = e * (simd_dot(e, r) / l1)
            }
            let n = simd_length(u)
            if n > maxShift { u *= maxShift / n }
            // Mean |n_xy| = sine of the slope: 0.1 ≈ 6°, 0.35 ≈ 20°. Above that, full displacement.
            let slope = steep[g] / tr
            let x = min(max((slope - 0.1) / 0.25, 0), 1)
            shiftOfGroup[g] = u * (x * x * (3 - 2 * x))
        }
        return groupOf.map { shiftOfGroup[$0] }
    }
}
