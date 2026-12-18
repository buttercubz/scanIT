import Foundation
import simd

/// STL binario. El formato no guarda unidades: los slicers asumen milímetros, por eso las coordenadas
/// en metros de RealityKit se multiplican por 1000 × factor de calibración.
public enum STLWriter {
    public struct Options: Sendable {
        /// Multiplicador final (metros del modelo → mm: `1000 * factor`).
        public var scale: Float
        /// RealityKit usa Y arriba; los slicers usan Z arriba. Gira +90° sobre X: (x, y, z) → (x, −z, y).
        public var convertYUpToZUp: Bool
        /// Centra en XY y apoya la pieza en Z = 0.
        public var placeOnBed: Bool
        public var header: String

        public init(scale: Float = 1000, convertYUpToZUp: Bool = true, placeOnBed: Bool = true, header: String = "scanIT") {
            self.scale = scale
            self.convertYUpToZUp = convertYUpToZUp
            self.placeOnBed = placeOnBed
            self.header = header
        }

        public static func millimeters(calibrationFactor: Double) -> Options {
            Options(scale: Calibration.outputScale(factor: calibrationFactor))
        }
    }

    public struct Summary: Sendable, Equatable {
        public var triangleCount: Int
        public var boundsMin: SIMD3<Float>
        public var boundsMax: SIMD3<Float>
        public var size: SIMD3<Float> { boundsMax - boundsMin }
    }

    @discardableResult
    public static func writeBinary(mesh: TriangleMesh, to url: URL, options: Options = Options()) throws -> Summary {
        try mesh.validate()
        // 1. Transformar vértices y calcular límites.
        var transformed = mesh.positions.map { p -> SIMD3<Float> in
            let q = options.convertYUpToZUp ? SIMD3(p.x, -p.z, p.y) : p
            return q * options.scale
        }
        var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var hi = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        for p in transformed {
            lo = simd_min(lo, p)
            hi = simd_max(hi, p)
        }
        if transformed.isEmpty { lo = .zero; hi = .zero }
        if options.placeOnBed, !transformed.isEmpty {
            let shift = SIMD3(-(lo.x + hi.x) / 2, -(lo.y + hi.y) / 2, -lo.z)
            for k in transformed.indices { transformed[k] += shift }
            lo += shift
            hi += shift
        }

        // 2. Escribir en bloques para no duplicar en memoria mallas de millones de caras.
        // Se escribe en un temporal y se sustituye al final: un fallo a medias no destruye la exportación anterior
        // ni deja un STL truncado con cabecera válida.
        let fm = FileManager.default
        let temporary = url.deletingLastPathComponent().appending(path: ".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        fm.createFile(atPath: temporary.path, contents: nil)
        let handle = try FileHandle(forWritingTo: temporary)
        var finished = false
        defer {
            try? handle.close()
            if !finished { try? fm.removeItem(at: temporary) }
        }

        var header = Data(options.header.utf8.prefix(80))
        header.append(Data(count: 80 - header.count))
        var triangleCount = UInt32(mesh.triangleCount).littleEndian
        header.append(Data(bytes: &triangleCount, count: 4))
        try handle.write(contentsOf: header)

        let trianglesPerChunk = 20_000
        var chunk = Data(capacity: trianglesPerChunk * 50)
        for t in 0..<mesh.triangleCount {
            let a = transformed[Int(mesh.indices[3 * t])]
            let b = transformed[Int(mesh.indices[3 * t + 1])]
            let c = transformed[Int(mesh.indices[3 * t + 2])]
            let cr = simd_cross(b - a, c - a)
            let len = simd_length(cr)
            let normal = len > 0 ? cr / len : .zero
            for v in [normal, a, b, c] {
                appendFloat(v.x, to: &chunk)
                appendFloat(v.y, to: &chunk)
                appendFloat(v.z, to: &chunk)
            }
            chunk.append(contentsOf: [0, 0]) // attribute byte count
            if chunk.count >= trianglesPerChunk * 50 {
                try handle.write(contentsOf: chunk)
                chunk.removeAll(keepingCapacity: true)
            }
        }
        if !chunk.isEmpty { try handle.write(contentsOf: chunk) }
        try handle.close()
        if fm.fileExists(atPath: url.path) {
            _ = try fm.replaceItemAt(url, withItemAt: temporary)
        } else {
            try fm.moveItem(at: temporary, to: url)
        }
        finished = true
        return Summary(triangleCount: mesh.triangleCount, boundsMin: lo, boundsMax: hi)
    }

    @inline(__always) private static func appendFloat(_ f: Float, to data: inout Data) {
        var le = f.bitPattern.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}

/// Lector de STL binario (verificación y tests).
public enum STLReader {
    public static func readBinary(url: URL) throws -> (triangles: [(SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)], header: String) {
        let data = try Data(contentsOf: url)
        guard data.count >= 84 else { throw ScanCoreError.malformedMesh("STL demasiado corto") }
        let count = data.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 80, as: UInt32.self))) }
        guard data.count == 84 + count * 50 else {
            throw ScanCoreError.malformedMesh("tamaño STL \(data.count) ≠ 84 + 50 × \(count)")
        }
        let header = String(decoding: data.prefix(80), as: UTF8.self).trimmingCharacters(in: .controlCharacters)
        var tris: [(SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)] = []
        tris.reserveCapacity(count)
        data.withUnsafeBytes { raw in
            func f(_ o: Int) -> Float { Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: o, as: UInt32.self))) }
            func v(_ o: Int) -> SIMD3<Float> { SIMD3(f(o), f(o + 4), f(o + 8)) }
            for t in 0..<count {
                let o = 84 + t * 50
                tris.append((v(o + 12), v(o + 24), v(o + 36)))
            }
        }
        return (tris, header)
    }
}
