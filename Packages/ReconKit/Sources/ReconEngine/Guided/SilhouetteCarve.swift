import CoreImage
import Foundation
import ScanCore
import simd

/// Bits of the surroundings stuck to the part (a piece of sheet next to the base, a flap of paper): whatever, seen from the
/// photos, falls outside the part silhouette in most of them.
///
/// A point of the part projects inside its silhouette in every photo (it does not matter if it is occluded: the silhouette
/// is that of the whole part). A piece of sheet stuck to the foot only falls inside when it is in front of or behind the
/// part. With the part masks (`masks/NNNN_part.tif`) and the RealityKit poses, we count, per vertex, in how many photos it
/// is seen and in how many it falls outside; those that fall outside in most are removed. The result is saved separately
/// (`exports/silhouette.json`) and the crop (`MeshCrop`) applies it to the reconstructed mesh.
public struct SilhouetteCarve: Codable, Sendable, Equatable {
    /// The mesh it refers to (if the reconstruction changes → no longer valid).
    public var rawVertexCount: Int
    public var rawTriangleCount: Int
    /// Vertices of the reconstructed mesh, next to the base, that fall outside the part silhouette in most photos.
    public var removedVertices: [UInt32]
    /// Vertices of the part (inside the crop volume) and how many of them are removed.
    public var partVertices: Int
    public var removedPartVertices: Int
    /// Photos with a part mask and pose that were used.
    public var cameras: Int
    public var builtAt: Date
    /// How far the part extends according to the photos (what falls inside its silhouette in almost all of them), along the
    /// crop axis: the crop is enlarged up to here if the iPhone's estimate fell short or was assumed.
    public var extent: Extent?
    /// With no table or sheet (the iPhone did not measure it), or with an ARKit table that the photos contradict (part
    /// below it), the base is cut at the lowest point of the part according to the photos.
    public var basePlane: CropVolume.Plane?

    /// Heights along `CropVolume.axisD` from `axisP` and radius from that axis (model units).
    public struct Extent: Codable, Sendable, Equatable {
        public var bottom: Double
        public var top: Double
        public var radius: Double
    }

    /// Only what reaches this height above the base cut is removed: that is where the bits of sheet are, and higher up a
    /// thin part (a cable) can fall outside a mask that does not capture it whole.
    public static let baseBandMillimeters = 8.0

    public static func url(_ folder: SessionFolder) -> URL { folder.exportsDirectory.appending(path: "silhouette.json") }

    public static func load(_ folder: SessionFolder) -> SilhouetteCarve? {
        guard let data = try? Data(contentsOf: url(folder)) else { return nil }
        return try? ScanJSON.decoder().decode(SilhouetteCarve.self, from: data)
    }

    public func matches(_ mesh: TriangleMesh) -> Bool {
        mesh.positions.count == rawVertexCount && mesh.indices.count / 3 == rawTriangleCount
    }

    /// Per-vertex flag (for `MeshCrop`).
    public func removalMask(count: Int) -> [Bool] {
        var m = [Bool](repeating: false, count: count)
        for v in removedVertices where Int(v) < count { m[Int(v)] = true }
        return m
    }

    // MARK: - Rules

    public struct Options: Sendable {
        /// Long side the masks are downscaled to for voting.
        public var maskLongSide = 640
        /// Silhouette margin (fraction of the long side): absorbs pose and mask error at the edge.
        public var maskDilation = 0.004
        /// Removed if it falls outside in at least this fraction of the photos where it is seen (a cable the mask does not
        /// capture whole falls outside in half of them)…
        public var outsideFraction = 0.6
        /// …and it is seen in at least this number of photos (and a quarter of those available).
        public var minimumViews = 4
        /// If it would remove more than this from the part, something is off (bad masks or poses): nothing is removed.
        public var maximumPartFraction = 0.2
        /// At least this many photos with a part mask and pose are required.
        public var minimumCameras = 6

        public init() {}
    }

    /// Votes per vertex: in how many photos it is seen within the frame and in how many it falls outside the silhouette.
    public struct Votes: Sendable {
        public var seen: [UInt16]
        public var outside: [UInt16]
        public var cameras: Int
        /// Vertices next to the base: votes from only the photos where they are seen.
        public var visible: [Int: (seen: Int, outside: Int)] = [:]
    }

