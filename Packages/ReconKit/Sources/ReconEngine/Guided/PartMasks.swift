import CoreGraphics
import Foundation
import ImageIO
import ScanCore
import simd

/// Masks of the part (not of the sheet) for each photo, recomputed on the Mac.
///
/// Vision, looking at the whole photo, takes the calibration sheet with the part on top as a single object: the iPhone
/// masks from before this version cut out the whole sheet. Here each photo is cropped around where the part is (projecting
/// the already reconstructed mesh or, if there is none, the cylinder measured by the iPhone) and only that is segmented.
/// They are saved separately (`masks/NNNN_part.tif`); the iPhone ones are not deleted.
///
/// With the mesh already reconstructed, the part's box in each photo is exact and the silhouettes are made by
/// `BoxSegmenter`, which does not confuse the part with whatever is behind it. Without a mesh, without macOS 27 or if it
/// fails, `PartSegmenter`.
public enum PartMasks {
    public struct Report: Codable, Sendable, Equatable {
        public struct Shot: Codable, Sendable, Equatable {
            public var index: Int
            /// `box` (mesh box), `region` (crop around the part), `focus` or `whole` (whole photo).
            public var method: String
            /// Fraction of the photo taken up by the mask.
            public var coverage: Double
        }

        public var generatedAt: Date
        /// Where the part's location in each photo came from: "mesh", "guided capture" or "none".
        public var regionSource: String
        public var shots: [Shot]
        /// Photos in which nothing resembling the part came out: they keep whatever mask they had.
        public var failed: [Int]
        public var seconds: Double
        /// They were made with the mesh box (`BoxSegmenter`); `nil` in earlier reports.
        public var fromBox: Bool?
    }

    public static func path(index: Int) -> String { SessionFolder.partMaskFileName(index: index) }

    /// Capture on the sheet or guided capture that lacks part masks (it has the old ones, of the whole sheet, or none): it
    /// is worth recomputing them before reconstructing.
    public static func shouldRegenerate(_ manifest: SessionManifest) -> Bool {
        guard manifest.guided != nil || manifest.calibrationSheet != nil else { return false }
        return manifest.activeShots.contains { !$0.hasPartMask }
    }
    /// The masks were made from the whole photo, without knowing where the part was: manual mode before there is a mesh
    /// (the iPhone ones, or those recomputed here with region "none").
    public static func madeWithoutRegion(folder: SessionFolder, manifest: SessionManifest) -> Bool {
        guard manifest.guided == nil, manifest.activeShots.contains(where: \.hasPartMask) else { return false }
        return loadReport(folder).map { $0.regionSource == "none" } ?? true
    }

    /// With the mesh just made, the masks have to be redone: they were made blind or with the segmenter that takes in what
    /// is behind the part, and now it can be done better (`boxReady`). Also if photos have arrived since then.
    static func shouldRedoWithMesh(folder: SessionFolder, manifest: SessionManifest, boxReady: Bool) -> Bool {
        if madeWithoutRegion(folder: folder, manifest: manifest) { return true }
        let masked = manifest.activeShots.filter(\.hasPartMask)
        guard boxReady, !masked.isEmpty else { return false }
        guard let report = loadReport(folder), report.fromBox == true else { return true }
        let known = Set(report.shots.map(\.index)).union(report.failed)
        return masked.contains { !known.contains($0.index) }
    }

    public static func reportURL(_ folder: SessionFolder) -> URL { folder.exportsDirectory.appending(path: "part_masks.json") }

    public static func loadReport(_ folder: SessionFolder) -> Report? {
        guard let data = try? Data(contentsOf: reportURL(folder)) else { return nil }
        guard var report = try? ScanJSON.decoder().decode(Report.self, from: data) else { return nil }
        // Reports written before the apps were in English.
        report.regionSource = ["ninguna": "none", "malla": "mesh", "captura guiada": "guided capture"][report.regionSource] ?? report.regionSource
        return report
    }

    /// Long side at which each photo is decoded (as on the iPhone).
    public static let decodeLongSide = 2048

    /// Photos at a time: decoding is CPU and segmenting is the Neural Engine; more does not go faster and takes up memory.
    static let parallelPhotos = 4

