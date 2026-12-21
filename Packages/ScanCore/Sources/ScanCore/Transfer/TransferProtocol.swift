import Foundation

/// iPhone ↔ Mac protocol over TCP (Wi‑Fi), advertised over Bonjour.
///
/// Frame: `[UInt32 BE header length][UInt64 BE payload length][JSON header][payload]`.
///
/// Two kinds of connection, according to `TransferHello.role`:
/// - `files`: hello → welcome, and per file: offer → offerReply(resumeFrom) → chunk… → complete → fileResult.
///   After each batch: `session.json` (offer/chunk/complete) → finish → finished. It serves both to send a whole
///   session and to sync it photo by photo while capturing.
/// - `live`: hello → welcome, and then, without taking turns: the iPhone sends `liveState` and `livePreview` (JPEG in the
///   payload) and the Mac replies whenever it wants with `liveFeedback` (optional JPEG in the payload).
public enum TransferProtocol {
    public static let serviceType = "_scanit._tcp"
    /// v2: live link and incremental sync. v1 was never released.
    /// v3: everything is encrypted with TLS-PSK derived from the code (`PairingTLS`); the code no longer travels in the
    /// greeting. A v2 device and a v3 one never get to greet each other: the TLS handshake fails.
    public static let version = 3
    public static let minimumPeerVersion = 3
    public static let chunkSize = 1 << 20
    public static let maxHeaderBytes = 64 * 1024
    public static let maxPayloadBytes = 8 * 1024 * 1024
    public static let maxFileBytes: Int64 = 1 << 30
}

/// New link features that do not break with the previous version: each device says which ones it understands when greeting
/// and the other uses only those. An unknown message cuts the connection, so without this both apps would have to be
/// updated at once.
public enum LinkFeature: String, Sendable, CaseIterable {
    /// The Mac can request photos (`photoRequest`).
    case photos
    /// Sign of life every few seconds (`ping`/`pong`), to notice a dropout right away.
    case heartbeat

    public static var all: [String] { allCases.map(\.rawValue) }
}

public struct TransferHello: Codable, Sendable, Equatable {
    public var protocolVersion: Int
    public var sessionID: UUID
    public var sessionName: String
    public var deviceName: String
    public var fileCount: Int
    public var totalBytes: Int64
    /// `nil` is equivalent to `.files`.
    public var role: Role?
    /// What this device can do besides the basics (`LinkFeature`); `nil` in earlier versions.
    public var features: [String]?
    /// It has connected with the code and wants an own key for next times.
    public var wantsKey: Bool?
    /// The iPhone's app; `nil` in earlier versions.
    public var appVersion: AppVersion?

    public enum Role: String, Codable, Sendable {
        /// Sending or syncing files of the session `sessionID`.
        case files
        /// Live channel (preview and state); `sessionID` identifies the link, not a session.
        case live
    }

    public init(protocolVersion: Int = TransferProtocol.version, sessionID: UUID, sessionName: String, deviceName: String,
                fileCount: Int, totalBytes: Int64, role: Role? = nil, features: [String]? = LinkFeature.all, wantsKey: Bool? = nil,
                appVersion: AppVersion? = .current) {
        self.protocolVersion = protocolVersion
        self.sessionID = sessionID
        self.sessionName = sessionName
        self.deviceName = deviceName
        self.fileCount = fileCount
        self.totalBytes = totalBytes
        self.role = role
        self.features = features
        self.wantsKey = wantsKey
        self.appVersion = appVersion
    }

    public func supports(_ feature: LinkFeature) -> Bool { features?.contains(feature.rawValue) == true }

    public var isLive: Bool { role == .live }
}

