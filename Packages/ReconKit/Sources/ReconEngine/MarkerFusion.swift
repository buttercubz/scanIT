import Foundation
import ScanCore

/// Scale from the calibration sheet: detects the QR markers in the photos, triangulates them with the RealityKit poses and
/// aligns them with their known positions. Works with any iPhone (no LiDAR needed).
public enum MarkerFusion {
    public struct Report: Sendable {
        public var result: MarkerScaleEstimator.Result
        public var framesScanned: Int
        public var framesWithMarkers: Int
    }

    public enum FusionError: Error, LocalizedError {
        case noSheetDetected

        public var errorDescription: String? {
            switch self {
            case .noSheetDetected: "The calibration sheet was not found in the photos"
            }
        }
    }

    static func cacheURL(_ folder: SessionFolder) -> URL { folder.exportsDirectory.appending(path: "markers.json") }

    /// Shots usable for the sheet: active ones, not from the flipped pass (when the part is flipped, the sheet is no longer
    /// fixed relative to it; removing it is also recommended) nor from a pass with the part turned on a stationary sheet
    /// (in the model, the sheet would show up in two places). If the sheet turned together with the part, it is still
    /// valid.
    public static func eligibleShots(_ manifest: SessionManifest) -> [ShotRecord] {
        let turnedOnSheet = Set((manifest.guided?.passes ?? []).filter { $0.rotationDegrees != nil && $0.sheetTurned != true }.map(\.id))
        let shots = manifest.activeShots.filter { s in
            s.ring != .flipped && !(s.arkit.map { turnedOnSheet.contains($0.pass) } ?? false)
        }
        // Photos added from another scan: the part is no longer in the same spot on the sheet, and mixing the two sheets
        // ruins the scale. The scan's own one counts; if it has not a single photo of its own, that of whichever
        // contributes the most.
        let groups = Dictionary(grouping: shots, by: \.mergedFrom)
        return groups[nil] ?? groups.values.max { $0.count < $1.count } ?? []
    }

    /// Detects the markers in the shots, reusing `exports/markers.json` if the photo did not change.
    public static func detect(folder: SessionFolder, shots: [ShotRecord], force: Bool = false, concurrency: Int = 4,
                              progress: (@Sendable (Int, Int) -> Void)? = nil) async throws -> [MarkerFrame] {
        var cached: [Int: MarkerFrame] = [:]
        if !force, let data = try? Data(contentsOf: cacheURL(folder)),
           let cache = try? JSONDecoder().decode(MarkerCache.self, from: data), cache.detectorVersion == MarkerDetector.version {
            cached = Dictionary(cache.frames.map { ($0.index, $0) }, uniquingKeysWith: { a, _ in a })
        }
        var results: [Int: MarkerFrame] = [:]
        var pending: [ShotRecord] = []
        for shot in shots {
            if let c = cached[shot.index], c.sha256 == shot.sha256 { results[shot.index] = c } else { pending.append(shot) }
        }
        let total = shots.count
        var done = results.count
        progress?(done, total)
        try await withThrowingTaskGroup(of: MarkerFrame?.self) { group in
            var iterator = pending.makeIterator()
            func addNext() throws {
                guard let shot = iterator.next() else { return }
                let url = try folder.resolve(shot.frameFile)
                // A photo that cannot be read does not abort detection or throw away what is already done: it is left
                // without a result (and does not enter the cache, in case the failure was temporary).
                group.addTask { try? await MarkerDetector.detect(imageAt: url, index: shot.index, sha256: shot.sha256) }
            }
            for _ in 0..<max(1, concurrency) { try addNext() }
            while let item = try await group.next() {
                if let frame = item { results[frame.index] = frame }
                done += 1
                progress?(done, total)
                try addNext()
            }
        }
        // The complete cache is saved (also what was already cached from other shots).
        var merged = cached
        for (k, v) in results { merged[k] = v }
        let cache = MarkerCache(detectorVersion: MarkerDetector.version, frames: merged.values.sorted { $0.index < $1.index })
        try? FileManager.default.createDirectory(at: folder.exportsDirectory, withIntermediateDirectories: true)
        try JSONEncoder().encode(cache).write(to: cacheURL(folder), options: .atomic)
        return shots.compactMap { results[$0.index] }
    }

    /// Quick probe on a few spread-out shots: avoids scanning the whole session if the sheet was not used.
    public static func sessionHasSheet(folder: SessionFolder, manifest: SessionManifest, samples: Int = 8) async -> Bool {
        let shots = eligibleShots(manifest)
        guard !shots.isEmpty else { return false }
        let step = max(1, shots.count / samples)
        let probe = stride(from: 0, to: shots.count, by: step).map { shots[$0] }
        let frames = (try? await detect(folder: folder, shots: probe)) ?? []
        return frames.contains { $0.sightings.count >= 2 }
    }

    /// For measuring the effect of the corners (`scanit markers --corner-weight`): weight of the QR corners.
    nonisolated(unsafe) public static var cornerWeightOverride: Double?

