import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import simd
import Vision

/// Silhouette of the part, not of everything that stands out in the photo.
///
/// Vision's foreground segmenter takes as an "object" whatever separates from the background. With the part on the
/// calibration sheet (or on a mat, a plate…), sheet and part come out as a single instance and the silhouette is the
/// sheet's. By cropping the image around the part, the sheet runs off the crop on the sides, becomes background and Vision
/// returns only the part (cable included). This is where the crops are chosen, whatever behaves like a support is discarded
/// (it touches almost all the crop's edges or contains the sheet's codes) and the silhouette is returned in the frame of
/// the whole image.
public enum PartSegmenter {
    public struct Hint: Sendable, Equatable {
        /// Where the part is expected (normalized 0…1, origin at top left).
        public var region: CGRect?
        /// A point on the part (where it is tapped, or the center of the screen).
        public var focus: CGPoint?
        /// Points that are certainly background: the centers of the sheet's codes. A silhouette containing two or more is
        /// the sheet.
        public var background: [CGPoint]

        public init(region: CGRect? = nil, focus: CGPoint? = nil, background: [CGPoint] = []) {
            self.region = region
            self.focus = focus
            self.background = background
        }
    }

    public enum Method: String, Codable, Sendable {
        /// Tight bounding box of the mesh (on the Mac, after reconstructing).
        case box
        /// Crop around where the part was expected.
        case region
        /// Crop around the focus point (in the whole image the sheet came out).
        case focus
        /// Whole image (no sheet, or no clues about where the part is).
        case whole
    }

    public struct Result: Sendable {
        /// Silhouette in the frame of the whole image.
        public var mask: LiveObjectMask
        public var method: Method
        /// Crop it came out with (normalized).
        public var crop: CGRect
    }

    // MARK: - With Vision

    /// Segments `image` (already upright). The silhouette comes out at `outputMaxSide` px on the long side (or at the
    /// image's size). `nil` if no crop yields something that looks like the part.
    public static func segment(_ image: CGImage, hint: Hint, outputMaxSide: Int? = nil) async throws -> Result? {
        let scale = outputMaxSide.map { min(1, Double($0) / Double(max(image.width, image.height))) } ?? 1
        let outW = max(1, Int((Double(image.width) * scale).rounded())), outH = max(1, Int((Double(image.height) * scale).rounded()))
        var tried: [CGRect] = []
        for candidate in candidates(for: hint) {
            guard !tried.contains(where: { nearlyEqual($0, candidate.crop) }) else { continue }
            tried.append(candidate.crop)
            guard var attempt = try await run(image, crop: candidate.crop, hint: hint) else { continue }
            var used = candidate
            // The part runs off the crop on a side that is not the edge of the photo (a cable, a part longer than
            // estimated): try once with a larger crop around what was found. If the sheet comes out there, the first one
            // stands.
            if candidate.method != .whole, !attempt.cutSides.isEmpty {
                let found = attempt.bounds.union(hint.region ?? attempt.bounds)
                let bigger = expand(found, factor: 1.5, minSide: 0.2)
                if !nearlyEqual(bigger, candidate.crop), let grown = try await run(image, crop: bigger, hint: hint),
                   grown.bounds.width * grown.bounds.height >= attempt.bounds.width * attempt.bounds.height {
                    attempt = grown
                    used = Candidate(crop: bigger, method: candidate.method)
                }
            }
            let mask = try paste(attempt.buffer, crop: used.crop, width: outW, height: outH)
            return Result(mask: mask, method: used.method, crop: used.crop)
        }
        return nil
    }

    /// Camera frame (`orientation` rotates it upright, `.right` on an iPhone held in portrait) to `workingMaxSide`.
    public static func segment(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation, hint: Hint,
                               workingMaxSide: CGFloat = 1280, outputMaxSide: Int = 192, context: CIContext) async throws -> Result? {
        let upright = CIImage(cvPixelBuffer: buffer).oriented(orientation)
        let s = min(1, workingMaxSide / max(upright.extent.width, upright.extent.height))
        let scaled = upright.transformed(by: CGAffineTransform(scaleX: s, y: s))
        guard let image = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return try await segment(image, hint: hint, outputMaxSide: outputMaxSide)
    }

