import CoreImage
import Foundation
import ScanCore
import simd

/// Visual hull: the real part never sticks out of its silhouette in any photo, and in smooth, shiny areas (where
/// photogrammetry finds no texture and leaves false dents) the silhouettes are reliable. With the part mask in each photo
/// and the pose of each camera:
/// - whatever sticks out of the real silhouette in several photos (remnants, the flap at the base, swollen surface) is
///   pushed in;
/// - smooth dents surrounded by surface that does touch the silhouette are filled up to it.
/// Silhouettes cannot see what truly sinks inward (a recess, a blind hole): only gentle, shallow depressions without sharp
/// edges are filled; the rest is left alone.
public enum SilhouetteFit {
    public struct Options: Sendable {
        /// Long side of the masks when comparing them (px).
        public var maskLongSide = 1280
        /// Minimum and maximum dent that gets filled (mm). More than `maxDent`: probably a real hole.
        public var minDent = 0.5
        public var maxDent = 4.0
        /// Maximum depth relative to the width of the depression: false dents are gentle basins.
        public var maxDepthToWidth = 0.25
        /// Minimum and maximum excess that is pushed in (mm), and in how many photos it has to stick out at once (masks
        /// that fail).
        public var minExcess = 0.6
        public var maxExcess = 2.0
        public var excessViews = 3
        /// An edge sharper than this inside the area: it is part shape (a hole, a recess), left alone.
        public var sharpDegrees = 40.0
        public init() {}
    }

    public struct Report: Codable, Sendable, Equatable {
        public var cameras: Int
        public var pushedOut: Int
        public var pulledIn: Int
        public var maxOut: Double
        public var maxIn: Double
        public var dentsFilled: Int
        /// Depressions left alone for being deep, having sharp edges or lacking reliable surface around them.
        public var dentsKept: Int
        /// Each depression the silhouette reveals (mm, part frame before resting it) and what was done.
        public struct Dent: Codable, Sendable, Equatable {
            public var center: [Double]
            public var depth: Double
            public var width: Double
            public var vertices: Int
            /// `nil` = filled; otherwise, why not.
            public var kept: String?
        }
        public var dents: [Dent] = []
        /// Areas pushed in because they stuck out of the silhouette.
        public var excess: [Dent] = []
        /// Vertices whose normal pointed inward according to the silhouettes (flipped triangles).
        public var flippedNormals: Int = 0
        public var text: String {
            var parts: [String] = []
            if dentsFilled > 0 { parts.append(String(format: "%d dent(s) filled up to the silhouette (%d vertices, up to %.2f mm)", dentsFilled, pushedOut, maxOut)) }
            if pulledIn > 0 { parts.append(String(format: "%d vertices that stuck out of the silhouette pushed in (up to %.2f mm)", pulledIn, maxIn)) }
            if dentsKept > 0 { parts.append("\(dentsKept) hole(s) left alone (they may belong to the part)") }
            return parts.isEmpty ? "The mesh already matches the silhouettes of \(cameras) photos" : parts.joined(separator: " · ") + " (\(cameras) photos)"
        }
    }

    /// Silhouette of one photo: signed distance to the part edge (grid px; + inside), only within the part's bounding box
    /// with a margin (outside it, "far outside").
    struct Silhouette: @unchecked Sendable {
        var camera: PartCamera
        var width: Int, height: Int
        var x0: Int, y0: Int, w: Int, h: Int
        var sdf: [Float]

        /// Signed distance at a point of the image (camera coordinates, pixels of the full photo).
        func signed(_ q: SIMD2<Double>) -> Float {
            let x = Int(q.x / camera.width * Double(width)) - x0, y = Int(q.y / camera.height * Double(height)) - y0
            guard x >= 0, y >= 0, x < w, y < h else { return -1000 }
            return sdf[y * w + x]
        }
        /// Pixels of this grid per pixel of the photo.
        var scale: Double { Double(width) / camera.width }
    }

    /// A photo constrains a point if it sees it almost edge-on (normal more than ~72° from the ray). 60° was enough for the
    /// sides, but the top of a part seen diagonally from above is not constrained (the back edge covers it) and it was
    /// "filled" upward.
    static let edgeOn = 0.3

