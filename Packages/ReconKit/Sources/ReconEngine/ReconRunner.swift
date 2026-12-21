import Darwin
import Foundation
import RealityKit
import ScanCore

/// Event from the live monitor of a reconstruction.
public enum ReconEvent: Sendable {
    case started(sampleCount: Int, settings: ReconSettings)
    case progress(fraction: Double, stage: String?, remaining: TimeInterval?)
    case invalidSample(id: Int, reason: String)
    case skippedSample(id: Int)
    case sampleLoadFailed(id: Int, reason: String)
    /// RealityKit downscaled the photos due to memory pressure: the advantage of 48 MP is lost.
    case automaticDownsampling
    case stitchingIncomplete
    case outputWritten(URL)
    case requestFailed(String)
    case log(String)
    case finished(BenchRecord)
}

/// Record of a run (`exports/bench.json`), basis of the MVP benchmarks.
public struct BenchRecord: Codable, Sendable, Equatable {
    public var label: String
    public var sessionName: String
    public var settingsSummary: String
    public var settings: ReconSettings
    public var host: HostInfo
    public var startedAt: Date
    public var wallSeconds: Double
    public var peakMemoryBytes: UInt64
    public var inputSamples: Int
    public var invalidSamples: Int
    public var skippedSamples: Int
    public var automaticDownsampling: Bool
    public var stitchingIncomplete: Bool
    public var outputBytes: Int64
    public var cancelled: Bool
    public var errors: [String]

    public struct HostInfo: Codable, Sendable, Equatable {
        public var model: String
        public var physicalMemoryBytes: UInt64
        public var osVersion: String
        public var limitsMaxImageDimension: Int?
        public var limitsMaxImages: Int?

        public static var current: HostInfo {
            var size = 0
            sysctlbyname("hw.model", nil, &size, nil, 0)
            var buf = [CChar](repeating: 0, count: max(size, 1))
            sysctlbyname("hw.model", &buf, &size, nil, 0)
            let limits = PhotogrammetrySession.limits
            let modelBytes = buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            return HostInfo(
                model: String(decoding: modelBytes, as: UTF8.self),
                physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory,
                osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
                limitsMaxImageDimension: limits.maximumInputImageDimension,
                limitsMaxImages: limits.maximumNumberOfInputImages
            )
        }
    }
}

/// Samples the process's physical footprint (includes RealityKit, which runs in the same process).
final class MemoryProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var peak: UInt64 = 0
    private var timer: DispatchSourceTimer?

    static func currentFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? info.phys_footprint : 0
    }

    func start() {
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        t.schedule(deadline: .now(), repeating: 0.5)
        t.setEventHandler { [weak self] in self?.sample() }
        t.resume()
        timer = t
    }

    func sample() {
        let f = Self.currentFootprint()
        lock.lock(); peak = max(peak, f); lock.unlock()
    }

    func stop() -> UInt64 {
        timer?.cancel()
        sample()
        lock.lock(); defer { lock.unlock() }
        return peak
    }
}

/// Runs `PhotogrammetrySession` on a session folder and writes all the outputs in one pass: `.modelFile` (USDZ and OBJ
/// folder), `.pointCloud` → PLY and `.poses` → JSON.
public final class ReconRunner: @unchecked Sendable {
    public let folder: SessionFolder
    public let settings: ReconSettings
    public let outputDirectory: URL
    public let label: String
    private var session: PhotogrammetrySession?
    private let lock = NSLock()
    /// Part volume in the model frame from the poses (e.g. with the ARKit alignment). If given, the reconstruction runs in
    /// two phases within the same session: first the poses and, with them, the mesh only inside that volume. That way,
    /// without RealityKit's automatic crop (which inflates the surface), polygons are not spent on the table and the room.
    /// Receives the freshly computed poses (temporary file) and RealityKit's sparse point cloud.
    public var partVolume: (@Sendable (_ posesURL: URL, _ sparsePoints: [SIMD3<Float>]) async -> PartVolume?)?

    /// Volume to reconstruct, in the model frame: the corners of a box (oriented in any way).
    public struct PartVolume: Sendable, Equatable {
        public var corners: [SIMD3<Float>]
        /// "sheet" (part measured in the point cloud over the paper) or "arkit" (guided capture cylinder).
        public var source: String

        public init(corners: [SIMD3<Float>], source: String) {
            self.corners = corners
            self.source = source
        }

