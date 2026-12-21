import Foundation
import simd

/// Parts of revolution (cans, bottles, bushings, pulleys): dents that do not belong to the part.
///
/// In smooth, shiny areas photogrammetry finds almost no texture and the surface comes out wavy, "dented". If the part is
/// of revolution, what it should look like is known: at each height, a circle. The axis is searched for, the radius is
/// measured at each height (median around the axis, which is not swayed by the dents) and, where the section is truly
/// circular, each vertex goes to the profile radius. Heights that are not (the button of an aerosol can, a tab, a raised
/// label) are not touched, nor are the vertices that depart a lot from the profile (a flat face at the bottom).
public enum RevolutionFit {
    public struct Options: Sendable {
        /// Height of each slice (mm).
        public var sliceHeight = 1.0
        /// A slice is circular if at least `minRoundFraction` of its points are within this distance of the circle
        /// (relative to the radius)…
        public var maxRelativeSpread = 0.035
        /// …or within this one in mm (small parts). That way a large dent (a quarter of the turn) does not take away its
        /// roundness.
        public var maxAbsoluteSpread = 0.35
        public var minRoundFraction = 0.5
        /// …and no more than this fraction sticks out: the corners of a hexagon or a square stick out of the circle (and
        /// are not dents); photogrammetry dents sink in.
        public var maxOutwardFraction = 0.12
        /// And it has vertices in at least this fraction of the directions around the axis (24 sectors).
        public var minAngularCoverage = 0.75
        /// Outward (relative to the radius and in mm) little is corrected: what sticks out further may belong to the part
        /// (a protrusion, a tab). Inward much more: photogrammetry dents sink in.
        public var maxOutwardRelative = 0.06
        public var maxOutwardAbsolute = 1.5
        public var maxInwardRelative = 0.3
        public var maxInwardAbsolute = 8.0
        /// In automatic mode, the part is of revolution if at least this fraction of its height is.
        public var autoMinimumCircularFraction = 0.6
        /// Take to the profile the fin left by the base cap (see `apply`). Off: flattening it brought its top and bottom
        /// faces against the wall (edges with three faces, 2–3 mm holes and 0.01 mm walls on the 11:42 aerosol can); the 1
        /// mm fin is less bad.
        public var clampBaseFin = false

        public init() {}
    }

    public struct Report: Codable, Sendable, Equatable {
        /// Axis (mm, mesh frame).
        public var axisPoint: [Double]
        public var axisDirection: [Double]
        /// Fraction of the height whose section is circular (and was corrected).
        public var circularFraction: Double
        /// Mean and maximum correction of the moved vertices (mm).
        public var meanCorrection: Double
        public var maxCorrection: Double
        public var verticesMoved: Int
        /// Median diameter of the circular sections (mm), for the assistant and the interface.
        public var medianDiameter: Double
    }

    /// Axis and profile of a mesh, if it resembles a part of revolution.
    public struct Fit: Sendable {
        public var point: SIMD3<Double>
        public var direction: SIMD3<Double>
        public var bottom: Double
        /// Radius per slice (from `bottom`, every `sliceHeight`) and whether the slice is circular.
        public var radius: [Double]
        public var circular: [Bool]
        public var circularFraction: Double
    }

    /// Searches for the best axis among the mesh's (X, Y, Z) and its principal axis. `nil` if none gives circular sections.
    public static func detect(_ mesh: TriangleMesh, options: Options = Options()) -> Fit? {
        let p = mesh.positions.map { SIMD3<Double>($0) }
        guard p.count >= 200 else { return nil }
        var candidates: [SIMD3<Double>] = [[0, 0, 1], [1, 0, 0], [0, 1, 0]]
        if let principal = principalAxis(p) { candidates.append(principal) }
        var best: Fit?
        for d in candidates {
            guard let fit = fit(p, direction: d, options: options) else { continue }
            if best == nil || fit.circularFraction > best!.circularFraction { best = fit }
        }
        return best
    }

