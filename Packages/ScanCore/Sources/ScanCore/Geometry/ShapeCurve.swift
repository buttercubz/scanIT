import Foundation
import simd

/// Points of an outline that are passed with a smooth curve instead of a corner: `true` (all) or their positions.
public enum ShapeSmooth: Codable, Sendable, Equatable {
    case all
    case points([Int])

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let all = try? c.decode(Bool.self) { self = all ? .all : .points([]); return }
        self = .points(try c.decode([Int].self))
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .all: try c.encode(true)
        case .points(let p): try c.encode(p)
        }
    }
}

/// Curved outlines. A single rule covers arcs, circles and free curves: at a smooth point the tangent is that of the circle
/// through it and its two neighbors, and a stretch between a corner and a smooth point is an arc. So corner, smooth, corner
/// is exactly the arc through the three points, and points taken from a circle give back the circle.
public enum ShapeCurve {
    /// How far the segments may stray from the real curve (mm): below what any printer can show.
    static let tolerance = 0.01

    /// The outline in short segments. `points`: [u, v], or [u, v, r] for a corner rounded with radius r.
    static func resolve(_ points: [[ShapeNumber]], smooth: ShapeSmooth?, closed: Bool, _ values: [String: Double],
                        _ what: String) throws -> (points: [SIMD2<Double>], curved: Bool) {
        var p: [SIMD2<Double>] = [], radii: [Double] = []
        for (i, raw) in points.enumerated() {
            guard raw.count == 2 || raw.count == 3 else { throw ShapeError("\(what)[\(i)]: [u, v] or [u, v, corner radius]") }
            let v = try raw.map { try $0.resolve(values) }
            p.append(SIMD2(v[0], v[1]))
            radii.append(v.count == 3 ? v[2] : 0)
        }
        let n = p.count
        var isSmooth = [Bool](repeating: false, count: n)
        switch smooth {
        case .all: isSmooth = isSmooth.map { _ in true }
        case .points(let list):
            for i in list {
                guard isSmooth.indices.contains(i) else { throw ShapeError("smooth: there is no point \(i) (\(what) has \(n), from 0 to \(n - 1))") }
                isSmooth[i] = true
            }
        case nil: break
        }
        if !closed, n > 0 { (isSmooth[0], isSmooth[n - 1]) = (false, false) }
        guard isSmooth.contains(true) || radii.contains(where: { $0 != 0 }) else { return (p, false) }
        for i in 0..<n where radii[i] != 0 {
            guard radii[i] > 0 else { throw ShapeError("\(what)[\(i)]: the corner radius cannot be negative") }
            guard closed || (i > 0 && i < n - 1) else { throw ShapeError("\(what)[\(i)]: the end of an open line has no corner to round") }
            guard !isSmooth[i], !isSmooth[(i + n - 1) % n], !isSmooth[(i + 1) % n] else {
                throw ShapeError("\(what)[\(i)]: a corner radius needs straight sides, and that point or one next to it is in smooth")
            }
        }
        return (flatten(p, radii: radii, smooth: isSmooth, closed: closed), true)
    }

    /// `radii` and `smooth` run parallel to `p`.
    static func flatten(_ p: [SIMD2<Double>], radii: [Double], smooth: [Bool], closed: Bool) -> [SIMD2<Double>] {
        let n = p.count
        guard n >= 3 else { return p }
        func unit(_ v: SIMD2<Double>) -> SIMD2<Double> { let l = simd_length(v); return l > 1e-12 ? v / l : .zero }
        // Tangent of the circle through each smooth point and its neighbors.
        let tangent = (0..<n).map { i -> SIMD2<Double> in
            guard smooth[i] else { return .zero }
            let a = p[i] - p[(i + n - 1) % n], b = p[(i + 1) % n] - p[i]
            return unit(a / max(simd_length_squared(a), 1e-18) + b / max(simd_length_squared(b), 1e-18))
        }
        // How much of each side a rounded corner takes; if two do not fit on a side, both shrink.
        let half = (0..<n).map { i -> Double in
            guard radii[i] > 0 else { return 0 }
            let u = unit(p[(i + n - 1) % n] - p[i]), v = unit(p[(i + 1) % n] - p[i])
            return acos(min(1, max(-1, simd_dot(u, v)))) / 2
        }
        let wanted = (0..<n).map { radii[$0] > 0 && half[$0] > 1e-4 && half[$0] < .pi / 2 - 1e-6 ? radii[$0] / tan(half[$0]) : 0 }
        func fits(_ i: Int, _ j: Int) -> Double {
            let need = wanted[i] + wanted[j]
            return need > 0 ? min(1, simd_distance(p[i], p[j]) * 0.999 / need) : 1
        }

        var out: [SIMD2<Double>] = []
        for i in 0..<n {
            let before = (i + n - 1) % n, after = (i + 1) % n
            if wanted[i] > 0 {
                let t = wanted[i] * min(fits(before, i), fits(i, after)), r = t * tan(half[i])
                let u = unit(p[before] - p[i]), v = unit(p[after] - p[i])
                let c = p[i] + unit(u + v) * (r / sin(half[i])), from = p[i] + u * t - c, turn = .pi - 2 * half[i]
                let sign: Double = u.x * v.y - u.y * v.x > 0 ? -1 : 1, steps = count(turn: turn, radius: r)
                for k in 0...steps {
                    let a = sign * turn * Double(k) / Double(steps)
                    out.append(c + SIMD2(from.x * cos(a) - from.y * sin(a), from.x * sin(a) + from.y * cos(a)))
                }
            } else {
                out.append(p[i])
            }
            guard closed || i < n - 1, smooth[i] || smooth[after] else { continue }
            let chord = p[after] - p[i], length = simd_length(chord)
            guard length > 1e-9 else { continue }
            let c = chord / length
            // At a corner, the tangent that makes the stretch an arc: the other one mirrored.
            func mirrored(_ t: SIMD2<Double>) -> SIMD2<Double> { 2 * simd_dot(t, c) * c - t }
            let t0 = smooth[i] ? tangent[i] : mirrored(tangent[after]), t1 = smooth[after] ? tangent[after] : mirrored(tangent[i])
            let a0 = acos(min(1, max(-1, simd_dot(t0, c)))), a1 = acos(min(1, max(-1, simd_dot(t1, c))))
            guard a0 + a1 > 1e-6 else { continue }
            // Handles that reproduce an arc when both angles match.
            let h0 = t0 * (length * 2 / (3 * (1 + max(cos(a0), 0)))), h1 = t1 * (length * 2 / (3 * (1 + max(cos(a1), 0))))
            let q1 = p[i] + h0, q2 = p[after] - h1
            let steps = count(turn: a0 + a1, radius: length / max(2 * sin(min((a0 + a1) / 2, .pi / 2)), 1e-9))
            for k in 1..<max(2, steps) {
                let t = Double(k) / Double(max(2, steps)), s = 1 - t
                out.append(p[i] * (s * s * s) + q1 * (3 * s * s * t) + q2 * (3 * s * t * t) + p[after] * (t * t * t))
            }
        }
        return out
    }