    struct Attempt {
        var buffer: CVPixelBuffer
        /// Box of the selection in the whole image (normalized).
        var bounds: CGRect
        /// Crop sides that cut through the part and are not edges of the photo.
        var cutSides: Set<Side>
    }

    private static func run(_ image: CGImage, crop: CGRect, hint: Hint) async throws -> Attempt? {
        let px = CGRect(x: crop.minX * Double(image.width), y: crop.minY * Double(image.height),
                        width: crop.width * Double(image.width), height: crop.height * Double(image.height)).integral
        guard px.width >= 32, px.height >= 32, let cropped = image.cropping(to: px) else { return nil }
        let request = GenerateForegroundInstanceMaskRequest()
        guard let observation = try await request.perform(on: cropped, orientation: nil), !observation.allInstances.isEmpty else { return nil }
        let instances = Array(observation.allInstances)
        let local = hint.local(to: crop)
        var stats: [InstanceStats] = []
        for i in instances {
            guard let m = LiveObjectMask(buffer: try observation.generateMask(for: IndexSet(integer: i)), maxSide: 96) else { continue }
            stats.append(InstanceStats(mask: m, instance: i, hint: local))
        }
        let isWhole = nearlyEqual(crop, CGRect(x: 0, y: 0, width: 1, height: 1))
        guard let chosen = select(stats, cropped: !isWhole, hint: local) else { return nil }
        let set = IndexSet(chosen.map { stats[$0].instance })
        let buffer = try observation.generateScaledMask(for: set, scaledToImageFrom: ImageRequestHandler(cropped))
        let box = chosen.map { stats[$0].bounds }.reduce(CGRect.null) { $0.union($1) }
        let bounds = CGRect(x: crop.minX + box.minX * crop.width, y: crop.minY + box.minY * crop.height,
                            width: box.width * crop.width, height: box.height * crop.height)
        var cut = Set<Side>()
        for s in Side.allCases where chosen.contains(where: { stats[$0].touched.contains(s) }) && !s.isImageBorder(of: crop) {
            cut.insert(s)
        }
        return Attempt(buffer: buffer, bounds: bounds, cutSides: cut)
    }

    // MARK: - Decisions (without Vision, with tests)

    struct Candidate: Equatable {
        var crop: CGRect
        var method: Method
    }

    /// Crops to try, in order: around the expected region (loose and tight), the whole image and, if the focus point is
    /// known, two squares around it (in case the whole image was the sheet).
    static func candidates(for hint: Hint) -> [Candidate] {
        var out: [Candidate] = []
        if let r = hint.region?.standardized, r.width > 0, r.height > 0 {
            out.append(Candidate(crop: expand(r, factor: 1.6, minSide: 0.22), method: .region))
            out.append(Candidate(crop: expand(r, factor: 1.25, minSide: 0.14), method: .region))
        }
        out.append(Candidate(crop: CGRect(x: 0, y: 0, width: 1, height: 1), method: .whole))
        if let f = hint.focus {
            for side in [0.6, 0.42] {
                out.append(Candidate(crop: expand(CGRect(x: f.x, y: f.y, width: 0, height: 0), factor: 1, minSide: side), method: .focus))
            }
        }
        return out
    }

    enum Side: CaseIterable, Hashable {
        case top, bottom, left, right

        /// That side of the crop coincides with the edge of the photo (the part cannot be followed any further).
        func isImageBorder(of crop: CGRect) -> Bool {
            switch self {
            case .top: crop.minY <= 0.001
            case .bottom: crop.maxY >= 0.999
            case .left: crop.minX <= 0.001
            case .right: crop.maxX >= 0.999
            }
        }
    }

    /// What is known about a Vision instance, in crop coordinates (0…1).
    struct InstanceStats {
        var instance: Int
        var area: Double
        var bounds: CGRect
        var centroid: CGPoint
        /// Crop sides it touches (even by a single pixel).
        var touched: Set<Side>
        var backgroundHits: Int
        /// Fraction of the instance inside the expected region (1 if there is no region).
        var insideRegion: Double
        var containsFocus: Bool