/// What the iPhone tells the Mac while capturing (live channel).
public struct LiveCaptureState: Codable, Sendable, Equatable {
    public var sessionID: UUID?
    public var sessionName: String?
    public var shotCount: Int
    public var ring: CaptureRing
    /// Photos per ring (key: `CaptureRing.rawValue`).
    public var ringCounts: [String: Int]
    /// Yaw sectors already covered per ring.
    public var coveredSectors: [String: [Int]]
    public var sectorsPerRing: Int
    public var currentSector: Int?
    public var elevationDegrees: Double?
    public var opticsLocked: Bool
    public var captureMode: CaptureMode
    public var depthStrategy: DepthStrategy?
    public var autoShutter: Bool
    public var message: String?
    public var messageIsWarning: Bool
    /// Files the iPhone has not been able to upload yet.
    public var pendingUploads: Int
    /// Guided capture: pass in progress (1 normal, 2 flipped…), whether the dome is that of a flipped part, and points
    /// already done.
    public var domePass: Int?
    public var domeFlipped: Bool?
    public var domeCaptured: [Int]?
    /// The user discarded the scan on the iPhone: the Mac moves it to the Trash.
    public var cancelled: Bool?
    /// Photos requested by the Mac: which ones are being taken, how many are done, and whether some have been turned down.
    public var photoRequest: UUID?
    public var photoRequestShots: Int?
    public var photoRequestDeclined: UUID?

    public init(sessionID: UUID? = nil, sessionName: String? = nil, shotCount: Int = 0, ring: CaptureRing = .low,
                ringCounts: [String: Int] = [:], coveredSectors: [String: [Int]] = [:], sectorsPerRing: Int = 24,
                currentSector: Int? = nil, elevationDegrees: Double? = nil, opticsLocked: Bool = false,
                captureMode: CaptureMode = .heif48, depthStrategy: DepthStrategy? = nil, autoShutter: Bool = false,
                message: String? = nil, messageIsWarning: Bool = false, pendingUploads: Int = 0,
                domePass: Int? = nil, domeFlipped: Bool? = nil, domeCaptured: [Int]? = nil, cancelled: Bool? = nil) {
        self.sessionID = sessionID
        self.sessionName = sessionName
        self.shotCount = shotCount
        self.ring = ring
        self.ringCounts = ringCounts
        self.coveredSectors = coveredSectors
        self.sectorsPerRing = sectorsPerRing
        self.currentSector = currentSector
        self.elevationDegrees = elevationDegrees
        self.opticsLocked = opticsLocked
        self.captureMode = captureMode
        self.depthStrategy = depthStrategy
        self.autoShutter = autoShutter
        self.message = message
        self.messageIsWarning = messageIsWarning
        self.pendingUploads = pendingUploads
        self.domePass = domePass
        self.domeFlipped = domeFlipped
        self.domeCaptured = domeCaptured
        self.cancelled = cancelled
    }
}

/// What the Mac sends back to the iPhone: what it has received and what it sees in the preview reconstruction.
public struct LiveFeedback: Codable, Sendable, Equatable {
    public var sessionID: UUID?
    /// Session photos already verified on the Mac.
    public var receivedShots: Int
    /// One-line status ("3D preview with 40 photos…").
    public var status: String?
    /// Recommendations ordered by importance ("The back area is missing…").
    public var hints: [String]
    /// Photos used in the last preview reconstruction.
    public var previewShots: Int?
    /// Fraction of the surface seen by ≥ 3 cameras at a good angle.
    public var coverageWellSeen: Double?
    /// Estimated size of the part (mm) if there is already a metric scale.
    public var sizeMillimeters: [Double]?
    /// Photos the Mac sees as blurry or could not align.
    public var flaggedShots: [Int]
    /// Progress (0…1) of the preview reconstruction in progress.
    public var previewProgress: Double?
    /// The payload carries several images back to back (the part with its colors and the coverage map): how much each one
    /// takes. An earlier iPhone reads only the first.
    public var imageSizes: [Int]?

    public init(sessionID: UUID? = nil, receivedShots: Int = 0, status: String? = nil, hints: [String] = [],
                previewShots: Int? = nil, coverageWellSeen: Double? = nil, sizeMillimeters: [Double]? = nil,
                flaggedShots: [Int] = [], previewProgress: Double? = nil) {
        self.sessionID = sessionID
        self.receivedShots = receivedShots
        self.status = status
        self.hints = hints
        self.previewShots = previewShots
        self.coverageWellSeen = coverageWellSeen
        self.sizeMillimeters = sizeMillimeters
        self.flaggedShots = flaggedShots
        self.previewProgress = previewProgress
    }
}

