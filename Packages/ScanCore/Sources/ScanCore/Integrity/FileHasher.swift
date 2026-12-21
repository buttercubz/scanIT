import CryptoKit
import Foundation

public enum FileHasher {
    /// SHA-256 in blocks: does not load 5–25 MB photos or large meshes into memory.
    public static func sha256Hex(of url: URL, chunkSize: Int = 1 << 20) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        // Each block read ends up autoreleased: without draining the pool on each iteration, a 1 GB file takes up 1 GB of
        // RAM.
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

/// Incremental SHA-256 to verify files as they arrive over the network.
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
