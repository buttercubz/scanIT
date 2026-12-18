import Foundation

/// Protocolo iPhone → Mac sobre TCP (Wi‑Fi 6), anunciado por Bonjour.
///
/// Trama: `[UInt32 BE longitud cabecera][UInt64 BE longitud carga][cabecera JSON][carga]`.
/// Flujo por conexión: hello → welcome, y por archivo: offer → offerReply(resumeFrom) → chunk… → complete → fileResult.
/// Al final, por una sola conexión: `session.json` (offer/chunk/complete) → finish → finished.
public enum TransferProtocol {
    public static let serviceType = "_scanit._tcp"
    public static let version = 1
    public static let chunkSize = 1 << 20
    public static let maxHeaderBytes = 64 * 1024
    public static let maxPayloadBytes = 8 * 1024 * 1024
    public static let maxFileBytes: Int64 = 1 << 30
}

public struct TransferHello: Codable, Sendable, Equatable {
    public var protocolVersion: Int
    public var sessionID: UUID
    public var sessionName: String
    public var deviceName: String
    public var pairingCode: String
    public var fileCount: Int
    public var totalBytes: Int64

    public init(protocolVersion: Int = TransferProtocol.version, sessionID: UUID, sessionName: String, deviceName: String,
                pairingCode: String, fileCount: Int, totalBytes: Int64) {
        self.protocolVersion = protocolVersion
        self.sessionID = sessionID
        self.sessionName = sessionName
        self.deviceName = deviceName
        self.pairingCode = pairingCode
        self.fileCount = fileCount
        self.totalBytes = totalBytes
    }
}

public enum TransferMessage: Codable, Sendable, Equatable {
    case hello(TransferHello)
    case welcome(accepted: Bool, reason: String?, serverName: String)
    case offer(path: String, size: Int64, sha256: String)
    /// `resumeFrom == size` significa que el Mac ya tiene el archivo verificado.
    case offerReply(path: String, resumeFrom: Int64)
    /// Seguido de `TransferProtocol.chunkSize` bytes de carga como máximo.
    case chunk(path: String, offset: Int64)
    case complete(path: String)
    case fileResult(path: String, ok: Bool, error: String?)
    case finish
    case finished(ok: Bool, missing: [String])
}

// MARK: - Tramas

public enum TransferFraming {
    public static func encode(_ message: TransferMessage, payload: Data = Data()) throws -> Data {
        let header = try JSONEncoder().encode(message)
        var out = Data(capacity: 12 + header.count + payload.count)
        var hl = UInt32(header.count).bigEndian
        var pl = UInt64(payload.count).bigEndian
        withUnsafeBytes(of: &hl) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &pl) { out.append(contentsOf: $0) }
        out.append(header)
        out.append(payload)
        return out
    }
}

/// Decodificador incremental: acepta bytes en cualquier troceado y devuelve mensajes completos.
public struct TransferFrameDecoder: Sendable {
    private var buffer = Data()

    public init() {}

    public var bufferedByteCount: Int { buffer.count }

    public mutating func append(_ data: Data) throws -> [(TransferMessage, Data)] {
        buffer.append(data)
        var out: [(TransferMessage, Data)] = []
        while buffer.count >= 12 {
            let start = buffer.startIndex
            let headerLength = buffer.withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self))) }
            let payloadLength = buffer.withUnsafeBytes { UInt64(bigEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt64.self)) }
            guard headerLength > 0, headerLength <= TransferProtocol.maxHeaderBytes,
                  payloadLength <= UInt64(TransferProtocol.maxPayloadBytes) else {
                throw ScanCoreError.protocolViolation("trama con longitudes no válidas (\(headerLength), \(payloadLength))")
            }
            let total = 12 + headerLength + Int(payloadLength)
            guard buffer.count >= total else { break }
            let header = buffer.subdata(in: start + 12 ..< start + 12 + headerLength)
            let payload = buffer.subdata(in: start + 12 + headerLength ..< start + total)
            let message = try JSONDecoder().decode(TransferMessage.self, from: header)
            out.append((message, payload))
            buffer.removeSubrange(start ..< start + total)
        }
        return out
    }
}

