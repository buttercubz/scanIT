import CoreGraphics
import Foundation
import simd
@testable import ScanCore

enum TestSupport {
    static func temporaryDirectory(_ name: String = #function) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "scanit-tests", directoryHint: .isDirectory)
            .appending(path: "\(name.filter { $0.isLetter || $0.isNumber })-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Esfera UV centrada en el origen.
    static func sphere(radius: Float, segments: Int = 32, rings: Int = 16) -> TriangleMesh {
        var positions: [SIMD3<Float>] = []
        var indices: [UInt32] = []
        for r in 0...rings {
            let phi = Float.pi * Float(r) / Float(rings)
            for s in 0...segments {
                let theta = 2 * Float.pi * Float(s) / Float(segments)
                positions.append(radius * SIMD3(sin(phi) * cos(theta), cos(phi), sin(phi) * sin(theta)))
            }
        }
        let stride = UInt32(segments + 1)
        for r in 0..<UInt32(rings) {
            for s in 0..<UInt32(segments) {
                let a = r * stride + s, b = a + stride
                indices += [a, b, a + 1, a + 1, b, b + 1]
            }
        }
        return TriangleMesh(positions: positions, indices: indices)
    }

    /// Cubo de lado `side` centrado en el origen (12 triángulos).
    static func cube(side: Float) -> TriangleMesh {
        let h = side / 2
        let p: [SIMD3<Float>] = [
            [-h, -h, -h], [h, -h, -h], [h, h, -h], [-h, h, -h],
            [-h, -h, h], [h, -h, h], [h, h, h], [-h, h, h],
        ]
        let i: [UInt32] = [
            0, 2, 1, 0, 3, 2, 4, 5, 6, 4, 6, 7,
            0, 1, 5, 0, 5, 4, 3, 7, 6, 3, 6, 2,
            0, 4, 7, 0, 7, 3, 1, 2, 6, 1, 6, 5,
        ]
        return TriangleMesh(positions: p, indices: i)
    }

    /// Pose "mirando a" con la convención de ejes indicada.
    static func lookAt(from eye: SIMD3<Float>, to target: SIMD3<Float>, convention: CameraAxisConvention) -> CameraPose {
        let forward = simd_normalize(target - eye)
        var up = SIMD3<Float>(0, 1, 0)
        if abs(simd_dot(forward, up)) > 0.99 { up = SIMD3(0, 0, 1) }
        let right = simd_normalize(simd_cross(forward, up))
        let camUp = simd_cross(right, forward)
        let m: simd_float3x3 = switch convention {
        case .openGL: simd_float3x3(columns: (right, camUp, -forward))
        case .openCV: simd_float3x3(columns: (right, -camUp, forward))
        }
        return CameraPose(translation: eye, rotation: simd_quatf(m))
    }

    static func checkerboard(size: Int, cell: Int) -> CGImage {
        let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        for y in stride(from: 0, to: size, by: cell) {
            for x in stride(from: 0, to: size, by: cell) where ((x / cell) + (y / cell)) % 2 == 0 {
                ctx.fill(CGRect(x: x, y: y, width: cell, height: cell))
            }
        }
        return ctx.makeImage()!
    }

    /// Reduce y vuelve a ampliar con interpolación: simula desenfoque o foto movida.
    static func blurred(_ image: CGImage, factor: Int) -> CGImage {
        let small = image.width / factor
        let down = CGContext(data: nil, width: small, height: small, bitsPerComponent: 8, bytesPerRow: 0,
                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        down.interpolationQuality = .high
        down.draw(image, in: CGRect(x: 0, y: 0, width: small, height: small))
        let up = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                           space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        up.interpolationQuality = .high
        up.draw(down.makeImage()!, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return up.makeImage()!
    }

    static func solid(size: Int, red: CGFloat, green: CGFloat, blue: CGFloat) -> CGImage {
        let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(red: red, green: green, blue: blue, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
        return ctx.makeImage()!
    }

    /// Crea una sesión con `count` "fotos" (bytes aleatorios) y su manifest.
    static func makeSession(at root: URL, count: Int, bytesPerFrame: Int = 50_000) throws -> (SessionFolder, SessionManifest) {
        var manifest = SessionManifest(name: "Prueba", captureMode: .heif48, source: "tests")
        let folder = try SessionFolder.create(at: root, manifest: manifest)
        for i in 1...count {
            let path = SessionFolder.frameFileName(index: i, mode: .heif48)
            let data = Data((0..<bytesPerFrame).map { _ in UInt8.random(in: 0...255) })
            try data.write(to: try folder.resolve(path))
            manifest.shots.append(ShotRecord(index: i, frameFile: path, sha256: FileHasher.sha256Hex(of: data),
                                             byteCount: Int64(data.count), ring: .mid))
        }
        try folder.writeManifest(manifest)
        return (folder, manifest)
    }
}