extension LiveFeedback {
    /// The payload images, separately.
    public func images(in payload: Data) -> [Data] {
        guard let sizes = imageSizes, !sizes.isEmpty, sizes.allSatisfy({ $0 > 0 }), sizes.reduce(0, { $0.addingReportingOverflow($1).partialValue }) == payload.count else {
            return payload.isEmpty ? [] : [payload]
        }
        var at = payload.startIndex
        return sizes.map { n in defer { at += n }; return payload.subdata(in: at..<(at + n)) }
    }
}

public enum TransferMessage: Codable, Sendable, Equatable {
    case hello(TransferHello)
    /// `features`: what the Mac can do (`LinkFeature`). `key`: this iPhone's own key, if it asked for it. `app`: the Mac's app.
    case welcome(accepted: Bool, reason: String?, serverName: String, features: [String]? = nil, key: LinkKey? = nil, app: AppVersion? = nil)
    case offer(path: String, size: Int64, sha256: String)
    /// `resumeFrom == size` means the Mac already has the file verified.
    case offerReply(path: String, resumeFrom: Int64)
    /// Followed by at most `TransferProtocol.chunkSize` bytes of payload.
    case chunk(path: String, offset: Int64)
    case complete(path: String)
    case fileResult(path: String, ok: Bool, error: String?)
    case finish
    case finished(ok: Bool, missing: [String])
    /// Live channel, iPhone → Mac.
    case liveState(LiveCaptureState)
    /// Live channel, iPhone → Mac: JPEG preview frame in the payload.
    case livePreview(sequence: Int, width: Int, height: Int)
    /// Live channel, Mac → iPhone. The payload, if not empty, is a JPEG (render of the preview reconstruction).
    case liveFeedback(LiveFeedback)
    /// Live channel, Mac → iPhone: missing photos, with one image per view in the payload.
    case photoRequest(PhotoRequest, imageSizes: [Int])
    /// Live channel, iPhone → Mac, and the reply with the same number.
    case ping(Int)
    case pong(Int)
}

// MARK: - Frames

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

/// Incremental decoder: accepts bytes in any chunking and returns complete messages.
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
                throw ScanCoreError.protocolViolation("frame with invalid lengths (\(headerLength), \(payloadLength))")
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

// MARK: - Receiver (Mac)

/// Remembers which files have already been verified (size, date and SHA-256) so as not to read them whole again. Without
/// this, syncing a session photo by photo would force recomputing the SHA-256 of all photos on every batch.
public final class VerifiedFileCache: @unchecked Sendable {
    private struct Entry {
        var sha256: String
        var size: Int64
        var modified: Date
    }

    private var entries: [String: Entry] = [:]
    private let lock = NSLock()

    public init() {}

    private static func stamp(_ url: URL) -> (size: Int64, modified: Date)? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value,
              let modified = attrs[.modificationDate] as? Date else { return nil }
        return (size, modified)
    }

    public func record(_ url: URL, sha256: String) {
        guard let s = Self.stamp(url) else { return }
        lock.withLock { entries[url.path] = Entry(sha256: sha256, size: s.size, modified: s.modified) }
    }

    /// SHA-256 of the file: from the cache if it has not changed since it was verified; otherwise, it is computed and
    /// remembered.
    public func sha256(of url: URL) throws -> String {
        if let s = Self.stamp(url), let e = lock.withLock({ entries[url.path] }), e.size == s.size, e.modified == s.modified {
            return e.sha256
        }
        let sha = try FileHasher.sha256Hex(of: url)
        record(url, sha256: sha)
        return sha
    }

    public func forget(_ url: URL) {
        lock.withLock { entries[url.path] = nil }
    }
}

/// Slows down online attempts at guessing the pairing code: after several failed TLS handshakes in a row, `TransferServer`
/// cuts every new connection before the handshake for a while (even with the right code, so as not to confirm a hit). With
/// 6 digits and no brake, trying them all takes minutes.
public final class PairingGate: @unchecked Sendable {
    public static let maxFailures = 5
    public static let window: TimeInterval = 60
    public static let lockout: TimeInterval = 30

