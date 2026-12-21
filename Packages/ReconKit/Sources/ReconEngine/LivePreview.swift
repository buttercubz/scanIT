import CoreGraphics
import Foundation
import ImageIO
import ScanCore
import simd
import UniformTypeIdentifiers

/// Preview reconstruction while capturing.
///
/// With the photos the iPhone keeps syncing, every few shots the Mac reconstructs a low-resolution model (`preview` detail,
/// downscaled photos), works out which areas have been seen by few cameras and turns that into concrete advice ("the +X
/// side is missing", "8 photos could not be aligned"). That way coverage gaps are discovered while the part is still on the
/// table, not when reconstructing the next day.
///
/// Everything is written to `exports/live/`: it does not touch the final model or the scales stored in `session.json`.
public enum LivePreview {
    public struct Options: Sendable, Equatable {
        /// Maximum number of photos; if there are more, a sample spread over the whole session is taken.
        public var maxShots = 90
        /// Long side the photos are reduced to (48 MP adds nothing to a 25,000-triangle model).
        public var maxLongSide = 1600
        /// Each image the iPhone receives (about 100 KB each: not noticeable over Wi‑Fi).
        public var renderSize = CGSize(width: 1280, height: 1280)
        /// Minimum number of photos to attempt it.
        public var minimumShots = 10

        public init() {}
    }

    public struct Result: Sendable {
        public var shotsUsed: Int
        public var seconds: Double
        public var objURL: URL
        public var triangles: Int
        public var coverage: CoverageReport?
        /// Part size in mm if there is already a metric scale (LiDAR or calibration sheet).
        public var sizeMillimeters: SIMD3<Double>?
        public var scaleSource: ScaleSource
        /// Photos in the sample that RealityKit could not align.
        public var unalignedShots: [Int]
        /// Recommendations, from most to least important.
        public var hints: [String]
        /// JPEG of the model with the coverage map (green = well seen, red = almost no photos).
        public var coverageJPEG: Data?
        /// JPEG of the part with the colors from the photos.
        public var textureJPEG: Data?
        /// The mesh could be cropped to the part (without table or sheet).
        public var cropped: Bool
        public var coverageImageURL: URL?
        /// View the map was rendered from.
        public var view: ViewRenderer.View
    }

    public enum PreviewError: Error, LocalizedError {
        case notEnoughPhotos(Int, Int)
        case noModel

        public var errorDescription: String? {
            switch self {
            case .notEnoughPhotos(let n, let needed): "There are \(n) photos; the 3D preview starts with \(needed)"
            case .noModel: "The preview produced no model: overlapping photos are missing"
            }
        }
    }

    public static func outputDirectory(_ folder: SessionFolder) -> URL {
        folder.exportsDirectory.appending(path: "live", directoryHint: .isDirectory)
    }

    /// Spread sample of the active photos (keeps the first and the last).
    static func sample(_ shots: [ShotRecord], max: Int) -> [ShotRecord] {
        guard shots.count > max, max > 1 else { return shots }
        let step = Double(shots.count - 1) / Double(max - 1)
        return (0..<max).map { shots[Int((Double($0) * step).rounded())] }
    }

    public static func settings(_ options: Options) -> ReconSettings {
        var s = ReconSettings()
        s.detail = .preview
        s.maxInputLongSide = options.maxLongSide
        s.useCheckpoint = false
        s.outputs.usdz = false
        s.outputs.pointCloud = false
        return s
    }

