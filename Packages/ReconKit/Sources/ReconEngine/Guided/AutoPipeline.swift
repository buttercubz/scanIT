import Foundation
import ScanCore
import simd

/// `exports/auto.json`: what the automatic processing did and with what result.
public struct AutoReport: Codable, Sendable, Equatable {
    public struct Step: Codable, Sendable, Equatable {
        public var stage: AutoPipeline.Stage
        /// `ok`, `skipped`, `failed`.
        public var status: String
        public var seconds: Double
        public var detail: String?
    }

    public struct ScaleInfo: Codable, Sendable, Equatable {
        public var source: ScaleSource
        public var factor: Double
        /// Relative difference from each other available source (0.01 = 1%).
        public var crossChecks: [String: Double]
    }

    public struct STLInfo: Codable, Sendable, Equatable {
        public var path: String
        public var sizeMillimeters: [Double]
        public var triangles: Int
        public var cropped: Bool
        /// `sheet`, `table` (ARKit vertical) or `model` (RealityKit Y).
        public var orientation: String
    }

    public var version = 1
    public var fingerprint: String
    public var startedAt: Date
    public var finishedAt: Date?
    public var settings: String
    public var steps: [Step]
    public var scale: ScaleInfo?
    public var stl: STLInfo?
    public var warnings: [String]
    public var succeeded: Bool
    public var error: String?
    /// Capture whose reprocessing was cancelled or failed while keeping this result: it is not retried on its own.
    public var skippedFingerprint: String?
    /// Consecutive times it was started without finishing (the app closed halfway).
    public var attempts: Int?

    /// The app closed halfway through this processing. If it has already happened twice, do not insist: the processing
    /// itself may be what closes it.
    public var shouldResume: Bool { finishedAt == nil && (attempts ?? 1) < 3 }
}

/// From the photos to the STL without intervention: quality and pruning → reconstruction → scales (sheet, LiDAR, ARKit) →
/// cropping of the surroundings → diagnosis → STL. Launched by ReconStudio when a guided capture ends and by `scanit auto`.
public enum AutoPipeline {
    public enum Stage: String, Codable, Sendable, CaseIterable {
        case quality, reconstruct, scale, crop, diagnose, export

        public var displayName: String {
            switch self {
            case .quality: "Reviewing photos"
            case .reconstruct: "Reconstructing"
            case .scale: "Computing the scale"
            case .crop: "Isolating the part"
            case .diagnose: "Diagnosing"
            case .export: "Exporting STL"
            }
        }

        /// Slice of the total progress taken by each step.
        var span: ClosedRange<Double> {
            switch self {
            case .quality: 0...0.06
            case .reconstruct: 0.06...0.82
            case .scale: 0.82...0.9
            case .crop: 0.9...0.91
            case .diagnose: 0.91...0.98
            case .export: 0.98...1
            }
        }
    }

    public struct Progress: Sendable, Equatable {
        public var stage: Stage
        /// Total progress, 0…1.
        public var fraction: Double
        public var detail: String?
    }

    public struct Options: Sendable {
        /// Forced level of detail (`scanit auto --detail`); `nil` = based on the photos and the Mac's memory.
        public var detail: ReconSettings.Detail?
        /// Dimensions of the printed sheet (if it was measured with calipers).
        public var sheet: CalibrationSheetInfo?
        public var renderDiagnosticImages = true
        /// Forced RealityKit automatic cropping (`scanit auto --rk-mask on|off`); `nil` = based on the capture.
        public var objectMasking: Bool?

        public init(detail: ReconSettings.Detail? = nil, sheet: CalibrationSheetInfo? = nil) {
            self.detail = detail
            self.sheet = sheet
        }
    }

    public static func reportURL(_ folder: SessionFolder) -> URL { folder.exportsDirectory.appending(path: "auto.json") }

    /// Current scale and its difference from each other available source.
    public static func scaleInfo(_ m: SessionManifest) -> AutoReport.ScaleInfo {
        let effective = m.effectiveScale
        var checks: [String: Double] = [:]
        for other in m.availableScales where other.source != effective.source {
            checks[other.source.rawValue] = m.scaleDifference(other.source, effective.source)
        }
        return .init(source: effective.source, factor: effective.factor, crossChecks: checks)
    }

    /// The processing STL was made with a scale other than the current one (sheet recomputed, calipers, another preferred
    /// source).
    public static func stlScaleIsStale(_ report: AutoReport?, manifest: SessionManifest) -> Bool {
        guard let report, report.succeeded, report.stl != nil, let used = report.scale else { return false }
        let now = manifest.effectiveScale
        guard now.source != .none, now.factor > 0, used.factor > 0 else { return false }
        return now.source != used.source || abs(now.factor / used.factor - 1) > 1e-6
    }

