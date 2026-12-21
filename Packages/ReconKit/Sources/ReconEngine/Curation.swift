import Foundation
import ScanCore

/// Batch scoring with the MPS graph and cache in `meta/NNNN.json`.
public enum QualityAnalyzer {
    public struct Progress: Sendable {
        public var done: Int
        public var total: Int
        public var index: Int
    }

    /// Analyzes all photos (reuses `meta/` if the SHA-256 and algorithm version match) and updates `metaFile` in the
    /// manifest. Returns the quality by index.
    @discardableResult
    public static func analyze(
        folder: SessionFolder,
        analysisLongSide: Int = 2048,
        force: Bool = false,
        progress: (@Sendable (Progress) -> Void)? = nil
    ) throws -> [Int: FrameQuality] {
        let shots = try folder.readManifest().shots
        guard !shots.isEmpty else { return [:] }
        let scorer = try SharpnessScorer(analysisLongSide: analysisLongSide)
        let state = AnalysisState(total: shots.count, progress: progress)
        // Several photos at once: decoding (the slow part) runs in parallel and only the GPU stage is serialized. No more
        // than 4: each 48 MP photo takes ~200 MB while being decoded.
        let workers = min(4, max(1, ProcessInfo.processInfo.activeProcessorCount / 2), shots.count)
        DispatchQueue.concurrentPerform(iterations: workers) { _ in
            while let n = state.next(), !Task.isCancelled {
                let shot = shots[n]
                defer { state.finished(shot.index) }
                if !force, let cached = folder.readMeta(index: shot.index),
                   cached.scorerVersion == SharpnessScorer.version, cached.frameSHA256 == shot.sha256,
                   let q = cached.quality, q.analysisSize.width * q.analysisSize.height > 0,
                   // Scores are only comparable at the same analysis size.
                   cached.analysisLongSide == analysisLongSide {
                    state.store(shot, quality: q, written: false)
                    continue
                }
                do {
                    let quality = try autoreleasepool { try scorer.score(imageAt: try folder.resolve(shot.frameFile)) }
                    let pitch = shot.cameraGravity.map { pitchDegrees(gravity: $0) }
                    try folder.writeMeta(FrameMeta(index: shot.index, quality: quality, estimatedPitchDegrees: pitch,
                                                   scorerVersion: SharpnessScorer.version, frameSHA256: shot.sha256,
                                                   analysisLongSide: analysisLongSide))
                    state.store(shot, quality: quality, written: true)
                } catch {
                    // One unreadable photo does not bring down the analysis of the rest.
                    state.fail(shot.index, error.localizedDescription)
                }
            }
        }
        try Task.checkCancellation()
        let (result, analyzed, failures) = state.snapshot()
        if result.isEmpty, let first = failures.first { throw ScanCoreError.imageDecodingFailed("#\(first.key): \(first.value)") }
        // Only `metaFile` is updated, on the current manifest: during the analysis the user may have excluded photos or the
        // iPhone may have synced new ones.
        if !analyzed.isEmpty {
            try folder.updateManifest { m in
                for i in m.shots.indices where analyzed[m.shots[i].index] == m.shots[i].sha256 {
                    m.shots[i].metaFile = SessionFolder.metaFileName(index: m.shots[i].index)
                }
            }
        }
        return result
    }

    /// Shared state of the parallel analysis.
    private final class AnalysisState: @unchecked Sendable {
        private let lock = NSLock()
        private let total: Int
        private let progress: (@Sendable (Progress) -> Void)?
        private var cursor = 0
        private var done = 0
        private var result: [Int: FrameQuality] = [:]
        private var analyzed: [Int: String] = [:]
        private var failures: [Int: String] = [:]

        init(total: Int, progress: (@Sendable (Progress) -> Void)?) {
            self.total = total
            self.progress = progress
        }

        func next() -> Int? {
            lock.withLock {
                guard cursor < total else { return nil }
                defer { cursor += 1 }
                return cursor
            }
        }

        func store(_ shot: ShotRecord, quality: FrameQuality, written: Bool) {
            lock.withLock {
                result[shot.index] = quality
                if written { analyzed[shot.index] = shot.sha256 }
            }
        }