    private var failures: [Date] = []
    private var lockedUntil = Date.distantPast
    private var announcedLockout = Date.distantPast
    private let lock = NSLock()

    public init() {}

    public func isLocked(now: Date = Date()) -> Bool { lock.withLock { now < lockedUntil } }

    /// `true` only the first time it is asked in each pause: the iPhone retries every few seconds and there is no need to
    /// log it every time.
    public func shouldAnnounceLockout(now: Date = Date()) -> Bool {
        lock.withLock {
            guard now < lockedUntil, announcedLockout != lockedUntil else { return false }
            announcedLockout = lockedUntil
            return true
        }
    }

    public func recordFailure(now: Date = Date()) {
        lock.withLock {
            failures = failures.filter { now.timeIntervalSince($0) < Self.window } + [now]
            if failures.count >= Self.maxFailures {
                lockedUntil = now.addingTimeInterval(Self.lockout)
                failures = []
            }
        }
    }
}

/// Receiver state machine for one connection. It does not touch the network: it takes a message and returns the replies. It
/// writes to `<sessionsRoot>/<sessionID>/` using resumable `.part` files and only publishes them after verifying SHA-256.
public final class TransferReceiver {
    public struct Event: Sendable {
        public enum Kind: Sendable {
            case accepted(TransferHello)
            case rejected(String)
            case fileStored(path: String, bytes: Int64)
            case fileFailed(path: String, reason: String)
            case chunk(bytes: Int)
            /// The session is complete and verified (at the end of a send or of a sync batch).
            case sessionCompleted(SessionFolder)
            case liveState(LiveCaptureState)
            case livePreview(jpeg: Data, width: Int, height: Int)
            /// The iPhone has been greeted and can now be sent things; at `accepted` it cannot yet (only `TransferServer`
            /// emits it).
            case liveReady(TransferHello)
            /// The connection ended (only `TransferServer` emits it).
            case disconnected(TransferHello?)
        }

        public var kind: Kind
    }

    public let sessionsRoot: URL
    public let serverName: String
    public private(set) var hello: TransferHello?
    private var offers: [String: (size: Int64, sha256: String)] = [:]
    private var openHandles: [String: FileHandle] = [:]
    /// Files whose write failed (e.g. disk full) with the reason returned in `fileResult`.
    private var failedFiles: [String: String] = [:]
    /// Offered ones that are not needed: this Mac's version is kept.
    private var keptFiles: Set<String> = []
    private var directoriesReady = false
    private let verified: VerifiedFileCache
    private let issueKey: @Sendable () -> LinkKey?
    private let onEvent: @Sendable (Event) -> Void

    /// Files open at once per connection (a legitimate client sends one at a time).
    static let maxOpenFiles = 8
    /// Margin that must remain free on the Mac's disk after receiving the session.
    static let freeSpaceReserve: Int64 = 500 * 1024 * 1024

    /// The receiver does not know the code: by the time a message reaches it, the TLS handshake has already proven that the
    /// iPhone has it (see `TransferServer`).
    public init(sessionsRoot: URL, serverName: String, verified: VerifiedFileCache = VerifiedFileCache(),
                issueKey: @escaping @Sendable () -> LinkKey? = { nil }, onEvent: @escaping @Sendable (Event) -> Void = { _ in }) {
        self.sessionsRoot = sessionsRoot
        self.serverName = serverName
        self.verified = verified
        self.issueKey = issueKey
        self.onEvent = onEvent
    }

    deinit {
        for h in openHandles.values { try? h.close() }
    }

    public var sessionFolder: SessionFolder? {
        guard let hello, !hello.isLive else { return nil }
        return SessionFolder(root: sessionsRoot.appending(path: hello.sessionID.uuidString, directoryHint: .isDirectory))
    }

