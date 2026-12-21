import CoreGraphics
import CoreVideo
import Foundation
import ImageIO

/// How the values of a depth map come.
///
/// The front camera (TrueDepth) of an iPhone 15 Plus saved **disparity** (1/m) with the depth format: the can at 17 cm was
/// worth 5.9 instead of 0.17 and the wall at 70 cm, 1.4. So the scale did not find the part ("only 22 rays match"). Instead
/// of trusting the label, the image itself is looked at: the part is closer than what surrounds it, so in meters it is
/// worth less than its surroundings and in disparity, more.
public enum DepthEncoding: String, Codable, Sendable, Equatable {
    case meters
    case inverseMeters

    /// The values in meters (invalid ones are left at 0).
    public func meters(_ values: [Float]) -> [Float] {
        switch self {
        case .meters: values
        case .inverseMeters: values.map { $0.isFinite && $0 > Self.trueDepthOffset + 0.05 ? 1 / ($0 - Self.trueDepthOffset) : 0 }
        }
    }

    /// Offset (1/m) of TrueDepth disparity: value = 1/distance + 0.205. Fitted against the sheet plane in three real scans
    /// (0.224, 0.190 and 0.203, iPhone 15 Plus); it does not depend on the size the sheet was printed at. Without
    /// subtracting it the distance came out short, and more so the farther away (−4% at 20 cm, −8% at 40 cm).
    public static let trueDepthOffset: Float = 0.205
}

public enum DepthEncodingCheck {
    public struct Vote: Sendable, Equatable {
        /// Median of the values inside the part and around it.
        public var inside: Float
        public var outside: Float
        public var says: DepthEncoding
    }

    /// Vote of one shot. `inside(x, y)` says whether the pixel (in the depth grid) belongs to the part. Without enough
    /// pixels on each side, or if inside and outside can barely be told apart (±5%), it does not vote.
    public static func vote(values: [Float], width: Int, height: Int, inside: (Int, Int) -> Bool) -> Vote? {
        var a: [Float] = [], b: [Float] = []
        for y in 0..<height {
            for x in 0..<width {
                let v = values[y * width + x]
                guard v.isFinite, v > 0 else { continue }
                if inside(x, y) { a.append(v) } else { b.append(v) }
            }
        }
        let minimum = max(20, width * height / 200)
        guard a.count >= minimum, b.count >= minimum else { return nil }
        let m1 = median(a), m2 = median(b)
        guard abs(m1 - m2) > 0.05 * max(m1, m2) else { return nil }
        return Vote(inside: m1, outside: m2, says: m1 < m2 ? .meters : .inverseMeters)
    }

    /// With no background to compare with (nothing behind within its reach), by value: a part scanned with the front camera
    /// is less than 80 cm away, so in meters it is worth < 0.8 and in disparity > 1.4. `nil` with little data.
    public static func magnitudeVote(values: [Float], width: Int, height: Int, inside: (Int, Int) -> Bool) -> Vote? {
        var a: [Float] = []
        for y in 0..<height { for x in 0..<width where inside(x, y) {
            let v = values[y * width + x]
            if v.isFinite, v > 0 { a.append(v) }
        } }
        guard a.count >= max(20, width * height / 200) else { return nil }
        let m = median(a)
        return Vote(inside: m, outside: .nan, says: m > 1.1 ? .inverseMeters : .meters)
    }

    /// Majority of votes; `nil` with no votes or a tie.
    public static func decide(_ votes: [Vote]) -> DepthEncoding? {
        let inverse = votes.filter { $0.says == .inverseMeters }.count
        let meters = votes.count - inverse
        return inverse == meters ? nil : inverse > meters ? .inverseMeters : .meters
    }

    /// Decision for a session's TrueDepth shots, with each one's part mask (or, without a mask, the center of the photo,
    /// where one aims at the part). With no TrueDepth shots or no votes, meters.
    ///
    /// It reads all the maps (about 3 s of CPU with 60 shots) and the viewer, the scale and the diagnosis ask for it: it is
    /// remembered as long as the shots and their masks do not change.
    public static func trueDepthEncoding(folder: SessionFolder, manifest: SessionManifest) -> (encoding: DepthEncoding, votes: [Vote]) {
        let shots = manifest.shots.filter { $0.depthSource == .truedepth && !$0.excluded && $0.depthFile != nil }
        guard !shots.isEmpty else { return (.meters, []) }
        let directories = Set(shots.flatMap { [$0.depthFile, $0.maskFile] }.compactMap { $0.map { ($0 as NSString).deletingLastPathComponent } })
        let dates = directories.sorted().map { d in
            ((try? FileManager.default.attributesOfItem(atPath: folder.root.appending(path: d).path))?[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? 0
        }
        let key = "\(folder.root.path)|\(dates)|" + shots.map { "\($0.index):\($0.depthFile ?? ""):\($0.maskFile ?? "")" }.joined(separator: ",")
        if let known = lock.withLock({ cache[key] }) { return known }
        let result = measureEncoding(folder: folder, shots: shots)
        lock.withLock {
            if cache.count > 8 { cache.removeAll() }
            cache[key] = result
        }
        return result
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: (encoding: DepthEncoding, votes: [Vote])] = [:]

    private static func measureEncoding(folder: SessionFolder, shots: [ShotRecord]) -> (encoding: DepthEncoding, votes: [Vote]) {
        var votes: [Vote] = []
        for shot in shots {
            guard let file = shot.depthFile, let url = try? folder.resolve(file),
                  let (values, w, h) = try? AuxiliaryImageIO.readDepthValues(from: url) else { continue }
            let mask = shot.maskFile.flatMap { try? folder.resolve($0) }.flatMap { readMaskGrid(from: $0, width: w, height: h) }
            let inside: (Int, Int) -> Bool = if let mask {
                { x, y in mask[y * w + x] }
            } else {
                { x, y in abs(Double(x) / Double(w) - 0.5) < 0.2 && abs(Double(y) / Double(h) - 0.5) < 0.2 }
            }
            if let vote = Self.vote(values: values, width: w, height: h, inside: inside)
                ?? Self.magnitudeVote(values: values, width: w, height: h, inside: inside) { votes.append(vote) }
        }
        return (decide(votes) ?? .meters, votes)
    }

    /// Depth encoding of each shot: TrueDepth ones according to `trueDepth`; the others, meters.
    public static func encoding(of shot: ShotRecord, trueDepth: DepthEncoding) -> DepthEncoding {
        shot.depthSource == .truedepth ? trueDepth : .meters
    }

    /// Mask reduced to the depth grid (same portrait orientation as the depth).
    static func readMaskGrid(from url: URL, width: Int, height: Int) -> [Bool]? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              // A landscape mask with portrait depth (or the other way around) does not correspond: better not to vote.
              (image.width >= image.height) == (width >= height) else { return nil }
        var bytes = [UInt8](repeating: 0, count: width * height)
        let ok = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        // In the context's memory the first row is the top one of the image, as in the depth.
        return ok ? bytes.map { $0 >= 128 } : nil
    }

    static func median(_ v: [Float]) -> Float {
        let s = v.sorted()
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }
}

extension AuxiliaryImageIO {
    /// Depth of a TIFF in meters according to its encoding.
    public static func readDepthMeters(from url: URL, encoding: DepthEncoding) throws -> (values: [Float], width: Int, height: Int) {
        let (values, w, h) = try readDepthValues(from: url)
        return (encoding.meters(values), w, h)
    }
}
