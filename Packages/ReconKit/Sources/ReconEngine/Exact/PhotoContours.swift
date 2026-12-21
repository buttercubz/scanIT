import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import ScanCore
import simd

/// El contorno de la pieza en una foto, con precisión de fracción de píxel. La máscara dice por dónde va; el sitio exacto
/// se busca en la foto a resolución completa, donde cambia el brillo entre la pieza y el fondo. Las máscaras se quedan a
/// una fracción de milímetro del borde real, y con eso no se puede ajustar nada a décimas.
public struct PhotoContour: Sendable {
    public struct Point: Sendable {
        /// Píxeles de la foto entera (vertical).
        public var pixel: SIMD2<Double>
        /// Hacia fuera de la pieza, en la imagen.
        public var normal: SIMD2<Double>
        /// 1 si se encontró el borde en la foto; menos si solo hay máscara.
        public var weight: Double
    }

    public var index: Int
    public var points: [Point]
    /// Cuánto se movió el borde respecto a la máscara (mediana, píxeles; + = la máscara se quedaba corta).
    public var maskShift: Double
    /// Parte de los puntos con borde claro en la foto.
    public var sharpFraction: Double

    nonisolated(unsafe) private static var cache: [String: PhotoContour] = [:]
    private static let lock = NSLock()

    /// Contornos de todas las fotos activas con máscara de la pieza. Leer las fotos enteras tarda unos segundos: se
    /// recuerdan mientras no cambien las máscaras.
    public static func load(folder: SessionFolder, manifest: SessionManifest, indices: Set<Int>, pointsPerPhoto: Int = 220) -> [PhotoContour] {
        let shots = manifest.activeShots.filter { indices.contains($0.index) && $0.hasPartMask }
        let ci = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])
        let results = UnsafeMutableBufferPointer<PhotoContour?>.allocate(capacity: shots.count)
        _ = results.initialize(from: repeatElement(nil, count: shots.count))
        defer { results.deinitialize(); results.deallocate() }
        nonisolated(unsafe) let out = results
        // De 6 en 6: cada foto entera ocupa unos 60 MB mientras se lee.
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
        // Donde la foto corta la pieza no hay borde de la pieza.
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
                // Hacia dentro: donde pesa más la máscara alrededor.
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
        // Repartidos por igual a lo largo del contorno: uno por casilla.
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

/// Foto entera en gris, vertical.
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

    /// Dónde está el borde respecto a `p` a lo largo de `n` (píxeles; + hacia fuera). `nil` si no hay un cambio claro.
    func edge(at p: SIMD2<Double>, normal n: SIMD2<Double>) -> Double? {
        let reach = max(8.0, Double(max(width, height)) / 340), step = 0.5, sigma = 1.6 / step, half = Int(3 * sigma)
        // El perfil se pasa de largo lo que necesita el suavizado: se busca en todo el alcance.
        let m = Int(reach / step), wide = m + half, tangent = SIMD2(-n.y, n.x)
        // Perfil promediado a lo largo del borde (quita ruido sin emborronarlo a través).
        let profile = (-wide...wide).map { k -> Double in
            var s = 0.0
            for t in -3...3 { s += at(p + n * (Double(k) * step) + tangent * Double(t)) }
            return s / 7
        }
        // Derivada suavizada.
        let kernel = (-half...half).map { Double($0) * exp(-Double($0 * $0) / (2 * sigma * sigma)) }
        let norm = zip(-half...half, kernel).map { Double($0) * $1 }.reduce(0, +)
        let slope = (0...(2 * m)).map { i -> Double in
            var s = 0.0
            for k in -half...half { s += profile[i + half + k] * kernel[k + half] }
            return s / norm / step // niveles por píxel
        }
        // Gana el cambio más fuerte, con ventaja para el más cercano; luego, el máximo de ese mismo borde.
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
        // Que sea un escalón y no ruido: destaca sobre el resto del perfil.
        let others = slope.enumerated().filter { abs($0.offset - at) > Int(4 / step) }.map { abs($0.element) }.sorted()
        if let typical = others.isEmpty ? nil : others[others.count * 3 / 4], abs(slope[at]) < 2 * typical { return nil }
        let a = abs(slope[at - 1]), b = abs(slope[at]), c = abs(slope[at + 1]), den = a - 2 * b + c
        let sub = den < 0 ? max(-1, min(1, 0.5 * (a - c) / den)) : 0
        return (Double(at - m) + sub) * step
    }
}
