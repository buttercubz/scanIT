import CoreGraphics
import Foundation
import ImageIO
import ScanCore
import simd
import UniformTypeIdentifiers

/// The colors that a mesh made elsewhere brings (textures, material colors or vertex colors), saved next to its version like
/// those of a kept part: the reconstruction's coordinate system and its cameras. That way they follow the part when the
/// scale changes or the scan is processed again.
enum ImportedColors {
    /// Side of the image with the plain colors, and of each of its cells: whole blocks of the texture compression.
    private static let side = 512, cell = 8
    private static var capacity: Int { (side / cell) * (side / cell) }

    /// Saves the colors of `obj` (mm, STL system). Returns the folder inside `exports/` (`nil` if it brings none worth
    /// using) and what has to be told.
    static func save(_ obj: OBJModel, id: String, folder: SessionFolder, frame: PartFrame) throws -> (folder: String?, note: String) {
        let count = obj.mesh.triangleCount, fm = FileManager.default
        guard obj.triangleMaterials.count == count, obj.cornerUVIndices.count == 3 * count else { return (nil, "") }
        var textures: [Int: URL] = [:], missing: [String] = []
        for i in Set(obj.triangleMaterials.map(Int.init)).sorted() {
            guard let url = obj.materials[i].diffuseTexture else { continue }
            if let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0 { textures[i] = url } else { missing.append(url.lastPathComponent) }
        }

        /// Plain color of a triangle: that of its vertices or, without them, that of its material.
        func plain(_ t: Int) -> SIMD3<UInt8>? {
            let color: SIMD3<Float>
            if obj.vertexColors.count == obj.mesh.positions.count {
                color = (0..<3).reduce(SIMD3<Float>.zero) { $0 + obj.vertexColors[Int(obj.mesh.indices[3 * t + $1])] } / 3
            } else if let c = obj.materials[Int(obj.triangleMaterials[t])].diffuseColor { color = c } else { return nil }
            return SIMD3<UInt8>(simd_clamp(color, .zero, .one) * 255, rounding: .toNearestOrEven)
        }
        var colors = [SIMD3<UInt8>?](repeating: nil, count: count), textured = [Bool](repeating: false, count: count)
        for t in 0..<count {
            textured[t] = textures[Int(obj.triangleMaterials[t])] != nil && (0..<3).allSatisfy { obj.cornerUVIndices[3 * t + $0] != .max }
            if !textured[t] { colors[t] = plain(t) }
        }
        let lost = missing.isEmpty ? "" : " Missing next to the .obj: " + missing.joined(separator: ", ") + "."
        var distinct = Set(colors.compactMap { $0 })
        // A single gray is what programs write when nobody chose a color.
        if !textured.contains(true), distinct.count <= 1, distinct.allSatisfy({ $0.max() - $0.min() < 8 }) {
            return (nil, "The file brings no colors: it is seen with those of the photos." + lost)
        }
        let used = distinct.count
        if distinct.count >= capacity {
            // 16 levels per channel fit in the image.
            colors = colors.map { $0.map { SIMD3($0.x / 17 * 17, $0.y / 17 * 17, $0.z / 17 * 17) } }
            distinct = Set(colors.compactMap { $0 })
        }
        // What has no color, in gray.
        if zip(colors, textured).contains(where: { $0 == nil && !$1 }), distinct.count < capacity {
            let gray = SIMD3<UInt8>(repeating: 190)
            distinct.insert(gray)
            for t in 0..<count where colors[t] == nil && !textured[t] { colors[t] = gray }
        }

        let name = "exact/\(id).colors", place = folder.exportsDirectory.appending(path: name, directoryHint: .isDirectory)
        let files = place.appending(path: "obj", directoryHint: .isDirectory)
        try? fm.removeItem(at: place)
        try fm.createDirectory(at: files, withIntermediateDirectories: true)
        try fm.copyItem(at: folder.posesURL, to: place.appending(path: "poses.json"))
        var library = ""
        for (i, url) in textures.sorted(by: { $0.key < $1.key }) {
            let file = "texture\(i)." + url.pathExtension.lowercased()
            try fm.copyItem(at: url, to: files.appending(path: file))
            library += "newmtl m\(i)\nmap_Kd \(file)\n"
        }
        let palette = distinct.sorted { ($0.x, $0.y, $0.z) < ($1.x, $1.y, $1.z) }, columns = side / cell
        if !palette.isEmpty {
            try write(palette, to: files.appending(path: "colors.png"))
            library += "newmtl plain\nmap_Kd colors.png\n"
        }
        try library.write(to: files.appending(path: "model.mtl"), atomically: true, encoding: .utf8)

        var text = "mtllib model.mtl\n"
        text.reserveCapacity(obj.mesh.positions.count * 40 + count * 40)
        for p in obj.mesh.positions {
            let q = SIMD3<Float>(frame.inverse(SIMD3<Double>(p)))
            text += "v \(q.x) \(q.y) \(q.z)\n"
        }
        for uv in obj.uvs { text += "vt \(uv.x) \(uv.y)\n" }
        for k in palette.indices {
            text += "vt \((Float(k % columns) + 0.5) / Float(columns)) \(1 - (Float(k / columns) + 0.5) / Float(columns))\n"
        }
        let slot = Dictionary(uniqueKeysWithValues: palette.enumerated().map { ($1, obj.uvs.count + $0 + 1) })
        var current = ""
        for t in 0..<count {
            let material = textured[t] ? "m\(obj.triangleMaterials[t])" : "plain"
            if material != current { text += "usemtl \(material)\n"; current = material }
            text += "f"
            for k in 0..<3 { text += " \(obj.mesh.indices[3 * t + k] + 1)/\(textured[t] ? Int(obj.cornerUVIndices[3 * t + k]) + 1 : slot[colors[t]!]!)" }
            text += "\n"
        }
        try text.write(to: files.appending(path: "model.obj"), atomically: true, encoding: .utf8)
        let what = [textures.isEmpty ? nil : textures.count == 1 ? "1 texture" : "\(textures.count) textures", used == 0 ? nil : used == 1 ? "1 plain color" : "\(used) plain colors"]
        return (name, "It is seen with its own colors (" + what.compactMap { $0 }.joined(separator: " and ") + ")." + lost)
    }

    private static func write(_ palette: [SIMD3<UInt8>], to url: URL) throws {
        var pixels = [UInt8](repeating: 255, count: side * side * 4)
        for y in 0..<side { for x in 0..<side {
            let k = y / cell * (side / cell) + x / cell
            guard k < palette.count else { continue }
            (pixels[4 * (y * side + x)], pixels[4 * (y * side + x) + 1], pixels[4 * (y * side + x) + 2]) = (palette[k].x, palette[k].y, palette[k].z)
        } }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let image = CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let out = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { throw ShapeError("the colors could not be saved") }
        CGImageDestinationAddImage(out, image, nil)
        guard CGImageDestinationFinalize(out) else { throw ShapeError("the colors could not be saved") }
    }
}
