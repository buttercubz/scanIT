import CoreImage
import CoreMotion
import CoreVideo
import Foundation
import ImageIO
import Metal
import MetalPerformanceShaders
import RealityKit
import ScanCore

/// Converts each `ShotRecord` into a `PhotogrammetrySample`: photo rotated upright (HEIC/DNG) → BGRA, optional downscaling
/// with MPS Lanczos, and gravity, Vision mask and LiDAR depth if available and enabled.
public final class SampleFactory: @unchecked Sendable {
    public struct Options: Sendable, Equatable {
        public var maxLongSide: Int?
        public var useMasks: Bool
        public var useGravity: Bool
        public var useDepth: Bool
        /// Shots whose depth is passed to RealityKit (the metric ones); `nil` = all that have it.
        public var depthShots: Set<Int>?
        /// How the values of TrueDepth shots come (`DepthEncodingCheck`): RealityKit always receives them in meters.
        public var trueDepthEncoding: DepthEncoding = .meters

        public init(maxLongSide: Int? = nil, useMasks: Bool = false, useGravity: Bool = true, useDepth: Bool = true) {
            self.maxLongSide = maxLongSide
            self.useMasks = useMasks
            self.useGravity = useGravity
            self.useDepth = useDepth
        }

        public init(settings: ReconSettings) {
            self.init(maxLongSide: settings.maxInputLongSide, useMasks: settings.useCaptureMasks,
                      useGravity: settings.useGravity, useDepth: settings.useLiDARDepth)
        }
    }

    public let folder: SessionFolder
    public let options: Options
    private let device: any MTLDevice
    private let queue: any MTLCommandQueue
    private let ciContext: CIContext
    private let lanczos: MPSImageLanczosScale
    private var textureCache: CVMetalTextureCache?
    private let lock = NSLock()
    /// Warning when a photo's mask or depth cannot be read (the photo is used anyway).
    public var onAuxiliaryFailure: (@Sendable (_ index: Int, _ reason: String) -> Void)?

