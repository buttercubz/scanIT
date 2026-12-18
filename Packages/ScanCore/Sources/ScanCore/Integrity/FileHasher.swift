import CryptoKit
import Foundation

public enum FileHasher {
    /// SHA-256 por bloques: no carga en memoria fotos de 5–25 MB ni mallas grandes.
    public static func sha256Hex(of url: URL, chunkSize: Int = 1 << 20) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        // Cada bloque leído queda autoliberado: sin vaciar el pool en cada vuelta, un archivo de 1 GB ocupa 1 GB de RAM.
        while try autoreleasepool(invoking: { () throws -> Bool in
            guard let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty else { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        return hasher.finalize().hexString
    }

    public static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).hexString
    }
}

/// SHA-256 incremental para verificar archivos mientras llegan por la red.
public struct StreamingSHA256: Sendable {
    private var hasher = SHA256()

    public init() {}

    public mutating func update(_ data: Data) { hasher.update(data: data) }

    public func finalizeHex() -> String { hasher.finalize().hexString }
}

extension Sequence where Element == UInt8 {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}

extension SHA256Digest {
    var hexString: String { Array(self).hexString }
}