    /// Fixes the dents. `force`: even if the part as a whole does not look like it, fixes the slices that are circular.
    public static func apply(_ mesh: TriangleMesh, force: Bool = false, options: Options = Options()) -> (mesh: TriangleMesh, report: Report?) {
        guard let fit = detect(mesh, options: options), qualifies(fit, force: force, options: options) else { return (mesh, nil) }
        return apply(mesh, fit: fit, force: force, options: options)
    }

    /// The fit is good enough to correct with (in automatic mode, most of the height circular).
    public static func qualifies(_ fit: Fit, force: Bool = false, options: Options = Options()) -> Bool {
        fit.circularFraction >= (force ? 0.15 : options.autoMinimumCircularFraction)
    }

    /// Corrects `mesh` with an already made fit (in the same frame): that way the textured model receives exactly the same
    /// correction as the mesh that is printed.
    public static func apply(_ mesh: TriangleMesh, fit: Fit, force: Bool = false, options: Options = Options()) -> (mesh: TriangleMesh, report: Report?) {
        let n = fit.radius.count
        // Smoothed profile (median of 5 slices) and a weight that goes from 1 to 0 over two slices at the border of the
        // circular areas (no step between what is corrected and what is not).
        var profile = [Double](repeating: 0, count: n), weight = [Double](repeating: 0, count: n)
        for i in 0..<n {
            let window = (max(0, i - 2)...min(n - 1, i + 2)).filter { fit.circular[$0] }.map { fit.radius[$0] }.sorted()
            profile[i] = window.isEmpty ? fit.radius[i] : window[window.count / 2]
            let near = (max(0, i - 2)...min(n - 1, i + 2)).filter { fit.circular[$0] }.count
            weight[i] = fit.circular[i] ? Double(near) / Double(min(n - 1, i + 2) - max(0, i - 2) + 1) : 0
        }
        var out = mesh
        let d = fit.direction
        let count = mesh.positions.count
        // Radial correction of each vertex; those that depart more than allowed inside a circular area are left "free" and
        // take that of their neighbors (otherwise, the deep dent ended up as a crater of stretched faces).
        var correction = [Double](repeating: 0, count: count)
        var free = [Bool](repeating: false, count: count), protruding = [Bool](repeating: false, count: count)
        var geometry = [(h: Double, radial: SIMD3<Double>, r: Double)](repeating: (0, .zero, 0), count: count)
        for (k, q) in mesh.positions.enumerated() {
            let v = SIMD3<Double>(q) - fit.point
            let h = simd_dot(v, d)
            let radial = v - h * d
            let r = simd_length(radial)
            geometry[k] = (h, radial, r)
            guard r > 1e-9 else { continue }
            let x = (h - fit.bottom) / options.sliceHeight - 0.5
            let i0 = max(0, min(n - 1, Int(x.rounded(.down)))), i1 = min(n - 1, i0 + 1)
            let t = max(0, min(1, x - Double(i0)))
            let w = weight[i0] * (1 - t) + weight[i1] * t
            guard w > 0 else { continue }
            let target = profile[i0] * (1 - t) + profile[i1] * t
            let delta = target - r
            // Forced (the user or the assistant asked for it), also outward bumps of up to double.
            let outward = force ? 2.0 : 1.0
            let limit = delta > 0 ? min(options.maxInwardRelative * target, options.maxInwardAbsolute)
                                  : outward * min(options.maxOutwardRelative * target, options.maxOutwardAbsolute)
            if abs(delta) <= limit { correction[k] = w * delta } else if delta > 0 { free[k] = true } else { protruding[k] = true }
        }
        var neighbors = [[Int]](repeating: [], count: count)
        for t in stride(from: 0, to: mesh.indices.count - 2, by: 3) {
            let a = Int(mesh.indices[t]), b = Int(mesh.indices[t + 1]), c = Int(mesh.indices[t + 2])
            neighbors[a] += [b, c]; neighbors[b] += [a, c]; neighbors[c] += [a, b]
        }
        // What sticks out is respected (a protrusion), except for a lone spike: if almost none of its neighbors sticks out,
        // it is noise and follows those around it.
        for k in 0..<count where protruding[k] && !neighbors[k].isEmpty {
            let alsoOut = neighbors[k].filter { protruding[$0] }.count
            if Double(alsoOut) < 0.3 * Double(neighbors[k].count) { free[k] = true }
        }
        if free.contains(true) {
            for _ in 0..<20 {
                for k in 0..<count where free[k] && !neighbors[k].isEmpty {
                    correction[k] = neighbors[k].map { correction[$0] }.reduce(0, +) / Double(neighbors[k].count)
                }
            }
        }
        // Fin at the foot: what sticks out in the bottom 2 mm is what remains after capping the base where there were
        // leftovers of table or sheet (a 1 mm tab), not the part: it goes to the profile radius just above. A real foot is
        // taller.
        let lowest = geometry.map(\.h).min() ?? 0
        let start = min(n - 1, max(0, Int(((lowest - fit.bottom) + 3) / options.sliceHeight)))
        if options.clampBaseFin, let reference = (start..<min(n, start + Int(12 / options.sliceHeight))).first(where: { fit.circular[$0] }) {
            let rRef = profile[reference]
            for k in 0..<count where geometry[k].h - lowest < 2 && geometry[k].r > rRef + max(0.3, options.maxRelativeSpread * rRef) {
                correction[k] = rRef - geometry[k].r
            }
        }
        var moved = 0, total = 0.0, maxC = 0.0
        for k in 0..<count {
            let c = correction[k], g = geometry[k]
            guard abs(c) > 1e-6, g.r > 1e-9 else { continue }
            out.positions[k] = SIMD3<Float>(fit.point + g.h * d + g.radial / g.r * (g.r + c))
            moved += 1
            total += abs(c)
            maxC = max(maxC, abs(c))
        }
        let diameters = zip(fit.radius, fit.circular).filter(\.1).map { 2 * $0.0 }.sorted()
        let report = Report(axisPoint: [fit.point.x, fit.point.y, fit.point.z], axisDirection: [d.x, d.y, d.z],
                            circularFraction: fit.circularFraction, meanCorrection: moved > 0 ? total / Double(moved) : 0,
                            maxCorrection: maxC, verticesMoved: moved,
                            medianDiameter: diameters.isEmpty ? 0 : diameters[diameters.count / 2])
        return (out, moved > 0 ? report : nil)
    }

