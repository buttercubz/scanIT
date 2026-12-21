import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Reading and writing of the contract's auxiliary images:
/// - `masks/NNNN_mask.tif`: 8 bits, 1 channel (255 = part).
/// - `depth/NNNN_depth.tif`: float32, 1 channel, meters (0 or NaN = no data).
public enum AuxiliaryImageIO {
    // MARK: - Depth

    /// Writes a `kCVPixelFormatType_DepthFloat32` buffer as a single-channel float32 TIFF.
    public static func writeDepthTIFF(_ buffer: CVPixelBuffer, to url: URL) throws {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_DepthFloat32 else {
            throw ScanCoreError.imageDecodingFailed("depth must be DepthFloat32")
        }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        guard let base = CVPixelBufferGetBaseAddress(buffer) else {
            throw ScanCoreError.imageDecodingFailed("empty depth buffer")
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
        else { throw ScanCoreError.imageDecodingFailed("could not create the depth TIFF") }
        try writeTIFF(image, to: url)
    }

    /// Reads a depth TIFF as an array of floats (meters).
    public static func readDepthValues(from url: URL) throws -> (values: [Float], width: Int, height: Int) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw ScanCoreError.imageDecodingFailed(url.lastPathComponent)
        }
        let width = image.width, height = image.height
        // Exact path: single-channel float32 TIFF written by us. Drawing it into a CGContext alters the values.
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

    /// Reads a depth TIFF as a DepthFloat32 `CVPixelBuffer`, ready for `PhotogrammetrySample.depthDataMap`.
    public static func readDepthPixelBuffer(from url: URL, encoding: DepthEncoding = .meters) throws -> CVPixelBuffer {
        let (values, width, height) = try readDepthMeters(from: url, encoding: encoding)
        var buffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_DepthFloat32, attrs as CFDictionary, &buffer)
        guard let buffer else { throw ScanCoreError.imageDecodingFailed("depth buffer") }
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

    // MARK: - Masks

    /// Writes a single-channel 8-bit mask (OneComponent8) as TIFF.
    public static func writeMaskTIFF(_ buffer: CVPixelBuffer, to url: URL) throws {
        let ci = CIImage(cvPixelBuffer: buffer)
        let context = CIContext(options: [.workingColorSpace: NSNull()])
        guard let cg = context.createCGImage(ci, from: ci.extent, format: .L8, colorSpace: CGColorSpace(name: CGColorSpace.linearGray)) else {
            throw ScanCoreError.imageDecodingFailed("mask")
        }
        try writeTIFF(cg, to: url)
    }

    /// Writes a mask given as 8-bit values (0 = background, 255 = part), row by row from the top.
    public static func writeMaskTIFF(values: [UInt8], width: Int, height: Int, to url: URL) throws {
        precondition(values.count == width * height)
        guard let provider = CGDataProvider(data: Data(values) as CFData),
              let cg = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
                               space: CGColorSpace(name: CGColorSpace.linearGray)!, bitmapInfo: CGBitmapInfo(rawValue: 0),
                               provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { throw ScanCoreError.imageDecodingFailed("mask") }
        try writeTIFF(cg, to: url)
    }

    /// Reads a mask and rescales it to the requested size as `OneComponent8` (what `objectMask` expects). `dilate` enlarges
    /// it by that fraction of the long side: an extra border does not get in the way (the Mac crops out the sheet), a
    /// missing one takes from the mesh what the mask did not cover (a cable, an edge in shadow).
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
        guard let buffer else { throw ScanCoreError.imageDecodingFailed("mask buffer") }
        context.render(image, to: buffer, bounds: CGRect(x: 0, y: 0, width: size.width, height: size.height), colorSpace: nil)
        return buffer
    }

    // MARK: - Common

    static func writeTIFF(_ image: CGImage, to url: URL) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.tiff.identifier as CFString, 1, nil) else {
            throw ScanCoreError.imageDecodingFailed("could not create \(url.lastPathComponent)")
        }
        let props: [CFString: Any] = [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 5] as CFDictionary, // lossless LZW
        ]
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw ScanCoreError.imageDecodingFailed("could not write \(url.lastPathComponent)")
        }
    }
}