    /// - Parameter progress: fraction 0…1 and stage.
    public static func run(folder: SessionFolder, options: Options = Options(),
                           progress: (@Sendable (Double, String?) -> Void)? = nil) async throws -> Result {
        let manifest = try folder.readManifest()
        let active = manifest.activeShots
        guard active.count >= options.minimumShots else { throw PreviewError.notEnoughPhotos(active.count, options.minimumShots) }
        let shots = sample(active, max: options.maxShots)
        let out = outputDirectory(folder)
        let started = Date()

        let runner = ReconRunner(folder: folder, settings: settings(options), outputDirectory: out, label: "preview",
                                 shotIndices: Set(shots.map(\.index)))
        try await withTaskCancellationHandler {
            for try await event in runner.run() {
                if case .progress(let fraction, let stage, _) = event { progress?(fraction * 0.85, stage) }
            }
        } onCancel: {
            runner.cancel()
        }
        try Task.checkCancellation()
        guard let objURL = ReconOutputs.objURL(in: out) else { throw PreviewError.noModel }
        progress?(0.88, "Coverage")
        let obj = try OBJReader.read(url: objURL, includeTexturing: true)
        guard obj.mesh.triangleCount > 0 else { throw PreviewError.noModel }

        // Metric scale of this mesh, without saving it: LiDAR if the session has depth; otherwise, the sheet.
        var scaled = manifest
        scaled.depthScale = nil
        scaled.markerScale = nil
        scaled.calibration = nil
        scaled.preferredScaleSource = nil
        let posesURL = runner.posesURL
        if manifest.hasDepth,
           let report = try? DepthFusion.estimate(folder: folder, manifest: manifest, objURL: objURL, posesURL: posesURL, maxShots: 24) {
            scaled.depthScale = report.result.estimate
        }
        // The sheet gives the scale if there is no depth and, in manual mode, also where the table ends.
        var sheet: MarkerScaleEstimate?
        if scaled.depthScale == nil || manifest.guided == nil, await MarkerFusion.sessionHasSheet(folder: folder, manifest: manifest),
           let report = try? await MarkerFusion.estimate(folder: folder, manifest: manifest, posesURL: posesURL) {
            sheet = report.result.estimate
            if scaled.depthScale == nil { scaled.markerScale = sheet }
        }
        let poses = (try? Data(contentsOf: posesURL)).flatMap { try? ScanJSON.decoder().decode(PoseFile.self, from: $0) }
        // Only the part: with the whole table, on the iPhone it came out tiny in the middle, its size was that of the table
        // and "full" coverage was measuring mostly table.
        let isolated = table(manifest: manifest, sheet: sheet, poses: poses).flatMap { plane in
            poses.flatMap { piece(of: obj, above: plane.normal, offset: plane.offset, lookingAt: focus($0)) }
        }
        let frame = PartFrame.make(manifest: scaled, mesh: isolated?.mesh ?? obj.mesh)
        let part = frame.transform(isolated?.mesh ?? obj.mesh)

        var coverage: CoverageAnalyzer.Result?
        var unaligned: [Int] = []
        if let poses {
            let aligned = Set(poses.entries.map(\.id))
            unaligned = shots.map(\.index).filter { !aligned.contains($0) }
            let (cameras, focalSource) = Diagnostics.cameras(folder: folder, manifest: scaled, poses: poses, frame: frame)
            if !cameras.isEmpty { coverage = CoverageAnalyzer.analyze(partMesh: part, cameras: cameras, focalSource: focalSource) }
        }
        try Task.checkCancellation()

        // The render looks toward the worst-covered area (not counting the base, which is not visible with the part resting
        // on it).
        progress?(0.95, "Render")
        let worst = coverage?.report.regions.first { !isBase($0) }
        let view = worst.map { self.view(facing: $0.normal.simd) } ?? .iso
        let scene = ViewRenderer.Scene(mesh: part, textured: isolated ?? obj, frame: frame, triangleViews: coverage?.triangleViews)
        let texture = (try? ViewRenderer.render(scene, view: .iso, mode: .texture, size: options.renderSize)).flatMap { encodeJPEG($0) }
        try? texture?.write(to: out.appending(path: "piece.jpg"), options: .atomic)
        var jpeg: Data?
        var imageURL: URL?
        if let image = try? ViewRenderer.render(scene, view: view, mode: coverage == nil ? .shaded : .coverage, size: options.renderSize) {
            jpeg = encodeJPEG(image)
            if let jpeg {
                let url = out.appending(path: "coverage.jpg")
                try? jpeg.write(to: url, options: .atomic)
                imageURL = url
            }
        }

        var size: SIMD3<Double>?
        if frame.source != .none {
            let b = part.bounds
            size = SIMD3<Double>(b.max - b.min)
        }
        progress?(1, nil)
        return Result(
            shotsUsed: shots.count, seconds: Date().timeIntervalSince(started), objURL: objURL, triangles: obj.mesh.triangleCount,
            coverage: coverage?.report, sizeMillimeters: size, scaleSource: frame.source, unalignedShots: unaligned,
            hints: hints(manifest: manifest, used: shots.count, unaligned: unaligned, coverage: coverage?.report),
            coverageJPEG: jpeg, textureJPEG: texture, cropped: isolated != nil, coverageImageURL: imageURL, view: view)
    }