        /// Oriented box: center, vertical axis and measurements (width, height, depth).
        public init(center: SIMD3<Float>, up: SIMD3<Float>, extents: SIMD3<Float>, source: String = "arkit") {
            let rotation = simd_quatf(from: [0, 1, 0], to: simd_normalize(up))
            var corners: [SIMD3<Float>] = []
            for sx in [-0.5, 0.5] as [Float] { for sy in [-0.5, 0.5] as [Float] { for sz in [-0.5, 0.5] as [Float] {
                corners.append(center + rotation.act(extents * SIMD3(sx, sy, sz)))
            } } }
            self.init(corners: corners, source: source)
        }

        public var center: SIMD3<Float> { corners.reduce(.zero, +) / Float(max(1, corners.count)) }
        public var extents: SIMD3<Float> {
            corners.reduce(SIMD3(repeating: -Float.infinity), simd_max) - corners.reduce(SIMD3(repeating: Float.infinity), simd_min)
        }

        /// Box aligned with the model axes that contains the corners. Without `transform`: in `Geometry` that transform
        /// moves the output model (and it would no longer match the poses), not the box.
        var geometry: PhotogrammetrySession.Request.Geometry {
            var lo = SIMD3<Float>(repeating: .infinity), hi = -lo
            for c in corners {
                lo = simd_min(lo, c)
                hi = simd_max(hi, c)
            }
            return .init(bounds: BoundingBox(min: lo, max: hi))
        }
    }

    /// If not `nil`, only these photos are used (the live preview reconstructs a subset).
    public let shotIndices: Set<Int>?

    public init(folder: SessionFolder, settings: ReconSettings, outputDirectory: URL? = nil, label: String = "default",
                shotIndices: Set<Int>? = nil) {
        self.folder = folder
        self.settings = settings
        self.outputDirectory = outputDirectory ?? folder.exportsDirectory
        self.label = label
        self.shotIndices = shotIndices
    }

    public var usdzURL: URL { outputDirectory.appending(path: "model.usdz") }
    public var objDirectory: URL { outputDirectory.appending(path: "obj", directoryHint: .isDirectory) }
    public var posesURL: URL { outputDirectory.appending(path: "poses.json") }
    public var pointCloudURL: URL { outputDirectory.appending(path: "sparse_cloud.ply") }
    public var benchURL: URL { outputDirectory.appending(path: "bench.json") }

    private var cancelRequested = false

    /// Cancels the reconstruction. Works even if it has not started yet: it is remembered and applied as soon as the
    /// session exists.
    public func cancel() {
        let current: PhotogrammetrySession? = lock.withLock {
            cancelRequested = true
            return session
        }
        current?.cancel()
    }

    private var wasCancelRequested: Bool { lock.withLock { cancelRequested } }