// MARK: - Receptor (Mac)

/// Máquina de estados del receptor para una conexión. No toca la red: recibe un mensaje y devuelve las respuestas.
/// Escribe en `<sessionsRoot>/<sessionID>/` usando archivos `.part` reanudables y solo los publica tras verificar SHA-256.
public final class TransferReceiver {
    public struct Event: Sendable {
        public enum Kind: Sendable {
            case accepted(TransferHello)
            case rejected(String)
            case fileStored(path: String, bytes: Int64)
            case fileFailed(path: String, reason: String)
            case chunk(bytes: Int)
            case sessionCompleted(SessionFolder)
        }

        public var kind: Kind
    }

    public let sessionsRoot: URL
    public let pairingCode: String?
    public let serverName: String
    public private(set) var hello: TransferHello?
    private var offers: [String: (size: Int64, sha256: String)] = [:]
    private var openHandles: [String: FileHandle] = [:]
    private let onEvent: @Sendable (Event) -> Void

    public init(sessionsRoot: URL, pairingCode: String?, serverName: String, onEvent: @escaping @Sendable (Event) -> Void = { _ in }) {
        self.sessionsRoot = sessionsRoot
        self.pairingCode = pairingCode
        self.serverName = serverName
        self.onEvent = onEvent
    }

    deinit {
        for h in openHandles.values { try? h.close() }
    }

    public var sessionFolder: SessionFolder? {
        hello.map { SessionFolder(root: sessionsRoot.appending(path: $0.sessionID.uuidString, directoryHint: .isDirectory)) }
    }