    /// Remakes the STL with the current scale (does not reconstruct: it only takes a second) and records it in `auto.json`.
    @discardableResult
    public static func refreshSTL(folder: SessionFolder) throws -> AutoReport {
        try refreshSTLReturningMesh(folder: folder).report
    }

    /// The same, also returning the exported mesh (to check it without preparing it again).
    public static func refreshSTLReturningMesh(folder: SessionFolder) throws -> (report: AutoReport, mesh: TriangleMesh) {
        let export = try STLExport.export(folder: folder)
        let manifest = try folder.readManifest()
        guard var report = loadReport(folder) else { throw ReconError.missingModel }
        let size = export.summary.size
        report.scale = scaleInfo(manifest)
        report.stl = .init(path: export.url.path, sizeMillimeters: [Double(size.x), Double(size.y), Double(size.z)],
                           triangles: export.summary.triangleCount, cropped: export.crop != nil,
                           orientation: export.alignedToSheet ? "sheet" : export.alignedToTable ? "table" : "model")
        try ScanJSON.encoder().encode(report).write(to: reportURL(folder), options: .atomic)
        return (report, export.mesh)
    }

    public static func loadReport(_ folder: SessionFolder) -> AutoReport? {
        guard let data = try? Data(contentsOf: reportURL(folder)) else { return nil }
        return try? ScanJSON.decoder().decode(AutoReport.self, from: data)
    }

    static func previousReportURL(_ folder: SessionFolder) -> URL { folder.exportsDirectory.appending(path: "auto.previous.json") }

    /// One scan, one processing run: two at once overwrite each other's files and memory. The system releases the lock if
    /// the app closes. Returns the descriptor (it must be closed when done), or `nil` if someone else holds it.
    static func lock(_ folder: SessionFolder) -> Int32? {
        let fd = open(folder.exportsDirectory.appending(path: ".processing.lock").path, O_RDWR | O_CREAT, 0o644)
        guard fd >= 0 else { return nil }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { return fd }
        close(fd)
        return nil
    }

    public static func isRunning(_ folder: SessionFolder) -> Bool {
        guard FileManager.default.fileExists(atPath: folder.exportsDirectory.appending(path: ".processing.lock").path) else { return false }
        guard let fd = lock(folder) else { return true }
        close(fd)
        return false
    }

    struct AlreadyRunning: LocalizedError { var errorDescription: String? { "this scan is already being processed in another window or program" } }

    /// A processing run left halfway (the app closed) that will not be repeated: the previous result is valid again, if its
    /// STL is still there.
    public static func restorePrevious(_ folder: SessionFolder) {
        let url = previousReportURL(folder)
        guard let data = try? Data(contentsOf: url), var previous = try? ScanJSON.decoder().decode(AutoReport.self, from: data) else { return }
        defer { try? FileManager.default.removeItem(at: url) }
        guard FileManager.default.fileExists(atPath: folder.scaledSTLURL.path) else { return }
        previous.skippedFingerprint = loadReport(folder)?.fingerprint
        try? ScanJSON.encoder().encode(previous).write(to: reportURL(folder), options: .atomic)
    }

    /// Fingerprint of the capture: photos (index and content) and end of capture. Pruning does not change it.
    public static func fingerprint(_ manifest: SessionManifest) -> String {
        var text = manifest.shots.map { "\($0.index):\($0.sha256)" }.joined(separator: ",")
        if let done = manifest.captureFinishedAt { text += "|\(done.timeIntervalSince1970)" }
        return FileHasher.sha256Hex(of: Data(text.utf8))
    }

    /// This same capture has already been processed and the STL is still there.
    public static func isUpToDate(_ folder: SessionFolder) -> Bool {
        guard let report = loadReport(folder), report.succeeded, let manifest = try? folder.readManifest(),
              report.fingerprint == fingerprint(manifest), FileManager.default.fileExists(atPath: folder.scaledSTLURL.path) else { return false }
        return true
    }

    /// Volume to reconstruct, right after computing the poses: the guided capture cylinder (the same as the crop's) with
    /// margin. Bounding to the part measured in the sparse cloud plus a strip of sheet was tried: on the user's hub the
    /// cloud had almost no points on the cable (thin and smooth) and the box cut it off. With the cylinder the part comes
    /// out whole.
    static func partVolume(folder: SessionFolder, manifest: SessionManifest, posesURL: URL,
                           points: [SIMD3<Float>]) async -> ReconRunner.PartVolume? {
        guard let data = try? Data(contentsOf: posesURL), let poses = try? ScanJSON.decoder().decode(PoseFile.self, from: data),
              let crop = arkitCrop(manifest: manifest, poses: poses) else { return nil }
        return arkitVolume(crop)
    }

