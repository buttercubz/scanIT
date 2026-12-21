import Foundation
import simd

/// How far each ideal shape of the part (flat faces P*, cylinders C*, sections of a part of revolution) departs from what
/// came out in the mesh: the exact measurement to decide what to perfect, in addition to the images.
public enum ShapeConformance {
    public struct Shape: Codable, Sendable, Equatable {
        public var id: String
        /// "plane", "hole", "boss".
        public var kind: String
        public var area: Double
        /// RMS and extremes of the deviation (mm): + sticks out from the ideal (out of the material), − sinks in.
        public var rms: Double
        public var maxOut: Double
        public var maxIn: Double
        /// Where the largest deviation is.
        public var worstAt: [Double]
        /// Ø (cylinders) or normal (planes), for the text.
        public var detail: String

        public var text: String {
            let at = worstAt.map { String(format: "%.1f", $0) }.joined(separator: ", ")
            return String(format: "%@ %@ %@ (%.0f mm²): RMS %.2f mm, sticks out up to %+.2f and sinks up to %+.2f mm (worst at %@)",
                          id, kind, detail, area, rms, maxOut, maxIn, at)
        }
    }

    public struct Section: Codable, Sendable, Equatable {
        /// Height along the axis from the base of the part (mm).
        public var height: Double
        /// Healthy radius (85th percentile) and how far the worst of the section sinks relative to it (mm).
        public var radius: Double
        public var dent: Double
        public var at: [Double]
    }

    /// Detected flat faces and cylinders with their deviation from the ideal shape, from most to least deviated.
    public static func shapes(_ mesh: TriangleMesh) -> (shapes: [Shape], features: MeshFeatures) {
        let (features, labels) = FeatureExtractor.extractLabeled(mesh)
        let planes = features.planes.count
        var perShape = [[Int]](repeating: [], count: planes + features.cylinders.count)
        for (t, l) in labels.enumerated() where l >= 0 && Int(l) < perShape.count {
            for k in 0..<3 { perShape[Int(l)].append(Int(mesh.indices[3 * t + k])) }
        }
        var out: [Shape] = []
        for (k, vertices) in perShape.enumerated() where !vertices.isEmpty {
            let unique = Array(Set(vertices))
            var d: [Double] = []
            var points: [SIMD3<Double>] = []
            let id: String, kind: String, area: Double, detail: String
            if k < planes {
                let p = features.planes[k]
                let n = p.normal.simd
                for v in unique { let q = SIMD3<Double>(mesh.positions[v]); points.append(q); d.append(simd_dot(n, q) - p.offset) }
                (id, kind, area) = (p.id, "plane", p.area)
                detail = String(format: "normal (%.2f, %.2f, %.2f)", n.x, n.y, n.z)
            } else {
                let c = features.cylinders[k - planes]
                let axis = simd_normalize(c.axis.simd), center = c.center.simd
                for v in unique {
                    let q = SIMD3<Double>(mesh.positions[v])
                    let w = q - center
                    let r = simd_length(w - simd_dot(w, axis) * axis)
                    points.append(q)
                    // + out of the material: in a hole, smaller radius (the wall goes into the hole).
                    d.append(c.isHole ? c.radius - r : r - c.radius)
                }
                (id, kind, area) = (c.id, c.isHole ? "hole" : "boss", c.area)
                detail = String(format: "Ø %.2f mm", c.diameter)
            }
            let rms = (d.map { $0 * $0 }.reduce(0, +) / Double(d.count)).squareRoot()
            let worst = d.indices.max { abs(d[$0]) < abs(d[$1]) } ?? 0
            let w = points[worst]
            out.append(Shape(id: id, kind: kind, area: area, rms: rms, maxOut: d.max() ?? 0, maxIn: d.min() ?? 0,
                             worstAt: [w.x, w.y, w.z], detail: detail))
        }
        out.sort { max($0.maxOut, -$0.maxIn) > max($1.maxOut, -$1.maxIn) }
        return (out, features)
    }

    /// Part of revolution: the sections (every 2 mm) that depart most from the circle, with how far they sink.
    public static func sections(_ mesh: TriangleMesh, minimumDent: Double = 0.3, limit: Int = 6) -> (fit: RevolutionFit.Fit, worst: [Section])? {
        guard let fit = RevolutionFit.detect(mesh), fit.circularFraction >= 0.3 else { return nil }
        let d = fit.direction
        let p = mesh.positions.map { SIMD3<Double>($0) }
        let h = p.map { simd_dot($0 - fit.point, d) }
        guard let lo = h.min(), let hi = h.max(), hi > lo else { return nil }
        let n = max(1, Int(((hi - lo) / 2).rounded(.up)))
        var bins = [[Int]](repeating: [], count: n)
        for i in p.indices { bins[min(n - 1, Int((h[i] - lo) / 2))].append(i) }
        var worst: [Section] = []
        for (b, idx) in bins.enumerated() where idx.count >= 24 {
            let radii = idx.map { i -> Double in let w = p[i] - fit.point; return simd_length(w - simd_dot(w, d) * d) }
            let sorted = radii.sorted()
            let healthy = sorted[Int(Double(sorted.count - 1) * 0.85)]
            guard let k = radii.indices.min(by: { radii[$0] < radii[$1] }) else { continue }
            let dent = healthy - radii[k]
            // Only what is between 25% and 100% of the healthy radius: the center of a cap is not a dent.
            guard dent >= minimumDent, radii[k] > healthy * 0.5 else { continue }
            let q = p[idx[k]]
            worst.append(Section(height: Double(b) * 2 + 1, radius: healthy, dent: dent, at: [q.x, q.y, q.z]))
        }
        worst.sort { $0.dent > $1.dent }
        return (fit, Array(worst.prefix(limit)))
    }
}
