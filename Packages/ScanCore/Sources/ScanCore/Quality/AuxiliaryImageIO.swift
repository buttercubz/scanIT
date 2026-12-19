import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Lectura y escritura de las imágenes auxiliares del contrato:
/// - `masks/NNNN_mask.tif`: 8 bits, 1 canal (255 = pieza).
/// - `depth/NNNN_depth.tif`: float32, 1 canal, metros (0 o NaN = sin dato).
public enum AuxiliaryImageIO {
    // MARK: - Profundidad

    /// Escribe un búfer `kCVPixelFormatType_DepthFloat32` como TIFF float32 de un canal.
    public static func writeDepthTIFF(_ buffer: CVPixelBuffer, to url: URL) throws {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_DepthFloat32 else {
            throw ScanCoreError.imageDecodingFailed("profundidad debe ser DepthFloat32")
        }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        guard let base = CVPixelBufferGetBaseAddress(buffer) else {
            throw ScanCoreError.imageDecodingFailed("búfer de profundidad vacío")
        }
        var values = [Float](repeating: 0, count: width * height)
        for y in 0..<height {
            let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: Float.self)
            for x in 0..<width { values[y * width + x] = row[x] }
        }
        try writeDepthTIFF(values: values, width: width, height: height, to: url)
    }

    public static func writeDepthTIFF(values: [Float], width: Int, height: Int, to url: URL) throws {
        precondition(values.count == width * height)
        let data = values.withUnsafeBufferPointer { Data(buffer: $0) }
        guard let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(
                width: width, height: height,
                bitsPerComponent: 32, bitsPerPixel: 32, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.linearGray)!,
                bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.floatComponents.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue
                    | CGImageAlphaInfo.none.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { throw ScanCoreError.imageDecodingFailed("no se pudo crear el TIFF de profundidad") }
        try writeTIFF(image, to: url)
    }

    /// Lee un TIFF de profundidad como matriz de floats (metros).
    public static func readDepthValues(from url: URL) throws -> (values: [Float], width: Int, height: Int) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw ScanCoreError.imageDecodingFailed(url.lastPathComponent)
        }
        let width = image.width, height = image.height
        // Camino exacto: TIFF float32 de un canal escrito por nosotros. Dibujarlo en un CGContext altera los valores.
        if image.bitsPerComponent == 32, image.bitsPerPixel == 32,
           image.bitmapInfo.contains(.floatComponents),
           let data = image.dataProvider?.data as Data? {
            let bigEndian = image.bitmapInfo.intersection(.byteOrderMask) == .byteOrder32Big
            var values = [Float](repeating: 0, count: width * height)
            data.withUnsafeBytes { raw in
                for y in 0..<height {
                    for x in 0..<width {
                        let bits = raw.loadUnaligned(fromByteOffset: y * image.bytesPerRow + x * 4, as: UInt32.self)
                        values[y * width + x] = Float(bitPattern: bigEndian ? UInt32(bigEndian: bits) : UInt32(littleEndian: bits))
                    }
                }
            }
            return (values, width, height)
        }
        var values = [Float](repeating: 0, count: width * height)
        let ok = values.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(
                data: raw.baseAddress, width: width, height: height,
                bitsPerComponent: 32, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.linearGray)!,
                bitmapInfo: CGBitmapInfo.floatComponents.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue
                    | CGImageAlphaInfo.none.rawValue)
            else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard ok else { throw ScanCoreError.imageDecodingFailed(url.lastPathComponent) }
        return (values, width, height)
    }

    /// Lee un TIFF de profundidad como `CVPixelBuffer` DepthFloat32, listo para `PhotogrammetrySample.depthDataMap`.
    public static func readDepthPixelBuffer(from url: URL, encoding: DepthEncoding = .meters) throws -> CVPixelBuffer {
        let (values, width, height) = try readDepthMeters(from: url, encoding: encoding)
        var buffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_DepthFloat32, attrs as CFDictionary, &buffer)
        guard let buffer else { throw ScanCoreError.imageDecodingFailed("búfer de profundidad") }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        let base = CVPixelBufferGetBaseAddress(buffer)!
        for y in 0..<height {
            let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: Float.self)
            for x in 0..<width { row[x] = values[y * width + x] }
        }
        return buffer
    }

    // MARK: - Máscaras

    /// Escribe una máscara 8 bits de un canal (OneComponent8) como TIFF.
    public static func writeMaskTIFF(_ buffer: CVPixelBuffer, to url: URL) throws {
        let ci = CIImage(cvPixelBuffer: buffer)
        let context = CIContext(options: [.workingColorSpace: NSNull()])
        guard let cg = context.createCGImage(ci, from: ci.extent, format: .L8, colorSpace: CGColorSpace(name: CGColorSpace.linearGray)) else {
            throw ScanCoreError.imageDecodingFailed("máscara")
        }
        try writeTIFF(cg, to: url)
    }

    /// Escribe una máscara dada como valores 8 bits (0 = fondo, 255 = pieza), fila a fila desde arriba.
    public static func writeMaskTIFF(values: [UInt8], width: Int, height: Int, to url: URL) throws {
        precondition(values.count == width * height)
        guard let provider = CGDataProvider(data: Data(values) as CFData),
              let cg = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
                               space: CGColorSpace(name: CGColorSpace.linearGray)!, bitmapInfo: CGBitmapInfo(rawValue: 0),
                               provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { throw ScanCoreError.imageDecodingFailed("máscara") }
        try writeTIFF(cg, to: url)
    }

    /// Lee una máscara y la reescala al tamaño pedido como `OneComponent8` (lo que espera `objectMask`).
    /// `dilate` la agranda esa fracción del lado largo: un borde de más no estorba (el Mac recorta la hoja), uno de
    /// menos le quita a la malla lo que la máscara no cubrió (un cable, un canto en sombra).
    public static func readMaskPixelBuffer(from url: URL, size: PixelSize, context: CIContext, dilate: Double = 0) throws -> CVPixelBuffer {
        guard var image = CIImage(contentsOf: url) else { throw ScanCoreError.imageDecodingFailed(url.lastPathComponent) }
        let sx = CGFloat(size.width) / image.extent.width
        let sy = CGFloat(size.height) / image.extent.height
        if abs(sx - 1) > 0.0001 || abs(sy - 1) > 0.0001 {
            image = image.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
        }
        if dilate > 0 {
            let radius = dilate * Double(max(size.width, size.height))
            image = image.clampedToExtent().applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: radius])
                .cropped(to: CGRect(x: 0, y: 0, width: size.width, height: size.height))
        }
        var buffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        CVPixelBufferCreate(kCFAllocatorDefault, size.width, size.height, kCVPixelFormatType_OneComponent8, attrs as CFDictionary, &buffer)
        guard let buffer else { throw ScanCoreError.imageDecodingFailed("búfer de máscara") }
        context.render(image, to: buffer, bounds: CGRect(x: 0, y: 0, width: size.width, height: size.height), colorSpace: nil)
        return buffer
    }

    // MARK: - Común

    static func writeTIFF(_ image: CGImage, to url: URL) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.tiff.identifier as CFString, 1, nil) else {
            throw ScanCoreError.imageDecodingFailed("no se pudo crear \(url.lastPathComponent)")
        }
        let props: [CFString: Any] = [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 5] as CFDictionary, // LZW sin pérdida
        ]
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw ScanCoreError.imageDecodingFailed("no se pudo escribir \(url.lastPathComponent)")
        }
    }
}
