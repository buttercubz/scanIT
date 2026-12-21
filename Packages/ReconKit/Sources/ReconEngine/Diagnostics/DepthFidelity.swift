import Foundation
import ScanCore
import simd

/// The part that gets printed against what the depth sensor (TrueDepth, LiDAR) measured: where they disagree repeatedly. It
/// is a second opinion independent of the photos, not a finer reference than them: averaging an entire scan, TrueDepth is
/// off by 0.5–0.7 mm (measured on the sheet, which is flat) and rounds off inside corners.
public enum DepthFidelity {
    /// Below this nothing is flagged: it is the sensor's error.
    public static let zoneThreshold = 2.0
    /// Next to the sheet the sensor blends the part with the paper.
    public static let baseBand = 8.0

    /// A depth map with its camera (in the coordinate system of `points`, mm).
    struct DepthView: Sendable {
        var camera: PartCamera
        /// Distance along the optical axis, in the sensor's unit (m). ≤ 0 or not finite = no data.
        var values: [Float]
        var width: Int
        var height: Int
    }

    public struct Zone: Sendable, Equatable {
        public var id: String
        /// Center in the STL coordinate system (mm).
        public var center: SIMD3<Double>
        public var radius: Double
        /// mm along the normal: > 0 the mesh protrudes beyond what the sensor measured; < 0 the sensor sees surface outside
        /// it.
        public var deviation: Double
        public var photos: Int
        /// Why to distrust this zone (inside corner, contact with the sheet).
        public var caution: String?

        public var text: String {
            String(format: "%@ at (%.1f, %.1f, %.1f), radius %.0f mm: ", id, center.x, center.y, center.z, radius)
                + String(format: deviation > 0 ? "the mesh protrudes %.1f mm beyond what the sensor measured" : "the sensor sees surface %.1f mm outside the mesh",
                         abs(deviation))
                + " · \(photos) photos" + (caution.map { " · DOUBTFUL, \($0)" } ?? "")
        }
    }

    public struct Check: Sendable {
        public var photos: Int
        /// Median of |difference| (mm) and fraction of the surface measured at ≤ 1 mm and at ≤ 2 mm.
        public var medianDifference: Double
        public var withinOne: Double
        public var withinTwo: Double
        /// Median distance from the sensor to the part (mm): the farther, the more noise.
        public var medianDistance: Double
        public var zones: [Zone]
        /// Per-vertex difference of the mesh that gets printed (mm; 0 where there is no measurement).
        public var vertexDeviation: [Double]
        /// Fraction of the vertices with a measurement.
        public var measured: Double
    }

    private struct Cell: Hashable { var x: Int32, y: Int32, z: Int32, side: Int8 }
    private struct Hit { var triangle: Int32; var difference: Float; var view: Int32 }

