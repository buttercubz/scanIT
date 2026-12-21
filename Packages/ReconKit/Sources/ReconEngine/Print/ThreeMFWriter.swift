import Foundation
import ScanCore

/// Errors of the export for printing (3MF and ZIP).
public enum PrintExportError: Error, LocalizedError, Equatable {
    case emptyMesh
    case coordinateOutOfRange
    case archiveTooLarge
    case invalidArchivePath(String)

    public var errorDescription: String? {
        switch self {
        case .emptyMesh: "The mesh has no valid triangles to export."
        case .coordinateOutOfRange: "The mesh has out-of-range coordinates (more than 1 km): does it still need converting to millimeters?"
        case .archiveTooLarge: "The 3MF would exceed the 4 GiB limit of the ZIP format without ZIP64."
        case let .invalidArchivePath(path): "Invalid path inside the 3MF: \(path)"
        }
    }
}

/// 3MF (core 2015/02): the modern alternative to STL. Unlike STL it stores the unit (`millimeter`), the part name and an
/// indexed mesh, so slicers (Bambu Studio, OrcaSlicer, PrusaSlicer, Cura) open it without asking about scale and it takes
/// up considerably less space.
///
/// The mesh must already be in the print frame (mm, Z up, resting on the bed), for example that of
/// `PrintPart.load(folder:)` or that of `PrintAdjust.apply`.
public enum ThreeMFWriter {
    public struct Summary: Sendable, Equatable {
        public var url: URL
        public var vertexCount: Int
        /// Triangles written: those that repeated a vertex are omitted because the format forbids them.
        public var triangleCount: Int
        public var skippedDegenerateTriangles: Int
        public var byteCount: Int
    }

    /// Path of the part inside the package (the one `_rels/.rels` points to).
    static let modelPath = "3D/3dmodel.model"

    /// Writes the 3MF atomically: a failure midway does not leave a broken file or destroy the previous one.
    /// - Parameters:
    ///   - name: object name in the slicer (normally the scan name); escaped for XML.
    ///   - bedCenter: if given, the `build` element translates the mesh origin (the center of the part, in the `PrintPart`
    ///     mesh) to that point on the bed, in mm: e.g. (128, 128) on Bambu X1/P1/A1 or (125, 105) on Prusa MK4. Some
    ///     slicers respect the 3MF position and, without this, the part would end up in the origin corner; the vertices do
    ///     not change.
    @discardableResult
    public static func write(mesh: TriangleMesh, name: String, to url: URL, bedCenter: SIMD2<Double>? = nil) throws -> Summary {
        let model = try modelXML(mesh: mesh, name: name, bedCenter: bedCenter)
        var zip = ZipArchive()
        // `[Content_Types].xml` first: some OPC readers look for it at the start.
        try zip.add(path: "[Content_Types].xml", contents: Data(contentTypesXML.utf8))
        try zip.add(path: "_rels/.rels", contents: Data(relationshipsXML.utf8))
        try zip.add(path: modelPath, contents: model.xml)
        let bytes = try zip.finalized()
        try bytes.write(to: url, options: .atomic)
        return Summary(url: url, vertexCount: mesh.positions.count, triangleCount: model.triangles,
                       skippedDegenerateTriangles: mesh.triangleCount - model.triangles, byteCount: bytes.count)
    }

    static let contentTypesXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
        <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
        <Default Extension="model" ContentType="application/vnd.ms-package.3dmanufacturing-3dmodel+xml"/>
        </Types>
        """

    static let relationshipsXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
        <Relationship Target="/\(modelPath)" Id="rel0" Type="http://schemas.microsoft.com/3dmanufacturing/2013/01/3dmodel"/>
        </Relationships>
        """

    /// Coordinates with 5 decimals (0.01 µm): below `Float` precision at part scale, so nothing is lost and the XML does
    /// not fill up with useless digits.
    private static let decimals: Int64 = 100_000
    /// Maximum |coordinate| in mm: beyond this, the mesh is almost certainly still in another unit.
    private static let maxCoordinate: Float = 1_000_000

