import CoreImage
import CoreVideo
import Foundation
import Testing
@testable import ScanCore

@Suite("Control de calidad MPS")
struct QualityTests {
    @Test func sharpImageScoresHigherThanBlurred() throws {
        let scorer = try SharpnessScorer(analysisLongSide: 512)
        let sharp = TestSupport.checkerboard(size: 1024, cell: 8)
        let soft = TestSupport.blurred(sharp, factor: 6)
        let a = try scorer.score(cgImage: sharp)
        let b = try scorer.score(cgImage: soft)
        #expect(a.analysisSize == PixelSize(width: 512, height: 512))
        #expect(a.laplacianVariance > 5 * b.laplacianVariance)
        #expect(abs(a.lumaMean - 0.5) < 0.05)
    }

    @Test func detectsBurnedAndBlackFrames() throws {
        let scorer = try SharpnessScorer(analysisLongSide: 256)
        let white = try scorer.score(cgImage: TestSupport.solid(size: 256, red: 1, green: 1, blue: 1))
        #expect(white.clippedHighFraction > 0.99)
        #expect(white.clippedLowFraction < 0.01)
        let black = try scorer.score(cgImage: TestSupport.solid(size: 256, red: 0, green: 0, blue: 0))
        #expect(black.clippedLowFraction > 0.99)
        #expect(black.clippedHighFraction < 0.01)
        // Rojo puro: canal R quemado, G y B a cero. Confirma que el histograma de MPS es planar por canal.
        let red = try scorer.score(cgImage: TestSupport.solid(size: 256, red: 1, green: 0, blue: 0))
        #expect(red.clippedHighFraction > 0.99)
        #expect(red.clippedLowFraction < 0.01)
    }

    @Test func scoresFromDiskAndFromPixelBuffer() throws {
        let dir = try TestSupport.temporaryDirectory()
        let url = dir.appending(path: "frame.png")
        let image = TestSupport.checkerboard(size: 600, cell: 10)
        let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, image, nil)
        #expect(CGImageDestinationFinalize(dest))
        let scorer = try SharpnessScorer(analysisLongSide: 300)
        let fromDisk = try scorer.score(imageAt: url)
        #expect(fromDisk.analysisSize == PixelSize(width: 300, height: 300))

        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, 600, 600, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &pb)
        CIContext().render(CIImage(cgImage: image), to: pb!)
        let fromBuffer = try scorer.score(pixelBuffer: pb!)
        #expect(abs(fromBuffer.laplacianVariance - fromDisk.laplacianVariance) / fromDisk.laplacianVariance < 0.2)
    }

    @Test func maskTIFFRoundTripAndResize() throws {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, 8, 8, kCVPixelFormatType_OneComponent8, nil, &pb)
        let buffer = try #require(pb)
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<8 { for x in 0..<8 { base[y * row + x] = x < 4 ? 255 : 0 } }
        CVPixelBufferUnlockBaseAddress(buffer, [])

        let url = try TestSupport.temporaryDirectory().appending(path: "0001_mask.tif")
        try AuxiliaryImageIO.writeMaskTIFF(buffer, to: url)
        let resized = try AuxiliaryImageIO.readMaskPixelBuffer(from: url, size: .init(width: 16, height: 16), context: CIContext())
        #expect(CVPixelBufferGetWidth(resized) == 16)
        CVPixelBufferLockBaseAddress(resized, .readOnly)
        let r = CVPixelBufferGetBaseAddress(resized)!.assumingMemoryBound(to: UInt8.self)
        let rr = CVPixelBufferGetBytesPerRow(resized)
        #expect(r[5 * rr + 2] > 200)
        #expect(r[5 * rr + 13] < 50)
        CVPixelBufferUnlockBaseAddress(resized, .readOnly)
    }

    @Test func visionForegroundMaskSeparatesObjectFromBackground() async throws {
        // Objeto texturizado en el centro sobre fondo gris liso, como una pieza sobre una mesa neutra.
        let size = 768
        let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(gray: 0.5, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
        ctx.addEllipse(in: CGRect(x: 234, y: 234, width: 300, height: 300))
        ctx.clip()
        ctx.draw(TestSupport.checkerboard(size: 300, cell: 20), in: CGRect(x: 234, y: 234, width: 300, height: 300))
        let image = ctx.makeImage()!
        guard let mask = try await ForegroundMasker.mask(for: image) else {
            Issue.record("Vision no detectó primer plano")
            return
        }
        let url = try TestSupport.temporaryDirectory().appending(path: "0001_mask.tif")
        try ForegroundMasker.writeMask(mask, to: url)
        let buffer = try AuxiliaryImageIO.readMaskPixelBuffer(from: url, size: .init(width: size, height: size), context: CIContext())
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let p = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRow(buffer)
        #expect(p[384 * row + 384] > 128)  // centro: pieza
        #expect(p[20 * row + 20] < 128)    // esquina: fondo
    }
}