    /// - Parameters:
    ///   - points: vertices in the camera coordinate system (mm); `stl`: the same ones in the STL's.
    static func compare(points: [SIMD3<Double>], indices: [UInt32], stl: [SIMD3<Double>], views: [DepthView], cell: Double = 6) -> Check? {
        let count = indices.count / 3
        guard count > 0, !views.isEmpty, points.count == stl.count else { return nil }
        let triangles = (0..<count).map { SIMD3(Int(indices[3 * $0]), Int(indices[3 * $0 + 1]), Int(indices[3 * $0 + 2])) }
        let normals = triangles.map { t -> SIMD3<Double> in
            let n = simd_cross(points[t.y] - points[t.x], points[t.z] - points[t.x]), l = simd_length(n)
            return l > 1e-12 ? n / l : .zero
        }

        // Each photo: the mesh seen from its camera (z-buffer) against the depth map.
        struct ViewHits { var hits: [(triangle: Int32, mesh: Double, sensor: Double, cosine: Double)] = [] }
        let storage = UnsafeMutableBufferPointer<ViewHits>.allocate(capacity: views.count)
        _ = storage.initialize(from: repeatElement(ViewHits(), count: views.count))
        defer { storage.baseAddress?.deinitialize(count: views.count); storage.deallocate() }
        nonisolated(unsafe) let out = storage
        DispatchQueue.concurrentPerform(iterations: views.count) { v in
            out[v].hits = project(views[v], points: points, triangles: triangles, normals: normals)
        }
        let perView = Array(storage)

        // The sensor brings its own scale (and a bias of ~1 mm, different in each photo): it is matched by the photo's
        // median, without straying more than 6% from that of the whole scan. Shape is compared here; scale is discussed
        // separately.
        func median(_ v: [Double]) -> Double { let s = v.sorted(); return s.isEmpty ? .nan : s[s.count / 2] }
        let global = median(perView.flatMap { $0.hits.map { $0.mesh / $0.sensor } })
        guard global.isFinite, global > 0 else { return nil }
        var hits: [Hit] = [], distances: [Double] = [], used = 0
        for (v, view) in perView.enumerated() where view.hits.count >= 50 {
            let own = median(view.hits.map { $0.mesh / $0.sensor })
            let ratio = min(max(own, global * 0.94), global * 1.06)
            used += 1
            distances.append(median(view.hits.map(\.mesh)))
            for h in view.hits {
                // + = the sensor sees the surface farther away: the mesh protrudes.
                let difference = (h.sensor * ratio - h.mesh) * h.cosine
                guard abs(difference) < 15 else { continue }
                hits.append(Hit(triangle: h.triangle, difference: Float(difference), view: Int32(v)))
            }
        }
        guard used >= 3, hits.count >= 500 else { return nil }

        // Average over surface cells (position and facing direction: the two faces of a wall are not mixed).
        func key(_ t: Int) -> Cell {
            let f = triangles[t], c = (points[f.x] + points[f.y] + points[f.z]) / 3 / cell, n = normals[t], a = simd_abs(n)
            let axis = a.x >= a.y && a.x >= a.z ? 0 : a.y >= a.z ? 1 : 2
            return Cell(x: Int32(c.x.rounded(.down)), y: Int32(c.y.rounded(.down)), z: Int32(c.z.rounded(.down)),
                        side: Int8(axis * 2 + (n[axis] > 0 ? 1 : 0)))
        }
        let keys = (0..<count).map(key)
        struct Bin { var even: [Double] = [], odd: [Double] = [], views = Set<Int32>(), stl = SIMD3<Double>(), at = SIMD3<Double>(), toCamera = SIMD3<Double>() }
        var bins: [Cell: Bin] = [:]
        for h in hits {
            let t = Int(h.triangle), f = triangles[t]
            var b = bins[keys[t]] ?? Bin()
            if h.view % 2 == 0 { b.even.append(Double(h.difference)) } else { b.odd.append(Double(h.difference)) }
            b.views.insert(h.view)
            b.stl += (stl[f.x] + stl[f.y] + stl[f.z]) / 3
            let p = (points[f.x] + points[f.y] + points[f.z]) / 3
            b.at += p
            b.toCamera += simd_normalize(views[Int(h.view)].camera.center - p)
            bins[keys[t]] = b
        }
        struct Surface { var value: Double, repeated: Bool, views: Set<Int32>, stl: SIMD3<Double>, at: SIMD3<Double>, out: SIMD3<Double>, weight: Int }
        let needed = max(4, min(8, used / 6))
        var surface: [Cell: Surface] = [:]
        for (k, b) in bins {
            let n = b.even.count + b.odd.count
            guard b.views.count >= needed, n >= 12 else { continue }
            let value = median(b.even + b.odd), e = median(b.even), o = median(b.odd)
            // Two independent halves of the photos have to say the same.
            let repeated = b.even.count >= 5 && b.odd.count >= 5 && e * o > 0 && min(abs(e), abs(o)) >= 0.6 * zoneThreshold
            surface[k] = Surface(value: value, repeated: repeated, views: b.views, stl: b.stl / Double(n), at: b.at / Double(n),
                                 out: simd_normalize(b.toCamera), weight: n)
        }
        guard surface.count >= 10 else { return nil }

        let values = surface.values.map { abs($0.value) }
        let flagged = surface.filter { $0.value.repeated && abs($0.value.value) >= zoneThreshold }
        var vertexDeviation = [Double](repeating: 0, count: stl.count), weight = [Int](repeating: 0, count: stl.count)
        for t in 0..<count {
            guard let s = surface[keys[t]] else { continue }
            for i in [triangles[t].x, triangles[t].y, triangles[t].z] { vertexDeviation[i] += s.value; weight[i] += 1 }
        }
        for i in stl.indices where weight[i] > 0 { vertexDeviation[i] /= Double(weight[i]) }
        return Check(photos: used, medianDifference: median(values),
                     withinOne: Double(values.filter { $0 <= 1 }.count) / Double(values.count),
                     withinTwo: Double(values.filter { $0 <= 2 }.count) / Double(values.count),
                     medianDistance: median(distances),
                     zones: cluster(flagged.map { ($0.key, $0.value.value, $0.value.views, $0.value.stl, $0.value.at, $0.value.out, $0.value.weight) },
                                    points: points),
                     vertexDeviation: vertexDeviation, measured: Double(weight.filter { $0 > 0 }.count) / Double(max(1, stl.count)))
    }

