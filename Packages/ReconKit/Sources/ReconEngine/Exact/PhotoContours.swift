import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import ScanCore
import simd

/// The part's outline in a photo, with sub-pixel precision. The mask says where it roughly runs; the exact spot is searched
/// for in the full-resolution photo, where the brightness changes between the part and the background. Masks stay a
/// fraction of a millimeter off the real edge, and with that nothing can be fitted to tenths.
public struct PhotoContour: Sendable {
    public struct Point: Sendable {
        /// Pixels of the whole photo (portrait).
        public var pixel: SIMD2<Double>
        /// Outward from the part, in the image.
        public var normal: SIMD2<Double>
        /// 1 if the edge was found in the photo; less if there is only the mask.
        public var weight: Double
    }

    public var index: Int
    public var points: [Point]
    /// How far the edge moved from the mask (median, pixels; + = the mask fell short).
    public var maskShift: Double
    /// Share of the points with a clear edge in the photo.
    public var sharpFraction: Double

    nonisolated(unsafe) private static var cache: [String: PhotoContour] = [:]
    private static let lock = NSLock()

    /// Outlines of all active photos with a part mask. Reading the whole photos takes a few seconds: they are remembered as
    /// long as the masks do not change.
    public static func load(folder: SessionFolder, manifest: SessionManifest, indices: Set<Int>, pointsPerPhoto: Int = 220) -> [PhotoContour] {
        let shots = manifest.activeShots.filter { indices.contains($0.index) && $0.hasPartMask }
        let ci = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])
        let results = UnsafeMutableBufferPointer<PhotoContour?>.allocate(capacity: shots.count)
        _ = results.initialize(from: repeatElement(nil, count: shots.count))
        defer { results.deinitialize(); results.deallocate() }
        nonisolated(unsafe) let out = results
        // 6 at a time: each whole photo takes up about 60 MB while being read.
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = min(6, ProcessInfo.processInfo.activeProcessorCount)
        for (i, shot) in shots.enumerated() {
            queue.addOperation {
                autoreleasepool {
                    guard let path = shot.maskFile, let maskURL = try? folder.resolve(path), let photoURL = try? folder.resolve(shot.frameFile) else { return }
                    let date = (try? maskURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate?.timeIntervalSince1970 ?? 0
                    let key = "\(maskURL.path)|\(date)|\(shot.sha256)|\(pointsPerPhoto)"
                    if let hit = lock.withLock({ cache[key] }) { out[i] = hit; return }
                    guard let mask = SilhouetteCarve.Raster(url: maskURL, longSide: 1536, dilation: 0, context: ci),
                          let photo = GrayPhoto(photoURL) else { return }
                    let contour = extract(index: shot.index, mask: mask, photo: photo, count: pointsPerPhoto)
                    lock.withLock {
                        if cache.count > 900 { cache.removeAll() }
                        cache[key] = contour
                    }
                    out[i] = contour
                }
            }
        }
        queue.waitUntilAllOperationsAreFinished()
        return results.compactMap { $0 }.filter { $0.points.count >= 20 }
    }

    static func extract(index: Int, mask: SilhouetteCarve.Raster, photo: GrayPhoto, count: Int) -> PhotoContour {
        let w = mask.width, h = mask.height
        let scale = SIMD2(Double(photo.width) / Double(w), Double(photo.height) / Double(h))
        // Where the photo cuts off the part there is no part edge.
        let border = max(3, w / 90)
        var raw: [(SIMD2<Double>, SIMD2<Double>)] = []
        func v(_ x: Int, _ y: Int) -> Double { Double(mask.values[y * w + x]) }
        for y in border..<(h - border - 1) { for x in border..<(w - border - 1) {
            let a = v(x, y), inside = a > 127
            for (dx, dy) in [(1, 0), (0, 1)] {
                let b = v(x + dx, y + dy)
                guard (b > 127) != inside else { continue }
                let t = (127.5 - a) / (b - a)
                let p = SIMD2(Double(x) + 0.5 + Double(dx) * t, Double(y) + 0.5 + Double(dy) * t)
                // Inward: where the surrounding mask weighs more.
                var g = SIMD2<Double>.zero
                for oy in -4...4 { for ox in -4...4 where ox * ox + oy * oy <= 18 {
                    let qx = x + ox, qy = y + oy
                    guard qx >= 0, qy >= 0, qx < w, qy < h else { continue }
                    g += SIMD2(Double(ox), Double(oy)) * v(qx, qy)
                } }
                let l = simd_length(g)
                if l > 1 { raw.append((p, -g / l)) }
            }
        } }
        guard raw.count > 40 else { return PhotoContour(index: index, points: [], maskShift: 0, sharpFraction: 0) }
        // Spread evenly along the outline: one per bin.
        let side = max(1.0, Double(raw.count) / 1.35 / Double(count))
        var taken: Set<SIMD2<Int32>> = []
        var points: [Point] = [], shifts: [Double] = []
        for (p, n) in raw where taken.insert(SIMD2(Int32(p.x / side), Int32(p.y / side))).inserted {
            let q = p * scale
            if let d = photo.edge(at: q, normal: n) {
                points.append(Point(pixel: q + n * d, normal: n, weight: 1))
                shifts.append(d)
            } else {
                points.append(Point(pixel: q, normal: n, weight: 0.25))
            }
        }
        shifts.sort()
        return PhotoContour(index: index, points: points, maskShift: shifts.isEmpty ? 0 : shifts[shifts.count / 2],
                            sharpFraction: Double(shifts.count) / Double(max(1, points.count)))
    }
}