    // MARK: - Fit

    /// Slices along `direction`: center of each section (least-squares circle), axis from the median of the centers, and
    /// radius and roundness of each slice.
    static func fit(_ p: [SIMD3<Double>], direction: SIMD3<Double>, options: Options) -> Fit? {
        let d = simd_normalize(direction)
        let helper: SIMD3<Double> = abs(d.x) < 0.9 ? [1, 0, 0] : [0, 1, 0]
        let u = simd_normalize(simd_cross(helper, d)), v = simd_cross(d, u)
        let heights = p.map { simd_dot($0, d) }
        guard let lo = heights.min(), let hi = heights.max(), hi - lo > 3 * options.sliceHeight else { return nil }
        let n = max(1, Int(((hi - lo) / options.sliceHeight).rounded(.up)))
        var slices = [[SIMD2<Double>]](repeating: [], count: n)
        var sliceHeights = [[Double]](repeating: [], count: n)
        for (i, q) in p.enumerated() {
            let s = min(n - 1, Int((heights[i] - lo) / options.sliceHeight))
            slices[s].append(SIMD2(simd_dot(q, u), simd_dot(q, v)))
            sliceHeights[s].append(heights[i] - lo)
        }
        // Center: median of the centers of the slices with enough points (the caps do not count: their points fill the
        // disk).
        var cu: [Double] = [], cv: [Double] = []
        for s in slices where s.count >= 12 {
            if let c = circleCenter(s) { cu.append(c.x); cv.append(c.y) }
        }
        guard cu.count >= 3 else { return nil }
        cu.sort(); cv.sort()
        let center2 = SIMD2(cu[cu.count / 2], cv[cv.count / 2])
        var radius = [Double](repeating: 0, count: n), circular = [Bool](repeating: false, count: n)
        var circularCount = 0, populated = 0
        for (s, pts) in slices.enumerated() {
            guard pts.count >= 12 else { continue }
            populated += 1
            // Radius against height within the slice (least-squares line): on a shoulder or a cone the radius changes with
            // height and that is not a lack of roundness. Radius = the line at the center of the slice.
            let rs = pts.map { simd_length($0 - center2) }
            let hs = sliceHeights[s]
            let mh = hs.reduce(0, +) / Double(hs.count), mr = rs.reduce(0, +) / Double(rs.count)
            var sxy = 0.0, sxx = 0.0
            for (h, r) in zip(hs, rs) { sxy += (h - mh) * (r - mr); sxx += (h - mh) * (h - mh) }
            let slope = sxx > 1e-12 ? sxy / sxx : 0
            let residuals = zip(hs, rs).map { $1 - slope * ($0 - mh) }.sorted()
            let atCenter = residuals[residuals.count / 2] + slope * ((Double(s) + 0.5) * options.sliceHeight - mh)
            let r = atCenter
            let mad = residuals.map { abs($0 - residuals[residuals.count / 2]) }.sorted()[residuals.count / 2]
            var sectors = Set<Int>()
            for q in pts { sectors.insert(Int(((atan2(q.y - center2.y, q.x - center2.x) + .pi) / (2 * .pi) * 24).rounded(.down)) % 24) }
            radius[s] = r
            let tolerance = max(options.maxRelativeSpread * r, options.maxAbsoluteSpread)
            let median = residuals[residuals.count / 2]
            let onCircle = residuals.filter { abs($0 - median) <= tolerance }.count
            let outward = residuals.filter { $0 - median > tolerance }.count
            let round = r > 0 && Double(onCircle) >= options.minRoundFraction * Double(residuals.count)
                && Double(outward) <= options.maxOutwardFraction * Double(residuals.count)
            _ = mad
            circular[s] = round && Double(sectors.count) / 24 >= options.minAngularCoverage
            if circular[s] { circularCount += 1 }
        }
        guard populated > 0 else { return nil }
        let point = center2.x * u + center2.y * v + lo * d
        return Fit(point: point, direction: d, bottom: 0, radius: radius, circular: circular,
                   circularFraction: Double(circularCount) / Double(populated))
    }

