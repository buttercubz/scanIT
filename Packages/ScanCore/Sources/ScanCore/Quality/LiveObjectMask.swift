import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import Vision

/// Silueta de la pieza, a baja resolución y en vertical: en vivo se dibuja como contorno sobre la cámara y sirve para
/// localizar la pieza en 3D (qué puntos de ARKit caen dentro); a tamaño de foto es la máscara que va al Mac.
public struct LiveObjectMask: Sendable, Equatable {
    public let width: Int
    public let height: Int
    /// 0 = fondo, 255 = pieza; fila a fila desde arriba.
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

    /// Punto normalizado (0…1, origen arriba a la izquierda).
    public func contains(normalized p: CGPoint) -> Bool {
        contains(x: Int(p.x * CGFloat(width)), y: Int(p.y * CGFloat(height)))
    }

    public var area: Double {
        Double(values.lazy.filter { $0 > 127 }.count) / Double(max(1, width * height))
    }

    /// Caja de la silueta en coordenadas normalizadas (origen arriba a la izquierda).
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

    /// Centro de masa normalizado.
    public var centroid: CGPoint? {
        var sx = 0.0, sy = 0.0, n = 0.0
        for y in 0..<height {
            for x in 0..<width where values[y * width + x] > 127 {
                sx += Double(x) + 0.5; sy += Double(y) + 0.5; n += 1
            }
        }
        return n > 0 ? CGPoint(x: sx / n / Double(width), y: sy / n / Double(height)) : nil
    }

    /// Imagen para superponer: relleno translúcido y borde marcado del color dado (RGBA 0…1).
    public func overlayImage(red: Double, green: Double, blue: Double, fillAlpha: Double = 0.18, edgeAlpha: Double = 0.95) -> CGImage? {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        func inside(_ x: Int, _ y: Int) -> Bool { contains(x: x, y: y) }
        for y in 0..<height {
            for x in 0..<width where inside(x, y) {
                // Borde: algún vecino (a 1 px) fuera. Así el contorno tiene ~2 px de grosor tras escalar.
                let edge = !inside(x - 1, y) || !inside(x + 1, y) || !inside(x, y - 1) || !inside(x, y + 1)
                let a = edge ? edgeAlpha : fillAlpha
                let i = (y * width + x) * 4
                // Alfa premultiplicado.
                pixels[i] = UInt8(red * a * 255); pixels[i + 1] = UInt8(green * a * 255); pixels[i + 2] = UInt8(blue * a * 255)
                pixels[i + 3] = UInt8(a * 255)
            }
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    // MARK: - Con Vision (la silueta la calcula `PartSegmenter`)

    /// Reduce una máscara de Vision (float 0…1 u 8 bits) a ≤ `maxSide` px.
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