/// Whole photo in gray, portrait.
struct GrayPhoto {
    var width: Int, height: Int
    var values: [UInt8]

    init(width: Int, height: Int, values: [UInt8]) { self.width = width; self.height = height; self.values = values }

    init?(_ url: URL, maxSide: Int = 4032) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxSide,
              ] as CFDictionary) else { return nil }
        let w = image.width, h = image.height
        var v = [UInt8](repeating: 0, count: w * h)
        let ok = v.withUnsafeMutableBytes { b -> Bool in
            guard let c = CGContext(data: b.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        width = w; height = h; values = v
    }

    @inline(__always) func at(_ p: SIMD2<Double>) -> Double {
        let x = min(max(p.x - 0.5, 0), Double(width) - 1.001), y = min(max(p.y - 0.5, 0), Double(height) - 1.001)
        let i = Int(x), j = Int(y), fx = x - Double(i), fy = y - Double(j), o = j * width + i
        return (Double(values[o]) * (1 - fx) + Double(values[o + 1]) * fx) * (1 - fy)
            + (Double(values[o + width]) * (1 - fx) + Double(values[o + width + 1]) * fx) * fy
    }

    /// Where the edge is relative to `p` along `n` (pixels; + outward). `nil` if there is no clear change.
    func edge(at p: SIMD2<Double>, normal n: SIMD2<Double>) -> Double? {
        let reach = max(8.0, Double(max(width, height)) / 340), step = 0.5, sigma = 1.6 / step, half = Int(3 * sigma)
        // The profile extends past by what the smoothing needs: the whole range is searched.
        let m = Int(reach / step), wide = m + half, tangent = SIMD2(-n.y, n.x)
        // Profile averaged along the edge (removes noise without blurring across it).
        let profile = (-wide...wide).map { k -> Double in
            var s = 0.0
            for t in -3...3 { s += at(p + n * (Double(k) * step) + tangent * Double(t)) }
            return s / 7
        }
        // Smoothed derivative.
        let kernel = (-half...half).map { Double($0) * exp(-Double($0 * $0) / (2 * sigma * sigma)) }
        let norm = zip(-half...half, kernel).map { Double($0) * $1 }.reduce(0, +)
        let slope = (0...(2 * m)).map { i -> Double in
            var s = 0.0
            for k in -half...half { s += profile[i + half + k] * kernel[k + half] }
            return s / norm / step // levels per pixel
        }
        // The strongest change wins, with an advantage for the closest; then, the maximum of that same edge.
        var best = 0.0, at = -1
        for i in slope.indices {
            let d = Double(i - m) * step / reach, score = abs(slope[i]) * exp(-d * d * 1.4)
            if score > best { best = score; at = i }
        }
        while at > 0, at < 2 * m {
            let next = abs(slope[at + 1]) > abs(slope[at]) ? at + 1 : abs(slope[at - 1]) > abs(slope[at]) ? at - 1 : at
            if next == at { break }
            at = next
        }
        guard at > 0, at < 2 * m, abs(slope[at]) > 2.2 else { return nil }
        // It has to be a step and not noise: it stands out over the rest of the profile.
        let others = slope.enumerated().filter { abs($0.offset - at) > Int(4 / step) }.map { abs($0.element) }.sorted()
        if let typical = others.isEmpty ? nil : others[others.count * 3 / 4], abs(slope[at]) < 2 * typical { return nil }
        let a = abs(slope[at - 1]), b = abs(slope[at]), c = abs(slope[at + 1]), den = a - 2 * b + c
        let sub = den < 0 ? max(-1, min(1, 0.5 * (a - c) / den)) : 0
        return (Double(at - m) + sub) * step
    }
}