    /// Detects the markers and estimates the scale against given poses, without touching `session.json`.
    public static func estimate(folder: SessionFolder, manifest: SessionManifest, posesURL: URL, sheet: CalibrationSheetInfo? = nil,
                                force: Bool = false, progress: (@Sendable (Int, Int) -> Void)? = nil) async throws -> Report {
        guard let poseData = try? Data(contentsOf: posesURL) else { throw ReconError.missingPoses }
        let poses = try ScanJSON.decoder().decode(PoseFile.self, from: poseData).posesByID
        // Only the shots with a pose: the others contribute nothing and detecting markers in them costs time.
        let shots = eligibleShots(manifest).filter { poses[$0.index] != nil }
        let frames = try await detect(folder: folder, shots: shots, force: force, progress: progress)
        let shotByIndex = Dictionary(shots.map { ($0.index, $0) }, uniquingKeysWith: { a, _ in a })

        var observations: [MarkerObservation] = []
        var focal35: [Double] = []
        for frame in frames where !frame.sightings.isEmpty {
            guard let pose = poses[frame.index], let shot = shotByIndex[frame.index] else { continue }
            observations.append(MarkerObservation(
                shotIndex: frame.index, pose: pose, imageSize: PixelSize(width: frame.width, height: frame.height),
                intrinsics: shot.intrinsics,
                centers: Dictionary(frame.sightings.map { ($0.id, $0.centerPoint) }, uniquingKeysWith: { a, _ in a }),
                corners: Dictionary(frame.sightings.filter { $0.corners.count == 4 }.map { s in (s.id, s.corners.map { SIMD2($0[0], $0[1]) }) },
                                    uniquingKeysWith: { a, _ in a })))
            if let f = frame.focal35mm, f > 0 {
                // 35 mm equivalent focal length → focal length / long side (the 35 mm diagonal measures 43.27 mm).
                let diag = Double(frame.width * frame.width + frame.height * frame.height).squareRoot()
                focal35.append(f * diag / 43.27 / Double(max(frame.width, frame.height)))
            }
        }
        guard !observations.isEmpty else { throw FusionError.noSheetDetected }

        var options = MarkerScaleEstimator.Options()
        if let w = cornerWeightOverride { options.cornerWeight = w }
        if !focal35.isEmpty { options.initialFocal = focal35.sorted()[focal35.count / 2] }
        let info = sheet ?? manifest.calibrationSheet ?? manifest.markerScale?.sheet ?? CalibrationSheetInfo()
        let result = try MarkerScaleEstimator.estimate(observations: observations, sheet: info, options: options)
        return Report(result: result, framesScanned: frames.count, framesWithMarkers: observations.count)
    }

    /// Detects, estimates and saves `markerScale` in `session.json`.
    /// - Parameter sheet: measurements of the printed sheet; if `nil`, the session's are reused or printing at 100% is
    ///   assumed.
    @discardableResult
    public static func estimateAndStore(folder: SessionFolder, sheet: CalibrationSheetInfo? = nil, force: Bool = false,
                                        progress: (@Sendable (Int, Int) -> Void)? = nil) async throws -> Report {
        let manifest = try folder.readManifest()
        let report = try await estimate(folder: folder, manifest: manifest, posesURL: folder.posesURL, sheet: sheet,
                                        force: force, progress: progress)
        // Only these fields are touched: the manifest may have changed during detection (minutes with 300 photos).
        try folder.updateManifest {
            $0.markerScale = report.result.estimate
            $0.calibrationSheet = report.result.estimate.sheet
        }
        return report
    }

    /// Like `estimateAndStore`, and it also looks at whether the size of the sheet is believable, against the other scale
    /// sources of the scan (compute those first).
    ///
    /// Nobody measured it and depth or ARKit say it was printed at another size: that size is used, marked as calculated. If
    /// someone measured it, the measurement stands and it only warns.
    public static func estimateCheckingSize(folder: SessionFolder, sheet: CalibrationSheetInfo? = nil, force: Bool = false,
                                            progress: (@Sendable (Int, Int) -> Void)? = nil) async throws -> (report: Report, warning: String?) {
        let manifest = try folder.readManifest()
        var told = sheet ?? manifest.calibrationSheet ?? manifest.markerScale?.sheet ?? CalibrationSheetInfo()
        // What was calculated in another scan or another run is worked out again from what this one says, if it says anything.
        let calculated = told.method == .estimated ? told : nil
        if calculated != nil, manifest.availableScales.contains(where: { $0.source != .markers }) { told = CalibrationSheetInfo() }
        let first = try await estimateAndStore(folder: folder, sheet: told, force: force, progress: progress)
        guard let evidence = SheetSizeEvidence(try folder.readManifest()), let warning = evidence.warning else {
            return (first, told.method == .estimated ? "The size of the sheet (\(SheetSizeEvidence.describe(told))) is calculated: measure A–B and C–D with a ruler to be sure." : nil)
        }
        guard !told.isMeasured, let corrected = evidence.corrected else { return (first, warning) }
        let second = try await estimateAndStore(folder: folder, sheet: corrected)
        return (second, "The sheet was not printed at its size: A–B and C–D measure about \(SheetSizeEvidence.describe(corrected)) instead of 140. "
                + "That calculated size was used (±1.5%). Measure them with a ruler to be sure.")
    }
}