    /// Plane for separating the part from the table in the draft (model units): 5 mm above the sheet or the table the
    /// iPhone measured. The quick mesh leaves the paper several millimeters above where it is; losing a bit of base does
    /// not matter in a passing view.
    static func table(manifest: SessionManifest, sheet: MarkerScaleEstimate?, poses: PoseFile?) -> (normal: SIMD3<Double>, offset: Double)? {
        if let sheet, let (n, offsetMM, k) = CropVolume.sheetPlane(sheet) { return (n, (offsetMM + 5 + (manifest.raisedMillimeters ?? 0)) / k) }
        guard let guided = manifest.guided, let pass = guided.passes.first(where: { !$0.flipped }) ?? guided.passes.first, let height = pass.tableHeight,
              let poses, let result = try? ARKitScale.estimate(manifest: manifest, poses: poses),
              let a = ARKitAlignmentFile(passes: result.alignments, posesFingerprint: "", estimatedAt: Date()).alignment(pass: pass.id) else { return nil }
        let n = a.upInModel
        return (n, simd_dot(n, a.toModel(SIMD3(pass.center.x, height, pass.center.z))) + (0.005 + (manifest.raisedMillimeters ?? 0) / 1000) * a.scale)
    }

    /// The point all the cameras aim at: that is where the part is, whether or not the iPhone located it correctly.
    static func focus(_ poses: PoseFile) -> SIMD3<Double> {
        var A = simd_double3x3(), b = SIMD3<Double>.zero
        for e in poses.entries {
            let c = SIMD3<Double>(e.pose.translation), d = simd_normalize(SIMD3<Double>(e.pose.quaternion.act([0, 0, -1])))
            let m = matrix_identity_double3x3 - simd_double3x3(columns: (d * d.x, d * d.y, d * d.z))
            A += m
            b += m * c
        }
        return abs(A.determinant) > 1e-9 ? A.inverse * b : poses.entries.map { SIMD3<Double>($0.pose.translation) }.reduce(.zero, +) / Double(max(1, poses.entries.count))
    }

