import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import ImageIO
import Metal
import MetalKit
import MetalPerformanceShaders

/// MPS quality control graph, shared by iOS (live scoring) and macOS (batch pruning):
///
/// `MPSImageLanczosScale` → `MPSImageLaplacian` → `MPSImageStatisticsMeanAndVariance`
/// plus `MPSImageHistogram` on the downscaled image to detect burned-out or black areas.
///
/// Scores are only comparable between photos analyzed at the same `analysisLongSide`.
public final class SharpnessScorer: @unchecked Sendable {
    /// Bump it if the algorithm changes: it invalidates the cached `meta/NNNN.json`.
    /// v2: the Laplacian no longer counts the image border as a step (see `init`).
    public static let version = 2

    public let device: any MTLDevice
    public let analysisLongSide: Int

    private let queue: any MTLCommandQueue
    private let lanczos: MPSImageLanczosScale
    private let laplacian: MPSImageLaplacian
    private let statistics: MPSImageStatisticsMeanAndVariance
    private let histogram: MPSImageHistogram
    private let histogramBins = 256
    private let textureLoader: MTKTextureLoader
    private let ciContext: CIContext
    private var textureCache: CVMetalTextureCache?
    private let lock = NSLock()

    /// - Parameter analysisLongSide: long side of the analysis buffer. 1024 for live scoring
    ///   on the iPhone; 2048 for the batch on the Mac (at 48 MP a blur of a few pixels is still visible).
    public init(analysisLongSide: Int = 2048, device: (any MTLDevice)? = MTLCreateSystemDefaultDevice()) throws {
        guard let device, let queue = device.makeCommandQueue() else { throw ScanCoreError.metalUnavailable }
        self.device = device
        self.queue = queue
        self.analysisLongSide = analysisLongSide
        self.lanczos = MPSImageLanczosScale(device: device)
        self.laplacian = MPSImageLaplacian(device: device)
        // By default MPS takes zeros outside the image: every edge pixel "sees" a step proportional to its brightness, and
        // that response drowned out the real sharpness (a uniform light background scored like a sharp photo).
        self.laplacian.edgeMode = .clamp
        self.statistics = MPSImageStatisticsMeanAndVariance(device: device)
        var info = MPSImageHistogramInfo(
            numberOfHistogramEntries: histogramBins,
            histogramForAlpha: false,
            minPixelValue: vector_float4(0, 0, 0, 0),
            maxPixelValue: vector_float4(1, 1, 1, 1)
        )
        self.histogram = MPSImageHistogram(device: device, histogramInfo: &info)
        self.textureLoader = MTKTextureLoader(device: device)
        self.ciContext = CIContext(mtlDevice: device, options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &textureCache)
    }

    // MARK: - Inputs

