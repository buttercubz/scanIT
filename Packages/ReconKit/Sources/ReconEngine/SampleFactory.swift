import CoreImage
import CoreMotion
import CoreVideo
import Foundation
import ImageIO
import Metal
import MetalPerformanceShaders
import RealityKit
import ScanCore

/// Convierte cada `ShotRecord` en un `PhotogrammetrySample`:
/// foto girada a vertical (HEIC/DNG) → BGRA, reducción opcional con MPS Lanczos,
/// y gravedad, máscara de Vision y profundidad LiDAR si están disponibles y activadas.
public final class SampleFactory: @unchecked Sendable {
    public struct Options: Sendable, Equatable {
        public var maxLongSide: Int?
        public var useMasks: Bool
        public var useGravity: Bool
        public var useDepth: Bool
        /// Tomas cuya profundidad se pasa a RealityKit (las métricas); `nil` = todas las que la traigan.
        public var depthShots: Set<Int>?
        /// Cómo vienen los valores de las tomas TrueDepth (`DepthEncodingCheck`): RealityKit los recibe siempre en metros.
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
    /// Aviso cuando la máscara o la profundidad de una foto no se pueden leer (la foto se usa igualmente).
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
        // Edad 0 y vaciado tras cada foto: si no, la caché retiene los búferes de 195 MB (foto entera) y 110 MB
        // (reducida) de las últimas fotos, alrededor de 1 GB fijo durante toda la reconstrucción en un Mac de 24 GB.
        CVMetalTextureCacheCreate(kCFAllocatorDefault, [kCVMetalTextureCacheMaximumTextureAgeKey: 0] as CFDictionary,
                                  device, nil, &textureCache)
    }

    /// Margen que se añade a cada máscara (fracción del lado largo, ~20 px en una foto de 12 MP): que se cuele un poco
    /// de hoja alrededor no importa; que la máscara se coma un cable o un canto, sí (RealityKit no reconstruye lo que
    /// queda fuera).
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
        // La de las fotos que faltaban no vale: la pieza pudo estar tumbada, y su «abajo» no es el del resto.
        if options.useGravity, shot.requested != true, let g = shot.cameraGravity {
            sample.gravity = CMAcceleration(x: g.x, y: g.y, z: g.z)
        }
        // Una máscara o un mapa de profundidad ilegibles no descartan la foto: se usa sin ellos.
        if options.useMasks, let mask = shot.maskFile {
            do {
                sample.objectMask = try AuxiliaryImageIO.readMaskPixelBuffer(from: try folder.resolve(mask), size: target, context: ciContext,
                                                                             dilate: Self.maskDilation)
            } catch {
                onAuxiliaryFailure?(shot.index, "máscara ilegible (\(error.localizedDescription))")
            }
        }
        if options.useDepth, options.depthShots?.contains(shot.index) ?? true, let depth = shot.depthFile {
            do {
                sample.depthDataMap = try AuxiliaryImageIO.readDepthPixelBuffer(
                    from: try folder.resolve(depth), encoding: DepthEncodingCheck.encoding(of: shot, trueDepth: options.trueDepthEncoding))
            } catch {
                onAuxiliaryFailure?(shot.index, "profundidad ilegible (\(error.localizedDescription))")
            }
        }
        return sample
    }

    public func targetSize(for size: PixelSize) -> PixelSize {
        guard let maxSide = options.maxLongSide, max(size.width, size.height) > maxSide else { return size }
        let s = Double(maxSide) / Double(max(size.width, size.height))
        return PixelSize(width: Int((Double(size.width) * s).rounded()), height: Int((Double(size.height) * s).rounded()))
    }

    // MARK: - Decodificación

    /// Imagen con la orientación EXIF aplicada. Los DNG se revelan sin enfoque artificial
    /// (el sharpening crea bordes falsos que confunden el emparejamiento de rasgos).
    ///
    /// Si la foto se va a reducir a la mitad o menos (`maxLongSide`), se decodifica ya submuestreada (1/2, 1/4, 1/8):
    /// una foto de 48 MP reducida a 1600 px se lee varias veces más rápido que decodificándola entera para luego
    /// encogerla. Nunca se baja de `maxLongSide`; el último ajuste sigue siendo Lanczos en GPU.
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
        guard let pb else { throw ScanCoreError.imageDecodingFailed("no se pudo reservar \(size.width)×\(size.height)") }
        return pb
    }

    private func render(_ image: CIImage, size: PixelSize, target: PixelSize) throws -> CVPixelBuffer {
        let colorSpace = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let origin = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        let full = try makeBuffer(size)
        ciContext.render(origin, to: full, bounds: CGRect(x: 0, y: 0, width: size.width, height: size.height), colorSpace: colorSpace)
        guard target != size else { return full }

        // Reducción controlada en GPU: ambos búferes se envuelven como texturas Metal sin copia.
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

    /// EXIF/TIFF originales (distancia focal, modelo de cámara) con la orientación ya aplicada y el tamaño final.
    /// Sin estos metadatos RealityKit no conoce la focal y la alineación empeora.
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

/// Secuencia diferida: cada foto se decodifica cuando RealityKit la pide, así 200 fotos de 48 MP
/// no viven en memoria a la vez. Las fotos que no se pueden decodificar se saltan y se informan.
public struct LazySampleSequence: Sequence {
    public let factory: SampleFactory
    public let shots: [ShotRecord]
    public let onError: @Sendable (Int, any Error) -> Void
    /// Se llama por cada foto entregada a RealityKit (para saber cuántas se pudieron leer de verdad).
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