    /// Part box according to the iPhone masks: the points of RealityKit's sparse cloud that fall inside the silhouette in
    /// almost all the photos where they are seen (visual hull), with a margin of 5% of the diagonal. For when RealityKit
    /// could not reconstruct with the masks and is rerun without them: without this box the whole scene came out (table,
    /// sheet, the surroundings). `nil` if there are not enough photos with a mask or points inside.
    static func maskVolume(folder: SessionFolder, manifest: SessionManifest, posesURL: URL,
                           points: [SIMD3<Float>]) -> ReconRunner.PartVolume? {
        guard points.count >= 50, let data = try? Data(contentsOf: posesURL),
              let poses = try? ScanJSON.decoder().decode(PoseFile.self, from: data),
              let votes = SilhouetteCarve.votes(folder: folder, manifest: manifest, mesh: TriangleMesh(positions: points, indices: []),
                                                tableUp: nil, poses: poses) else { return nil }
        let minimumViews = max(3, votes.cameras / 6)
        let kept = points.indices.filter { i in
            Int(votes.seen[i]) >= minimumViews && Double(votes.outside[i]) <= 0.15 * Double(votes.seen[i])
        }.map { points[$0] }
        guard kept.count >= 30 else { return nil }
        // 1st–99th percentiles per axis: a few stray points do not enlarge the box.
        func range(_ axis: Int) -> (Float, Float) {
            let v = kept.map { $0[axis] }.sorted()
            return (v[v.count / 100], v[(v.count - 1) * 99 / 100])
        }
        let (x, y, z) = (range(0), range(1), range(2))
        var lo = SIMD3(x.0, y.0, z.0), hi = SIMD3(x.1, y.1, z.1)
        // Where the part is smooth or shiny there are no points: a 207 mm aerosol can ended up 166 because the cap had
        // none. The silhouettes do see it whole: what falls inside them in almost all the photos is added.
        if let hull = maskHull(folder: folder, manifest: manifest, poses: poses, around: (lo, hi)) {
            lo = simd_min(lo, hull.lo)
            hi = simd_max(hi, hull.hi)
        }
        let margin = simd_length(hi - lo) * 0.05
        lo -= SIMD3(repeating: margin)
        hi += SIMD3(repeating: margin)
        var corners: [SIMD3<Float>] = []
        for cx in [lo.x, hi.x] { for cy in [lo.y, hi.y] { for cz in [lo.z, hi.z] { corners.append(SIMD3(cx, cy, cz)) } } }
        return .init(corners: corners, source: "masks")
    }

    /// Visual hull box: the centers of a grid around `around` that fall inside the silhouette in almost all the photos that
    /// see them. A silhouette that takes in some background does not enlarge it: in the other photos it falls outside.
    static func maskHull(folder: SessionFolder, manifest: SessionManifest, poses: PoseFile,
                         around: (lo: SIMD3<Float>, hi: SIMD3<Float>)) -> (lo: SIMD3<Float>, hi: SIMD3<Float>)? {
        let size = around.hi - around.lo, center = (around.lo + around.hi) / 2
        // Up to twice the largest dimension in each direction: what is missing may be almost the whole part.
        let half = simd_max(size, SIMD3(repeating: size.max() * 0.5)) * 1.25
        let n = 36, cell = half * 2 / Float(n)
        var points: [SIMD3<Float>] = []
        points.reserveCapacity(n * n * n)
        for i in 0..<n { for j in 0..<n { for k in 0..<n {
            points.append(center - half + cell * (SIMD3(Float(i), Float(j), Float(k)) + 0.5))
        } } }
        guard let votes = SilhouetteCarve.votes(folder: folder, manifest: manifest, mesh: TriangleMesh(positions: points, indices: []),
                                                tableUp: nil, poses: poses) else { return nil }
        let needed = max(3, votes.cameras / 2)
        var lo = SIMD3<Float>(repeating: .infinity), hi = -lo
        for i in points.indices where Int(votes.seen[i]) >= needed && Double(votes.outside[i]) <= 0.1 * Double(votes.seen[i]) {
            lo = simd_min(lo, points[i] - cell / 2)
            hi = simd_max(hi, points[i] + cell / 2)
        }
        return lo.x.isFinite ? (lo, hi) : nil
    }