    /// What remains above the plane and belongs to the part: the chunk that is where the cameras look and those directly
    /// above it. `nil` if almost nothing remains.
    static func piece(of obj: OBJModel, above n: SIMD3<Double>, offset: Double, lookingAt focus: SIMD3<Double>) -> OBJModel? {
        let p = obj.mesh.positions.map { SIMD3<Double>($0) }, count = obj.mesh.triangleCount
        // Vertices duplicated at the texture seams are the same point.
        var first: [SIMD3<Float>: Int] = [:], parent = Array(p.indices)
        for (i, v) in obj.mesh.positions.enumerated() { if let k = first[v] { parent[i] = k } else { first[v] = i } }
        func root(_ x: Int) -> Int { var x = x; while parent[x] != x { parent[x] = parent[parent[x]]; x = parent[x] }; return x }
        let kept = (0..<count).filter { t in (0..<3).allSatisfy { simd_dot(n, p[Int(obj.mesh.indices[3 * t + $0])]) > offset } }
        guard kept.count >= 100 else { return nil }
        for t in kept { let a = root(Int(obj.mesh.indices[3 * t])); for k in 1..<3 { parent[root(Int(obj.mesh.indices[3 * t + k]))] = a } }
        // Each chunk: how many triangles and how far it passes from the vertical axis through the look-at point.
        let up = simd_normalize(n)
        func across(_ v: SIMD3<Double>) -> SIMD3<Double> { v - simd_dot(v, up) * up }
        struct Group { var triangles = 0; var nearest = Double.infinity; var sum = SIMD3<Double>.zero }
        var groups: [Int: Group] = [:]
        for t in kept {
            let c = (0..<3).map { p[Int(obj.mesh.indices[3 * t + $0])] }.reduce(.zero, +) / 3
            var g = groups[root(Int(obj.mesh.indices[3 * t]))] ?? Group()
            g.triangles += 1
            g.nearest = min(g.nearest, simd_distance(c, focus))
            g.sum += c
            groups[root(Int(obj.mesh.indices[3 * t]))] = g
        }
        let big = groups.filter { $0.value.triangles >= max(30, kept.count / 50) }
        guard let main = big.min(by: { $0.value.nearest < $1.value.nearest })?.key else { return nil }
        let center = across(groups[main]!.sum / Double(groups[main]!.triangles))
        let reach = kept.filter { root(Int(obj.mesh.indices[3 * $0])) == main }.map { simd_distance(across(p[Int(obj.mesh.indices[3 * $0])]), center) }.max() ?? 0
        let ids = Set(groups.filter { simd_distance(across($0.value.sum / Double($0.value.triangles)), center) < 0.7 * reach || $0.key == main }.keys)
        let mine = kept.filter { ids.contains(root(Int(obj.mesh.indices[3 * $0]))) }
        guard mine.count >= 100 else { return nil }
        var out = obj
        out.mesh = TriangleMesh(positions: obj.mesh.positions, indices: mine.flatMap { t in (0..<3).map { obj.mesh.indices[3 * t + $0] } })
        if obj.cornerUVIndices.count == 3 * count { out.cornerUVIndices = mine.flatMap { t in (0..<3).map { obj.cornerUVIndices[3 * t + $0] } } }
        if obj.triangleMaterials.count == count { out.triangleMaterials = mine.map { obj.triangleMaterials[$0] } }
        // No loose vertices: the box (size and framing) comes from them.
        var remap = [UInt32](repeating: .max, count: p.count), positions: [SIMD3<Float>] = []
        for k in out.mesh.indices.indices {
            let i = Int(out.mesh.indices[k])
            if remap[i] == .max { remap[i] = UInt32(positions.count); positions.append(obj.mesh.positions[i]) }
            out.mesh.indices[k] = remap[i]
        }
        out.mesh.positions = positions
        return out
    }

    // MARK: - Advice

    static func isBase(_ region: CoverageReport.Region) -> Bool { region.normal.z < -0.7 }

    /// Canonical view that looks head-on at a normal in the part frame.
    static func view(facing normal: SIMD3<Double>) -> ViewRenderer.View {
        let candidates: [(ViewRenderer.View, SIMD3<Double>)] = [
            (.top, [0, 0, 1]), (.bottom, [0, 0, -1]), (.front, [0, -1, 0]), (.back, [0, 1, 0]), (.left, [-1, 0, 0]), (.right, [1, 0, 0]),
        ]
        return candidates.max { simd_dot($0.1, normal) < simd_dot($1.1, normal) }?.0 ?? .iso
    }