    /// Recomputes the masks. With `outputDirectory` it leaves them there (`NNNN_mask.tif`) without touching the session
    /// (for comparison). `useBox: false` forces the previous segmenter.
    public static func regenerate(folder: SessionFolder, useMesh: Bool = true, useBox: Bool = true, outputDirectory: URL? = nil,
                                  progress: (@Sendable (Int, Int) -> Void)? = nil) async throws -> Report {
        let start = Date()
        let manifest = try folder.readManifest()
        let shots = manifest.shots.filter { !$0.excluded }
        let boxReady = useBox && useMesh ? await BoxSegmenter.isReady() : false
        // First, remove the sheet remnants that can already be seen with the existing masks (the majority is enough): with
        // them the part's box comes out loose and the segmenter needs a tight one (real blower: 12 bad out of 99 with
        // remnants, 0 without them). The caller recomputes them afterwards with the new masks.
        if boxReady, outputDirectory == nil { _ = try? SilhouetteCarve.build(folder: folder) }
        let views = useMesh ? meshViews(folder: folder, manifest: manifest) : nil
        let meshRegions = views?.mapValues(\.box)
        let background = Self.backgroundPoints(folder: folder)
        var source = meshRegions == nil ? "none" : "mesh"
        if meshRegions == nil, manifest.guided != nil { source = "guided capture" }
        var boxes = [Int: MeshView]()
        if boxReady, let views, let meshRegions, meshHoldsPart(folder: folder, shots: shots, regions: meshRegions) { boxes = views }

        if let outputDirectory { try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true) }
        typealias Done = (shot: ShotRecord, path: String, sha: String, method: PartSegmenter.Method, coverage: Double)
        @Sendable func make(_ shot: ShotRecord, view: MeshView?) async throws -> Done? {
            var hint = PartSegmenter.Hint(region: meshRegions?[shot.index] ?? guidedRegion(shot: shot, manifest: manifest),
                                          background: background[shot.index] ?? [])
            if hint.region == nil, hint.background.count >= 2 {
                // Without knowing where the part is but with the sheet in view: it is within the box, between the codes.
                hint.focus = centroid(hint.background)
            }
            guard let image = decode(try folder.resolve(shot.frameFile)) else { return nil }
            var found: (mask: LiveObjectMask, method: PartSegmenter.Method)?
            // An isolated failure does not spoil the rest: that photo comes out with the previous segmenter.
            if let view, let mask = try? await BoxSegmenter.mask(image, box: view.box), view.inside(mask) >= 0.75 { found = (mask, .box) }
            try Task.checkCancellation()
            if found == nil, let r = try await PartSegmenter.segment(image, hint: hint) { found = (r.mask, r.method) }
            guard let (mask, method) = found else { return nil }
            let relative = outputDirectory == nil ? path(index: shot.index) : "\(SessionFolder.padded(shot.index))_mask.tif"
            let url = try outputDirectory?.appending(path: relative) ?? folder.resolve(relative)
            try AuxiliaryImageIO.writeMaskTIFF(values: mask.values, width: mask.width, height: mask.height, to: url)
            return (shot, relative, try FileHasher.sha256Hex(of: url), method, mask.area)
        }

        var done: [Done] = [], failed: [Int] = []
        progress?(0, shots.count)
        try await withThrowingTaskGroup(of: (Int, Done?).self) { group in
            var next = 0
            func add() {
                guard next < shots.count else { return }
                let shot = shots[next], view = boxes[shot.index]
                next += 1
                group.addTask { (shot.index, try await make(shot, view: view)) }
            }
            for _ in 0..<parallelPhotos { add() }
            while let (index, result) = try await group.next() {
                try Task.checkCancellation()
                if let result { done.append(result) } else { failed.append(index) }
                progress?(done.count + failed.count, shots.count)
                add()
            }
        }
        done.sort { $0.shot.index < $1.shot.index }
        failed.sort()

