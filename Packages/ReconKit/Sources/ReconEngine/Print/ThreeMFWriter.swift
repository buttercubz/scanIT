import Foundation
import ScanCore

/// Errores de la exportación para imprimir (3MF y ZIP).
public enum PrintExportError: Error, LocalizedError, Equatable {
    case emptyMesh
    case coordinateOutOfRange
    case archiveTooLarge
    case invalidArchivePath(String)

    public var errorDescription: String? {
        switch self {
        case .emptyMesh: "La malla no tiene triángulos válidos que exportar."
        case .coordinateOutOfRange: "La malla tiene coordenadas fuera de rango (más de 1 km): ¿falta pasarla a milímetros?"
        case .archiveTooLarge: "El 3MF superaría los 4 GiB del formato ZIP sin ZIP64."
        case let .invalidArchivePath(path): "Ruta no válida dentro del 3MF: \(path)"
        }
    }
}

/// 3MF (núcleo 2015/02): la alternativa moderna al STL. A diferencia del STL guarda la unidad (`millimeter`), el
/// nombre de la pieza y una malla indexada, así que los slicers (Bambu Studio, OrcaSlicer, PrusaSlicer, Cura) la
/// abren sin preguntar por la escala y ocupa bastante menos.
///
/// La malla debe venir ya en el sistema de impresión (mm, Z arriba, apoyada en la cama), por ejemplo la de
/// `PrintPart.load(folder:)` o la de `PrintAdjust.apply`.
public enum ThreeMFWriter {
    public struct Summary: Sendable, Equatable {
        public var url: URL
        public var vertexCount: Int
        /// Triángulos escritos: los que repetían un vértice se omiten porque el formato los prohíbe.
        public var triangleCount: Int
        public var skippedDegenerateTriangles: Int
        public var byteCount: Int
    }

    /// Ruta de la pieza dentro del paquete (la que apunta `_rels/.rels`).
    static let modelPath = "3D/3dmodel.model"

    /// Escribe el 3MF de forma atómica: un fallo a medias no deja un archivo roto ni destruye el anterior.
    /// - Parameters:
    ///   - name: nombre del objeto en el slicer (normalmente el nombre del escaneo); se escapa para XML.
    ///   - bedCenter: si se da, el elemento de `build` traslada el origen de la malla (el centro de la pieza, en
    ///     la malla de `PrintPart`) a ese punto de la cama, en mm: p. ej. (128, 128) en Bambu X1/P1/A1 o (125, 105)
    ///     en Prusa MK4. Algunos slicers respetan la posición del 3MF y, sin esto, la pieza quedaría en la esquina
    ///     del origen; los vértices no cambian.
    @discardableResult
    public static func write(mesh: TriangleMesh, name: String, to url: URL, bedCenter: SIMD2<Double>? = nil) throws -> Summary {
        let model = try modelXML(mesh: mesh, name: name, bedCenter: bedCenter)
        var zip = ZipArchive()
        // `[Content_Types].xml` primero: algunos lectores OPC lo buscan al principio.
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

    /// Coordenadas con 5 decimales (0,01 µm): por debajo de la precisión de `Float` a escala de pieza, así que no
    /// se pierde nada y el XML no se llena de dígitos inútiles.
    private static let decimals: Int64 = 100_000
    /// |coordenada| máxima en mm: más allá, casi seguro la malla sigue en otra unidad.
    private static let maxCoordinate: Float = 1_000_000

    /// XML del modelo. Se escribe a bytes con un puntero y sin `String` intermedios: 300 000 triángulos en
    /// décimas de segundo.
    static func modelXML(mesh: TriangleMesh, name: String, bedCenter: SIMD2<Double>? = nil) throws -> (xml: Data, triangles: Int) {
        try mesh.validate()
        guard mesh.positions.allSatisfy({ abs($0.x) <= maxCoordinate && abs($0.y) <= maxCoordinate && abs($0.z) <= maxCoordinate })
        else { throw PrintExportError.coordinateOutOfRange }
        let title = xmlEscaped(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "scanIT" : name)

        // El núcleo de 3MF exige v1, v2 y v3 distintos: los triángulos con un vértice repetido se omiten.
        let tris = mesh.triangleCount
        var valid = 0
        for t in 0..<tris {
            let a = mesh.indices[3 * t], b = mesh.indices[3 * t + 1], c = mesh.indices[3 * t + 2]
            if a != b, b != c, a != c { valid += 1 }
        }
        guard valid > 0 else { throw PrintExportError.emptyMesh }
        // Matriz 3 × 4 del núcleo de 3MF: rotación identidad y la traslación en la última fila.
        let transform = bedCenter.map {
            String(format: " transform=\"1 0 0 0 1 0 0 0 1 %.4f %.4f 0\"", $0.x.isFinite ? $0.x : 0, $0.y.isFinite ? $0.y : 0)
        } ?? ""

        var xml = Data()
        xml.append(contentsOf: """
            <?xml version="1.0" encoding="UTF-8"?>
            <model unit="millimeter" xml:lang="es-ES" xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02">
            <metadata name="Title">\(title)</metadata>
            <metadata name="Application">scanIT</metadata>
            <resources>
            <object id="1" name="\(title)" type="model">
            <mesh>
            <vertices>

            """.utf8)

        // Cotas por elemento: `<vertex x="…" y="…" z="…"/>\n` ≤ 34 + 3 × 15; `<triangle …/>\n` ≤ 30 + 3 × 10.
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

    /// Escapa los cinco caracteres especiales y quita los controles que XML 1.0 no admite (un nombre con un salto
    /// de línea se queda en un espacio: en un atributo se normalizaría igual).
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

    /// Escritor de bytes sobre memoria ya reservada (las cotas de arriba garantizan que cabe).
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

        /// Decimal en punto fijo sin ceros sobrantes: `20`, `-3.5`, `0.00125`.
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