    /// Actionable advice for whoever is capturing. Pure: it is tested without reconstructing anything.
    public static func hints(manifest: SessionManifest, used: Int, unaligned: [Int], coverage: CoverageReport?) -> [String] {
        var out: [String] = []
        if !unaligned.isEmpty, used > 0 {
            let list = unaligned.prefix(6).map { "#\($0)" }.joined(separator: ", ") + (unaligned.count > 6 ? "…" : "")
            if Double(unaligned.count) > 0.3 * Double(used) {
                out.append("\(unaligned.count) of \(used) photos could not be aligned (\(list)): overlap shots more (≥ 70%) and avoid changing backgrounds")
            } else {
                out.append("Not aligned: \(list). Retake that area with more overlap")
            }
        }
        var baseHint: String?
        if let c = coverage {
            // Several areas on the same side are counted together: one piece of advice per direction.
            var areaByDirection: [String: Double] = [:], viewsByDirection: [String: Int] = [:], order: [String] = []
            var baseArea = 0.0, topArea = 0.0, topViews = 0
            for region in c.regions {
                if isBase(region) {
                    baseArea += region.areaSquareCentimeters
                } else if region.normal.z > 0.7 {
                    topArea += region.areaSquareCentimeters
                    topViews = max(topViews, region.maxViews)
                } else {
                    if areaByDirection[region.direction] == nil { order.append(region.direction) }
                    areaByDirection[region.direction, default: 0] += region.areaSquareCentimeters
                    viewsByDirection[region.direction] = max(viewsByDirection[region.direction] ?? 0, region.maxViews)
                }
            }
            if topArea > 0 {
                out.append(String(format: "The top is missing (%.0f cm², max. %d photos): do the “Top” ring", topArea, topViews))
            }
            for direction in order.sorted(by: { areaByDirection[$0]! > areaByDirection[$1]! }).prefix(3) {
                out.append(String(format: "Area barely seen: %@ (%.0f cm², max. %d photos). Add photos from that side",
                                  direction, areaByDirection[direction]!, viewsByDirection[direction] ?? 0))
            }
            if baseArea > 0 {
                baseHint = String(format: "The base is not visible (%.0f cm²): if you need it, flip the part and do the “Flipped” pass", baseArea)
            }
            if topArea == 0, order.isEmpty, c.fractionWellSeen >= 0.85, unaligned.isEmpty {
                out.append(String(format: "Full coverage of what is visible (%.0f%% with 3 cameras or more)", c.fractionWellSeen * 100))
            }
        }
        // Rings not started: cheap advice that does not depend on the reconstruction.
        let rings = Set(manifest.activeShots.map(\.ring))
        if rings == [.low] { out.append("There is only a low ring: add the 45° one to see the top faces") }
        // The base goes last: with the part resting on it, it is never seen and is not the first thing to fix.
        if let baseHint { out.append(baseHint) }
        return out
    }

    static func encodeJPEG(_ image: CGImage, quality: Double = 0.8) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }
}