    public func run() -> AsyncThrowingStream<ReconEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task.detached { [self] in
                do {
                    try await self.execute { continuation.yield($0) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { [weak self] _ in
                task.cancel()
                self?.cancel()
            }
        }
    }

    // MARK: - RealityKit working folder

    /// RealityKit works in `$TMPDIR/com.apple.coreoc.Photogrammetry/<UUID>/` and never deletes it: each reconstruction left
    /// from hundreds of MB to several GB there (and with the live preview, one folder per run).
    static var workRoot: URL {
        FileManager.default.temporaryDirectory.appending(path: "com.apple.coreoc.Photogrammetry", directoryHint: .isDirectory)
    }

    private static let workLock = NSLock()
    nonisolated(unsafe) private static var activeRuns = 0
    nonisolated(unsafe) private static var workBaseline: Set<String> = []

    private static func workFolders() -> Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: workRoot.path)) ?? [])
    }

    private static func runStarted() {
        workLock.withLock {
            if activeRuns == 0 { workBaseline = workFolders() }
            activeRuns += 1
        }
    }

    /// When the last running reconstruction of this process finishes, the folders created since the first one started are
    /// deleted. (Another process reconstructing at the same time could lose its own: that case does not happen in normal
    /// use.)
    private static func runEnded() {
        workLock.withLock {
            activeRuns -= 1
            guard activeRuns == 0 else { return }
            for name in workFolders().subtracting(workBaseline) {
                try? FileManager.default.removeItem(at: workRoot.appending(path: name))
            }
        }
    }

    /// Deletes abandoned working folders (from runs that closed midway). Call at launch.
    public static func sweepStaleWorkFolders(olderThan age: TimeInterval = 6 * 3600) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: workRoot, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for url in items {
            guard let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  Date().timeIntervalSince(modified) > age else { continue }
            try? fm.removeItem(at: url)
        }
    }

    // MARK: - Execution

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func increment() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
    }

    private func execute(_ emit: @escaping @Sendable (ReconEvent) -> Void) async throws {
        guard PhotogrammetrySession.isSupported else {
            throw ReconError.unsupported
        }
        let manifest = try folder.readManifest()
        let shots = manifest.activeShots.filter { shotIndices?.contains($0.index) ?? true }
        guard shots.count >= 3 else { throw ReconError.notEnoughPhotos(shots.count) }
        guard settings.outputs.usdz || settings.outputs.obj || settings.outputs.pointCloud || settings.outputs.poses else {
            throw ReconError.noOutputs
        }
        try Task.checkCancellation()
        if wasCancelRequested { throw CancellationError() }

        // Everything is first written to a temporary folder. The previous model, poses and scales are only replaced if this
        // run finishes successfully: canceling or failing destroys nothing.
        let fm = FileManager.default
        try fm.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        for stale in (try? fm.contentsOfDirectory(at: outputDirectory, includingPropertiesForKeys: nil,
                                                  options: [])) ?? [] where stale.lastPathComponent.hasPrefix(".run-") {
            try? fm.removeItem(at: stale) // leftovers of a run that closed midway
        }
        let staging = outputDirectory.appending(path: ".run-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        let stagedOBJ = staging.appending(path: "obj", directoryHint: .isDirectory)
        try fm.createDirectory(at: stagedOBJ, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        try settings.save(to: outputDirectory.appending(path: "recon_settings.json"))

        var options = SampleFactory.Options(settings: settings)
        options.useDepth = settings.useLiDARDepth && manifest.hasDepth
        // Only depth in meters (LiDAR, TrueDepth): stereo or relative depth does not go into the reconstruction.
        options.depthShots = Set(manifest.shots.filter { manifest.hasMetricDepth($0) }.map(\.index))
        if manifest.shots.contains(where: { $0.depthSource == .truedepth }) {
            options.trueDepthEncoding = DepthEncodingCheck.trueDepthEncoding(folder: folder, manifest: manifest).encoding
            if options.trueDepthEncoding == .inverseMeters {
                emit(.log("TrueDepth depth stored as disparity (1/m): converted to meters"))
            }
        }
        let factory = try SampleFactory(folder: folder, options: options)
        factory.onAuxiliaryFailure = { id, reason in emit(.log("Photo #\(id): \(reason); used without that data")) }
        let loaded = Counter()
        let samples = LazySampleSequence(factory: factory, shots: shots, onLoaded: { _ in loaded.increment() }) { id, error in
            emit(.sampleLoadFailed(id: id, reason: error.localizedDescription))
        }

        // The Mac does not go to sleep in the middle of an hour-long reconstruction.
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled],
                                                             reason: "scanIT reconstruction")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        Self.runStarted()
        defer {
            lock.withLock { session = nil }
            Self.runEnded()
        }

        let session: PhotogrammetrySession
        do {
            // With a sample sequence as input RealityKit does not use `checkpointDirectory` (verified): it is not passed.
            session = try PhotogrammetrySession(input: samples, configuration: settings.configuration(checkpointDirectory: nil))
        } catch let e as PhotogrammetrySession.Error {
            throw ReconError.photogrammetry(Self.describe(e))
        }
        let cancelledEarly: Bool = lock.withLock {
            self.session = session
            return cancelRequested
        }
        if cancelledEarly { throw CancellationError() }

        let probe = MemoryProbe()
        probe.start()
        let started = Date()
        let log = ReconLog(url: outputDirectory.appending(path: "recon_log.jsonl"))
        emit(.started(sampleCount: shots.count, settings: settings))
        log.write("started", ["samples": shots.count, "settings": settings.summary])

        var requests: [PhotogrammetrySession.Request] = []
        var modelKeys: [String] = []
        func modelRequests(_ geometry: PhotogrammetrySession.Request.Geometry?) -> [PhotogrammetrySession.Request] {
            var out: [PhotogrammetrySession.Request] = []
            if settings.outputs.usdz {
                out.append(.modelFile(url: staging.appending(path: "model.usdz"), detail: settings.requestDetail, geometry: geometry))
            }
            if settings.outputs.obj { out.append(.modelFile(url: stagedOBJ, detail: settings.requestDetail, geometry: geometry)) }
            return out
        }
        // Two phases if the mesh has to be bounded to the part volume (the poses need to be known first).
        let volumeProvider = settings.outputs.poses ? partVolume : nil
        var deferredModels = volumeProvider != nil
        let firstModels = modelRequests(nil)
        modelKeys = firstModels.map(Self.key)
        if !deferredModels { requests += firstModels }
        if settings.outputs.pointCloud { requests.append(.pointCloud) }
        if settings.outputs.poses { requests.append(.poses) }
        var modelsDone = 0
        var sparsePoints: [SIMD3<Float>]?
        var posesDone = false
        func issueModels(_ volume: PartVolume?) throws {
            guard deferredModels else { return }
            deferredModels = false
            if let volume {
                emit(.log(String(format: "Mesh bounded to the part (%@): %.3f × %.3f × %.3f", volume.source,
                                 volume.extents.x, volume.extents.y, volume.extents.z)))
                log.write("partVolume", ["source": volume.source,
                                         "extents": [volume.extents.x, volume.extents.y, volume.extents.z].map(Double.init)])
            }
            try session.process(requests: modelRequests(volume?.geometry))
        }

        var invalid = 0, skipped = 0, downsampled = false, stitching = false, cancelled = false
        var errors: [String] = []
        var fractions: [String: Double] = [:]
        var staged: [String] = [] // output names already written in the temporary folder
        /// The first model does almost all the work (alignment and mesh); the others reuse what is already computed. With a
        /// plain average of all requests the bar showed 13% at two thirds of the actual time.
        func overall() -> Double {
            guard let first = modelKeys.first else {
                return fractions.values.reduce(0, +) / Double(max(1, requests.count))
            }
            let rest = modelKeys.dropFirst().map { fractions[$0] ?? 0 }
            let tail = rest.isEmpty ? (fractions[first] ?? 0) : rest.reduce(0, +) / Double(rest.count)
            return 0.85 * (fractions[first] ?? 0) + 0.15 * tail
        }

        do {
            try session.process(requests: requests)
        } catch let e as PhotogrammetrySession.Error {
            throw ReconError.photogrammetry(Self.describe(e))
        }
        for try await output in session.outputs {
            switch output {
            case .requestProgress(let request, let fraction):
                fractions[Self.key(request)] = fraction
                emit(.progress(fraction: overall(), stage: nil, remaining: nil))
            case .requestProgressInfo(let request, let info):
                emit(.progress(fraction: overall(),
                               stage: info.processingStage.map(Self.stageName) ?? Self.key(request),
                               remaining: info.estimatedRemainingTime))
            case .invalidSample(let id, let reason):
                invalid += 1
                emit(.invalidSample(id: id, reason: reason))
                log.write("invalidSample", ["id": id, "reason": reason])
            case .skippedSample(let id):
                skipped += 1
                emit(.skippedSample(id: id))
                log.write("skippedSample", ["id": id])
            case .automaticDownsampling:
                downsampled = true
                emit(.automaticDownsampling)
                log.write("automaticDownsampling", [:])
            case .stitchingIncomplete:
                stitching = true
                emit(.stitchingIncomplete)
                log.write("stitchingIncomplete", [:])
            case .requestComplete(let request, let result):
                fractions[Self.key(request)] = 1
                if modelKeys.contains(Self.key(request)) { modelsDone += 1 }
                do {
                    let names = try write(result, into: staging)
                    staged += names
                    log.write("requestComplete", ["request": Self.key(request), "files": names])
                } catch {
                    errors.append(error.localizedDescription)
                    emit(.requestFailed(error.localizedDescription))
                }
                if case .pointCloud(let cloud) = result { sparsePoints = cloud.points.map(\.position) }
                if case .poses = result { posesDone = true }
                // With the poses (and the point cloud, if requested) the location of the part is known: the bounded mesh is
                // requested.
                if deferredModels, posesDone, sparsePoints != nil || !settings.outputs.pointCloud, let volumeProvider {
                    emit(.progress(fraction: overall(), stage: "Locating the part", remaining: nil))
                    let volume = await volumeProvider(staging.appending(path: "poses.json"), sparsePoints ?? [])
                    do { try issueModels(volume) } catch let e as PhotogrammetrySession.Error {
                        throw ReconError.photogrammetry(Self.describe(e))
                    }
                }
            case .requestError(let request, let error):
                // After a cancellation RealityKit reports one error per request: they are not failures.
                if wasCancelRequested || Task.isCancelled { break }
                let msg = "\(Self.key(request)): \(Self.describe(error))"
                errors.append(msg)
                emit(.requestFailed(msg))
                log.write("requestError", ["message": msg])
            case .inputComplete:
                emit(.log("Input complete: RealityKit now has all the photos"))
            case .processingCancelled:
                cancelled = true
                emit(.log("Cancelled"))
            case .processingComplete:
                emit(.log("Processing complete"))
            @unknown default:
                emit(.log("Unknown output: \(output)"))
            }
            if case .processingCancelled = output { break }
            if case .processingComplete = output {
                // First phase finished without poses (or without a volume): the mesh, unbounded.
                if deferredModels, !cancelled, !wasCancelRequested {
                    do { try issueModels(nil) } catch let e as PhotogrammetrySession.Error { throw ReconError.photogrammetry(Self.describe(e)) }
                    continue
                }
                // With the mesh requested in a second phase, RealityKit may report "complete" between the two.
                if modelsDone < modelKeys.count, errors.isEmpty, !cancelled { continue }
                break
            }
        }
        // If the task consuming the events was canceled, the loop above ends without notice: RealityKit has to be stopped.
        if !cancelled, Task.isCancelled || wasCancelRequested {
            session.cancel()
            cancelled = true
        }

        let hasModel = fm.fileExists(atPath: staging.appending(path: "model.usdz").path) || ReconOutputs.objURL(in: staging) != nil
        var record = BenchRecord(
            label: label,
            sessionName: manifest.name,
            settingsSummary: settings.summary,
            settings: settings,
            host: .current,
            startedAt: started,
            wallSeconds: Date().timeIntervalSince(started),
            peakMemoryBytes: probe.stop(),
            inputSamples: shots.count,
            invalidSamples: invalid,
            skippedSamples: skipped,
            automaticDownsampling: downsampled,
            stitchingIncomplete: stitching,
            outputBytes: Self.directorySize(staging),
            cancelled: cancelled,
            errors: errors
        )
        log.write("finished", ["wallSeconds": record.wallSeconds, "peakMemoryGB": Double(record.peakMemoryBytes) / 1e9,
                               "cancelled": cancelled, "errors": errors.count])
        if cancelled {
            emit(.finished(record))
            return
        }
        if !modelKeys.isEmpty, !hasModel {
            let reason = loaded.count < 3
                ? "only \(loaded.count) of \(shots.count) photos could be read"
                : (errors.first ?? "RealityKit produced no model")
            throw ReconError.photogrammetry("Could not reconstruct: \(reason). What was there before is kept.")
        }

        // Success: the previous outputs are replaced by the new ones, all at once.
        let isMainOutput = outputDirectory.standardizedFileURL == folder.exportsDirectory.standardizedFileURL
        var stale = ["model.usdz", "obj", "poses.json", "sparse_cloud.ply"]
        let readPoses = { (dir: URL) in (try? Data(contentsOf: dir.appending(path: "poses.json"))).flatMap { try? ScanJSON.decoder().decode(PoseFile.self, from: $0) } }
        let posesBefore = readPoses(outputDirectory)
        if isMainOutput {
            // What the AI did (or what was corrected by hand) is not lost: the previous part is still the one that is
            // printed.
            let kept = try AssistantEditLog.keepPiece(folder)
            if let kept { emit(.log(kept)) }
            // The diagnosis and the STL describe the previous mesh; the AI notes, the part: they are only removed if it
            // changes.
            stale += ["diagnostics.json", "diagnostics", "part_scaled_mm.stl"] + (kept == nil ? ["assistant_report.json"] : [])
        }
        for name in stale { try? fm.removeItem(at: outputDirectory.appending(path: name)) }
        for name in Set(staged).sorted() {
            try fm.moveItem(at: staging.appending(path: name), to: outputDirectory.appending(path: name))
            emit(.outputWritten(outputDirectory.appending(path: name)))
        }
        if isMainOutput, let note = try ReconstructionMove.carryMeasures(folder, from: posesBefore, to: readPoses(outputDirectory)) { emit(.log(note)) }
        record.outputBytes = Self.directorySize(outputDirectory)
        try ScanJSON.encoder().encode(record).write(to: benchURL, options: .atomic)
        emit(.finished(record))
    }

    /// Writes an output into the temporary folder and returns its name (relative to the outputs folder).
    private func write(_ result: PhotogrammetrySession.Result, into staging: URL) throws -> [String] {
        switch result {
        case .modelFile(let url):
            return [url.lastPathComponent]
        case .pointCloud(let cloud):
            try PLYWriter.write(points: cloud.points.map { ($0.position, $0.color) }, to: staging.appending(path: "sparse_cloud.ply"))
            return ["sparse_cloud.ply"]
        case .poses(let poses):
            let urls = poses.urlsBySample
            let entries = poses.posesBySample.map { id, pose in
                PoseFile.Entry(id: id, pose: CameraPose(translation: pose.translation, rotation: pose.rotation),
                               imageFile: urls[id]?.lastPathComponent)
            }
            try ScanJSON.encoder().encode(PoseFile(entries: entries)).write(to: staging.appending(path: "poses.json"), options: .atomic)
            return ["poses.json"]
        case .bounds, .modelEntity:
            return []
        @unknown default:
            return []
        }
    }

    /// A request's errors arrive as an internal RealityKit type whose localized description says nothing ("The operation
    /// couldn't be completed… error 6"): the case and a hint are shown.
    static func describe(_ error: any Error) -> String {
        if let e = error as? PhotogrammetrySession.Error { return describe(e) }
        let name = String(describing: error)
        let hint = name.contains("processError")
            ? " (RealityKit could not reconstruct: usually due to too few valid photos or a lack of overlap between them)" : ""
        return name + hint
    }

    static func describe(_ e: PhotogrammetrySession.Error) -> String {
        switch e {
        case .invalidImages(let url): "RealityKit does not accept the images in \(url.lastPathComponent)"
        case .invalidOutput(let url): "RealityKit cannot write to \(url.path) (does it already exist or is permission missing?)"
        case .insufficientStorage(let bytes):
            "Not enough disk space: RealityKit needs \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))"
        @unknown default: "RealityKit error: \(e)"
        }
    }

    static func key(_ request: PhotogrammetrySession.Request) -> String {
        switch request {
        case .modelFile(let url, _, _): url.pathExtension.isEmpty ? "obj" : url.pathExtension
        case .modelEntity: "entity"
        case .bounds: "bounds"
        case .pointCloud: "pointCloud"
        case .poses: "poses"
        @unknown default: "request"
        }
    }

    static func stageName(_ stage: PhotogrammetrySession.Output.ProcessingStage) -> String {
        switch stage {
        case .preProcessing: "Preprocessing"
        case .imageAlignment: "Image alignment"
        case .pointCloudGeneration: "Point cloud"
        case .meshGeneration: "Mesh"
        case .textureMapping: "Textures"
        case .optimization: "Optimization"
        @unknown default: "Processing"
        }
    }

    static func directorySize(_ url: URL) -> Int64 {
        guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { return 0 }
        var total: Int64 = 0
        for case let f as URL in e {
            if f.path.contains("/checkpoint/") { continue }
            total += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }
}