        func fail(_ index: Int, _ reason: String) { lock.withLock { failures[index] = reason } }

        func finished(_ index: Int) {
            let n = lock.withLock { () -> Int in done += 1; return done }
            progress?(Progress(done: n, total: total, index: index))
        }

        func snapshot() -> ([Int: FrameQuality], [Int: String], [Int: String]) { lock.withLock { (result, analyzed, failures) } }
    }

    /// Elevation of the rear camera above the horizon, in degrees (negative = looking down at the part).
    ///
    /// In the device frame the rear camera looks toward c = (0, 0, −1) and "up" is −g/|g|, so sin(elevation) = c · (−g/|g|)
    /// = g.z/|g|.
    public static func pitchDegrees(gravity g: Vector3) -> Double {
        let n = max(1e-9, sqrt(g.x * g.x + g.y * g.y + g.z * g.z))
        return asin(max(-1, min(1, g.z / n))) * 180 / .pi
    }
}

/// Automatic pruning before reconstructing.
public enum Curation {
    public struct Options: Sendable, Equatable {
        /// Photos below this fraction of the median sharpness are discarded (motion-blurred or out of focus).
        public var relativeSharpnessFloor = 0.35
        /// Same for the photos that were missing (`PhotoRequest`).
        public var requestedSharpnessFloor = 0.15
        public var maxClippedHighFraction = 0.25
        public var maxClippedLowFraction = 0.45
        /// A burst is nearly identical shots (double tap): all less than this time from the first…
        public var burstWindowSeconds = 0.8
        /// …and less than this yaw angle from the first. Without a known heading it is not considered a burst.
        public var burstYawToleranceDegrees = 2.0
        /// Never leave fewer photos than this: the best discarded ones are recovered.
        public var minimumKept = 20

        public init() {}
    }

    public struct Decision: Sendable, Equatable {
        public var index: Int
        public var keep: Bool
        public var reason: String?
    }