    /// Bound the reconstruction to the iPhone cylinder only if it is trustworthy and needed. With part masks in almost all
    /// the photos, RealityKit already reconstructs only the part, and the cylinder could only cut it off if the estimate
    /// came out short; without a table (or sheet) the iPhone did not locate the part and assumed it was at 30 cm: an 18 cm
    /// aerosol can came out 13.
    static func shouldBoundReconstruction(_ manifest: SessionManifest) -> Bool {
        guard let guided = manifest.guided, let primary = guided.passes.first(where: { !$0.flipped }) ?? guided.passes.first else { return false }
        let active = manifest.activeShots
        if !active.isEmpty, Double(active.filter(\.hasPartMask).count) >= 0.8 * Double(active.count) { return false }
        return primary.tableHeight != nil
    }

    /// Guided capture cylinder (the same as the crop's), aligned with ARKit using the freshly computed poses.
    static func arkitCrop(manifest: SessionManifest, poses: PoseFile) -> CropVolume? {
        guard let guided = manifest.guided, let result = try? ARKitScale.estimate(manifest: manifest, poses: poses) else { return nil }
        let file = ARKitAlignmentFile(passes: result.alignments, posesFingerprint: "", estimatedAt: Date())
        return CropVolume.make(guided: guided, alignments: file)
    }

    /// That cylinder with a 15% margin.
    static func arkitVolume(_ crop: CropVolume) -> ReconRunner.PartVolume? {
        let up = crop.axisD
        let center = crop.axisP + up * (crop.bottom + crop.top) / 2
        let margin = 1.15
        let width = 2 * crop.radius * margin, height = (crop.top - crop.bottom) * margin
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        return .init(center: SIMD3<Float>(center), up: SIMD3<Float>(simd_normalize(up)),
                     extents: SIMD3<Float>(Float(width), Float(height), Float(width)))
    }

    /// Photos with a pose after reconstructing (`exports/poses.json`).
    static func alignedPhotos(_ folder: SessionFolder) -> Int? {
        guard let data = try? Data(contentsOf: folder.exportsDirectory.appending(path: "poses.json")),
              let poses = try? ScanJSON.decoder().decode(PoseFile.self, from: data) else { return nil }
        return poses.entries.count
    }