    /// Those of the last scan (100–300 MB): only while in use. They are needed several times in a row when preparing a part
    /// and never afterward; rebuilding them takes less than a second.
    nonisolated(unsafe) private static var cache: (key: String, list: [Silhouette], used: Date)?
    private static let cacheLock = NSLock()
    static let cacheSeconds = 45.0

    private static func evictLater() {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + cacheSeconds) {
            let again = cacheLock.withLock { () -> Bool in
                guard let c = cache else { return false }
                if Date().timeIntervalSince(c.used) >= cacheSeconds - 1 { cache = nil; return false }
                return true
            }
            if again { evictLater() }
        }
    }

    /// The silhouettes of the photos with a part mask (cached while neither the masks nor the poses change).
    static func silhouettes(folder: SessionFolder, frame: PartFrame, options: Options) -> [Silhouette]? {
        guard let manifest = try? folder.readManifest(),
              let data = try? Data(contentsOf: folder.posesURL), let poses = try? ScanJSON.decoder().decode(PoseFile.self, from: data) else { return nil }
        let shots = Dictionary(manifest.activeShots.map { ($0.index, $0) }, uniquingKeysWith: { a, _ in a })
        let stamp = [folder.posesURL, folder.root.appending(path: "masks")].compactMap {
            try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate?.timeIntervalSince1970
        }
        let key = folder.root.path + "|" + stamp.map { String($0) }.joined(separator: ",") + "|\(frame.scale)|\(frame.translation)|\(options.maskLongSide)"
        if let hit = cacheLock.withLock({ () -> [Silhouette]? in
            guard cache?.key == key else { return nil }
            cache?.used = Date()
            return cache?.list
        }) { return hit }
        let (cameras, _) = Diagnostics.cameras(folder: folder, manifest: manifest, poses: poses, frame: frame)
        let ci = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])
        let usable = cameras.filter { shots[$0.shotIndex]?.hasPartMask == true }
        let results = UnsafeMutableBufferPointer<Silhouette?>.allocate(capacity: usable.count)
        _ = results.initialize(from: repeatElement(nil, count: usable.count))
        // Without `deinitialize`, each silhouette (several MB) stayed in memory forever, a hundred per scan.
        defer { results.deinitialize(); results.deallocate() }
        nonisolated(unsafe) let out = results
        DispatchQueue.concurrentPerform(iterations: usable.count) { i in
            let camera = usable[i]
            guard let shot = shots[camera.shotIndex], let path = shot.maskFile, let url = try? folder.resolve(path),
                  let raster = SilhouetteCarve.Raster(url: url, longSide: options.maskLongSide, dilation: 0, context: ci) else { return }
            out[i] = make(camera: camera, raster: raster)
        }
        let list = results.compactMap { $0 }
        guard list.count >= 8 else { return nil }
        let first = cacheLock.withLock { () -> Bool in defer { cache = (key, list, Date()) }; return cache == nil }
        if first { evictLater() }
        return list
    }

    static func make(camera: PartCamera, raster: SilhouetteCarve.Raster) -> Silhouette? {
        let W = raster.width, H = raster.height
        var lo = SIMD2<Int>(W, H), hi = SIMD2<Int>(-1, -1)
        for y in 0..<H { for x in 0..<W where raster.values[y * W + x] > 127 {
            lo = simd_min(lo, SIMD2(x, y)); hi = simd_max(hi, SIMD2(x, y))
        } }
        guard hi.x > lo.x, hi.y > lo.y else { return nil }
        let m = 48
        let x0 = max(0, lo.x - m), y0 = max(0, lo.y - m), x1 = min(W, hi.x + m + 1), y1 = min(H, hi.y + m + 1)
        let w = x1 - x0, h = y1 - y0
        var inside = [UInt8](repeating: 0, count: w * h), outside = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h { for x in 0..<w {
            let v = raster.values[(y + y0) * W + (x + x0)] > 127
            inside[y * w + x] = v ? 255 : 0
            outside[y * w + x] = v ? 0 : 255
        } }
        let toOutside = PartFidelity.distance(to: .init(width: w, height: h, values: outside))
        let toInside = PartFidelity.distance(to: .init(width: w, height: h, values: inside))
        var sdf = [Float](repeating: 0, count: w * h)
        for i in 0..<(w * h) { sdf[i] = inside[i] > 0 ? toOutside[i] - 0.5 : -(toInside[i] - 0.5) }
        return Silhouette(camera: camera, width: W, height: H, x0: x0, y0: y0, w: w, h: h, sdf: sdf)
    }

    /// How far each mesh point can move along its normal before leaving the silhouettes (mm; − = already outside). For each
    /// photo: distance to the silhouette edge divided by how many pixels the point advances per mm along the normal.
    /// `rank`: the k-th strictest photo is taken (0 = the strictest).
    static func clearance(_ p: SIMD3<Double>, normal n: SIMD3<Double>, silhouettes: [Silhouette], rank: Int) -> Double? {
        guard let values = clearances(p, normal: n, silhouettes: silhouettes), values.count > rank else { return nil }
        return values[rank]
    }

    /// Whether `n` points out of the part according to the silhouettes: advancing along it, the point gets closer to the
    /// edge (or moves away outside) in most of the photos that see it edge-on. `nil` if none says. Triangle orientation is
    /// not enough: with flipped areas, "outward" was inward and filling a dent sank it.
    static func pointsOutward(_ p: SIMD3<Double>, normal n: SIMD3<Double>, silhouettes: [Silhouette]) -> Bool? {
        var out = 0, inward = 0
        for s in silhouettes {
            guard abs(simd_dot(simd_normalize(p - s.camera.center), n)) <= Self.edgeOn,
                  let a = s.camera.pixel(p), let b = s.camera.pixel(p + n * 1.0) else { continue }
            let da = s.signed(a), db = s.signed(b)
            guard da > -999, db > -999, abs(da - db) > 0.2 else { continue }
            if db < da { out += 1 } else { inward += 1 }
        }
        guard out + inward >= 2 else { return nil }
        return out >= inward
    }

    /// The clearances from all the photos that see the point edge-on, from strictest to least strict.
    static func clearances(_ p: SIMD3<Double>, normal n: SIMD3<Double>, silhouettes: [Silhouette]) -> [Double]? {
        var values: [Double] = []
        values.reserveCapacity(silhouettes.count)
        for s in silhouettes {
            guard let a = s.camera.pixel(p), let b = s.camera.pixel(p + n * 0.5),
                  a.x >= 0, a.y >= 0, a.x < s.camera.width, a.y < s.camera.height else { continue }
            // Only the photos that see that surface edge-on (normal more than 60° from the ray): there the silhouette
            // passes through it. Looking at it head-on, moving the point barely moves it in the image and the division
            // inflated the distances.
            let ray = simd_normalize(p - s.camera.center)
            guard abs(simd_dot(ray, n)) <= Self.edgeOn else { continue }
            let pxPerMM = simd_length(b - a) * 2 * s.scale
            guard pxPerMM > 1e-6 else { continue }
            values.append(Double(s.signed(a)) / pxPerMM)
        }
        guard !values.isEmpty else { return nil }
        values.sort()
        return values
    }

    /// Fits `mesh` (mm, the system of `frame`) to the silhouettes. `nil` if there are not enough poses or part masks.
    public static func apply(_ mesh: TriangleMesh, folder: SessionFolder, frame: PartFrame,
                             options: Options = Options()) -> (mesh: TriangleMesh, report: Report)? {
        guard let silhouettes = silhouettes(folder: folder, frame: frame, options: options) else { return nil }
        return apply(mesh, silhouettes: silhouettes, options: options)
    }

    static func apply(_ input: TriangleMesh, silhouettes: [Silhouette], options: Options) -> (mesh: TriangleMesh, report: Report) {
        let topo = Adjacency(input)
        let n = topo.positions.count
        var report = Report(cameras: silhouettes.count, pushedOut: 0, pulledIn: 0, maxOut: 0, maxIn: 0, dentsFilled: 0, dentsKept: 0)
        guard n > 0 else { return (input, report) }
        // Clearance of each vertex: the strictest photo (for filling) and the `excessViews`-th one (for pushing in).
        let strict = UnsafeMutableBufferPointer<Double>.allocate(capacity: n), robust = UnsafeMutableBufferPointer<Double>.allocate(capacity: n)
        _ = strict.initialize(from: repeatElement(.nan, count: n))
        _ = robust.initialize(from: repeatElement(.nan, count: n))
        defer { strict.deallocate(); robust.deallocate() }
        nonisolated(unsafe) let s0 = strict, s1 = robust
        let positions = topo.positions
        // Outward normals according to the silhouettes (not according to triangle winding).
        let oriented = UnsafeMutableBufferPointer<SIMD3<Double>>.allocate(capacity: n)
        _ = oriented.initialize(from: topo.normals)
        defer { oriented.deallocate() }
        nonisolated(unsafe) let o = oriented
        let chunks = max(1, min(64, n / 1000))
        DispatchQueue.concurrentPerform(iterations: chunks) { c in
            for i in stride(from: c, to: n, by: chunks) where simd_length(o[i]) > 0 {
                if pointsOutward(positions[i], normal: o[i], silhouettes: silhouettes) == false { o[i] = -o[i] }
            }
        }
        let normals = Array(oriented)
        report.flippedNormals = zip(normals, topo.normals).filter { simd_dot($0, $1) < 0 }.count
        DispatchQueue.concurrentPerform(iterations: chunks) { c in
            for i in stride(from: c, to: n, by: chunks) where simd_length(normals[i]) > 0 {
                guard let values = clearances(positions[i], normal: normals[i], silhouettes: silhouettes) else { continue }
                s0[i] = values[0]
                // For pushing in: the median of the photos that see it edge-on, and there must be a few of them (a mask
                // that crops too much must not eat into the part).
                if values.count >= options.excessViews { s1[i] = values[values.count / 2] }
            }
        }
        var displacement = [Double](repeating: 0, count: n)

        // 1. Excess: what sticks out of the silhouette in several photos.
        for i in 0..<n where s1[i].isFinite && s1[i] < -options.minExcess {
            displacement[i] = max(s1[i], -options.maxExcess)
        }

        // 2. Dents: connected areas where even the strictest photo leaves room outward. Not at the base (the mask gets
        //    confused there with the shadow and the table) or on faces looking toward the table.
        let bottom = positions.map(\.z).min() ?? 0
        func eligible(_ v: Int) -> Bool { positions[v].z > bottom + 3 && normals[v].z > -0.5 }
        // Smoothed normals (two rings): the noise of a dented mesh does not count as a sharp edge; the rim of a real hole
        // or recess does.
        var smooth = normals
        for _ in 0..<2 {
            smooth = (0..<n).map { v in
                let sum = topo.neighbors[v].reduce(smooth[v]) { $0 + smooth[$1] }
                return simd_length(sum) > 0 ? simd_normalize(sum) : smooth[v]
            }
        }
        var visited = [Bool](repeating: false, count: n)
        for seed in 0..<n where !visited[seed] && s0[seed].isFinite && s0[seed] > options.minDent && eligible(seed) {
            var region: [Int] = [], stack = [seed]
            visited[seed] = true
            while let v = stack.popLast() {
                region.append(v)
                for w in topo.neighbors[v] where !visited[w] && s0[w].isFinite && s0[w] > options.minDent * 0.6 && eligible(w) {
                    visited[w] = true
                    stack.append(w)
                }
            }
            let inRegion = Set(region)
            let depth = region.map { s0[$0] }.max() ?? 0
            let center = region.map { positions[$0] }.reduce(SIMD3<Double>(), +) / Double(region.count)
            let width = 2 * (region.map { simd_distance(positions[$0], center) }.max() ?? 0)
            // Around it, surface that does touch the silhouette (otherwise, the silhouette says nothing about that area).
            var ring: Set<Int> = []
            for v in region { for w in topo.neighbors[v] where !inRegion.contains(w) { ring.insert(w) } }
            let tight = ring.filter { s0[$0].isFinite && abs(s0[$0]) < 0.6 }.count
            // No sharp edges inside (a real hole or recess has them: a whole rim, not isolated points).
            let cosSharp = cos(options.sharpDegrees * .pi / 180)
            let sharpVertices = region.filter { v in topo.neighbors[v].contains { inRegion.contains($0) && simd_dot(smooth[v], smooth[$0]) < cosSharp } }
            let sharp = Double(sharpVertices.count) > 0.08 * Double(region.count)
            var kept: String?
            if region.count < 3 { kept = "small" }
            else if depth > options.maxDent { kept = String(format: "deep (%.1f mm)", depth) }
            else if width <= 0 || depth / width > options.maxDepthToWidth { kept = String(format: "narrow (%.1f deep over %.1f)", depth, width) }
            else if ring.isEmpty || Double(tight) < 0.6 * Double(ring.count) { kept = String(format: "no silhouette around (%d of %d)", tight, ring.count) }
            else if sharp { kept = "sharp edges" }
            if region.count >= 3 {
                report.dents.append(.init(center: [center.x, center.y, center.z], depth: depth, width: width, vertices: region.count, kept: kept))
            }
            guard kept == nil else { report.dentsKept += region.count >= 3 ? 1 : 0; continue }
            report.dentsFilled += 1
            for v in region { displacement[v] = max(0, s0[v] - 0.1) }
        }

        // Smooth displacement (each vertex's clearance has one pixel of noise) with no steps at the borders: an abrupt 2 mm
        // change between neighbors left an edge that counted as a new defect.
        for _ in 0..<6 {
            var next = displacement
            for v in 0..<n where !topo.neighbors[v].isEmpty {
                let around = topo.neighbors[v].map { displacement[$0] }
                next[v] = 0.5 * displacement[v] + 0.5 * around.reduce(0, +) / Double(around.count)
            }
            displacement = next
        }
        // Areas pushed in (for the report).
        var seen = [Bool](repeating: false, count: n)
        for seed in 0..<n where !seen[seed] && displacement[seed] < -0.05 {
            var region: [Int] = [], stack = [seed]
            seen[seed] = true
            while let v = stack.popLast() {
                region.append(v)
                for w in topo.neighbors[v] where !seen[w] && displacement[w] < -0.05 { seen[w] = true; stack.append(w) }
            }
            guard region.count >= 10 else { continue }
            let c = region.map { positions[$0] }.reduce(SIMD3<Double>(), +) / Double(region.count)
            report.excess.append(.init(center: [c.x, c.y, c.z], depth: -(region.map { displacement[$0] }.min() ?? 0),
                                       width: 2 * (region.map { simd_distance(positions[$0], c) }.max() ?? 0), vertices: region.count, kept: nil))
        }
        var moved = topo.positions
        for v in 0..<n where abs(displacement[v]) > 0.02 {
            moved[v] = positions[v] + normals[v] * displacement[v]
            if displacement[v] > 0 {
                report.pushedOut += 1
                report.maxOut = max(report.maxOut, displacement[v])
            } else {
                report.pulledIn += 1
                report.maxIn = max(report.maxIn, -displacement[v])
            }
        }
        var out = input
        out.positions = topo.original.map { SIMD3<Float>(moved[$0]) }
        return (out, report)
    }

    /// Mesh welded by position: neighbors and normals per vertex, and for each original vertex its welded vertex.
    struct Adjacency {
        var positions: [SIMD3<Double>]
        var normals: [SIMD3<Double>]
        var neighbors: [[Int]]
        var original: [Int]

        init(_ mesh: TriangleMesh) {
            var index: [SIMD3<Float>: Int] = [:]
            var positions: [SIMD3<Double>] = []
            var original: [Int] = []
            original.reserveCapacity(mesh.positions.count)
            for p in mesh.positions {
                if let i = index[p] {
                    original.append(i)
                } else {
                    index[p] = positions.count
                    original.append(positions.count)
                    positions.append(SIMD3<Double>(p))
                }
            }
            var normals = [SIMD3<Double>](repeating: .zero, count: positions.count)
            var neighbors = [Set<Int>](repeating: [], count: positions.count)
            for t in stride(from: 0, to: mesh.indices.count - 2, by: 3) {
                let a = original[Int(mesh.indices[t])], b = original[Int(mesh.indices[t + 1])], c = original[Int(mesh.indices[t + 2])]
                let f = simd_cross(positions[b] - positions[a], positions[c] - positions[a])
                normals[a] += f; normals[b] += f; normals[c] += f
                neighbors[a].formUnion([b, c]); neighbors[b].formUnion([a, c]); neighbors[c].formUnion([a, b])
            }
            self.positions = positions
            self.normals = normals.map { simd_length($0) > 0 ? simd_normalize($0) : .zero }
            self.neighbors = neighbors.map { Array($0) }
            self.original = original
        }
    }
}