        init(mask m: LiveObjectMask, instance: Int, hint: Hint) {
            self.instance = instance
            area = m.area
            bounds = m.boundingBox ?? .null
            centroid = m.centroid ?? CGPoint(x: 0.5, y: 0.5)
            // Fraction of each edge it occupies: any contact says the part continues outside the crop (a thin cable too);
            // more than 12% of three or four sides is what a support (sheet, table) does.
            func edge(_ count: Int, _ inside: (Int) -> Bool) -> Double {
                Double((0..<count).filter(inside).count) / Double(max(1, count))
            }
            let edges: [(Side, Double)] = [
                (.top, edge(m.width) { m.contains(x: $0, y: 0) }),
                (.bottom, edge(m.width) { m.contains(x: $0, y: m.height - 1) }),
                (.left, edge(m.height) { m.contains(x: 0, y: $0) }),
                (.right, edge(m.height) { m.contains(x: m.width - 1, y: $0) }),
            ]
            touched = Set(edges.filter { $0.1 > 0 }.map(\.0))
            wideTouched = Set(edges.filter { $0.1 > 0.12 }.map(\.0))
            backgroundHits = hint.background.filter { m.contains(normalized: $0) }.count
            if let r = hint.region {
                var inside = 0, total = 0
                for y in 0..<m.height {
                    for x in 0..<m.width where m.contains(x: x, y: y) {
                        total += 1
                        if r.contains(CGPoint(x: (Double(x) + 0.5) / Double(m.width), y: (Double(y) + 0.5) / Double(m.height))) { inside += 1 }
                    }
                }
                insideRegion = total > 0 ? Double(inside) / Double(total) : 0
            } else {
                insideRegion = 1
            }
            containsFocus = hint.focus.map { m.contains(normalized: $0) } ?? false
        }

        /// Sides occupied by more than 12%: a support (sheet, table) runs off like that on three or four sides.
        var wideTouched: Set<Side>

        init(instance: Int, area: Double, bounds: CGRect, centroid: CGPoint, touched: Set<Side>, wideTouched: Set<Side>,
             backgroundHits: Int, insideRegion: Double, containsFocus: Bool) {
            self.instance = instance
            self.area = area
            self.bounds = bounds
            self.centroid = centroid
            self.touched = touched
            self.wideTouched = wideTouched
            self.backgroundHits = backgroundHits
            self.insideRegion = insideRegion
            self.containsFocus = containsFocus
        }

        /// Sheet, table or mat: it contains codes from the sheet or, within a crop, runs off on three or more sides or
        /// nearly fills it.
        func isSupport(cropped: Bool) -> Bool {
            backgroundHits >= 2 || (cropped && (wideTouched.count >= 3 || area > 0.8))
        }
    }

    /// Indices into `stats` that make up the part, or `nil` if nothing looks like it. With a region: whatever falls mostly
    /// inside it; with a focus point: the instance under the point (or the nearest one) and those touching it; with no
    /// clues, everything that is not a support.
    static func select(_ stats: [InstanceStats], cropped: Bool, hint: Hint) -> [Int]? {
        let candidates = stats.indices.filter { !stats[$0].isSupport(cropped: cropped) && stats[$0].area > 0.0005 }
        guard !candidates.isEmpty else { return nil }
        var chosen: [Int]
        if hint.region != nil {
            chosen = candidates.filter { stats[$0].insideRegion >= 0.25 }
        } else if let focus = hint.focus {
            let primary = candidates.first { stats[$0].containsFocus }
                ?? candidates.min { hypot(stats[$0].centroid.x - focus.x, stats[$0].centroid.y - focus.y)
                    < hypot(stats[$1].centroid.x - focus.x, stats[$1].centroid.y - focus.y) }!
            let near = stats[primary].bounds.insetBy(dx: -0.05, dy: -0.05)
            chosen = candidates.filter { $0 == primary || stats[$0].bounds.intersects(near) }
        } else {
            chosen = candidates
        }
        return chosen.isEmpty ? nil : chosen
    }

