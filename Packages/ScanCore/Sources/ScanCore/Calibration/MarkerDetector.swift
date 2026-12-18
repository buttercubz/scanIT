import CoreGraphics
import Foundation
import ImageIO
import Vision

/// Un marcador de la hoja visto en una foto (píxeles, origen arriba a la izquierda, imagen vertical).
public struct MarkerSighting: Codable, Sendable, Equatable {
    public var id: Int
    /// Proyección exacta del centro del QR: cruce de las diagonales del cuadrilátero detectado
    /// (la perspectiva conserva intersecciones; el promedio de las esquinas no).
    public var center: [Double]
    public var corners: [[Double]]

    public var centerPoint: SIMD2<Double> { SIMD2(center[0], center[1]) }
}

/// Marcadores detectados en una toma (caché en `exports/markers.json`).
public struct MarkerFrame: Codable, Sendable, Equatable {
    public var index: Int
    public var sha256: String
    /// Tamaño de la imagen vertical sobre la que se detectó.
    public var width: Int
    public var height: Int
    public var sightings: [MarkerSighting]
    /// Focal equivalente a 35 mm del EXIF, si existe (punto de partida para estimar la focal).
    public var focal35mm: Double?
}

public struct MarkerCache: Codable, Sendable {
    public var detectorVersion: Int
    public var frames: [MarkerFrame]

    public init(detectorVersion: Int, frames: [MarkerFrame]) {
        self.detectorVersion = detectorVersion
        self.frames = frames
    }
}

public enum MarkerDetector {
    public static let version = 1
    /// Lado largo al que se decodifica para detectar: de 48 MP a 4032 px el QR de 22 mm sigue ocupando >100 px.
    public static let detectionLongSide = 4032

    public static func detect(in image: CGImage) async throws -> [MarkerSighting] {
        var request = DetectBarcodesRequest()
        request.symbologies = [.qr]
        let observations = try await request.perform(on: image, orientation: nil)
        let size = CGSize(width: image.width, height: image.height)
        var seen = Set<Int>()
        var result: [MarkerSighting] = []
        for o in observations {
            guard let payload = o.payloadString, let id = CalibrationSheet.markerID(fromPayload: payload),
                  !seen.contains(id) else { continue }
            let corners = [o.topLeft, o.topRight, o.bottomRight, o.bottomLeft].map {
                let p = $0.toImageCoordinates(size, origin: .upperLeft)
                return SIMD2(Double(p.x), Double(p.y))
            }
            guard let center = diagonalIntersection(corners) else { continue }
            seen.insert(id)
            result.append(MarkerSighting(id: id, center: [center.x, center.y], corners: corners.map { [$0.x, $0.y] }))
        }
        return result.sorted { $0.id < $1.id }
    }

    /// Decodifica la foto girada a vertical (como las ve RealityKit) y detecta los marcadores.
    public static func detect(imageAt url: URL, index: Int, sha256: String) async throws -> MarkerFrame {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw ScanCoreError.imageDecodingFailed(url.lastPathComponent)
        }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let longSide = max(props?[kCGImagePropertyPixelWidth] as? Int ?? 0, props?[kCGImagePropertyPixelHeight] as? Int ?? 0)
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            // Nunca ampliar: ImageIO amplía si se le pide más que el original.
            kCGImageSourceThumbnailMaxPixelSize: longSide > 0 ? min(detectionLongSide, longSide) : detectionLongSide,
        ] as CFDictionary) else { throw ScanCoreError.imageDecodingFailed(url.lastPathComponent) }
        let exif = props?[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let f35 = (exif?[kCGImagePropertyExifFocalLenIn35mmFilm] as? NSNumber)?.doubleValue
        return MarkerFrame(index: index, sha256: sha256, width: image.width, height: image.height,
                           sightings: try await detect(in: image), focal35mm: f35)
    }

    /// Cruce de las diagonales 0–2 y 1–3 de un cuadrilátero.
    static func diagonalIntersection(_ q: [SIMD2<Double>]) -> SIMD2<Double>? {
        guard q.count == 4 else { return nil }
        let d1 = q[2] - q[0], d2 = q[3] - q[1]
        let denom = d1.x * d2.y - d1.y * d2.x
        guard abs(denom) > 1e-9 else { return nil }
        let w = q[1] - q[0]
        let s = (w.x * d2.y - w.y * d2.x) / denom
        return q[0] + s * d1
    }
}
