import CoreGraphics
import CoreVideo
import Foundation
import os
import ScanCore
import Vision

/// Silhouette of what is inside a box, with Apple's segmenter being told which object it is
/// (`GenerateIterativeSegmentationRequest`, macOS 27; runs on the Neural Engine).
///
/// The foreground segmenter (`PartSegmenter`) separates "what stands out": with a black part in front of something black,
/// it also took in what was behind. On a real blower, 19 of 99 silhouettes came out wrong (overlap with the part < 0.85)
/// and with this one, 1; on an aerosol can, none with either; on a hub with a cable, this one picks up the whole connector
/// and the other cut it off.
///
/// It only works with a TIGHT box: with 15% slack, 12 of 99 failed and with 30%, 80. That is why it is used with the box of
/// the already reconstructed mesh and not with the approximate cylinder measured by the iPhone. It is not given background
/// points either (the sheet codes): with them 68 failed.
///
/// The model belongs to the system (about 50 MB): Vision downloads it once for the whole Mac.
enum BoxSegmenter {
    /// Slack of the box, as a fraction of its size on each side.
    static let margin = 0.03

    /// The model is downloaded, compiled and responding. The first time may take a few seconds (or however long the
    /// download takes, up to `patience`); if it cannot be done, `false` and it carries on with `PartSegmenter`.
    static func isReady(patience: TimeInterval = 60) async -> Bool {
        guard #available(macOS 27.0, *) else { return false }
        return await Readiness.shared.check(patience: patience)
    }

    /// Silhouette in the framing of `image`. `box` normalized, origin at the top left. `nil` if what it returns does not
    /// fill the box: it is something else or only a piece of the part.
    static func mask(_ image: CGImage, box: CGRect) async throws -> LiveObjectMask? {
        guard #available(macOS 27.0, *) else { return nil }
        let loose = box.insetBy(dx: -box.width * margin, dy: -box.height * margin).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !loose.isNull, loose.width > 0.01, loose.height > 0.01 else { return nil }
        let mask = try await segment(image, box: loose)
        guard let mask, let found = mask.boundingBox, fills(found, box) else { return nil }
        return mask
    }

    /// What was found takes up at least 70% of the expected width and height.
    static func fills(_ found: CGRect, _ box: CGRect) -> Bool {
        let common = found.intersection(box)
        return !common.isNull && common.width >= 0.7 * box.width && common.height >= 0.7 * box.height
    }

    @available(macOS 27.0, *)
    private static func segment(_ image: CGImage, box: CGRect) async throws -> LiveObjectMask? {
        // Vision counts Y from the bottom.
        let request = GenerateIterativeSegmentationRequest(seedBox: NormalizedRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height))
        request.qualityLevel = .balanced
        guard let observation = try await request.perform(on: image, orientation: nil) else { return nil }
        let out = try observation.cgImage
        let w = image.width, h = image.height
        var values = [UInt8](repeating: 0, count: w * h)
        let drawn = values.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(out, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { throw ScanCoreError.imageDecodingFailed("silhouette") }
        for i in values.indices { values[i] = values[i] > 127 ? 255 : 0 }
        return LiveObjectMask(width: w, height: h, values: values)
    }

    /// Prepares the model once per process.
    @available(macOS 27.0, *)
    private actor Readiness {
        static let shared = Readiness()
        private var running: Task<Bool, Never>?
        private var failedAt: Date?

        func check(patience: TimeInterval) async -> Bool {
            // Without a network or with a broken model, it does not insist on every scan: it tries again after ten minutes.
            if let failedAt, Date().timeIntervalSince(failedAt) < 600 { return false }
            let task = running ?? Task { await Self.prepare(patience: patience) }
            running = task
            let ok = await task.value
            if !ok { running = nil; failedAt = Date() }
            return ok
        }

        private static func prepare(patience: TimeInterval) async -> Bool {
            let request = GenerateIterativeSegmentationRequest(seedPoint: NormalizedPoint(x: 0.5, y: 0.5))
            if await request.assetStatus != .ready {
                // The download carries on by itself even if we stop waiting here: it will serve the next scan.
                let failed = OSAllocatedUnfairLock(initialState: false)
                Task { do { try await request.downloadAssets() } catch { failed.withLock { $0 = true } } }
                let limit = Date().addingTimeInterval(patience)
                while await request.assetStatus != .ready {
                    guard Date() < limit, !failed.withLock({ $0 }) else { return false } // no network
                    try? await Task.sleep(for: .milliseconds(300))
                }
            }
            return await FirstUse.alone { await warmUp() }
        }

        /// The first time, each program compiles the model for the Neural Engine. If two do it at once (the app and the
        /// AI's MCP server), both fail and keep failing until they are closed: that is why they take turns.
        private static func warmUp() async -> Bool {
            guard let ctx = CGContext(data: nil, width: 256, height: 256, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.setFillColor(gray: 1, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: 256, height: 256))
            ctx.setFillColor(gray: 0.2, alpha: 1)
            ctx.fill(CGRect(x: 80, y: 80, width: 96, height: 96))
            guard let image = ctx.makeImage() else { return false }
            for attempt in 0..<3 {
                if attempt > 0 { try? await Task.sleep(for: .seconds(1)) }
                if (try? await segment(image, box: CGRect(x: 0.3, y: 0.3, width: 0.4, height: 0.4))) != nil { return true }
            }
            return false
        }
    }
}

/// Turn-taking between programs for the first use of a model (file lock; the system releases it if the program dies).
enum FirstUse {
    static var lockURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appending(path: "dev.scanit.segmenter.lock")
    }

    static func alone<T: Sendable>(lock: URL = lockURL, patience: TimeInterval = 30, _ body: @Sendable () async -> T) async -> T {
        let fd = open(lock.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return await body() }
        defer { close(fd) }
        let limit = Date().addingTimeInterval(patience)
        while flock(fd, LOCK_EX | LOCK_NB) != 0, Date() < limit { try? await Task.sleep(for: .milliseconds(50)) }
        defer { flock(fd, LOCK_UN) }
        return await body()
    }
}