    public static func prune(shots allShots: [ShotRecord], quality: [Int: FrameQuality], options: Options = Options()) -> [Decision] {
        // What the user excluded by hand does not compete: if it won a burst, the others would be lost to a photo that will
        // not be used anyway.
        func isManual(_ s: ShotRecord) -> Bool { isDecided(s) }
        let shots = allShots.filter { !isManual($0) }
        var decisions: [Int: Decision] = Dictionary(shots.map { ($0.index, Decision(index: $0.index, keep: true, reason: nil)) },
                                                    uniquingKeysWith: { a, _ in a })
        for s in allShots where isManual(s) { decisions[s.index] = Decision(index: s.index, keep: false, reason: s.exclusionReason) }
        // Each batch with its own: photos added from another scan come from another camera, another distance or another
        // resolution, and their sharpness cannot be compared with these.
        let medians = Dictionary(grouping: shots, by: \.mergedFrom).mapValues { group -> Double in
            let scored = group.compactMap { quality[$0.index]?.laplacianVariance }.sorted()
            return scored.isEmpty ? 0 : scored[scored.count / 2]
        }

        // 1. Absolute exposure and sharpness relative to the session.
        for shot in shots {
            guard let q = quality[shot.index] else { continue }
            let median = medians[shot.mergedFrom] ?? 0
            if shot.requested == true {
                // Someone got up to take exactly this photo, and the iPhone already rejects blurry ones: only a worthless
                // one is thrown out.
                if median > 0, q.laplacianVariance < options.requestedSharpnessFloor * median {
                    decisions[shot.index] = .init(index: shot.index, keep: false, reason: String(format: "Out of focus or blurry (%.0f%% of the median)", q.laplacianVariance / median * 100))
                }
            } else if q.clippedHighFraction > options.maxClippedHighFraction {
                decisions[shot.index] = .init(index: shot.index, keep: false, reason: String(format: "Blown out (%.0f%% of pixels)", q.clippedHighFraction * 100))
            } else if q.clippedLowFraction > options.maxClippedLowFraction {
                decisions[shot.index] = .init(index: shot.index, keep: false, reason: String(format: "Underexposed (%.0f%% black)", q.clippedLowFraction * 100))
            } else if median > 0, q.laplacianVariance < options.relativeSharpnessFloor * median {
                decisions[shot.index] = .init(index: shot.index, keep: false,
                                              reason: String(format: "Out of focus or blurry (%.0f%% of the median)", q.laplacianVariance / median * 100))
            }
        }

        // 2. Bursts: in each group of nearly identical shots the sharpest one is kept. Shots with LiDAR depth do not
        //    compete with the 48 MP ones (in alternating mode they are deliberately taken together).
        let ordered = shots.sorted { $0.capturedAt < $1.capturedAt }
        var group: [ShotRecord] = []
        func flush() {
            defer { group.removeAll() }
            guard group.count > 1 else { return }
            let alive = group.filter { decisions[$0.index]?.keep == true }
            guard alive.count > 1,
                  let best = alive.max(by: { (quality[$0.index]?.laplacianVariance ?? 0) < (quality[$1.index]?.laplacianVariance ?? 0) })
            else { return }
            for s in alive where s.index != best.index {
                decisions[s.index] = .init(index: s.index, keep: false, reason: "Repeated in a burst (#\(best.index) is kept)")
            }
        }
        for shot in ordered {
            // Compared with the FIRST shot of the group: comparing with the previous one, a full turn at a steady pace
            // chained into a single "burst" and the session was left with 20 photos.
            if let first = group.first, belongsToBurst(shot, after: first, options: options) {
                group.append(shot)
            } else {
                flush()
                group = [shot]
            }
        }
        flush()

        // 3. Safety floor.
        var kept = shots.filter { decisions[$0.index]?.keep == true }.count
        if kept < min(options.minimumKept, shots.count) {
            let recoverable = shots
                .filter { decisions[$0.index]?.keep == false }
                .sorted { (quality[$0.index]?.laplacianVariance ?? 0) > (quality[$1.index]?.laplacianVariance ?? 0) }
            for s in recoverable where kept < options.minimumKept {
                decisions[s.index] = .init(index: s.index, keep: true, reason: "Recovered so as not to drop below \(options.minimumKept) photos")
                kept += 1
            }
        }
        return allShots.compactMap { decisions[$0.index] }
    }

    static func belongsToBurst(_ shot: ShotRecord, after previous: ShotRecord, options: Options) -> Bool {
        guard shot.ring == previous.ring,
              (shot.depthFile != nil) == (previous.depthFile != nil),
              shot.imageSize == previous.imageSize,
              shot.requested != true,
              shot.capturedAt.timeIntervalSince(previous.capturedAt) <= options.burstWindowSeconds
        else { return false }
        // Without a heading (imported photos, another camera) there is no way to know whether two shots are the same:
        // nothing is pruned.
        guard let a = shot.yawDegrees, let b = previous.yawDegrees else { return false }
        let d = abs(a - b).truncatingRemainder(dividingBy: 360)
        return min(d, 360 - d) <= options.burstYawToleranceDegrees
    }

    /// Reason the interface uses to mark a photo excluded by hand.
    public static let manualExclusionReason = ShotRecord.manualReason

    /// A person discarded it: by hand on the Mac, or by retaking it on the iPhone because it came out blurry.
    static func isDecided(_ s: ShotRecord) -> Bool {
        s.excluded && (s.exclusionReason == manualExclusionReason || s.exclusionReason == ShotRecord.repeatedReason)
    }

    /// Applies the decisions to the manifest. Photos the user excluded by hand stay excluded: automatic pruning does not
    /// undo their decision.
    public static func apply(_ decisions: [Decision], to manifest: inout SessionManifest) {
        let byIndex = Dictionary(decisions.map { ($0.index, $0) }, uniquingKeysWith: { a, _ in a })
        for i in manifest.shots.indices {
            guard let d = byIndex[manifest.shots[i].index] else { continue }
            if isDecided(manifest.shots[i]) { continue }
            manifest.shots[i].excluded = !d.keep
            manifest.shots[i].exclusionReason = d.keep ? nil : d.reason
        }
    }
}