    public func handle(_ message: TransferMessage, payload: Data) throws -> [TransferMessage] {
        switch message {
        case .hello(let h):
            guard h.protocolVersion == TransferProtocol.version else {
                onEvent(.init(kind: .rejected("versión de protocolo \(h.protocolVersion)")))
                return [.welcome(accepted: false, reason: "Versión de protocolo incompatible", serverName: serverName)]
            }
            if let pairingCode, h.pairingCode != pairingCode {
                onEvent(.init(kind: .rejected("código de emparejamiento incorrecto de \(h.deviceName)")))
                return [.welcome(accepted: false, reason: "Código de emparejamiento incorrecto", serverName: serverName)]
            }
            hello = h
            try sessionFolder!.ensureDirectories()
            onEvent(.init(kind: .accepted(h)))
            return [.welcome(accepted: true, reason: nil, serverName: serverName)]

        case .offer(let path, let size, let sha):
            let folder = try requireSession()
            guard size >= 0, size <= TransferProtocol.maxFileBytes else {
                throw ScanCoreError.protocolViolation("tamaño no permitido para \(path)")
            }
            let final = try folder.resolve(path)
            let part = partURL(for: final)
            offers[path] = (size, sha)
            if FileManager.default.fileExists(atPath: final.path),
               (try? FileHasher.sha256Hex(of: final)) == sha {
                return [.offerReply(path: path, resumeFrom: size)]
            }
            var resume: Int64 = 0
            if let attrs = try? FileManager.default.attributesOfItem(atPath: part.path),
               let partSize = (attrs[.size] as? NSNumber)?.int64Value, partSize <= size {
                resume = partSize
            } else {
                try? FileManager.default.removeItem(at: part)
            }
            return [.offerReply(path: path, resumeFrom: resume)]

        case .chunk(let path, let offset):
            let folder = try requireSession()
            guard let offer = offers[path] else { throw ScanCoreError.protocolViolation("chunk sin offer: \(path)") }
            let part = partURL(for: try folder.resolve(path))
            let handle = try openHandle(for: path, part: part)
            let current = try handle.seekToEnd()
            guard UInt64(offset) == current else {
                throw ScanCoreError.protocolViolation("offset \(offset) ≠ \(current) en \(path)")
            }
            guard offset + Int64(payload.count) <= offer.size else {
                throw ScanCoreError.protocolViolation("\(path) excede el tamaño anunciado")
            }
            try handle.write(contentsOf: payload)
            onEvent(.init(kind: .chunk(bytes: payload.count)))
            return []

        case .complete(let path):
            let folder = try requireSession()
            guard let offer = offers[path] else { throw ScanCoreError.protocolViolation("complete sin offer: \(path)") }
            if let h = openHandles.removeValue(forKey: path) { try h.close() }
            let final = try folder.resolve(path)
            let part = partURL(for: final)
            if FileManager.default.fileExists(atPath: final.path), !FileManager.default.fileExists(atPath: part.path),
               (try? FileHasher.sha256Hex(of: final)) == offer.sha256 {
                return [.fileResult(path: path, ok: true, error: nil)] // ya estaba (offerReply == size)
            }
            let actual = (try? FileHasher.sha256Hex(of: part)) ?? ""
            guard actual == offer.sha256 else {
                try? FileManager.default.removeItem(at: part)
                onEvent(.init(kind: .fileFailed(path: path, reason: "SHA-256 distinto")))
                return [.fileResult(path: path, ok: false, error: "SHA-256 distinto")]
            }
            if FileManager.default.fileExists(atPath: final.path) { try FileManager.default.removeItem(at: final) }
            try FileManager.default.moveItem(at: part, to: final)
            onEvent(.init(kind: .fileStored(path: path, bytes: offer.size)))
            return [.fileResult(path: path, ok: true, error: nil)]

        case .finish:
            let folder = try requireSession()
            guard let manifest = try? folder.readManifest() else {
                return [.finished(ok: false, missing: [SessionManifest.fileName])]
            }
            let missing = folder.verifyIntegrity(manifest).map(\.file)
            if missing.isEmpty { onEvent(.init(kind: .sessionCompleted(folder))) }
            return [.finished(ok: missing.isEmpty, missing: missing)]

        case .welcome, .offerReply, .fileResult, .finished:
            throw ScanCoreError.protocolViolation("mensaje inesperado en el receptor")
        }
    }

    private func requireSession() throws -> SessionFolder {
        guard let folder = sessionFolder else { throw ScanCoreError.protocolViolation("falta hello") }
        return folder
    }

    private func partURL(for final: URL) -> URL {
        final.deletingLastPathComponent().appending(path: "." + final.lastPathComponent + ".part")
    }

    private func openHandle(for path: String, part: URL) throws -> FileHandle {
        if let h = openHandles[path] { return h }
        if !FileManager.default.fileExists(atPath: part.path) {
            FileManager.default.createFile(atPath: part.path, contents: nil)
        }
        let h = try FileHandle(forWritingTo: part)
        openHandles[path] = h
        return h
    }
}

// MARK: - Lista de envío (iPhone)

public struct TransferFile: Sendable, Equatable {
    public var path: String
    public var size: Int64
    public var sha256: String
}

public enum TransferPlan {
    /// Archivos a enviar, sin `session.json` (va al final). Incluye máscaras, profundidad y meta si existen.
    public static func files(for folder: SessionFolder, manifest: SessionManifest) throws -> [TransferFile] {
        var files: [TransferFile] = []
        for shot in manifest.shots {
            files.append(TransferFile(path: shot.frameFile, size: shot.byteCount, sha256: shot.sha256))
            for (path, sha) in [(shot.maskFile, shot.maskSHA256), (shot.depthFile, shot.depthSHA256), (shot.metaFile, nil)] {
                guard let path else { continue }
                let url = try folder.resolve(path)
                guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { continue }
                let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                files.append(TransferFile(path: path, size: size, sha256: try sha ?? FileHasher.sha256Hex(of: url)))
            }
        }
        return files
    }
}