    // MARK: - Geometry

    /// The box of a previous silhouette is still a valid clue if the focus point falls inside it (with a margin): if the
    /// camera points elsewhere, search again.
    public static func contains(_ box: CGRect, focus: CGPoint) -> Bool {
        expand(box, factor: 1.6, minSide: 0.12).contains(focus)
    }

    /// Enlarges `r` around its center (and at least up to `minSide` per side), without leaving the image: if it touches an
    /// edge, it shifts inward instead of shrinking.
    static func expand(_ r: CGRect, factor: Double, minSide: Double) -> CGRect {
        let w = min(1, max(r.width * factor, minSide)), h = min(1, max(r.height * factor, minSide))
        var x = r.midX - w / 2, y = r.midY - h / 2
        x = min(max(0, x), 1 - w)
        y = min(max(0, y), 1 - h)
        return CGRect(x: x, y: y, width: w, height: h)
    }

    static func nearlyEqual(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 0.01 && abs(a.minY - b.minY) < 0.01 && abs(a.width - b.width) < 0.01 && abs(a.height - b.height) < 0.01
    }

    /// Pastes the crop's mask (any Vision format) onto a canvas the size of the whole image.
    static func paste(_ buffer: CVPixelBuffer, crop: CGRect, width: Int, height: Int) throws -> LiveObjectMask {
        var out = [UInt8](repeating: 0, count: width * height)
        let bw = CVPixelBufferGetWidth(buffer), bh = CVPixelBufferGetHeight(buffer)
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer), bw > 0, bh > 0 else { throw ScanCoreError.imageDecodingFailed("mask") }
        let row = CVPixelBufferGetBytesPerRow(buffer), format = CVPixelBufferGetPixelFormatType(buffer)
        let x0 = max(0, Int((crop.minX * Double(width)).rounded(.down))), x1 = min(width, Int((crop.maxX * Double(width)).rounded(.up)))
        let y0 = max(0, Int((crop.minY * Double(height)).rounded(.down))), y1 = min(height, Int((crop.maxY * Double(height)).rounded(.up)))
        for y in y0..<y1 {
            let v = ((Double(y) + 0.5) / Double(height) - crop.minY) / crop.height
            guard v >= 0, v < 1 else { continue }
            let line = base.advanced(by: min(bh - 1, Int(v * Double(bh))) * row)
            for x in x0..<x1 {
                let u = ((Double(x) + 0.5) / Double(width) - crop.minX) / crop.width
                guard u >= 0, u < 1 else { continue }
                let sx = min(bw - 1, Int(u * Double(bw)))
                let value: Float
                switch format {
                case kCVPixelFormatType_OneComponent32Float: value = line.assumingMemoryBound(to: Float.self)[sx]
                case kCVPixelFormatType_OneComponent16Half: value = Float(line.assumingMemoryBound(to: Float16.self)[sx])
                default: value = Float(line.assumingMemoryBound(to: UInt8.self)[sx]) / 255
                }
                if value > 0.5 { out[y * width + x] = 255 }
            }
        }
        return LiveObjectMask(width: width, height: height, values: out)
    }
}

extension PartSegmenter.Hint {
    /// The clues in crop coordinates (whatever falls outside is discarded).
    func local(to crop: CGRect) -> PartSegmenter.Hint {
        func map(_ p: CGPoint) -> CGPoint { CGPoint(x: (p.x - crop.minX) / crop.width, y: (p.y - crop.minY) / crop.height) }
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        let r = region.map { CGRect(x: ($0.minX - crop.minX) / crop.width, y: ($0.minY - crop.minY) / crop.height,
                                    width: $0.width / crop.width, height: $0.height / crop.height) }
        return PartSegmenter.Hint(region: r, focus: focus.map(map).flatMap { unit.contains($0) ? $0 : nil },
                                  background: background.map(map).filter { unit.contains($0) })
    }
}

// MARK: - Where the part falls in a guided photo