    /// Model XML. Written to bytes with a pointer and without intermediate `String`s: 300,000 triangles in tenths of a
    /// second.
    static func modelXML(mesh: TriangleMesh, name: String, bedCenter: SIMD2<Double>? = nil) throws -> (xml: Data, triangles: Int) {
        try mesh.validate()
        guard mesh.positions.allSatisfy({ abs($0.x) <= maxCoordinate && abs($0.y) <= maxCoordinate && abs($0.z) <= maxCoordinate })
        else { throw PrintExportError.coordinateOutOfRange }
        let title = xmlEscaped(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "scanIT" : name)

        // The 3MF core requires v1, v2 and v3 to be distinct: triangles with a repeated vertex are omitted.
        let tris = mesh.triangleCount
        var valid = 0
        for t in 0..<tris {
            let a = mesh.indices[3 * t], b = mesh.indices[3 * t + 1], c = mesh.indices[3 * t + 2]
            if a != b, b != c, a != c { valid += 1 }
        }
        guard valid > 0 else { throw PrintExportError.emptyMesh }
        // 3 × 4 matrix of the 3MF core: identity rotation and the translation in the last row.
        let transform = bedCenter.map {
            String(format: " transform=\"1 0 0 0 1 0 0 0 1 %.4f %.4f 0\"", $0.x.isFinite ? $0.x : 0, $0.y.isFinite ? $0.y : 0)
        } ?? ""

        var xml = Data()
        xml.append(contentsOf: """
            <?xml version="1.0" encoding="UTF-8"?>
            <model unit="millimeter" xml:lang="en-US" xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02">
            <metadata name="Title">\(title)</metadata>
            <metadata name="Application">scanIT</metadata>
            <resources>
            <object id="1" name="\(title)" type="model">
            <mesh>
            <vertices>

            """.utf8)

        // Bounds per element: `<vertex x="…" y="…" z="…"/>\n` ≤ 34 + 3 × 15; `<triangle …/>\n` ≤ 30 + 3 × 10.
        let vertexBytes = [UInt8](unsafeUninitializedCapacity: mesh.positions.count * 80) { buffer, count in
            var w = ByteWriter(base: buffer.baseAddress!)
            for p in mesh.positions {
                w.write("<vertex x=\"")
                w.writeFixed(p.x)
                w.write("\" y=\"")
                w.writeFixed(p.y)
                w.write("\" z=\"")
                w.writeFixed(p.z)
                w.write("\"/>\n")
            }
            count = w.count
        }
        xml.append(contentsOf: vertexBytes)
        xml.append(contentsOf: "</vertices>\n<triangles>\n".utf8)

        let triangleBytes = [UInt8](unsafeUninitializedCapacity: valid * 64) { buffer, count in
            var w = ByteWriter(base: buffer.baseAddress!)
            mesh.indices.withUnsafeBufferPointer { idx in
                for t in 0..<tris {
                    let a = idx[3 * t], b = idx[3 * t + 1], c = idx[3 * t + 2]
                    guard a != b, b != c, a != c else { continue }
                    w.write("<triangle v1=\"")
                    w.writeUInt(UInt64(a))
                    w.write("\" v2=\"")
                    w.writeUInt(UInt64(b))
                    w.write("\" v3=\"")
                    w.writeUInt(UInt64(c))
                    w.write("\"/>\n")
                }
            }
            count = w.count
        }
        xml.append(contentsOf: triangleBytes)
        xml.append(contentsOf: """
            </triangles>
            </mesh>
            </object>
            </resources>
            <build>
            <item objectid="1"\(transform)/>
            </build>
            </model>

            """.utf8)
        return (xml, valid)
    }

    /// Escapes the five special characters and removes the controls XML 1.0 does not allow (a name with a line break
    /// becomes a space: in an attribute it would be normalized the same way).
    static func xmlEscaped(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.utf8.count)
        for scalar in s.unicodeScalars {
            switch scalar {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&apos;"
            case "\t", "\n", "\r": out += " "
            default:
                let v = scalar.value
                if v < 0x20 || v == 0xFFFE || v == 0xFFFF { continue }
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    /// Byte writer over already reserved memory (the bounds above guarantee it fits).
    private struct ByteWriter {
        let base: UnsafeMutablePointer<UInt8>
        var count = 0

        init(base: UnsafeMutablePointer<UInt8>) { self.base = base }

        mutating func write(_ s: StaticString) {
            s.withUTF8Buffer { bytes in
                (base + count).update(from: bytes.baseAddress!, count: bytes.count)
                count += bytes.count
            }
        }

        mutating func writeUInt(_ value: UInt64) {
            var digits = 1
            var t = value
            while t >= 10 { t /= 10; digits += 1 }
            var v = value
            var i = count + digits - 1
            repeat {
                base[i] = 48 + UInt8(v % 10)
                v /= 10
                i -= 1
            } while v > 0
            count += digits
        }

        /// Fixed-point decimal without trailing zeros: `20`, `-3.5`, `0.00125`.
        mutating func writeFixed(_ f: Float) {
            var m = Int64((Double(f) * Double(ThreeMFWriter.decimals)).rounded())
            if m < 0 { base[count] = UInt8(ascii: "-"); count += 1; m = -m }
            writeUInt(UInt64(m / ThreeMFWriter.decimals))
            var frac = m % ThreeMFWriter.decimals
            guard frac != 0 else { return }
            var digits = 5
            while frac % 10 == 0 { frac /= 10; digits -= 1 }
            base[count] = UInt8(ascii: ".")
            count += 1
            var i = count + digits - 1
            for _ in 0..<digits {
                base[i] = 48 + UInt8(frac % 10)
                frac /= 10
                i -= 1
            }
            count += digits
        }
    }
}