    /// Reconstruction settings for the automatic processing.
    public static func settings(for manifest: SessionManifest, base: ReconSettings? = nil, detail: ReconSettings.Detail? = nil,
                                objectMasking: Bool? = nil,
                                physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> ReconSettings {
        var s = base ?? ReconSettings.defaults(physicalMemory: physicalMemory)
        let pixels = manifest.activeShots.compactMap { $0.imageSize.map { $0.width * $0.height } }.max() ?? 0
        if let detail {
            s.detail = detail
        } else if pixels > 0, pixels <= 25_000_000 {
            // ARKit photos (~12 MP) or 24 MP ones: `full` at full resolution fits on any Mac.
            s.detail = .full
            s.maxInputLongSide = nil
        } else if base == nil, Double(physicalMemory) / 1_073_741_824 >= 30 {
            s.detail = .full
        }
        s.useCaptureMasks = manifest.shots.contains { $0.maskFile != nil }
        // RealityKit's automatic cropping swells the surface: +0.4…0.8 mm on the sides with synthetic scenes with ground
        // truth (without it, ±0.05 mm). With guided capture we crop ourselves (ARKit volume and sheet plane), so it is
        // disabled; in manual mode there is no other way to remove the surroundings and it is kept. Exception: if the part
        // was moved between passes (flipped or turned), the surroundings no longer match it and RealityKit needs to isolate
        // it in each photo to join the passes. The missing photos were taken with the part in another spot on the table: as
        // if it had been moved.
        s.objectMasking = objectMasking ?? (manifest.guided == nil || manifest.guided?.passes.contains(where: \.movedPart) == true
            || manifest.activeShots.contains { $0.requested == true })
        s.outputs.obj = true
        s.outputs.poses = true
        // RealityKit computes each requested model in full: with USDZ and OBJ the mesh and textures were made twice (76 s +
        // 76 s out of 188 s with 100 photos). Nothing in ReconStudio uses the USDZ; in "Reconstruct" it is still optional.
        s.outputs.usdz = false
        return s
    }

    /// A cancellable run.
    public final class Run: @unchecked Sendable {
        public let folder: SessionFolder
        public let options: Options
        private let lock = NSLock()
        private var runner: ReconRunner?
        private var cancelled = false

        public init(folder: SessionFolder, options: Options = Options()) {
            self.folder = folder
            self.options = options
        }

        public func cancel() {
            let r: ReconRunner? = lock.withLock {
                cancelled = true
                return runner
            }
            r?.cancel()
        }

        private var isCancelled: Bool { lock.withLock { cancelled } || Task.isCancelled }

        private func checkCancelled() throws { if isCancelled { throw CancellationError() } }

        /// Runs everything and writes `exports/auto.json` (also if it fails or is cancelled).
        @discardableResult
        public func run(progress: @escaping @Sendable (Progress) -> Void = { _ in },
                        reconEvents: (@Sendable (ReconEvent) -> Void)? = nil) async throws -> AutoReport {
            let manifest = try folder.readManifest()
            try FileManager.default.createDirectory(at: folder.exportsDirectory, withIntermediateDirectories: true)
            guard let running = AutoPipeline.lock(folder) else { throw AlreadyRunning() }
            defer { close(running) }
            let settingsURL = folder.exportsDirectory.appending(path: "recon_settings.json")
            var settings = AutoPipeline.settings(for: manifest, base: nil, detail: options.detail, objectMasking: options.objectMasking)
            var report = AutoReport(fingerprint: AutoPipeline.fingerprint(manifest), startedAt: Date(), settings: settings.summary,
                                    steps: [], warnings: [], succeeded: false)
            // Until there is a new mesh, the valid result is the previous one: it is set aside and comes back if this does
            // not get there.
            let before = AutoPipeline.loadReport(folder), backupURL = AutoPipeline.previousReportURL(folder)
            let meshBefore = AssistantEditLog.reconstructionStamp(folder)
            // Risers: what the iPhone said is checked the first time; from then on it is whatever the user leaves in Export.
            let checksRisers = before?.succeeded != true
            report.attempts = before.map { $0.finishedAt == nil ? ($0.attempts ?? 1) + 1 : 1 } ?? 1
            if let before, before.succeeded { try? ScanJSON.encoder().encode(before).write(to: backupURL, options: .atomic) }
            defer { try? FileManager.default.removeItem(at: backupURL) }
            func save() { try? ScanJSON.encoder().encode(report).write(to: AutoPipeline.reportURL(folder), options: .atomic) }
            func step(_ stage: Stage, _ body: () async throws -> String?) async throws {
                try checkCancelled()
                progress(Progress(stage: stage, fraction: stage.span.lowerBound, detail: nil))
                let start = Date()
                do {
                    let detail = try await body()
                    report.steps.append(.init(stage: stage, status: "ok", seconds: Date().timeIntervalSince(start), detail: detail))
                } catch let skip as Skip {
                    report.steps.append(.init(stage: stage, status: "skipped", seconds: Date().timeIntervalSince(start), detail: skip.reason))
                }
                save()
            }

            do {
                try await step(.quality) {
                    let span = Stage.quality.span
                    let q = try QualityAnalyzer.analyze(folder: folder) { p in
                        progress(Progress(stage: .quality, fraction: span.lowerBound + (span.upperBound - span.lowerBound) * Double(p.done) / Double(max(1, p.total)),
                                          detail: "\(p.done)/\(p.total) photos"))
                    }
                    var kept = 0, total = 0, skipped = 0
                    try folder.updateManifest { m in
                        // With nobody watching, pruning is cautious: a white background or sheet do not make photos
                        // overexposed (RealityKit ignores them) and, if it wanted to drop more than 30%, something is off:
                        // all of them are used.
                        var o = Curation.Options()
                        o.maxClippedHighFraction = 0.6
                        o.maxClippedLowFraction = 0.75
                        let decisions = Curation.prune(shots: m.shots, quality: q, options: o)
                        let candidates = m.shots.filter { !($0.excluded && $0.exclusionReason == Curation.manualExclusionReason) }.count
                        let dropping = decisions.filter { !$0.keep && $0.reason != Curation.manualExclusionReason }.count
                        if Double(dropping) <= 0.3 * Double(candidates) {
                            Curation.apply(decisions, to: &m)
                        } else {
                            skipped = dropping
                        }
                        total = m.shots.count
                        kept = m.activeShots.count
                    }
                    if skipped > 0 {
                        report.warnings.append("Automatic pruning wanted to discard \(skipped) photos; all of them are used (review them in Photos)")
                    }
                    // Captures on the sheet without part masks (those from the previous iPhone version cut out the whole
                    // sheet): they are recomputed before reconstructing. RealityKit comes out just as accurate, with no
                    // stuck bits of sheet, and faster. If it fails, reconstruction proceeds with whatever there was.
                    var masks = ""
                    if let current = try? folder.readManifest(), PartMasks.shouldRegenerate(current) {
                        progress(Progress(stage: .quality, fraction: span.upperBound, detail: "Isolating the part in each photo"))
                        do {
                            let r = try await PartMasks.regenerate(folder: folder)
                            masks = " · part isolated in \(r.shots.count) of \(r.shots.count + r.failed.count) photos"
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            report.warnings.append("Could not recompute the part masks (\(error.localizedDescription)); using the iPhone ones")
                        }
                    }
                    return "keeping \(kept) of \(total) photos" + masks
                }

                // The silhouette model is downloaded and prepared while RealityKit reconstructs: by the time it is needed,
                // it is ready.
                Task.detached(priority: .utility) { _ = await BoxSegmenter.isReady() }

                try await step(.reconstruct) {
                    // The masks may have been recomputed when reviewing the photos (or appeared where there were none).
                    if let current = try? folder.readManifest() {
                        settings.useCaptureMasks = current.activeShots.contains { $0.maskFile != nil }
                        report.settings = settings.summary
                    }
                    var attempt = settings
                    var retried: (before: Int, total: Int)?
                    var withoutMasks = false
                    while true {
                        try attempt.save(to: settingsURL)
                        // Without the masks the photos are placed by the sheet and the table: those where the part was
                        // in another position on them would put it in two places at once.
                        let fixed = withoutMasks ? Underside.fixedShots((try? folder.readManifest()) ?? manifest) : nil
                        let runner = ReconRunner(folder: folder, settings: attempt, label: manifest.name, shotIndices: fixed)
                        if !attempt.objectMasking, AutoPipeline.shouldBoundReconstruction((try? folder.readManifest()) ?? manifest) {
                            let sessionFolder = folder
                            runner.partVolume = { posesURL, points in
                                await AutoPipeline.partVolume(folder: sessionFolder, manifest: manifest, posesURL: posesURL, points: points)
                            }
                        } else if withoutMasks {
                            // Without the masks RealityKit reconstructs the whole scene: it is bounded to the part using
                            // them.
                            let sessionFolder = folder
                            let current = (try? folder.readManifest()) ?? manifest
                            runner.partVolume = { posesURL, points in
                                AutoPipeline.maskVolume(folder: sessionFolder, manifest: current, posesURL: posesURL, points: points)
                            }
                        }
                        lock.withLock { self.runner = runner }
                        try checkCancelled()
                        // The retry takes up the second half of the bar.
                        let full = Stage.reconstruct.span
                        let half = (full.upperBound - full.lowerBound) / 2
                        let span = retried == nil && !withoutMasks ? full : (full.lowerBound + half)...full.upperBound
                        var record: BenchRecord?
                        var incomplete = false
                        do {
                        for try await event in runner.run() {
                            reconEvents?(event)
                            switch event {
                            case .progress(let f, let s, _):
                                progress(Progress(stage: .reconstruct, fraction: span.lowerBound + (span.upperBound - span.lowerBound) * f,
                                                  detail: retried != nil ? "High sensitivity · " + (s ?? "")
                                                      : withoutMasks ? "Without the masks · " + (s ?? "") : s))
                            case .automaticDownsampling:
                                report.warnings.append("RealityKit downscaled the photos due to memory pressure")
                            case .stitchingIncomplete:
                                incomplete = true
                            case .finished(let r): record = r
                            default: break
                            }
                        }
                        } catch let error as ReconError {
                            lock.withLock { self.runner = nil }
                            // Dark or smooth part: with the iPhone masks RealityKit only sees the part, without the sheet
                            // or the table from which it gets the points to orient the photos, and it fails within seconds
                            // (real TrueDepth scan: "processError" with masks, fine without them). It is rerun once without
                            // them; RealityKit still isolates the part (`objectMasking`) and the later crop uses the masks
                            // anyway.
                            guard case .photogrammetry = error, attempt.useCaptureMasks, !withoutMasks else { throw error }
                            try checkCancelled()
                            withoutMasks = true
                            attempt.useCaptureMasks = false
                            report.warnings.append("RealityKit could not do it with the part masks (\(error.localizedDescription)): "
                                                   + "it was rerun without them, with the sheet and the table as reference.")
                            continue
                        }
                        lock.withLock { self.runner = nil }
                        if record?.cancelled == true { throw CancellationError() }
                        guard ReconOutputs.objURL(for: folder) != nil else { throw ReconError.missingModel }
                        let total = record?.inputSamples ?? manifest.activeShots.count
                        let aligned = AutoPipeline.alignedPhotos(folder) ?? total
                        // Smooth or low-texture part: RealityKit does not find enough points and leaves photos unaligned.
                        // `featureSensitivity = .high` is its mode for such objects (slower): it is rerun once.
                        if retried == nil, attempt.featureSensitivity == .normal, total >= 12,
                           incomplete || Double(aligned) < 0.75 * Double(total) {
                            retried = (aligned, total)
                            attempt.featureSensitivity = .high
                            continue
                        }
                        if incomplete { report.warnings.append("Incomplete merge: photos connecting sections of the part are missing") }
                        if let retried {
                            report.warnings.append("Only \(retried.before) of \(retried.total) photos were aligned: it was rerun with high sensitivity "
                                                   + "(low-texture part) → \(aligned) of \(total).")
                        }
                        if let errors = record?.errors, !errors.isEmpty { report.warnings += errors }
                        return record.map { String(format: "%.0f s · %d of %d photos aligned · %@", $0.wallSeconds, aligned, $0.inputSamples,
                                                   attempt.summary) }
                    }
                }

                try await step(.scale) {
                    var done: [String] = []
                    var sheetExplained = false
                    let current = try folder.readManifest()
                    if current.hasDepth {
                        let metric = current.depthSourcesUsed.filter(\.isMetric)
                        let name = metric.map(\.displayName).joined(separator: " + ")
                        do { _ = try DepthFusion.estimateAndStore(folder: folder); done.append(name.isEmpty ? "depth" : name) }
                        catch { report.warnings.append("Scale \(name.isEmpty ? "from depth" : name): \(error.localizedDescription)") }
                    }
                    try checkCancelled()
                    if current.hasStereoDepth {
                        do {
                            let stereo = try DepthFusion.estimateStereoAndStore(folder: folder)
                            done.append("check " + stereo.note)
                        } catch { report.warnings.append("Stereo scale: \(error.localizedDescription)") }
                    }
                    if current.shots.contains(where: { $0.arkit != nil }) {
                        do {
                            _ = try ARKitScale.estimateAndStore(folder: folder)
                            // ARKit's precision (±1.5% at least, that of the IMU), not the spread of its trajectory.
                            let precision = ScalePrecision.uncertainty(of: .arkit, in: try folder.readManifest())?.relative ?? 0.015
                            done.append("ARKit ±" + ScalePrecision.percent(precision))
                        } catch {
                            report.warnings.append("ARKit scale: \(error.localizedDescription)")
                        }
                    }
                    try checkCancelled()
                    if await MarkerFusion.sessionHasSheet(folder: folder, manifest: current) {
                        do {
                            let (r, warning) = try await MarkerFusion.estimateCheckingSize(folder: folder, sheet: options.sheet)
                            if let warning { report.warnings.append(warning) }
                            sheetExplained = warning != nil
                            done.append("sheet" + (r.result.estimate.checks.map { String(format: " (checked ±%.2f%%)", $0.scaleRMS * 100) } ?? ""))
                        }
                        catch { report.warnings.append("Calibration sheet: \(error.localizedDescription)") }
                    }
                    let m = try folder.readManifest()
                    report.scale = AutoPipeline.scaleInfo(m)
                    if m.effectiveScale.source == .none {
                        report.warnings.append("No metric scale: use the calibration sheet, LiDAR or calipers")
                        throw Skip(reason: "no scale source available")
                    }
                    // Same criterion as the inspector: only if they differ by more than the two sources can explain (ARKit
                    // 2.5% off the sheet is normal; LiDAR 1.5% off is not).
                    if !sheetExplained, let precision = ScalePrecision.estimate(m), precision.sourcesDisagree {
                        report.warnings.append("The scale sources differ by \(ScalePrecision.percent(precision.disagreement ?? 0)), more than expected: check the sheet or measure with calipers")
                    }
                    return done.joined(separator: " · ")
                }

                try await step(.crop) {
                    var m = try folder.readManifest()
                    if checksRisers, let height = m.raisedMillimeters, RiserCheck.missing(folder: folder, manifest: m) {
                        try folder.updateManifest { $0.raisedMillimeters = nil }
                        m = try folder.readManifest()
                        report.warnings.append(String(format: "The scan says the part was on %.0f mm risers, but its surface goes straight down to the sheet: "
                                                      + "it is processed as resting on it. If there were risers, turn them on in Export.", height))
                    }
                    if case .apart(let n) = Underside.evidence(folder: folder, manifest: m, alignment: ARKitAlignmentFile.load(folder)) {
                        report.warnings.append("The \(n) photos of the bottom did not fit with the rest: the base is assumed flat. The AI can still look at them.")
                    }
                    guard m.guided != nil || m.markerScale != nil else { throw Skip(reason: "manual capture without a calibration sheet") }
                    guard let crop = PartGeometry.currentCrop(folder: folder, manifest: m, alignment: ARKitAlignmentFile.load(folder)) else {
                        throw Skip(reason: m.guided == nil ? "the part could not be located on the sheet" : "no ARKit alignment")
                    }
                    guard crop.enabled else { return "disabled by the user" }
                    // Manual scan, first time: the masks were made without knowing where the part was, and in some photos
                    // they picked up the sheet or whatever was behind (real blower: 23 of 91). With the mesh that is now
                    // known: they are redone before using them to remove remnants and fit the shape (2 of 99). Those made
                    // with the previous segmenter too, once: with a black part in front of something black, it took in what
                    // was behind.
                    var redone = ""
                    if PartMasks.shouldRedoWithMesh(folder: folder, manifest: m, boxReady: await BoxSegmenter.isReady()) {
                        do {
                            let masks = try await PartMasks.regenerate(folder: folder) { n, total in
                                progress(Progress(stage: .crop, fraction: Stage.crop.span.lowerBound, detail: "Part masks \(n)/\(total)"))
                            }
                            redone = " · masks redone with the mesh (\(m.activeShots.count - masks.failed.count) of \(m.activeShots.count))"
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            report.warnings.append("Could not redo the masks with the mesh (\(error.localizedDescription))")
                        }
                        try checkCancelled()
                    }
                    // Bits of sheet stuck to the base that fall outside the part's silhouette in the photos.
                    if let carve = try? SilhouetteCarve.build(folder: folder), carve.removedPartVertices > 0 {
                        return "part volume ready\(redone) · sheet remnants outside the silhouette removed (\(carve.removedPartVertices) vertices)"
                    }
                    return "part volume ready\(redone)"
                }

                try await step(.diagnose) {
                    let render = options.renderDiagnosticImages
                    let context = try Diagnostics.run(folder: folder, renderImages: render) { text in
                        progress(Progress(stage: .diagnose, fraction: Stage.diagnose.span.lowerBound, detail: text))
                    }
                    let r = context.report
                    let blockers = r.issues.filter { $0.severity == .critical }.count
                    if blockers > 0 { report.warnings.append("\(blockers) major problem(s) in the diagnosis") }
                    return "\(r.issues.count) warnings" + (r.coverage.map { String(format: " · coverage %.0f%%", $0.fractionWellSeen * 100) } ?? "")
                }

                try await step(.export) {
                    let r = try STLExport.export(folder: folder)
                    let size = r.summary.size
                    report.stl = .init(path: r.url.path, sizeMillimeters: [Double(size.x), Double(size.y), Double(size.z)],
                                       triangles: r.summary.triangleCount, cropped: r.crop != nil,
                                       orientation: r.alignedToSheet ? "sheet" : r.alignedToTable ? "table" : "model")
                    // Print check (holes, loose pieces, thin walls): used by the Export panel and the AI.
                    let (_, check) = MeshRepair.printCheck(r.mesh)
                    try? ScanJSON.encoder().encode(check).write(to: folder.exportsDirectory.appending(path: "print_check.json"), options: .atomic)
                    if !check.isPrintReady { report.warnings.append("It is not ready to print: " + (check.issues.first?.message ?? "")) }
                    report.warnings += r.prep.notes
                    return String(format: "%.1f × %.1f × %.1f mm", size.x, size.y, size.z)
                }
                report.succeeded = true
            } catch {
                lock.withLock { self.runner = nil }
                report.error = error is CancellationError ? "Cancelled" : error.localizedDescription
                // The step that failed was never recorded.
                if let failed = Stage.allCases.first(where: { s in !report.steps.contains { $0.stage == s } }) {
                    report.steps.append(.init(stage: failed, status: error is CancellationError ? "cancelled" : "failed", seconds: 0,
                                              detail: report.error))
                }
                report.finishedAt = Date()
                if meshBefore != nil, AssistantEditLog.reconstructionStamp(folder) == meshBefore, FileManager.default.fileExists(atPath: folder.scaledSTLURL.path),
                   let data = try? Data(contentsOf: backupURL), var previous = try? ScanJSON.decoder().decode(AutoReport.self, from: data) {
                    // The previous mesh and STL are still there. With the "cancelled" report on top, the STL stopped
                    // following the scale.
                    previous.skippedFingerprint = report.fingerprint
                    report = previous
                }
                save()
                throw error
            }
            report.finishedAt = Date()
            save()
            progress(Progress(stage: .export, fraction: 1, detail: report.stl.map {
                String(format: "%.1f × %.1f × %.1f mm", $0.sizeMillimeters[0], $0.sizeMillimeters[1], $0.sizeMillimeters[2])
            }))
            return report
        }
    }

    struct Skip: Error { var reason: String }
}