/// Camera of a shot with an ARKit pose: projects points from its pass's world into the photo, already rotated upright.
public struct ShotCamera: Sendable {
    /// Camera → world (ARKit axes in the sensor's native orientation).
    public var cameraToWorld: simd_double4x4
    /// Intrinsics of the upright photo, at `size`.
    public var intrinsics: CameraIntrinsics
    public var size: PixelSize

    public init(cameraToWorld: simd_double4x4, intrinsics: CameraIntrinsics, size: PixelSize) {
        self.cameraToWorld = cameraToWorld
        self.intrinsics = intrinsics.scaled(to: size)
        self.size = size
    }

    public init?(shot: ShotRecord) {
        guard let t = shot.arkit?.transform, t.count == 16, let k = shot.intrinsics else { return nil }
        let m = simd_double4x4(columns: (SIMD4(t[0], t[1], t[2], t[3]), SIMD4(t[4], t[5], t[6], t[7]),
                                         SIMD4(t[8], t[9], t[10], t[11]), SIMD4(t[12], t[13], t[14], t[15])))
        self.init(cameraToWorld: m, intrinsics: k, size: shot.imageSize ?? k.referenceSize)
    }

    /// Pixel of the point in the photo, or `nil` if it falls behind the camera. ARKit gives the pose in the sensor's
    /// orientation (landscape); if the photo is portrait, it was rotated 90° to the right: u = cx + fx·y/z, v = cy +
    /// fy·x/z.
    public func project(_ p: SIMD3<Double>) -> SIMD2<Double>? {
        let c = cameraToWorld.inverse * SIMD4(p, 1)
        guard c.z < -1e-6 else { return nil }
        let z = -c.z, k = intrinsics
        if size.height > size.width { return SIMD2(k.cx + k.fx * c.y / z, k.cy + k.fy * c.x / z) }
        return SIMD2(k.cx + k.fx * c.x / z, k.cy - k.fy * c.y / z)
    }

    /// Direction (world) of the ray through a point of the photo (0…1, origin at top left).
    public func direction(normalized p: CGPoint) -> SIMD3<Double> {
        let k = intrinsics, a = (Double(p.x) * Double(size.width) - k.cx) / k.fx, b = (Double(p.y) * Double(size.height) - k.cy) / k.fy
        let r = cameraToWorld * (size.height > size.width ? SIMD4(b, a, -1, 0) : SIMD4(a, -b, -1, 0))
        return simd_normalize(SIMD3(r.x, r.y, r.z))
    }

    /// Box (normalized, origin at top left) that a vertical cylinder occupies in the photo: the part as the iPhone
    /// estimated it. `nil` if it falls almost entirely outside the frame or behind.
    public func region(center: SIMD3<Double>, radius: Double, bottom: Double, top: Double) -> CGRect? {
        var pts: [SIMD2<Double>] = []
        var behind = 0
        for y in [bottom, (bottom + top) / 2, top] {
            for k in 0..<16 {
                let a = Double(k) / 16 * 2 * .pi
                if let p = project(SIMD3(center.x + radius * cos(a), y, center.z + radius * sin(a))) { pts.append(p) } else { behind += 1 }
            }
        }
        guard behind < 8, let minX = pts.map(\.x).min(), let maxX = pts.map(\.x).max(),
              let minY = pts.map(\.y).min(), let maxY = pts.map(\.y).max() else { return nil }
        let w = Double(size.width), h = Double(size.height)
        let box = CGRect(x: minX / w, y: minY / h, width: (maxX - minX) / w, height: (maxY - minY) / h)
        let visible = box.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !visible.isNull, visible.width * visible.height >= 0.3 * box.width * box.height else { return nil }
        return visible
    }

    /// Region of the part from a guided pass in this photo.
    public func region(for pass: GuidedCaptureInfo.Pass) -> CGRect? {
        let c = pass.center.simd
        var bottom = c.y - pass.height / 2
        if let table = pass.tableHeight { bottom = min(bottom, table) }
        return region(center: c, radius: pass.radius, bottom: bottom, top: c.y + pass.height / 2)
    }
}
