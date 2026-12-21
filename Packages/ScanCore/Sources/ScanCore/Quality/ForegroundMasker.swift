import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import Vision

/// Foreground mask with Vision (`GenerateForegroundInstanceMaskRequest`, Neural Engine). `partMask` isolates the part even
/// if it is on the calibration sheet (see `PartSegmenter`). It is saved separately (`masks/NNNN_mask.tif`) and is never
/// applied to the original photo: an aggressive crop on thin edges can break alignment, so the Mac decides whether to use
/// it.
public enum ForegroundMasker {
    /// Long side at which the photo is decoded to generate the mask (the Mac rescales it to the sample's size).
    public static let maskLongSide = 2048

    /// A photo from disk, rotated to portrait, at `maskLongSide`.
    public static func decode(_ url: URL) throws -> CGImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: maskLongSide,
              ] as CFDictionary)
        else { throw ScanCoreError.imageDecodingFailed(url.lastPathComponent) }
        return image
    }

    /// Mask of the part (not of the sheet): Vision on a crop around `hint.region` (where guided capture estimated it). With
    /// `findSheet`, the sheet codes read in the photo mark the background and, if it is not known where the part is, the
    /// center of the box. `image`, from `decode`.
    public static func partMask(for image: CGImage, hint: PartSegmenter.Hint, findSheet: Bool) async throws -> LiveObjectMask? {
        var hint = hint
        if findSheet, let sightings = try? await MarkerDetector.detect(in: image), !sightings.isEmpty {
            let w = Double(image.width), h = Double(image.height)
            hint.background = sightings.map { CGPoint(x: $0.center[0] / w, y: $0.center[1] / h) }
            if hint.region == nil, hint.focus == nil, hint.background.count >= 2 {
                let n = Double(hint.background.count)
                hint.focus = CGPoint(x: hint.background.map(\.x).reduce(0, +) / n, y: hint.background.map(\.y).reduce(0, +) / n)
            }
        }
        return try await PartSegmenter.segment(image, hint: hint)?.mask
    }

    /// `image` must already be in portrait orientation: the mask is in the same frame the Mac uses for the photos.
    public static func mask(for image: CGImage) async throws -> CVPixelBuffer? {
        let request = GenerateForegroundInstanceMaskRequest()
        guard let observation = try await request.perform(on: image, orientation: nil),
              !observation.allInstances.isEmpty else { return nil }
        let handler = ImageRequestHandler(image)
        return try observation.generateScaledMask(for: observation.allInstances, scaledToImageFrom: handler)
    }

    /// Writes the mask as an 8-bit TIFF. Vision delivers it in float (0…1); it is converted to OneComponent8.
    public static func writeMask(_ mask: CVPixelBuffer, to url: URL) throws {
        if CVPixelBufferGetPixelFormatType(mask) == kCVPixelFormatType_OneComponent8 {
            try AuxiliaryImageIO.writeMaskTIFF(mask, to: url)
            return
        }
        let w = CVPixelBufferGetWidth(mask), h = CVPixelBufferGetHeight(mask)
        var out: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_OneComponent8, nil, &out)
        guard let out else { throw ScanCoreError.imageDecodingFailed("mask") }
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