    /// Neighboring cells with the same sign, together; from largest to smallest.
    private static func cluster(_ cells: [(key: Cell, value: Double, views: Set<Int32>, stl: SIMD3<Double>, at: SIMD3<Double>, out: SIMD3<Double>, weight: Int)],
                                points: [SIMD3<Double>]) -> [Zone] {
        var left = Array(cells.indices), zones: [Zone] = []
        while let first = left.popLast() {
            var group = [first], frontier = [first]
            while let i = frontier.popLast() {
                let near = left.filter { j in
                    let a = cells[i].key, b = cells[j].key
                    return abs(a.x - b.x) <= 1 && abs(a.y - b.y) <= 1 && abs(a.z - b.z) <= 1 && cells[i].value * cells[j].value > 0
                }
                left.removeAll(where: near.contains)
                group += near; frontier += near
            }
            let total = Double(group.map { cells[$0].weight }.reduce(0, +))
            func mean(_ f: (Int) -> SIMD3<Double>) -> SIMD3<Double> { group.map { f($0) * Double(cells[$0].weight) }.reduce(.zero, +) / total }
            let center = mean { cells[$0].stl }, at = mean { cells[$0].at }, outward = simd_normalize(mean { cells[$0].out })
            let deviation = group.map { cells[$0].value * Double(cells[$0].weight) }.reduce(0, +) / total
            // A lone cell at the limit is noise.
            if group.count == 1, abs(deviation) < 1.25 * zoneThreshold { continue }
            var caution: String?
            if center.z < baseBand {
                caution = deviation > 0 ? "next to the sheet: it may be paper stuck to the foot of the part, or the sensor blending it"
                    : "next to the sheet the sensor blends the part with the paper"
            } else if deviation < 0 {
                // Inside corner: the part rises around the zone toward the camera. The sensor sees it rounded, outside.
                let around = points.lazy.filter { simd_distance($0, at) < 18 }.map { simd_dot($0 - at, outward) }.sorted()
                if around.count > 20, around[around.count * 9 / 10] > 4 { caution = "inside corner or depression: the sensor rounds corners inward" }
            }
            zones.append(Zone(id: "", center: center, radius: max(3, group.map { simd_distance(cells[$0].stl, center) }.max() ?? 3),
                              deviation: deviation, photos: group.reduce(into: Set<Int32>()) { $0.formUnion(cells[$1].views) }.count, caution: caution))
        }
        zones.sort { ($0.caution == nil ? 1 : 0, abs($0.deviation) * $0.radius) > ($1.caution == nil ? 1 : 0, abs($1.deviation) * $1.radius) }
        return zones.prefix(12).enumerated().map { i, z in var z = z; z.id = "R\(i + 1)"; return z }
    }

    /// What each pixel (one of every two) of the mesh and the sensor sees, away from the edges and without grazing views.
    private static func project(_ view: DepthView, points: [SIMD3<Double>], triangles: [SIMD3<Int>],
                                normals: [SIMD3<Double>]) -> [(triangle: Int32, mesh: Double, sensor: Double, cosine: Double)] {
        let camera = view.camera, step = max(1, view.width / 240)
        let w = view.width / step, h = view.height / step
        guard w > 10, h > 10 else { return [] }
        let sx = Double(w) / camera.width, sy = Double(h) / camera.height, back = camera.rotation.transpose
        let front = camera.convention == .openGL ? -1.0 : 1.0
        let projected = points.map { p -> SIMD3<Double> in
            let z = (back * (p - camera.center)).z * front
            guard z > 10, let q = camera.pixel(p) else { return SIMD3(0, 0, -1) }
            return SIMD3(q.x * sx, q.y * sy, z)
        }
        var depth = [Float](repeating: .infinity, count: w * h), owner = [Int32](repeating: -1, count: w * h)
        for (t, f) in triangles.enumerated() {
            let a = projected[f.x], b = projected[f.y], c = projected[f.z]
            guard a.z > 0, b.z > 0, c.z > 0 else { continue }
            let x0 = max(0, Int(min(a.x, b.x, c.x))), x1 = min(w - 1, Int(max(a.x, b.x, c.x)) + 1)
            let y0 = max(0, Int(min(a.y, b.y, c.y))), y1 = min(h - 1, Int(max(a.y, b.y, c.y)) + 1)
            guard x0 <= x1, y0 <= y1 else { continue }
            let area = (b.x - a.x) * (c.y - a.y) - (c.x - a.x) * (b.y - a.y)
            guard abs(area) > 1e-9 else { continue }
            for y in y0...y1 {
                for x in x0...x1 {
                    let px = Double(x) + 0.5, py = Double(y) + 0.5
                    let u = ((px - a.x) * (c.y - a.y) - (c.x - a.x) * (py - a.y)) / area
                    let v = ((b.x - a.x) * (py - a.y) - (px - a.x) * (b.y - a.y)) / area
                    guard u >= 0, v >= 0, u + v <= 1 else { continue }
                    let z = Float(1 / ((1 - u - v) / a.z + u / b.z + v / c.z)), i = y * w + x
                    if z < depth[i] { depth[i] = z; owner[i] = Int32(t) }
                }
            }
        }
        var out: [(triangle: Int32, mesh: Double, sensor: Double, cosine: Double)] = []
        let border = 4
        for y in border..<(h - border) {
            for x in border..<(w - border) {
                let i = y * w + x
                guard owner[i] >= 0 else { continue }
                let z = depth[i]
                // Near an edge the sensor blends the part with what is behind it.
                guard [i - border, i + border, i - border * w, i + border * w].allSatisfy({ abs(depth[$0] - z) < 12 }) else { continue }
                let s = view.values[(y * step + step / 2) * view.width + x * step + step / 2]
                guard s.isFinite, s > 0.05, s < 3 else { continue }
                let f = triangles[Int(owner[i])], p = (points[f.x] + points[f.y] + points[f.z]) / 3
                let cosine = abs(simd_dot(normals[Int(owner[i])], simd_normalize(p - camera.center)))
                guard cosine > 0.5 else { continue }
                out.append((owner[i], Double(z), Double(s) * 1000, cosine))
            }
        }
        return out
    }