    public func handle(_ message: TransferMessage, payload: Data) throws -> [TransferMessage] {
        switch message {
        case .hello(let h):
            guard (TransferProtocol.minimumPeerVersion...TransferProtocol.version).contains(h.protocolVersion) else {
                onEvent(.init(kind: .rejected("protocol version \(h.protocolVersion)")))
                let which = h.protocolVersion > TransferProtocol.version ? "ReconStudio on the Mac" : "scanIT on the iPhone"
                return [.welcome(accepted: false, reason: "Incompatible versions: update \(which)", serverName: serverName)]
            }
            if !h.isLive, h.totalBytes > 0, let shortfall = missingDiskSpace(for: h) {
                let text = ByteCountFormatter.string(fromByteCount: shortfall, countStyle: .file)
                onEvent(.init(kind: .rejected("there is no space for “\(h.sessionName)” (\(text) short)")))
                return [.welcome(accepted: false, reason: "No space on the Mac: \(text) short", serverName: serverName)]
            }
            hello = h
            onEvent(.init(kind: .accepted(h)))
            return [.welcome(accepted: true, reason: nil, serverName: serverName, features: LinkFeature.all,
                             key: h.isLive && h.wantsKey == true ? issueKey() : nil, app: .current)]

        case .offer(let path, let size, let sha):
            let folder = try requireSession()
            guard size >= 0, size <= TransferProtocol.maxFileBytes else {
                throw ScanCoreError.protocolViolation("size not allowed for \(path)")
            }
            try SessionFolder.validateIncomingPath(path)
            let final = try folder.resolve(path)
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: final.path, isDirectory: &isDirectory), isDirectory.boolValue {
                throw ScanCoreError.invalidPath(path)
            }
            guard openHandles.count < Self.maxOpenFiles else {
                throw ScanCoreError.protocolViolation("too many files open at once")
            }
            failedFiles[path] = nil
            // The folder is created with the first file, not with the hello: a connection that drops right after greeting
            // leaves no empty folders.
            if !directoriesReady {
                try folder.ensureDirectories()
                directoriesReady = true
            }
            let part = partURL(for: final)
            if let stale = openHandles.removeValue(forKey: path) { try? stale.close() }
            offers[path] = (size, sha)
            if FileManager.default.fileExists(atPath: final.path), (try? verified.sha256(of: final)) == sha {
                try? FileManager.default.removeItem(at: part)
                return [.offerReply(path: path, resumeFrom: size)]
            }
            // The mask the Mac redid is worth more than the incoming one (and replacing it halfway through a reconstruction
            // spoils it).
            if keepsOwnMask(path, in: folder) {
                keptFiles.insert(path)
                try? FileManager.default.removeItem(at: part)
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
            guard let offer = offers[path] else { throw ScanCoreError.protocolViolation("chunk without offer: \(path)") }
            if failedFiles[path] != nil { return [] } // already failed: the reason is given when `complete` arrives
            let part = partURL(for: try folder.resolve(path))
            let handle = try openHandle(for: path, part: part)
            let current = try handle.seekToEnd()
            guard offset >= 0, UInt64(offset) == current else {
                throw ScanCoreError.protocolViolation("offset \(offset) ≠ \(current) in \(path)")
            }
            guard offset + Int64(payload.count) <= offer.size else {
                throw ScanCoreError.protocolViolation("\(path) exceeds the announced size")
            }
            do {
                try handle.write(contentsOf: payload)
            } catch {
                // Disk full or gone: the connection is not cut; the iPhone gets the reason in `fileResult`.
                if let h = openHandles.removeValue(forKey: path) { try? h.close() }
                try? FileManager.default.removeItem(at: part)
                let nsError = error as NSError
                let full = nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOSPC)
                    || nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileWriteOutOfSpaceError
                failedFiles[path] = full ? "The Mac ran out of disk space" : "The Mac could not write: \(error.localizedDescription)"
                return []
            }
            onEvent(.init(kind: .chunk(bytes: payload.count)))
            return []

        case .complete(let path):
            let folder = try requireSession()
            guard let offer = offers.removeValue(forKey: path) else { throw ScanCoreError.protocolViolation("complete without offer: \(path)") }
            if let h = openHandles.removeValue(forKey: path) { try h.close() }
            let final = try folder.resolve(path)
            let part = partURL(for: final)
            let fm = FileManager.default
            if let reason = failedFiles.removeValue(forKey: path) {
                try? fm.removeItem(at: part)
                onEvent(.init(kind: .fileFailed(path: path, reason: reason)))
                return [.fileResult(path: path, ok: false, error: reason)]
            }
            if keptFiles.remove(path) != nil { return [.fileResult(path: path, ok: true, error: nil)] }
            if fm.fileExists(atPath: final.path), !fm.fileExists(atPath: part.path),
               (try? verified.sha256(of: final)) == offer.sha256 {
                return [.fileResult(path: path, ok: true, error: nil)] // already there (offerReply == size)
            }
            // An empty file sends no chunk: its `.part` does not exist yet.
            if offer.size == 0, !fm.fileExists(atPath: part.path) { fm.createFile(atPath: part.path, contents: nil) }
            let actual = (try? FileHasher.sha256Hex(of: part)) ?? ""
            guard actual == offer.sha256 else {
                try? fm.removeItem(at: part)
                onEvent(.init(kind: .fileFailed(path: path, reason: "SHA-256 mismatch")))
                return [.fileResult(path: path, ok: false, error: "SHA-256 mismatch")]
            }
            if path == SessionManifest.fileName {
                // Check that this Mac can read it BEFORE publishing it: a manifest from a newer version would leave the
                // session invisible in the library with gigabytes of photos already uploaded.
                let remote: SessionManifest
                do {
                    remote = try ScanJSON.decoder().decode(SessionManifest.self, from: Data(contentsOf: part))
                } catch {
                    try? fm.removeItem(at: part)
                    let reason = "ReconStudio cannot read session.json (\(error.localizedDescription)): update the Mac app"
                    onEvent(.init(kind: .fileFailed(path: path, reason: reason)))
                    return [.fileResult(path: path, ok: false, error: reason)]
                }
                if fm.fileExists(atPath: final.path), (try? folder.readManifest()) != nil {
                    // The Mac already had this session: its calibration, dimensions and excluded photos are kept.
                    try folder.updateManifest { $0 = $0.mergingCapture(from: remote) }
                    try? fm.removeItem(at: part)
                } else {
                    if fm.fileExists(atPath: final.path) { try fm.removeItem(at: final) }
                    try fm.moveItem(at: part, to: final)
                }
            } else {
                if fm.fileExists(atPath: final.path) { try fm.removeItem(at: final) }
                try fm.moveItem(at: part, to: final)
                verified.record(final, sha256: offer.sha256)
            }
            onEvent(.init(kind: .fileStored(path: path, bytes: offer.size)))
            return [.fileResult(path: path, ok: true, error: nil)]

        case .finish:
            let folder = try requireSession()
            guard let manifest = try? folder.readManifest() else {
                return [.finished(ok: false, missing: [SessionManifest.fileName])]
            }
            let missing = folder.verifyIntegrity(manifest, cache: verified).map(\.file)
            if missing.isEmpty { onEvent(.init(kind: .sessionCompleted(folder))) }
            return [.finished(ok: missing.isEmpty, missing: missing)]

        case .liveState(let state):
            guard hello?.isLive == true else { throw ScanCoreError.protocolViolation("liveState outside the live channel") }
            onEvent(.init(kind: .liveState(state)))
            return []

        case .livePreview(_, let width, let height):
            guard hello?.isLive == true else { throw ScanCoreError.protocolViolation("livePreview outside the live channel") }
            if !payload.isEmpty { onEvent(.init(kind: .livePreview(jpeg: payload, width: width, height: height))) }
            return []

        case .ping(let n):
            guard hello?.isLive == true else { throw ScanCoreError.protocolViolation("ping outside the live channel") }
            return [.pong(n)]

        case .welcome, .offerReply, .fileResult, .finished, .liveFeedback, .photoRequest, .pong:
            throw ScanCoreError.protocolViolation("unexpected message at the receiver")
        }
    }

    /// Bytes missing on disk to receive the announced session (subtracting what has already been received); `nil` if it
    /// fits. `path` is the mask of a photo that has not changed, and the one here is the one the Mac's manifest says.
    private func keepsOwnMask(_ path: String, in folder: SessionFolder) -> Bool {
        guard path.hasPrefix("masks/"), let shot = (try? folder.readManifest())?.shots.first(where: { $0.maskFile == path && $0.hasPartMask }),
              let sha = shot.maskSHA256, let mask = try? folder.resolve(path), (try? verified.sha256(of: mask)) == sha,
              let frame = try? folder.resolve(shot.frameFile), (try? verified.sha256(of: frame)) == shot.sha256 else { return false }
        return true
    }

    private func missingDiskSpace(for hello: TransferHello) -> Int64? {
        let fm = FileManager.default
        guard let values = try? sessionsRoot.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let free = values.volumeAvailableCapacityForImportantUsage else { return nil }
        let folder = sessionsRoot.appending(path: hello.sessionID.uuidString, directoryHint: .isDirectory)
        var existing: Int64 = 0
        if let e = fm.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey]) {
            for case let url as URL in e { existing += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        }
        let needed = max(0, hello.totalBytes - existing) + Self.freeSpaceReserve
        return needed > free ? needed - free : nil
    }

    private func requireSession() throws -> SessionFolder {
        guard hello != nil else { throw ScanCoreError.protocolViolation("missing hello") }
        guard let folder = sessionFolder else { throw ScanCoreError.protocolViolation("the live channel does not accept files") }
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

// MARK: - Send list (iPhone)

public struct TransferFile: Sendable, Equatable {
    public var path: String
    public var size: Int64
    public var sha256: String
}

/// What has to be sent from a session: the file list and the exact bytes of `session.json`.
public struct PreparedSession: Sendable {
    public var manifest: SessionManifest
    /// Content of `session.json` that is sent (read only once; consistent with `files`).
    public var manifestData: Data
    public var files: [TransferFile]
}

public enum TransferPlan {
    /// Reads `session.json` only once and prepares the file list (without the manifest, which goes last).
    ///
    /// If a mask, a depth map or a meta appear in the manifest but are no longer on the iPhone, that reference is removed
    /// from the manifest that is sent: they are optional, and leaving it would make the Mac find it missing forever. A
    /// missing photo is indeed an error.
    public static func prepare(_ folder: SessionFolder) throws -> PreparedSession {
        var data = try Data(contentsOf: folder.manifestURL)
        var manifest = try ScanJSON.decoder().decode(SessionManifest.self, from: data)
        var files: [TransferFile] = []
        var changed = false
        let fm = FileManager.default
        func size(_ path: String) -> Int64? {
            guard let url = try? folder.resolve(path), let attrs = try? fm.attributesOfItem(atPath: url.path) else { return nil }
            return (attrs[.size] as? NSNumber)?.int64Value
        }
        for i in manifest.shots.indices {
            let shot = manifest.shots[i]
            guard size(shot.frameFile) != nil else { throw ScanCoreError.missingFile(shot.frameFile) }
            files.append(TransferFile(path: shot.frameFile, size: shot.byteCount, sha256: shot.sha256))
            if let path = shot.maskFile {
                if let bytes = size(path) {
                    files.append(TransferFile(path: path, size: bytes, sha256: try shot.maskSHA256 ?? FileHasher.sha256Hex(of: try folder.resolve(path))))
                } else {
                    manifest.shots[i].maskFile = nil
                    manifest.shots[i].maskSHA256 = nil
                    changed = true
                }
            }
            if let path = shot.depthFile {
                if let bytes = size(path) {
                    files.append(TransferFile(path: path, size: bytes, sha256: try shot.depthSHA256 ?? FileHasher.sha256Hex(of: try folder.resolve(path))))
                } else {
                    manifest.shots[i].depthFile = nil
                    manifest.shots[i].depthSHA256 = nil
                    changed = true
                }
            }
            if let path = shot.metaFile {
                if let bytes = size(path) {
                    files.append(TransferFile(path: path, size: bytes, sha256: try FileHasher.sha256Hex(of: try folder.resolve(path))))
                } else {
                    manifest.shots[i].metaFile = nil
                    changed = true
                }
            }
        }
        if changed { data = try ScanJSON.encoder().encode(manifest) }
        return PreparedSession(manifest: manifest, manifestData: data, files: files)
    }
}
