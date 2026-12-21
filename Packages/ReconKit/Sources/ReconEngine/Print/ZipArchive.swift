import Foundation

/// Minimal ZIP to package a 3MF (OPC container) without external processes or dependencies.
///
/// Only what is needed: entries stored or compressed with DEFLATE, local headers, central directory and end record. No
/// ZIP64: each entry and the whole file must fit in 4 GiB (a 3MF of millions of triangles is still far from that limit).
struct ZipArchive {
    enum Method: UInt16 {
        case stored = 0
        case deflated = 8
    }

    struct Entry {
        var path: String
        var method: Method
        var crc32: UInt32
        var compressedSize: Int
        var uncompressedSize: Int
        var localHeaderOffset: Int
    }

    private(set) var entries: [Entry] = []
    private var body = Data()
    private let dosTime: UInt16
    private let dosDate: UInt16

    init(date: Date = Date()) {
        (dosTime, dosDate) = Self.dosTimestamp(date)
    }

    /// Adds a file. With `compress`, DEFLATE is used only if it actually takes less space (mesh XMLs shrink to ~¼); if
    /// compression fails, it is stored as is: the ZIP is still valid.
    mutating func add(path: String, contents: Data, compress: Bool = true) throws {
        // OPC: names relative, ASCII and without a leading slash (those of the 3MF are; checked just in case).
        guard !path.isEmpty, !path.hasPrefix("/"), path.utf8.count <= Int(UInt16.max),
              path.unicodeScalars.allSatisfy({ $0.isASCII }) else {
            throw PrintExportError.invalidArchivePath(path)
        }
        var method = Method.stored
        var payload = contents
        if compress, contents.count > 64,
           let deflated = try? (contents as NSData).compressed(using: .zlib) as Data, deflated.count < contents.count {
            // Foundation's `.zlib` produces raw DEFLATE (RFC 1951), which is exactly what ZIP method 8 expects.
            method = .deflated
            payload = deflated
        }
        let entry = Entry(path: path, method: method, crc32: CRC32.checksum(contents), compressedSize: payload.count,
                          uncompressedSize: contents.count, localHeaderOffset: body.count)
        try Self.checkFits(entry.compressedSize, entry.uncompressedSize, entry.localHeaderOffset)

        var header = Data()
        header.appendLE(UInt32(0x0403_4B50))
        header.appendLE(Self.versionNeeded)
        header.appendLE(UInt16(0)) // flags: no data descriptor, ASCII names
        header.appendLE(method.rawValue)
        header.appendLE(dosTime)
        header.appendLE(dosDate)
        header.appendLE(entry.crc32)
        header.appendLE(UInt32(entry.compressedSize))
        header.appendLE(UInt32(entry.uncompressedSize))
        header.appendLE(UInt16(path.utf8.count))
        header.appendLE(UInt16(0)) // extra field
        header.append(contentsOf: path.utf8)
        body.append(header)
        body.append(payload)
        entries.append(entry)
    }

    /// Bytes of the whole ZIP: data + central directory + end record.
    func finalized() throws -> Data {
        guard entries.count < Int(UInt16.max) else { throw PrintExportError.archiveTooLarge }
        var central = Data()
        for e in entries {
            central.appendLE(UInt32(0x0201_4B50))
            central.appendLE(Self.versionNeeded) // created by: MS-DOS / 2.0 (no Unix permissions to interpret)
            central.appendLE(Self.versionNeeded)
            central.appendLE(UInt16(0))
            central.appendLE(e.method.rawValue)
            central.appendLE(dosTime)
            central.appendLE(dosDate)
            central.appendLE(e.crc32)
            central.appendLE(UInt32(e.compressedSize))
            central.appendLE(UInt32(e.uncompressedSize))
            central.appendLE(UInt16(e.path.utf8.count))
            central.appendLE(UInt16(0)) // extra
            central.appendLE(UInt16(0)) // comment
            central.appendLE(UInt16(0)) // disk
            central.appendLE(UInt16(0)) // internal attributes
            central.appendLE(UInt32(0)) // external attributes
            central.appendLE(UInt32(e.localHeaderOffset))
            central.append(contentsOf: e.path.utf8)
        }
        try Self.checkFits(central.count, body.count, body.count + central.count)

        var out = body
        out.append(central)
        out.appendLE(UInt32(0x0605_4B50))
        out.appendLE(UInt16(0)) // this disk
        out.appendLE(UInt16(0)) // central directory disk
        out.appendLE(UInt16(entries.count))
        out.appendLE(UInt16(entries.count))
        out.appendLE(UInt32(central.count))
        out.appendLE(UInt32(body.count))
        out.appendLE(UInt16(0)) // comment
        return out
    }

    /// 2.0: the minimum version that supports DEFLATE.
    private static let versionNeeded: UInt16 = 20

    private static func checkFits(_ values: Int...) throws {
        // 0xFFFFFFFF is reserved to signal ZIP64; below it, the value fits in the 32-bit fields.
        if values.contains(where: { $0 >= Int(UInt32.max) }) { throw PrintExportError.archiveTooLarge }
    }

    /// MS-DOS date and time (local time, 2 s resolution; the format does not allow years before 1980).
    static func dosTimestamp(_ date: Date) -> (time: UInt16, date: UInt16) {
        let c = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = min(max((c.year ?? 1980) - 1980, 0), 127)
        let d = UInt16(year) << 9 | UInt16(c.month ?? 1) << 5 | UInt16(c.day ?? 1)
        let t = UInt16(c.hour ?? 0) << 11 | UInt16(c.minute ?? 0) << 5 | UInt16((c.second ?? 0) / 2)
        return (t, d)
    }
}

/// ZIP CRC-32 (reflected polynomial 0xEDB88320), with tables for 8 bytes per step: a 20 MB model takes milliseconds even
/// without optimization.
enum CRC32 {
    /// Eight tables of 256 entries back to back: `table[k * 256 + b]`.
    private static let table: [UInt32] = {
        var t = [UInt32](repeating: 0, count: 8 * 256)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
            t[i] = c
        }
        for k in 1..<8 {
            for i in 0..<256 {
                let prev = t[(k - 1) * 256 + i]
                t[k * 256 + i] = (prev >> 8) ^ t[Int(prev & 0xFF)]
            }
        }
        return t
    }()

    static func checksum(_ data: Data) -> UInt32 {
        data.withUnsafeBytes { checksum($0) }
    }

    static func checksum(_ bytes: UnsafeRawBufferPointer) -> UInt32 {
        table.withUnsafeBufferPointer { t in
            var crc: UInt32 = 0xFFFF_FFFF
            var i = 0
            let n = bytes.count
            while i + 8 <= n {
                let lo = crc ^ (UInt32(bytes[i]) | UInt32(bytes[i + 1]) << 8 | UInt32(bytes[i + 2]) << 16 | UInt32(bytes[i + 3]) << 24)
                crc = t[7 * 256 + Int(lo & 0xFF)] ^ t[6 * 256 + Int((lo >> 8) & 0xFF)]
                    ^ t[5 * 256 + Int((lo >> 16) & 0xFF)] ^ t[4 * 256 + Int(lo >> 24)]
                    ^ t[3 * 256 + Int(bytes[i + 4])] ^ t[2 * 256 + Int(bytes[i + 5])]
                    ^ t[1 * 256 + Int(bytes[i + 6])] ^ t[Int(bytes[i + 7])]
                i += 8
            }
            while i < n {
                crc = t[Int((crc ^ UInt32(bytes[i])) & 0xFF)] ^ (crc >> 8)
                i += 1
            }
            return crc ^ 0xFFFF_FFFF
        }
    }
}

extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