    /// Counts the votes. `nil` if there are no poses or not enough photos with a part mask. `poses`: poses other than the
    /// session's (those of a half-finished reconstruction, before requesting the mesh).
    public static func votes(folder: SessionFolder, manifest: SessionManifest, mesh: TriangleMesh, tableUp: SIMD3<Double>?,
                             poses: PoseFile? = nil, options: Options = Options(),
                             band: ((SIMD3<Float>) -> Bool)? = nil) -> Votes? {
        guard let poses = poses ?? (try? Data(contentsOf: folder.posesURL)).flatMap({ try? ScanJSON.decoder().decode(PoseFile.self, from: $0) })
        else { return nil }
        let shots = Dictionary(manifest.activeShots.map { ($0.index, $0) }, uniquingKeysWith: { a, _ in a })
        let frame = PartFrame.make(manifest: manifest, mesh: mesh, tableUp: tableUp)
        let (cameras, _) = Diagnostics.cameras(folder: folder, manifest: manifest, poses: poses, frame: frame)
        let context = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])
        var silhouettes: [(camera: PartCamera, mask: Raster)] = []
        for camera in cameras {
            guard let shot = shots[camera.shotIndex], shot.hasPartMask, let path = shot.maskFile, let url = try? folder.resolve(path),
                  let raster = Raster(url: url, longSide: options.maskLongSide, dilation: options.maskDilation, context: context) else { continue }
            silhouettes.append((camera, raster))
        }
        guard silhouettes.count >= options.minimumCameras, silhouettes.count * 2 >= cameras.count else { return nil }

        let points = mesh.positions.map { frame.apply($0) }
        // Next to the base (`band`), another count with only the photos where the vertex is not occluded.
        var visible: [Int: (seen: Int, outside: Int)] = [:]
        if let band, !mesh.indices.isEmpty {
            let candidates = mesh.positions.indices.filter { band(mesh.positions[$0]) }
            let blocker = RayMesh(mesh: TriangleMesh(positions: points.map { SIMD3<Float>($0) }, indices: mesh.indices))
            visible = Dictionary(uniqueKeysWithValues: zip(candidates, visibleVotes(silhouettes: silhouettes, points: points,
                                                                                    mesh: blocker, candidates: candidates)))
        }
        var seen = [UInt16](repeating: 0, count: points.count), outside = [UInt16](repeating: 0, count: points.count)
        for (camera, mask) in silhouettes {
            let w = camera.width, h = camera.height
            for (i, p) in points.enumerated() {
                guard let px = camera.pixel(p) else { continue }
                let u = px.x / w, v = px.y / h
                guard u >= 0, v >= 0, u < 1, v < 1 else { continue }
                seen[i] += 1
                if !mask.inside(u: u, v: v) { outside[i] += 1 }
            }
        }
        return Votes(seen: seen, outside: outside, cameras: silhouettes.count, visible: visible)
    }

    /// Votes of the `candidates` vertices counting only the photos where they are actually seen (the mesh does not occlude
    /// them). A piece of sheet under an overhang or behind the part falls "inside" the silhouette in almost every photo
    /// because the part covers it; where it is visible, it is outside. A real base, where visible, is inside.
    static func visibleVotes(silhouettes: [(camera: PartCamera, mask: Raster)], points: [SIMD3<Double>], mesh: RayMesh,
                             candidates: [Int], slack: Double = 2) -> [(seen: Int, outside: Int)] {
        var out = [(seen: Int, outside: Int)](repeating: (0, 0), count: candidates.count)
        out.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let result = buffer
            DispatchQueue.concurrentPerform(iterations: candidates.count) { n in
                let p = points[candidates[n]]
                var seen = 0, outside = 0
                for (camera, mask) in silhouettes {
                    guard let px = camera.pixel(p) else { continue }
                    let u = px.x / camera.width, v = px.y / camera.height
                    guard u >= 0, v >= 0, u < 1, v < 1 else { continue }
                    let toPoint = p - camera.center, distance = simd_length(toPoint)
                    let direction = SIMD3<Float>(toPoint / max(distance, 1e-9))
                    if let hit = mesh.intersect(origin: SIMD3<Float>(camera.center), direction: direction),
                       Double(hit.distance) < distance - slack { continue }
                    seen += 1
                    if !mask.inside(u: u, v: v) { outside += 1 }
                }
                result[n] = (seen, outside)
            }
        }
        return out
    }

    /// What gets removed with those votes.
    public static func decide(_ votes: Votes, options: Options = Options()) -> [Bool] {
        let minSeen = max(options.minimumViews, votes.cameras / 4)
        var remove = zip(votes.seen, votes.outside).map { seen, out in
            Int(seen) >= minSeen && Double(out) >= options.outsideFraction * Double(seen)
        }
        for (i, v) in votes.visible where v.seen >= options.minimumViews {
            remove[i] = Double(v.outside) >= options.outsideFraction * Double(v.seen)
        }
        return remove
    }

    /// Computes, saves and returns the cleanup of the current reconstruction. With no part masks, no poses, or if it would
    /// remove too much of the part, deletes the previous one and returns `nil` (the mesh stays as the crop left it).
    @discardableResult
    public static func build(folder: SessionFolder, options: Options = Options()) throws -> SilhouetteCarve? {
        try? FileManager.default.removeItem(at: url(folder))
        let manifest = try folder.readManifest()
        let loaded = try PartGeometry.load(folder: folder, applyCrop: false)
        let mesh = loaded.mesh
        let alignment = ARKitAlignmentFile.load(folder)
        guard let estimated = PartGeometry.currentCrop(folder: folder, manifest: manifest, alignment: alignment, rawMesh: mesh),
              estimated.enabled,
              let votes = votes(folder: folder, manifest: manifest, mesh: mesh, tableUp: loaded.tableUp, options: options, band: { p in
                  let q = SIMD3<Double>(p)
                  return estimated.planes.contains { plane in
                      guard plane.capsBase, let k = plane.millimetersPerUnit else { return false }
                      let d = plane.distance(q)
                      return d > -1 / k && d < baseBandMillimeters / k
                  }
              }) else { return nil }
        // mm per model unit: the sheet if it was measured; otherwise, the ARKit scale of the main pass.
        let primary = manifest.guided?.passes.first { !$0.flipped } ?? manifest.guided?.passes.first
        let k = manifest.markerScale.map { 1000 * $0.factor }
            ?? primary.flatMap { alignment?.alignment(pass: $0.id) }.map { 1000 / $0.scale }
        let (extent, basePlane) = partBounds(votes: votes, mesh: mesh, crop: estimated, millimetersPerUnit: k,
                                             singlePass: !Underside.evidence(folder: folder, manifest: manifest, alignment: alignment).isSeen, options: options)
        let crop = estimated.extended(extent: extent, basePlane: basePlane)
        // Only removed next to a base cut by a plane with scale (that is where the remnants are; see
        // `MeshCrop.removeSkirt`).
        let bases = crop.planes.compactMap { plane in plane.capsBase ? plane.millimetersPerUnit.map { (plane, $0) } : nil }
        let remove = decide(votes, options: options)
        var part = 0, removedPart = 0
        var removed: [UInt32] = []
        for (i, p) in mesh.positions.enumerated() {
            let q = SIMD3<Double>(p)
            let inPart = crop.containsLaterally(q) && crop.planes.allSatisfy { $0.distance(q) >= 0 }
            if inPart { part += 1 }
            guard remove[i], bases.contains(where: { $0.0.distance(q) < baseBandMillimeters / $0.1 }) else { continue }
            removed.append(UInt32(i))
            if inPart { removedPart += 1 }
        }
        if part == 0 || Double(removedPart) > options.maximumPartFraction * Double(part) {
            // The silhouettes do not match the mesh well enough to remove remnants; the part limits still hold if they came
            // out.
            removed = []
            removedPart = 0
        }
        guard !removed.isEmpty || extent != nil || basePlane != nil else { return nil }
        let carve = SilhouetteCarve(rawVertexCount: mesh.positions.count, rawTriangleCount: mesh.indices.count / 3,
                                    removedVertices: removed, partVertices: part, removedPartVertices: removedPart,
                                    cameras: votes.cameras, builtAt: Date(), extent: extent, basePlane: basePlane)
        try ScanJSON.encoder().encode(carve).write(to: url(folder), options: .atomic)
        return carve
    }

    /// What falls inside the part silhouette in almost all the photos where it is seen (≤ 25% outside) is part: its extent
    /// along the crop axis (with a 3 mm margin) and, with a single pass, if there is no base plane (no table or sheet) or
    /// the ARKit table ended up above the foot, a cut 0.6 mm above its lowest point, which is then capped and lowered to
    /// that point.
    static func partBounds(votes: Votes, mesh: TriangleMesh, crop: CropVolume, millimetersPerUnit k: Double?, singlePass: Bool,
                           options: Options) -> (Extent?, CropVolume.Plane?) {
        let minSeen = max(options.minimumViews, votes.cameras / 4)
        let a = crop.axisP, d = simd_normalize(crop.axisD)
        var heights: [Double] = [], radii: [Double] = []
        for (i, p) in mesh.positions.enumerated() where Int(votes.seen[i]) >= minSeen && Double(votes.outside[i]) <= 0.25 * Double(votes.seen[i]) {
            let v = SIMD3<Double>(p) - a
            let h = simd_dot(v, d)
            heights.append(h)
            radii.append(simd_length(v - h * d))
        }
        guard heights.count >= 100, let k, k > 0 else { return (nil, nil) }
        heights.sort(); radii.sort()
        func pct(_ x: [Double], _ q: Double) -> Double { x[min(x.count - 1, Int(Double(x.count - 1) * q))] }
        let margin = 3 / k
        let extent = Extent(bottom: pct(heights, 0.002) - margin, top: pct(heights, 0.998) + margin, radius: pct(radii, 0.998) + margin)
        guard singlePass else { return (extent, nil) }
        let cut = 0.6 / k, lowest = pct(heights, 0.005)
        if !crop.planes.isEmpty {
            // ARKit table (without the sheet, which is precise): if the photos see part below it, ARKit placed it too high
            // and the cut was eating the foot (a spray can lost 11 mm). It is lowered to the lowest point of the part, only
            // if it is an error like ARKit's (≤ 25 mm): any lower could be the reflection of the part on a glossy table.
            guard let table = crop.planes.first(where: { $0.capsBase && $0.millimetersPerUnit == nil }),
                  abs(simd_dot(simd_normalize(table.n), d)) > 0.95 else { return (extent, nil) }
            let tableHeight = (table.offset - simd_dot(table.n, a)) / simd_dot(table.n, d)
            let below = heights.filter { $0 < tableHeight - 3 / k }.count
            guard Double(below) >= 0.02 * Double(heights.count), lowest > tableHeight - 25 / k else { return (extent, nil) }
        }
        let plane = CropVolume.Plane(pass: 1, normal: [d.x, d.y, d.z], offset: simd_dot(d, a) + lowest + cut, capsBase: true,
                                     baseDrop: cut, millimetersPerUnit: k)
        return (extent, plane)
    }

    /// Mask downscaled and dilated, in memory: 255 = part.
    struct Raster {
        var width: Int
        var height: Int
        var values: [UInt8]

        init(width: Int, height: Int, values: [UInt8]) {
            self.width = width
            self.height = height
            self.values = values
        }

        init?(url: URL, longSide: Int, dilation: Double, context: CIContext) {
            guard var image = CIImage(contentsOf: url), image.extent.width > 0, image.extent.height > 0 else { return nil }
            let s = Double(longSide) / Double(max(image.extent.width, image.extent.height))
            image = image.transformed(by: CGAffineTransform(scaleX: s, y: s))
            let w = Int(image.extent.width.rounded()), h = Int(image.extent.height.rounded())
            guard w > 0, h > 0 else { return nil }
            if dilation > 0 {
                image = image.clampedToExtent().applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: dilation * Double(longSide)])
            }
            // Via CGImage and a bitmap context: rows from top to bottom, like the photo coordinates.
            let cropped = image.cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
            guard let cg = context.createCGImage(cropped, from: cropped.extent, format: .L8,
                                                 colorSpace: CGColorSpace(name: CGColorSpace.linearGray)) else { return nil }
            var values = [UInt8](repeating: 0, count: w * h)
            let drawn = values.withUnsafeMutableBytes { buffer -> Bool in
                guard let bitmap = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                             space: CGColorSpace(name: CGColorSpace.linearGray)!,
                                             bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
                bitmap.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
                return true
            }
            guard drawn else { return nil }
            self.width = w
            self.height = h
            self.values = values
        }

        func inside(u: Double, v: Double) -> Bool {
            let x = min(width - 1, max(0, Int(u * Double(width)))), y = min(height - 1, max(0, Int(v * Double(height))))
            return values[y * width + x] > 127
        }
    }
}
