import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import ImageIO
import Metal
import MetalKit
import MetalPerformanceShaders

/// Grafo MPS de control de calidad, compartido por iOS (puntuación en vivo) y macOS (poda por lote):
///
/// `MPSImageLanczosScale` → `MPSImageLaplacian` → `MPSImageStatisticsMeanAndVariance`
/// más `MPSImageHistogram` sobre la imagen reducida para detectar zonas quemadas o negras.
///
/// Las puntuaciones solo son comparables entre fotos analizadas al mismo `analysisLongSide`.
public final class SharpnessScorer: @unchecked Sendable {
    /// Súbelo si cambia el algoritmo: invalida los `meta/NNNN.json` en caché.
    /// v2: el laplaciano ya no cuenta el borde de la imagen como un escalón (ver `init`).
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

    /// - Parameter analysisLongSide: lado largo del búfer de análisis. 1024 para la puntuación en vivo
    ///   en el iPhone; 2048 para el lote en el Mac (con 48 MP un desenfoque de pocos píxeles sigue siendo visible).
    public init(analysisLongSide: Int = 2048, device: (any MTLDevice)? = MTLCreateSystemDefaultDevice()) throws {
        guard let device, let queue = device.makeCommandQueue() else { throw ScanCoreError.metalUnavailable }
        self.device = device
        self.queue = queue
        self.analysisLongSide = analysisLongSide
        self.lanczos = MPSImageLanczosScale(device: device)
        self.laplacian = MPSImageLaplacian(device: device)
        // Por defecto MPS toma ceros fuera de la imagen: cada píxel del borde "ve" un escalón proporcional a su brillo
        // y esa respuesta tapaba la nitidez real (un fondo claro uniforme puntuaba como una foto nítida).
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

    // MARK: - Entradas

    /// Decodifica una foto del disco (HEIC/DNG/JPEG) y la puntúa en GPU.
    ///
    /// No usa las miniaturas de ImageIO: su remuestreo suaviza la imagen y borra la señal de nitidez
    /// (en pruebas, −33 % de varianza laplaciana a igual tamaño). En su lugar decodifica submuestreado
    /// (1/2, 1/4, 1/8: rápido y nítido en HEIF/JPEG) sin bajar de `analysisLongSide`, y el último paso es Lanczos en GPU.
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
        // El cargador de texturas deja objetos autoliberados: sin este pool un lote de fotos crece ~25 MB por foto.
        try autoreleasepool {
            let texture = try textureLoader.newTexture(cgImage: try Self.rgbImage(cgImage), options: [
                .SRGB: false,
                .textureUsage: NSNumber(value: MTLTextureUsage.shaderRead.rawValue),
                .textureStorageMode: NSNumber(value: MTLStorageMode.private.rawValue),
            ])
            return try score(texture: texture)
        }
    }

    /// Una imagen que no es RGB (escala de grises, indexada, CMYK) da una textura de un canal y MPS aborta el proceso
    /// al reescalarla: se redibuja en RGB de 8 bits.
    static func rgbImage(_ image: CGImage) throws -> CGImage {
        if image.colorSpace?.model == .rgb { return image }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw ScanCoreError.imageDecodingFailed("no se pudo convertir a RGB")
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let converted = context.makeImage() else { throw ScanCoreError.imageDecodingFailed("no se pudo convertir a RGB") }
        return converted
    }

    /// Para la puntuación en vivo en iOS: `AVCapturePhoto.previewPixelBuffer` (BGRA) sin copia.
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
        // Otros formatos (420f, RAW revelado…): Core Image lo convierte a una textura RGBA en GPU.
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        let texture = try makeTexture(width: Int(image.extent.width), height: Int(image.extent.height),
                                      format: .rgba16Float, usage: [.shaderRead, .shaderWrite], storage: .private)
        guard let cb = queue.makeCommandBuffer() else { throw ScanCoreError.metalUnavailable }
        ciContext.render(image, to: texture, commandBuffer: cb, bounds: image.extent, colorSpace: CGColorSpaceCreateDeviceRGB())
        cb.commit()
        cb.waitUntilCompleted()
        return try score(texture: texture)
    }

    // MARK: - Grafo MPS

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

        // 1. Reducción Lanczos en GPU (también convierte a float de 16 bits).
        lanczos.encode(commandBuffer: cb, sourceTexture: source, destinationTexture: scaled)
        // 2. Respuesta de alta frecuencia: la desviación de bordes mide el foco y el movimiento.
        laplacian.encode(commandBuffer: cb, sourceTexture: scaled, destinationTexture: edges)
        // 3. Media y varianza del laplaciano y de la imagen.
        statistics.encode(commandBuffer: cb, sourceTexture: edges, destinationTexture: edgeStats)
        statistics.encode(commandBuffer: cb, sourceTexture: scaled, destinationTexture: imageStats)
        // 4. Histograma por canal para medir píxeles quemados o negros.
        histogram.encode(to: cb, sourceTexture: scaled, histogram: histogramBuffer, histogramOffset: 0)
        cb.commit()
        cb.waitUntilCompleted()
        if let error = cb.error { throw error }

        let edge = readStats(edgeStats)
        let img = readStats(imageStats)
        let (high, low) = clippingFractions(histogramBuffer, pixelCount: size.width * size.height)

        let laplacianVariance = Double(edge.variance.x + edge.variance.y + edge.variance.z) / 3
        let lumaMean = 0.2126 * Double(img.mean.x) + 0.7152 * Double(img.mean.y) + 0.0722 * Double(img.mean.z)
        // Aproximación: ignora la covarianza entre canales; suficiente para detectar fotos planas.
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

    // MARK: - Ayudantes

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

    /// El búfer de MPSImageHistogram es planar: `histogramBins` contadores UInt32 por canal (R, G, B).
    /// Quemado ≈ máximo por canal de la fracción en las bandas superiores (≥ 0.98);
    /// negro ≈ mínimo por canal de la fracción en las bandas inferiores (≤ 0.02).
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