/// Decides when to redo the preview of the session being captured and writes what the iPhone is told. Used by ReconStudio
/// and `scanit serve`; it does not depend on the interface.
public actor LiveCoordinator {
    public struct Policy: Sendable, Equatable {
        /// First preview upon reaching this many photos…
        public var firstAt = 12
        /// …and after that every time there are at least this many new photos (or 25% more, whichever is greater).
        public var every = 8

        public init() {}
    }

    public struct Update: Sendable {
        public var folder: SessionFolder
        public var feedback: LiveFeedback
        /// Images for the iPhone (`feedback.imageSizes` says how they are split), only when a preview has just finished.
        public var image: Data?
        public var result: LivePreview.Result?
        public var isRunning: Bool
    }

    private let options: LivePreview.Options
    private let policy: Policy
    private let isBusy: @Sendable () -> Bool
    private let onUpdate: @Sendable (Update) -> Void
    private var folder: SessionFolder?
    private var task: Task<Void, Never>?
    private var lastResult: LivePreview.Result?
    private var lastPreviewShots = 0
    private var lastError: String?
    private var lastProgressSent = Date.distantPast
    private var lastProgress = 0.0

    /// - Parameter isBusy: if it returns `true` (e.g. a full reconstruction is running) the preview is not launched.
    public init(options: LivePreview.Options = .init(), policy: Policy = .init(), isBusy: @escaping @Sendable () -> Bool = { false },
                onUpdate: @escaping @Sendable (Update) -> Void) {
        self.options = options
        self.policy = policy
        self.isBusy = isBusy
        self.onUpdate = onUpdate
    }

    public var isRunning: Bool { task != nil }

    /// A session has just synced a batch of files.
    public func sessionSynced(_ synced: SessionFolder) {
        if folder != synced {
            task?.cancel()
            task = nil
            folder = synced
            lastResult = nil
            lastPreviewShots = 0
            lastError = nil
        }
        guard let manifest = try? synced.readManifest() else { return }
        emit(manifest: manifest, progress: nil, image: nil, fresh: nil)
        startIfNeeded(manifest: manifest)
    }

    /// Forces a preview now (interface button).
    public func refresh() {
        guard let folder, let manifest = try? folder.readManifest(), task == nil else { return }
        lastPreviewShots = 0
        startIfNeeded(manifest: manifest, force: true)
    }

    public func cancel() {
        task?.cancel()
        task = nil
    }

    private func due(_ active: Int) -> Bool {
        guard active >= max(policy.firstAt, options.minimumShots) else { return false }
        if lastPreviewShots == 0 { return true }
        return active - lastPreviewShots >= max(policy.every, lastPreviewShots / 4)
    }

    private func startIfNeeded(manifest: SessionManifest, force: Bool = false) {
        let active = manifest.activeShots.count
        guard task == nil, let folder, force || due(active), active >= options.minimumShots, !isBusy() else { return }
        lastPreviewShots = active
        lastError = nil
        lastProgress = 0
        emit(manifest: manifest, progress: 0, image: nil, fresh: nil)
        let options = options
        // The task retains the coordinator only while the preview lasts.
        task = Task {
            do {
                let result = try await LivePreview.run(folder: folder, options: options) { fraction, _ in
                    Task { await self.progress(fraction, folder: folder) }
                }
                self.finished(folder: folder, result: .success(result))
            } catch {
                self.finished(folder: folder, result: .failure(error))
            }
        }
    }

    private func progress(_ fraction: Double, folder: SessionFolder) {
        guard self.folder == folder, task != nil, Date().timeIntervalSince(lastProgressSent) > 0.5,
              let manifest = try? folder.readManifest() else { return }
        lastProgressSent = Date()
        lastProgress = fraction
        emit(manifest: manifest, progress: fraction, image: nil, fresh: nil)
    }

    private func finished(folder: SessionFolder, result: Result<LivePreview.Result, any Error>) {
        guard self.folder == folder else { return }
        task = nil
        var image: Data?
        var fresh: LivePreview.Result?
        switch result {
        case .success(let r):
            lastResult = r
            image = [r.textureJPEG, r.coverageJPEG].compactMap { $0 }.reduce(into: Data()) { $0.append($1) }
            fresh = r
        case .failure(let error):
            if !(error is CancellationError) { lastError = error.localizedDescription }
        }
        guard let manifest = try? folder.readManifest() else { return }
        emit(manifest: manifest, progress: nil, image: image, fresh: fresh)
        // While it was reconstructing, enough photos may have arrived for another run.
        startIfNeeded(manifest: manifest)
    }

    private func emit(manifest: SessionManifest, progress: Double?, image: Data?, fresh: LivePreview.Result?) {
        guard let folder else { return }
        let active = manifest.activeShots.count
        var feedback = LiveFeedback(sessionID: manifest.sessionID, receivedShots: manifest.shots.count)
        feedback.previewProgress = progress
        if let r = lastResult {
            feedback.previewShots = r.shotsUsed
            feedback.coverageWellSeen = r.coverage?.fractionWellSeen
            feedback.sizeMillimeters = r.sizeMillimeters.map { [$0.x, $0.y, $0.z] }
            feedback.flaggedShots = r.unalignedShots
            feedback.hints = r.hints
        }
        if image != nil, let fresh { feedback.imageSizes = [fresh.textureJPEG, fresh.coverageJPEG].compactMap { $0?.count } }
        if progress != nil || task != nil {
            feedback.status = "Reconstructing the 3D preview with \(min(lastPreviewShots, options.maxShots)) photos…"
            feedback.previewProgress = progress ?? lastProgress
        } else if let lastError {
            feedback.status = "3D preview: \(lastError)"
        } else if let r = lastResult {
            feedback.status = String(format: "3D preview with %d photos (%.0f s)", r.shotsUsed, r.seconds)
        } else {
            let needed = max(policy.firstAt, options.minimumShots)
            feedback.status = active < needed ? "The 3D preview starts with \(needed) photos (\(active) so far)" : nil
        }
        onUpdate(Update(folder: folder, feedback: feedback, image: image, result: fresh, isRunning: task != nil))
    }
}