    // MARK: - From the scan

    /// `nil` if no posed photo carries depth in meters or there are not enough measurements on the part.
    public static func check(folder: SessionFolder, context: Diagnostics.Context) throws -> Check? {
        let manifest = try folder.readManifest()
        let shots = Dictionary(manifest.activeShots.filter { manifest.hasMetricDepth($0) }.map { ($0.index, $0) }, uniquingKeysWith: { a, _ in a })
        guard !shots.isEmpty else { return nil }
        let trueDepth = shots.values.contains { $0.depthSource == .truedepth }
            ? DepthEncodingCheck.trueDepthEncoding(folder: folder, manifest: manifest).encoding : .meters
        let views = context.cameras.compactMap { camera -> DepthView? in
            guard let shot = shots[camera.shotIndex], let file = shot.depthFile, let url = try? folder.resolve(file),
                  let (values, w, h) = try? AuxiliaryImageIO.readDepthMeters(
                    from: url, encoding: DepthEncodingCheck.encoding(of: shot, trueDepth: trueDepth)) else { return nil }
            return DepthView(camera: camera, values: values, width: w, height: h)
        }
        let printed = try PartFidelity.printed(folder: folder, context: context)
        return compare(points: printed.inCameras, indices: printed.mesh.indices, stl: printed.mesh.positions.map { SIMD3<Double>($0) }, views: views)
    }

    /// The report for the AI.
    public static func report(_ check: Check, manifest: SessionManifest) -> String {
        let sources = manifest.depthSourcesUsed.filter(\.isMetric).map(\.displayName).joined(separator: " y ")
        var lines = [String(format: "Compared with the depth of %d photos (%@), a median of %.0f mm from the part; %.0f%% of the vertices measured.",
                            check.photos, sources, check.medianDistance, check.measured * 100)]
        lines.append(String(format: "Typical difference %.2f mm · %.0f%% of the measured surface matches to ≤ 1 mm and %.0f%% to ≤ 2 mm.",
                            check.medianDifference, check.withinOne * 100, check.withinTwo * 100))
        lines.append("SENSOR ERROR: 0.5–0.7 mm even averaging all the photos. The photos (compare_with_photos) are more accurate: this only serves to CONFIRM OR RULE OUT errors of several mm, never to move the surface to the points or to refine measurements.")
        let solid = check.zones.filter { $0.caution == nil }, doubtful = check.zones.filter { $0.caution != nil }
        lines.append(solid.isEmpty ? String(format: "No reliable zone disagrees by %.0f mm or more: the sensor confirms the shape of the mesh.", zoneThreshold)
            : "Zones where both halves of the photos agree that the mesh is wrong or the sensor is mistaken:\n" + solid.map(\.text).joined(separator: "\n")
                + "\nBefore touching up, look at each one in the photos (get_part_photos) and in the mesh (render_region): touch up only if the photos confirm it.")
        if !doubtful.isEmpty { lines.append("Discrepancies where the sensor usually fails (do not use them without confirming them in the photos):\n" + doubtful.map(\.text).joined(separator: "\n")) }
        if let own = manifest.scaleFactor(.lidar), manifest.effectiveScale.source != .lidar, manifest.effectiveScale.factor > 0 {
            lines.append(String(format: "Scale: depth would make the part %+.1f%% relative to the current scale (%@). It has already been matched for the shape.",
                                (own / manifest.effectiveScale.factor - 1) * 100, manifest.effectiveScale.source.rawValue))
        }
        return lines.joined(separator: "\n")
    }
}