    private static func count(turn: Double, radius: Double) -> Int {
        min(48, max(2, Int((turn / (8 * tolerance / max(radius, tolerance)).squareRoot()).rounded(.up))))
    }

    // MARK: - From a measured outline

    public struct Fit: Sendable {
        /// Few points, ready for a `polygon`.
        public var points: [SIMD2<Double>]
        /// Which ones are smooth.
        public var smooth: ShapeSmooth
        /// Farthest the measured outline ends up from the curve (mm).
        public var error: Double
    }

    /// The fewest points whose curve follows a closed, densely measured outline to within `tolerance`. `nil` if more than
    /// `limit` are needed.
    public static func fit(_ loop: [SIMD2<Double>], tolerance: Double, limit: Int = 40) -> Fit? {
        guard loop.count >= 8 else { return nil }
        // Evenly spaced, so that a corner is judged by its shape and not by where the mesh has its triangles.
        var along = [0.0]
        for i in loop.indices { along.append(along[i] + simd_distance(loop[i], loop[(i + 1) % loop.count])) }
        let total = along.last!, n = min(720, max(120, Int(total / 0.25)))
        guard total > 1 else { return nil }
        var j = 0
        let dense = (0..<n).map { k -> SIMD2<Double> in
            let s = total * Double(k) / Double(n)
            while along[j + 1] < s { j += 1 }
            let l = along[j + 1] - along[j]
            return loop[j] + (loop[(j + 1) % loop.count] - loop[j]) * (l > 1e-12 ? (s - along[j]) / l : 0)
        }
        let step = total / Double(n), w = max(2, Int((max(4 * tolerance, total * 0.01) / step).rounded()))
        // Corners: where it turns more than 40° in a very short stretch, and more than around it.
        let turns = (0..<n).map { i -> Double in
            let a = dense[i] - dense[(i + n - w) % n], b = dense[(i + w) % n] - dense[i]
            return acos(min(1, max(-1, simd_dot(a, b) / max(simd_length(a) * simd_length(b), 1e-12))))
        }
        let corners = Set((0..<n).filter { i in turns[i] > 40 * .pi / 180 && (-w...w).allSatisfy { d in d == 0 || (turns[(i + d + n) % n], -d) < (turns[i], 0) } })
        var chosen = corners
        if corners.count < 3 { for k in 0..<4 { chosen.insert(((corners.min() ?? 0) + k * n / 4) % n) } }
        while true {
            let keys = chosen.sorted(), curve = flatten(keys.map { dense[$0] }, radii: keys.map { _ in 0 }, smooth: keys.map { !corners.contains($0) }, closed: true)
            let line = ShapeProfile.Lines([curve + [curve[0]]])
            // The point farthest away in each stretch; the ones that are too far get a new point there.
            var worst = 0.0, extra: [(Double, Int)] = []
            for (k, from) in keys.enumerated() {
                let to = k + 1 < keys.count ? keys[k + 1] : keys[0] + n
                guard to - from > 1 else { continue }
                var far = (0.0, from)
                for i in (from + 1)..<to { let d = line.distance(dense[i % n]); if d > far.0 { far = (d, i) } }
                worst = max(worst, far.0)
                if far.0 > tolerance, to - from >= 4 { extra.append((far.0, min(to - 2, max(from + 2, (far.1 + (from + to) / 2) / 2)) % n)) }
            }
            if worst <= tolerance || extra.isEmpty {
                guard worst <= tolerance * 1.5 else { return nil }
                let all = corners.isEmpty
                return Fit(points: keys.map { dense[$0] }, smooth: all ? .all : .points(keys.indices.filter { !corners.contains(keys[$0]) }), error: worst)
            }
            // The worst third at a time: a point also corrects its neighbors.
            for (_, i) in extra.sorted(by: { $0.0 > $1.0 }).prefix(max(1, extra.count / 3)) { chosen.insert(i) }
            guard chosen.count <= limit else { return nil }
        }
    }
}
