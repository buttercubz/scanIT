import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import Vision

/// Silhouette of the part, at low resolution and in portrait: live, it is drawn as an outline over the camera and serves to
/// locate the part in 3D (which ARKit points fall inside); at photo size it is the mask that goes to the Mac.
public struct LiveObjectMask: Sendable, Equatable {
    public let width: Int
    public let height: Int
    /// 0 = background, 255 = part; row by row from the top.
    public let values: [UInt8]

    public init(width: Int, height: Int, values: [UInt8]) {
        precondition(values.count == width * height)
        self.width = width
        self.height = height
        self.values = values
    }

    public func contains(x: Int, y: Int) -> Bool {
        x >= 0 && y >= 0 && x < width && y < height && values[y * width + x] > 127
    }

    /// Normalized point (0…1, origin at top left).
    public func contains(normalized p: CGPoint) -> Bool {
        contains(x: Int(p.x * CGFloat(width)), y: Int(p.y * CGFloat(height)))
    }

    public var area: Double {
        Double(values.lazy.filter { $0 > 127 }.count) / Double(max(1, width * height))
    }

    /// Bounding box of the silhouette in normalized coordinates (origin at top left).
    public var boundingBox: CGRect? {
        var minX = width, minY = height, maxX = -1, maxY = -1
        for y in 0..<height {
            for x in 0..<width where values[y * width + x] > 127 {
                minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard maxX >= 0 else { return nil }
        return CGRect(x: Double(minX) / Double(width), y: Double(minY) / Double(height),
                      width: Double(maxX - minX + 1) / Double(width), height: Double(maxY - minY + 1) / Double(height))
    }

    /// Normalized center of mass.
    public var centroid: CGPoint? {
        var sx = 0.0, sy = 0.0, n = 0.0
        for y in 0..<height {
            for x in 0..<width where values[y * width + x] > 127 {
                sx += Double(x) + 0.5; sy += Double(y) + 0.5; n += 1
            }
        }
        return n > 0 ? CGPoint(x: sx / n / Double(width), y: sy / n / Double(height)) : nil
    }

    /// Image to overlay: translucent fill and marked border of the given color (RGBA 0…1).
    public func overlayImage(red: Double, green: Double, blue: Double, fillAlpha: Double = 0.18, edgeAlpha: Double = 0.95) -> CGImage? {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        func inside(_ x: Int, _ y: Int) -> Bool { contains(x: x, y: y) }
        for y in 0..<height {
            for x in 0..<width where inside(x, y) {
                // Border: some neighbor (1 px away) outside. That way the outline is ~2 px thick after scaling.
                let edge = !inside(x - 1, y) || !inside(x + 1, y) || !inside(x, y - 1) || !inside(x, y + 1)
                let a = edge ? edgeAlpha : fillAlpha
                let i = (y * width + x) * 4
                // Premultiplied alpha.
                pixels[i] = UInt8(red * a * 255); pixels[i + 1] = UInt8(green * a * 255); pixels[i + 2] = UInt8(blue * a * 255)
                pixels[i + 3] = UInt8(a * 255)
            }
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    // MARK: - With Vision (the silhouette is computed by `PartSegmenter`)

    /// Reduces a Vision mask (float 0…1 or 8-bit) to ≤ `maxSide` px.
    public init?(buffer: CVPixelBuffer, maxSide: Int) {
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        guard w > 0, h > 0 else { return nil }
        let scale = min(1, Double(maxSide) / Double(max(w, h)))
        let ow = max(1, Int(Double(w) * scale)), oh = max(1, Int(Double(h) * scale))
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let row = CVPixelBufferGetBytesPerRow(buffer), format = CVPixelBufferGetPixelFormatType(buffer)
        var out = [UInt8](repeating: 0, count: ow * oh)
        for y in 0..<oh {
            let sy = min(h - 1, Int((Double(y) + 0.5) / scale))
            let line = base.advanced(by: sy * row)
            for x in 0..<ow {
                let sx = min(w - 1, Int((Double(x) + 0.5) / scale))
                let v: Float = format == kCVPixelFormatType_OneComponent32Float
                    ? line.assumingMemoryBound(to: Float.self)[sx]
                    : Float(line.assumingMemoryBound(to: UInt8.self)[sx]) / 255
                out[y * ow + x] = v > 0.5 ? 255 : 0
            }
        }
        self.init(width: ow, height: oh, values: out)
    }
}