public enum ReconError: Error, LocalizedError {
    case unsupported
    case notEnoughPhotos(Int)
    case noOutputs
    case missingModel
    case missingPoses
    case photogrammetry(String)

    public var errorDescription: String? {
        switch self {
        case .unsupported: "PhotogrammetrySession is not supported on this computer"
        case .notEnoughPhotos(let n): "There are only \(n) active photos; at least 3 are required (60 or more recommended, well spread)"
        case .noOutputs: "No output was requested"
        case .missingModel: "There is no reconstructed OBJ model in exports/obj"
        case .missingPoses: "There are no poses (exports/poses.json): reconstruct with the poses output enabled"
        case .photogrammetry(let m): m
        }
    }
}

/// Line-delimited JSON log for auditing long sessions.
final class ReconLog: @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()

    init(url: URL) {
        self.url = url
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
    }

    func write(_ event: String, _ fields: [String: Any]) {
        var obj = fields
        obj["event"] = event
        obj["time"] = ISO8601DateFormatter().string(from: Date())
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return }
        lock.lock(); defer { lock.unlock() }
        if let h = try? FileHandle(forWritingTo: url) {
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: data + Data("\n".utf8))
            try? h.close()
        }
    }
}

/// Little-endian binary PLY with color.
public enum PLYWriter {
    public static func write(points: [(SIMD3<Float>, SIMD4<UInt8>)], to url: URL) throws {
        var data = Data("""
        ply
        format binary_little_endian 1.0
        element vertex \(points.count)
        property float x
        property float y
        property float z
        property uchar red
        property uchar green
        property uchar blue
        end_header

        """.utf8)
        data.reserveCapacity(data.count + points.count * 15)
        for (p, c) in points {
            for f in [p.x, p.y, p.z] {
                var le = f.bitPattern.littleEndian
                withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
            }
            data.append(contentsOf: [c.x, c.y, c.z])
        }
        try data.write(to: url, options: .atomic)
    }
}