    /// Least-squares circle (Kåsa): center of the points of a section.
    public static func circleCenter(_ pts: [SIMD2<Double>]) -> SIMD2<Double>? {
        var sxx = 0.0, sxy = 0.0, syy = 0.0, sx = 0.0, sy = 0.0, sxz = 0.0, syz = 0.0, sz = 0.0
        let n = Double(pts.count)
        for q in pts {
            let z = q.x * q.x + q.y * q.y
            sxx += q.x * q.x; sxy += q.x * q.y; syy += q.y * q.y; sx += q.x; sy += q.y
            sxz += q.x * z; syz += q.y * z; sz += z
        }
        // [sxx sxy sx; sxy syy sy; sx sy n] · [a b c] = [sxz syz sz]; center = (a/2, b/2).
        let m = simd_double3x3(rows: [SIMD3(sxx, sxy, sx), SIMD3(sxy, syy, sy), SIMD3(sx, sy, n)])
        guard abs(m.determinant) > 1e-12 else { return nil }
        let sol = m.inverse * SIMD3(sxz, syz, sz)
        return SIMD2(sol.x / 2, sol.y / 2)
    }

    /// Principal axis (the one of greatest extent) of the points.
    static func principalAxis(_ p: [SIMD3<Double>]) -> SIMD3<Double>? {
        let c = p.reduce(.zero, +) / Double(p.count)
        var cov = simd_double3x3(0)
        for q in p {
            let v = q - c
            cov += simd_double3x3(columns: (v * v.x, v * v.y, v * v.z))
        }
        // Power iteration.
        var x = SIMD3<Double>(0.577, 0.577, 0.577)
        for _ in 0..<50 {
            let y = cov * x
            let len = simd_length(y)
            guard len > 1e-12 else { return nil }
            x = y / len
        }
        return x
    }
}