    public init(folder: SessionFolder, options: Options) throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw ScanCoreError.metalUnavailable
        }
        self.folder = folder
        self.options = options
        self.device = device
        self.queue = queue
        self.ciContext = CIContext(mtlDevice: device, options: [.cacheIntermediates: false])
        self.lanczos = MPSImageLanczosScale(device: device)
        // Age 0 and a flush after each photo: otherwise, the cache retains the 195 MB (full photo) and 110 MB (downscaled)
        // buffers of the last photos, about 1 GB held throughout the whole reconstruction on a 24 GB Mac.
        CVMetalTextureCacheCreate(kCFAllocatorDefault, [kCVMetalTextureCacheMaximumTextureAgeKey: 0] as CFDictionary,
                                  device, nil, &textureCache)
    }

    /// Margin added to each mask (fraction of the long side, ~20 px in a 12 MP photo): a bit of sheet slipping in around it
    /// does not matter; the mask eating a cable or an edge does (RealityKit does not reconstruct what is left outside).
    public static let maskDilation = 0.005

    public func makeSample(for shot: ShotRecord) throws -> PhotogrammetrySample {
        lock.lock()
        defer {
            if let textureCache { CVMetalTextureCacheFlush(textureCache, 0) }
            lock.unlock()
        }
        let url = try folder.resolve(shot.frameFile)
        let image = try loadOrientedImage(url, maxLongSide: options.maxLongSide)
        let fullSize = PixelSize(width: Int(image.extent.width), height: Int(image.extent.height))
        let target = targetSize(for: fullSize)
        let buffer = try render(image, size: fullSize, target: target)

        var sample = PhotogrammetrySample(id: shot.index, image: buffer)
        sample.metadata = metadata(for: url, size: target)
        // That of the photos that were missing does not count: the part may have been lying down, and its "down" is not
        // that of the rest.
        if options.useGravity, shot.requested != true, let g = shot.cameraGravity {
            sample.gravity = CMAcceleration(x: g.x, y: g.y, z: g.z)
        }
        // An unreadable mask or depth map does not discard the photo: it is used without them.
        if options.useMasks, let mask = shot.maskFile {
            do {
                sample.objectMask = try AuxiliaryImageIO.readMaskPixelBuffer(from: try folder.resolve(mask), size: target, context: ciContext,
                                                                             dilate: Self.maskDilation)
            } catch {
                onAuxiliaryFailure?(shot.index, "unreadable mask (\(error.localizedDescription))")
            }
        }
        if options.useDepth, options.depthShots?.contains(shot.index) ?? true, let depth = shot.depthFile {
            do {
                sample.depthDataMap = try AuxiliaryImageIO.readDepthPixelBuffer(
                    from: try folder.resolve(depth), encoding: DepthEncodingCheck.encoding(of: shot, trueDepth: options.trueDepthEncoding))
            } catch {
                onAuxiliaryFailure?(shot.index, "unreadable depth (\(error.localizedDescription))")
            }
        }
        return sample
    }

    public func targetSize(for size: PixelSize) -> PixelSize {
        guard let maxSide = options.maxLongSide, max(size.width, size.height) > maxSide else { return size }
        let s = Double(maxSide) / Double(max(size.width, size.height))
        return PixelSize(width: Int((Double(size.width) * s).rounded()), height: Int((Double(size.height) * s).rounded()))
    }

    // MARK: - Decoding

    /// Image with EXIF orientation applied. DNGs are developed without artificial sharpening (sharpening creates false
    /// edges that confuse feature matching).
    ///
    /// If the photo is going to be reduced to half or less (`maxLongSide`), it is decoded already subsampled (1/2, 1/4,
    /// 1/8): a 48 MP photo reduced to 1600 px is read several times faster than by decoding it whole and then shrinking it.
    /// It never goes below `maxLongSide`; the final adjustment is still Lanczos on the GPU.
    func loadOrientedImage(_ url: URL, maxLongSide: Int? = nil) throws -> CIImage {
        if url.pathExtension.lowercased() == "dng", let raw = CIRAWFilter(imageURL: url) {
            raw.sharpnessAmount = 0
            raw.extendedDynamicRangeAmount = 0
            if let out = raw.outputImage { return out }
        }
        if let maxLongSide, maxLongSide > 0,
           let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
           let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            let longSide = max(props[kCGImagePropertyPixelWidth] as? Int ?? 0, props[kCGImagePropertyPixelHeight] as? Int ?? 0)
            var factor = 1
            while factor < 8, longSide / (factor * 2) >= maxLongSide { factor *= 2 }
            if factor > 1, let cg = CGImageSourceCreateImageAtIndex(source, 0, [
                kCGImageSourceSubsampleFactor: factor, kCGImageSourceShouldCacheImmediately: true,
            ] as CFDictionary) {
                let orientation = (props[kCGImagePropertyOrientation] as? UInt32).flatMap(CGImagePropertyOrientation.init(rawValue:)) ?? .up
                return CIImage(cgImage: cg).oriented(orientation)
            }
        }
        guard let image = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else {
            throw ScanCoreError.imageDecodingFailed(url.lastPathComponent)
        }
        return image
    }

    private func makeBuffer(_ size: PixelSize) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        CVPixelBufferCreate(kCFAllocatorDefault, size.width, size.height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb)
        guard let pb else { throw ScanCoreError.imageDecodingFailed("could not allocate \(size.width)×\(size.height)") }
        return pb
    }

    private func render(_ image: CIImage, size: PixelSize, target: PixelSize) throws -> CVPixelBuffer {
        let colorSpace = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let origin = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        let full = try makeBuffer(size)
        ciContext.render(origin, to: full, bounds: CGRect(x: 0, y: 0, width: size.width, height: size.height), colorSpace: colorSpace)
        guard target != size else { return full }

        // Controlled GPU downscaling: both buffers are wrapped as Metal textures without copying.
        let small = try makeBuffer(target)
        guard let src = texture(for: full), let dst = texture(for: small), let cb = queue.makeCommandBuffer() else {
            throw ScanCoreError.metalUnavailable
        }
        lanczos.encode(commandBuffer: cb, sourceTexture: src, destinationTexture: dst)
        cb.commit()
        cb.waitUntilCompleted()
        if let error = cb.error { throw error }
        return small
    }

    private func texture(for buffer: CVPixelBuffer) -> (any MTLTexture)? {
        guard let cache = textureCache else { return nil }
        var cv: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, buffer, nil, .bgra8Unorm,
                                                  CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer), 0, &cv)
        return cv.flatMap(CVMetalTextureGetTexture)
    }

    /// Original EXIF/TIFF (focal length, camera model) with the orientation already applied and the final size. Without
    /// this metadata RealityKit does not know the focal length and alignment gets worse.
    private func metadata(for url: URL, size: PixelSize) -> [String: Any] {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              var props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] else { return [:] }
        props[kCGImagePropertyOrientation as String] = 1
        props[kCGImagePropertyPixelWidth as String] = size.width
        props[kCGImagePropertyPixelHeight as String] = size.height
        if var tiff = props[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
            tiff[kCGImagePropertyTIFFOrientation as String] = 1
            props[kCGImagePropertyTIFFDictionary as String] = tiff
        }
        if var exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any] {
            exif[kCGImagePropertyExifPixelXDimension as String] = size.width
            exif[kCGImagePropertyExifPixelYDimension as String] = size.height
            props[kCGImagePropertyExifDictionary as String] = exif
        }
        return props
    }
}

/// Lazy sequence: each photo is decoded when RealityKit asks for it, so 200 photos of 48 MP do not live in memory at once.
/// Photos that cannot be decoded are skipped and reported.
public struct LazySampleSequence: Sequence {
    public let factory: SampleFactory
    public let shots: [ShotRecord]
    public let onError: @Sendable (Int, any Error) -> Void
    /// Called for each photo delivered to RealityKit (to know how many could actually be read).
    public let onLoaded: (@Sendable (Int) -> Void)?

    public init(factory: SampleFactory, shots: [ShotRecord], onLoaded: (@Sendable (Int) -> Void)? = nil,
                onError: @escaping @Sendable (Int, any Error) -> Void) {
        self.factory = factory
        self.shots = shots
        self.onLoaded = onLoaded
        self.onError = onError
    }

    public struct Iterator: IteratorProtocol {
        let factory: SampleFactory
        let shots: [ShotRecord]
        let onLoaded: (@Sendable (Int) -> Void)?
        let onError: @Sendable (Int, any Error) -> Void
        var position = 0

        public mutating func next() -> PhotogrammetrySample? {
            while position < shots.count {
                let shot = shots[position]
                position += 1
                do {
                    let sample = try autoreleasepool { try factory.makeSample(for: shot) }
                    onLoaded?(shot.index)
                    return sample
                } catch {
                    onError(shot.index, error)
                }
            }
            return nil
        }
    }

    public func makeIterator() -> Iterator { Iterator(factory: factory, shots: shots, onLoaded: onLoaded, onError: onError) }
}
