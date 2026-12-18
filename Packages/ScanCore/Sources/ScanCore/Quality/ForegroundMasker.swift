import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import Vision

/// Máscara de primer plano con Vision (`GenerateForegroundInstanceMaskRequest`, Neural Engine).
/// Se guarda aparte (`masks/NNNN_mask.tif`) y nunca se aplica sobre la foto original:
/// un recorte agresivo en bordes finos puede romper la alineación, así que el Mac decide si usarla.
public enum ForegroundMasker {
    /// Lado largo al que se decodifica la foto para generar la máscara (el Mac la reescala al tamaño de la muestra).
    public static let maskLongSide = 2048

    /// Genera la máscara de una foto del disco, girada a vertical. Devuelve `nil` si Vision no ve primer plano.
    public static func mask(forImageAt url: URL) async throws -> CVPixelBuffer? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: maskLongSide,
              ] as CFDictionary)
        else { throw ScanCoreError.imageDecodingFailed(url.lastPathComponent) }
        return try await mask(for: image)
    }

    /// `image` debe estar ya en orientación vertical: la máscara queda en el mismo marco que el Mac usa para las fotos.
    public static func mask(for image: CGImage) async throws -> CVPixelBuffer? {
        let request = GenerateForegroundInstanceMaskRequest()
        guard let observation = try await request.perform(on: image, orientation: nil),
              !observation.allInstances.isEmpty else { return nil }
        let handler = ImageRequestHandler(image)
        return try observation.generateScaledMask(for: observation.allInstances, scaledToImageFrom: handler)
    }

    /// Escribe la máscara como TIFF 8 bits. Vision la entrega en float (0…1); se convierte a OneComponent8.
    public static func writeMask(_ mask: CVPixelBuffer, to url: URL) throws {
        if CVPixelBufferGetPixelFormatType(mask) == kCVPixelFormatType_OneComponent8 {
            try AuxiliaryImageIO.writeMaskTIFF(mask, to: url)
            return
        }
        let w = CVPixelBufferGetWidth(mask), h = CVPixelBufferGetHeight(mask)
        var out: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_OneComponent8, nil, &out)
        guard let out else { throw ScanCoreError.imageDecodingFailed("máscara") }
        CVPixelBufferLockBaseAddress(mask, .readOnly)
        CVPixelBufferLockBaseAddress(out, [])
        defer {
            CVPixelBufferUnlockBaseAddress(mask, .readOnly)
            CVPixelBufferUnlockBaseAddress(out, [])
        }
        let src = CVPixelBufferGetBaseAddress(mask)!, dst = CVPixelBufferGetBaseAddress(out)!
        let srcRow = CVPixelBufferGetBytesPerRow(mask), dstRow = CVPixelBufferGetBytesPerRow(out)
        let format = CVPixelBufferGetPixelFormatType(mask)
        for y in 0..<h {
            let d = dst.advanced(by: y * dstRow).assumingMemoryBound(to: UInt8.self)
            for x in 0..<w {
                let v: Float
                switch format {
                case kCVPixelFormatType_OneComponent32Float:
                    v = src.advanced(by: y * srcRow).assumingMemoryBound(to: Float.self)[x]
                case kCVPixelFormatType_OneComponent16Half:
                    v = Float(src.advanced(by: y * srcRow).assumingMemoryBound(to: Float16.self)[x])
                default:
                    v = Float(src.advanced(by: y * srcRow).assumingMemoryBound(to: UInt8.self)[x]) / 255
                }
                d[x] = UInt8(max(0, min(255, (v * 255).rounded())))
            }
        }
        try AuxiliaryImageIO.writeMaskTIFF(out, to: url)
    }
}