    /// Decodes a photo from disk (HEIC/DNG/JPEG) and scores it on the GPU.
    ///
    /// It does not use ImageIO thumbnails: their resampling smooths the image and erases the sharpness signal (in tests,
    /// −33% Laplacian variance at the same size). Instead it decodes subsampled (1/2, 1/4, 1/8: fast and sharp in
    /// HEIF/JPEG) without going below `analysisLongSide`, and the last step is Lanczos on the GPU.
    public func score(imageAt url: URL) throws -> FrameQuality {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            throw ScanCoreError.imageDecodingFailed(url.lastPathComponent)
        }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let longSide = max(props?[kCGImagePropertyPixelWidth] as? Int ?? 0, props?[kCGImagePropertyPixelHeight] as? Int ?? 0)
        var factor = 1
        while factor < 8, longSide / (factor * 2) >= analysisLongSide { factor *= 2 }
        let options: [CFString: Any] = [
            kCGImageSourceSubsampleFactor: factor,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary) else {
            throw ScanCoreError.imageDecodingFailed(url.lastPathComponent)
        }
        return try score(cgImage: image)
    }

    public func score(cgImage: CGImage) throws -> FrameQuality {
        // The texture loader leaves autoreleased objects behind: without this pool a batch of photos grows ~25 MB per
        // photo.
        try autoreleasepool {
            let texture = try textureLoader.newTexture(cgImage: try Self.rgbImage(cgImage), options: [
                .SRGB: false,
                .textureUsage: NSNumber(value: MTLTextureUsage.shaderRead.rawValue),
                .textureStorageMode: NSNumber(value: MTLStorageMode.private.rawValue),
            ])
            return try score(texture: texture)
        }
    }

    /// A non-RGB image (grayscale, indexed, CMYK) gives a single-channel texture and MPS aborts the process when rescaling
    /// it: it is redrawn as 8-bit RGB.
    static func rgbImage(_ image: CGImage) throws -> CGImage {
        if image.colorSpace?.model == .rgb { return image }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw ScanCoreError.imageDecodingFailed("could not convert to RGB")
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let converted = context.makeImage() else { throw ScanCoreError.imageDecodingFailed("could not convert to RGB") }
        return converted
    }

    /// For live scoring on iOS: `AVCapturePhoto.previewPixelBuffer` (BGRA) with no copy.
    public func score(pixelBuffer: CVPixelBuffer) throws -> FrameQuality {
        if CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA,
           let cache = textureCache {
            var cvTexture: CVMetalTexture?
            let w = CVPixelBufferGetWidth(pixelBuffer), h = CVPixelBufferGetHeight(pixelBuffer)
            CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pixelBuffer, nil, .bgra8Unorm, w, h, 0, &cvTexture)
            if let cvTexture, let texture = CVMetalTextureGetTexture(cvTexture) {
                return try score(texture: texture)
            }
        }
        // Other formats (420f, developed RAW…): Core Image converts it to an RGBA texture on the GPU.
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        let texture = try makeTexture(width: Int(image.extent.width), height: Int(image.extent.height),
                                      format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storage: .private)
        guard let cb = queue.makeCommandBuffer() else { throw ScanCoreError.metalUnavailable }
        ciContext.render(image, to: texture, commandBuffer: cb, bounds: image.extent, colorSpace: CGColorSpaceCreateDeviceRGB())
        cb.commit()
        cb.waitUntilCompleted()
        return try score(texture: texture)
    }

    // MARK: - MPS graph

    public func analysisSize(forWidth width: Int, height: Int) -> PixelSize {
        let longSide = max(width, height)
        guard longSide > analysisLongSide else { return PixelSize(width: width, height: height) }
        let s = Double(analysisLongSide) / Double(longSide)
        return PixelSize(width: max(8, Int((Double(width) * s).rounded())), height: max(8, Int((Double(height) * s).rounded())))
    }

    public func score(texture source: any MTLTexture) throws -> FrameQuality {
        lock.lock()
        defer { lock.unlock() }

        let size = analysisSize(forWidth: source.width, height: source.height)
        let scaled = try makeTexture(width: size.width, height: size.height, format: .rgba16Float,
                                     usage: [.shaderRead, .shaderWrite], storage: .private)
        let edges = try makeTexture(width: size.width, height: size.height, format: .rgba16Float,
                                    usage: [.shaderRead, .shaderWrite], storage: .private)
        let edgeStats = try makeTexture(width: 2, height: 1, format: .rgba32Float, usage: [.shaderWrite], storage: .shared)
        let imageStats = try makeTexture(width: 2, height: 1, format: .rgba32Float, usage: [.shaderWrite], storage: .shared)
        let histogramLength = histogram.histogramSize(forSourceFormat: scaled.pixelFormat)
        guard let histogramBuffer = device.makeBuffer(length: histogramLength, options: .storageModeShared),
              let cb = queue.makeCommandBuffer() else { throw ScanCoreError.metalUnavailable }
        memset(histogramBuffer.contents(), 0, histogramLength)

        // 1. Lanczos downscale on the GPU (also converts to 16-bit float).
        lanczos.encode(commandBuffer: cb, sourceTexture: source, destinationTexture: scaled)
        // 2. High-frequency response: the edge deviation measures focus and motion.
        laplacian.encode(commandBuffer: cb, sourceTexture: scaled, destinationTexture: edges)
        // 3. Mean and variance of the Laplacian and of the image.
        statistics.encode(commandBuffer: cb, sourceTexture: edges, destinationTexture: edgeStats)
        statistics.encode(commandBuffer: cb, sourceTexture: scaled, destinationTexture: imageStats)
        // 4. Per-channel histogram to measure burned-out or black pixels.
        histogram.encode(to: cb, sourceTexture: scaled, histogram: histogramBuffer, histogramOffset: 0)
        cb.commit()
        cb.waitUntilCompleted()
        if let error = cb.error { throw error }

        let edge = readStats(edgeStats)
        let img = readStats(imageStats)
        let (high, low) = clippingFractions(histogramBuffer, pixelCount: size.width * size.height)

        let laplacianVariance = Double(edge.variance.x + edge.variance.y + edge.variance.z) / 3
        let lumaMean = 0.2126 * Double(img.mean.x) + 0.7152 * Double(img.mean.y) + 0.0722 * Double(img.mean.z)
        // Approximation: it ignores the covariance between channels; good enough to detect flat photos.
        let lumaVariance = 0.2126 * 0.2126 * Double(img.variance.x)
            + 0.7152 * 0.7152 * Double(img.variance.y)
            + 0.0722 * 0.0722 * Double(img.variance.z)

        return FrameQuality(
            laplacianVariance: laplacianVariance,
            lumaMean: lumaMean,
            lumaVariance: lumaVariance,
            clippedHighFraction: high,
            clippedLowFraction: low,
            analysisSize: size
        )
    }

    // MARK: - Helpers

    private func makeTexture(width: Int, height: Int, format: MTLPixelFormat,
                             usage: MTLTextureUsage, storage: MTLStorageMode) throws -> any MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        d.usage = usage
        d.storageMode = storage
        guard let t = device.makeTexture(descriptor: d) else { throw ScanCoreError.metalUnavailable }
        return t
    }

    private func readStats(_ texture: any MTLTexture) -> (mean: SIMD4<Float>, variance: SIMD4<Float>) {
        var pixels = [SIMD4<Float>](repeating: .zero, count: 2)
        pixels.withUnsafeMutableBytes { raw in
            texture.getBytes(raw.baseAddress!, bytesPerRow: 2 * MemoryLayout<SIMD4<Float>>.stride,
                             from: MTLRegionMake2D(0, 0, 2, 1), mipmapLevel: 0)
        }
        return (pixels[0], pixels[1])
    }

    /// The MPSImageHistogram buffer is planar: `histogramBins` UInt32 counters per channel (R, G, B).
    /// Burned out ≈ per-channel maximum of the fraction in the upper bins (≥ 0.98);
    /// black ≈ per-channel minimum of the fraction in the lower bins (≤ 0.02).
    private func clippingFractions(_ buffer: any MTLBuffer, pixelCount: Int) -> (high: Double, low: Double) {
        let counts = buffer.contents().bindMemory(to: UInt32.self, capacity: histogramBins * 3)
        let edgeBins = max(1, Int(Double(histogramBins) * 0.02))
        var high = 0.0
        var low = 1.0
        for channel in 0..<3 {
            let base = channel * histogramBins
            var top = 0, bottom = 0
            for i in 0..<edgeBins {
                top += Int(counts[base + histogramBins - 1 - i])
                bottom += Int(counts[base + i])
            }
            high = max(high, Double(top) / Double(pixelCount))
            low = min(low, Double(bottom) / Double(pixelCount))
        }
        return (high, low)
    }
}