        if outputDirectory == nil, !done.isEmpty {
            // On the current session: it may have changed in the meantime (excluded photos, another sync).
            try folder.updateManifest { current in
                for d in done {
                    guard let i = current.shots.firstIndex(where: { $0.index == d.shot.index && $0.sha256 == d.shot.sha256 }) else { continue }
                    current.shots[i].maskFile = d.path
                    current.shots[i].maskSHA256 = d.sha
                }
            }
        }
        let report = Report(generatedAt: Date(), regionSource: source,
                            shots: done.map { .init(index: $0.shot.index, method: $0.method.rawValue, coverage: $0.coverage) },
                            failed: failed, seconds: Date().timeIntervalSince(start), fromBox: !boxes.isEmpty)
        if outputDirectory == nil {
            try ScanJSON.encoder().encode(report).write(to: reportURL(folder), options: .atomic)
        }
        return report
    }

    // MARK: - Where the part is

    /// The mesh box serves as the box if the part fits inside it. If the mesh is missing a piece (a cable that was not
    /// reconstructed, a crop that fell short), the silhouettes go outside the box in almost all the photos: with that box
    /// the segmenter would hide exactly what is missing. When what goes outside is something behind the part, it only
    /// happens in the photos where they coincide (real blower, iPhone masks: 1 in 3).
    static func meshHoldsPart(folder: SessionFolder, shots: [ShotRecord], regions: [Int: CGRect]) -> Bool {
        let masked = shots.filter { $0.hasPartMask && regions[$0.index] != nil }
        let step = max(1, masked.count / 24)
        let outside = stride(from: 0, to: masked.count, by: step).compactMap { i -> Double? in
            guard let file = masked[i].maskFile, let url = try? folder.resolve(file), let mask = smallMask(url), let region = regions[masked[i].index] else { return nil }
            return outsideFraction(mask, of: region)
        }
        return holdsPart(outside)
    }

    static func holdsPart(_ outside: [Double]) -> Bool {
        outside.count < 4 || Double(outside.filter { $0 > 0.03 }.count) < 0.6 * Double(outside.count)
    }

    /// Fraction of the silhouette that falls outside the box (with 5% slack).
    static func outsideFraction(_ mask: LiveObjectMask, of box: CGRect) -> Double {
        let loose = box.insetBy(dx: -box.width * 0.05, dy: -box.height * 0.05)
        var all = 0, out = 0
        for y in 0..<mask.height { for x in 0..<mask.width where mask.contains(x: x, y: y) {
            all += 1
            if !loose.contains(CGPoint(x: (Double(x) + 0.5) / Double(mask.width), y: (Double(y) + 0.5) / Double(mask.height))) { out += 1 }
        } }
        return all == 0 ? 0 : Double(out) / Double(all)
    }

    private static func smallMask(_ url: URL) -> LiveObjectMask? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 256,
              ] as CFDictionary) else { return nil }
        var values = [UInt8](repeating: 0, count: image.width * image.height)
        let ok = values.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        return ok ? LiveObjectMask(width: image.width, height: image.height, values: values) : nil
    }

    /// The reconstructed part seen from a photo (normalized, origin at the top left).
    struct MeshView: Sendable {
        var box: CGRect
        /// A few hundred points of the mesh, those that fall inside the photo.
        var points: [CGPoint]

        /// Fraction of the part that falls inside the silhouette. A good silhouette contains almost all of it; one of
        /// something else (the sheet, what is behind) occupying the same box does not.
        func inside(_ mask: LiveObjectMask) -> Double {
            points.isEmpty ? 0 : Double(points.filter { mask.contains(normalized: $0) }.count) / Double(points.count)
        }
    }

    /// Box of the reconstructed part (already cropped) projected into each photo with the RealityKit poses.
    static func meshRegions(folder: SessionFolder, manifest: SessionManifest) -> [Int: CGRect]? {
        meshViews(folder: folder, manifest: manifest)?.mapValues(\.box)
    }

    static func meshViews(folder: SessionFolder, manifest: SessionManifest) -> [Int: MeshView]? {
        guard let data = try? Data(contentsOf: folder.posesURL), let poses = try? ScanJSON.decoder().decode(PoseFile.self, from: data),
              let loaded = try? PartGeometry.load(folder: folder), loaded.crop != nil else { return nil }
        // Without cropping, the mesh includes table and sheet: its box does not say where the part is.
        let frame = PartFrame.make(manifest: manifest, mesh: loaded.mesh, tableUp: loaded.tableUp)
        let (cameras, _) = Diagnostics.cameras(folder: folder, manifest: manifest, poses: poses, frame: frame)
        let all = loaded.mesh.positions
        let step = max(1, all.count / 3000)
        let points = stride(from: 0, to: all.count, by: step).map { frame.apply(all[$0]) }
        var views: [Int: MeshView] = [:]
        for camera in cameras {
            let px = points.compactMap { camera.pixel($0) }
            guard px.count > points.count / 2, let minX = px.map(\.x).min(), let maxX = px.map(\.x).max(),
                  let minY = px.map(\.y).min(), let maxY = px.map(\.y).max() else { continue }
            let box = CGRect(x: minX / camera.width, y: minY / camera.height,
                             width: (maxX - minX) / camera.width, height: (maxY - minY) / camera.height)
            let visible = box.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            guard !visible.isNull, visible.width > 0.005, visible.height > 0.005 else { continue }
            let sample = stride(from: 0, to: px.count, by: max(1, px.count / 400)).map { CGPoint(x: px[$0].x / camera.width, y: px[$0].y / camera.height) }
            views[camera.shotIndex] = MeshView(box: visible, points: sample.filter { visible.contains($0) })
        }
        return views.isEmpty ? nil : views
    }

    /// The cylinder measured by the iPhone at the start of the pass, projected with the photo's ARKit pose.
    static func guidedRegion(shot: ShotRecord, manifest: SessionManifest) -> CGRect? {
        guard let pose = shot.arkit, let pass = manifest.guided?.passes.first(where: { $0.id == pose.pass }),
              let camera = ShotCamera(shot: shot) else { return nil }
        return camera.region(for: pass)
    }

    /// Centers of the sheet codes in each photo (normalized), from `exports/markers.json`.
    static func backgroundPoints(folder: SessionFolder) -> [Int: [CGPoint]] {
        guard let data = try? Data(contentsOf: MarkerFusion.cacheURL(folder)),
              let cache = try? JSONDecoder().decode(MarkerCache.self, from: data) else { return [:] }
        var out: [Int: [CGPoint]] = [:]
        for f in cache.frames where f.width > 0 && f.height > 0 {
            out[f.index] = f.sightings.map { CGPoint(x: $0.center[0] / Double(f.width), y: $0.center[1] / Double(f.height)) }
        }
        return out
    }

    static func centroid(_ points: [CGPoint]) -> CGPoint {
        let n = Double(max(1, points.count))
        return CGPoint(x: points.map(\.x).reduce(0, +) / n, y: points.map(\.y).reduce(0, +) / n)
    }

    static func decode(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: decodeLongSide,
        ] as CFDictionary)
    }
}
