import Foundation
import Network
import Testing
@testable import ScanCore

@Suite("Wi‑Fi transfer")
struct TransferTests {
    @Test func framingSurvivesArbitraryChunking() throws {
        let messages: [(TransferMessage, Data)] = [
            (.offer(path: "frames/0001.heic", size: 10, sha256: "a"), Data()),
            (.chunk(path: "frames/0001.heic", offset: 0), Data(repeating: 7, count: 10)),
            (.finish, Data()),
        ]
        var stream = Data()
        for (m, p) in messages { stream.append(try TransferFraming.encode(m, payload: p)) }
        for chunkSize in [1, 3, 17, stream.count] {
            var decoder = TransferFrameDecoder()
            var out: [(TransferMessage, Data)] = []
            var i = 0
            while i < stream.count {
                out += try decoder.append(stream.subdata(in: i ..< min(stream.count, i + chunkSize)))
                i += chunkSize
            }
            #expect(out.map(\.0) == messages.map(\.0))
            #expect(out.map(\.1) == messages.map(\.1))
            #expect(decoder.bufferedByteCount == 0)
        }
    }

    @Test func decoderRejectsHugeFrames() {
        var bad = Data()
        var hl = UInt32(10).bigEndian, pl = UInt64(1 << 40).bigEndian
        withUnsafeBytes(of: &hl) { bad.append(contentsOf: $0) }
        withUnsafeBytes(of: &pl) { bad.append(contentsOf: $0) }
        var decoder = TransferFrameDecoder()
        #expect(throws: ScanCoreError.self) { try decoder.append(bad) }
    }

    @Test func receiverRejectsOldPeersAndTraversal() throws {
        let root = try TestSupport.temporaryDirectory()
        let r = TransferReceiver(sessionsRoot: root, serverName: "Mac")
        // A v2 iPhone would not get to say hello (without TLS the handshake fails), but if it did it is asked to update.
        var hello = TransferHello(protocolVersion: 2, sessionID: UUID(), sessionName: "s", deviceName: "iPhone",
                                  fileCount: 1, totalBytes: 1)
        guard case .welcome(false, let reason?, _, _, _, _)? = try r.handle(.hello(hello), payload: Data()).first else {
            Issue.record("expected a rejection"); return
        }
        #expect(reason.contains("update scanIT on the iPhone"))
        hello.protocolVersion = TransferProtocol.version
        #expect(try r.handle(.hello(hello), payload: Data()) == [.welcome(accepted: true, reason: nil, serverName: "Mac", features: LinkFeature.all)])
        #expect(throws: ScanCoreError.self) { try r.handle(.offer(path: "../../evil", size: 1, sha256: "x"), payload: Data()) }
    }

    @Test func pairingKeyDependsOnlyOnTheCode() {
        func bytes(_ code: String) -> Data { PairingTLS.key(for: code).withUnsafeBytes { Data($0) } }
        #expect(bytes("123456").count == 32)
        #expect(bytes("123456") == bytes("123456"))
        #expect(bytes("123456") != bytes("123457"))
    }

    @Test func receiverStoresResumesAndVerifies() throws {
        let src = try TestSupport.temporaryDirectory()
        let (folder, manifest) = try TestSupport.makeSession(at: src, count: 2, bytesPerFrame: 3000)
        let root = try TestSupport.temporaryDirectory()
        let r = TransferReceiver(sessionsRoot: root, serverName: "Mac")
        _ = try r.handle(.hello(TransferHello(sessionID: manifest.sessionID, sessionName: "s", deviceName: "i",
                                              fileCount: 3, totalBytes: 0)), payload: Data())
        let shot = manifest.shots[0]
        let bytes = try Data(contentsOf: try folder.resolve(shot.frameFile))

        // First attempt: half arrives and it is cut.
        #expect(try r.handle(.offer(path: shot.frameFile, size: shot.byteCount, sha256: shot.sha256), payload: Data())
                == [.offerReply(path: shot.frameFile, resumeFrom: 0)])
        _ = try r.handle(.chunk(path: shot.frameFile, offset: 0), payload: bytes.prefix(1000))

        // Reconnection: a new receiver resumes from 1000.
        let r2 = TransferReceiver(sessionsRoot: root, serverName: "Mac")
        _ = try r2.handle(.hello(r.hello!), payload: Data())
        #expect(try r2.handle(.offer(path: shot.frameFile, size: shot.byteCount, sha256: shot.sha256), payload: Data())
                == [.offerReply(path: shot.frameFile, resumeFrom: 1000)])
        #expect(throws: ScanCoreError.self) { try r2.handle(.chunk(path: shot.frameFile, offset: 0), payload: Data([1])) }
        _ = try r2.handle(.chunk(path: shot.frameFile, offset: 1000), payload: bytes.suffix(from: 1000))
        #expect(try r2.handle(.complete(path: shot.frameFile), payload: Data()) == [.fileResult(path: shot.frameFile, ok: true, error: nil)])

        // A corrupt file is rejected.
        let s2 = manifest.shots[1]
        _ = try r2.handle(.offer(path: s2.frameFile, size: s2.byteCount, sha256: s2.sha256), payload: Data())
        _ = try r2.handle(.chunk(path: s2.frameFile, offset: 0), payload: Data(repeating: 0, count: Int(s2.byteCount)))
        #expect(try r2.handle(.complete(path: s2.frameFile), payload: Data()) == [.fileResult(path: s2.frameFile, ok: false, error: "SHA-256 mismatch")])

        // Without a manifest the session is not complete.
        #expect(try r2.handle(.finish, payload: Data()) == [.finished(ok: false, missing: ["session.json"])])
    }

    @Test(.timeLimit(.minutes(1)))
    func endToEndOverLoopback() async throws {
        let src = try TestSupport.temporaryDirectory()
        var (folder, manifest) = try TestSupport.makeSession(at: src, count: 7, bytesPerFrame: 2_500_000)
        // A shot with LiDAR depth to check that depth/ also travels.
        let depthPath = SessionFolder.depthFileName(index: 1)
        try AuxiliaryImageIO.writeDepthTIFF(values: [Float](repeating: 0.4, count: 64 * 48), width: 64, height: 48,
                                            to: try folder.resolve(depthPath))
        manifest.shots[0].depthFile = depthPath
        manifest.shots[0].depthSHA256 = try FileHasher.sha256Hex(of: try folder.resolve(depthPath))
        try folder.writeManifest(manifest)

        let root = try TestSupport.temporaryDirectory()
        let server = TransferServer(sessionsRoot: root, serviceName: "scanIT tests", pairingCode: "424242")
        let port: UInt16 = try await withCheckedThrowingContinuation { cont in
            let once = OnceBox(cont)
            do {
                try server.start(advertise: false) { event in
                    if case .listening(let p?) = event { once.resume(.success(p)) }
                    if case .stopped(let e) = event { once.resume(.failure(TransferClientError.unexpected(e ?? "parado"))) }
                }
            } catch { once.resume(.failure(error)) }
        }
        defer { server.stop() }

        let last = ProgressBox()
        try await TransferClient.send(folder: folder, to: .hostPort(host: "127.0.0.1", port: .init(rawValue: port)!),
                                      pairingCode: "424242", deviceName: "test", parallelism: 3) { last.value = $0 }
        let received = SessionFolder(root: root.appending(path: manifest.sessionID.uuidString))
        let got = try received.readManifest()
        #expect(try Data(contentsOf: received.manifestURL) == Data(contentsOf: folder.manifestURL))
        #expect(got.shots.map(\.sha256) == manifest.shots.map(\.sha256))
        #expect(received.verifyIntegrity(got).isEmpty)
        #expect(last.value?.bytesSent == last.value?.totalBytes)
        #expect(last.value?.filesDone == last.value?.totalFiles)

        // Resend: everything is already there, nothing is transferred again (resumeFrom == size).
        try await TransferClient.send(folder: folder, to: .hostPort(host: "127.0.0.1", port: .init(rawValue: port)!),
                                      pairingCode: "424242", deviceName: "test") { _ in }

        // With another code the TLS handshake fails and the iPhone explains it as is (not as a network failure).
        let error = await #expect(throws: TransferClientError.self) {
            try await TransferClient.send(folder: folder, to: .hostPort(host: "127.0.0.1", port: .init(rawValue: port)!),
                                          pairingCode: "999999", deviceName: "intruder") { _ in }
        }
        guard case .wrongPairingCode? = error else { Issue.record("expected wrong code: \(String(describing: error))"); return }
        #expect(error?.localizedDescription.hasPrefix("Wrong pairing code") == true)
    }

    /// What someone on the same Wi‑Fi would see: neither the session name, nor the paths, nor the content of the photos.
    @Test(.timeLimit(.minutes(1)))
    func nothingTravelsInClearText() async throws {
        let src = try TestSupport.temporaryDirectory()
        let (folder, manifest) = try TestSupport.makeSession(at: src, count: 3, bytesPerFrame: 400_000)
        try folder.updateManifest { $0.name = "Secret part 7Q" }
        let root = try TestSupport.temporaryDirectory()
        let server = TransferServer(sessionsRoot: root, serviceName: "scanIT tests", pairingCode: "424242")
        let port: UInt16 = try await withCheckedThrowingContinuation { cont in
            let once = OnceBox(cont)
            do {
                try server.start(advertise: false) { event in
                    if case .listening(let p?) = event { once.resume(.success(p)) }
                }
            } catch { once.resume(.failure(error)) }
        }
        defer { server.stop() }
        let tap = TapRelay(target: .hostPort(host: "127.0.0.1", port: .init(rawValue: port)!))
        let relayed = try await tap.start()
        defer { tap.stop() }

        try await TransferClient.send(folder: folder, to: relayed, pairingCode: "424242", deviceName: "Ana's iPhone") { _ in }
        let received = SessionFolder(root: root.appending(path: manifest.sessionID.uuidString))
        #expect(try received.readManifest().name == "Secret part 7Q")

        let wire = tap.captured
        #expect(wire.count > 3 * 400_000) // everything went through the relay
        for secret in ["Secret part", "Ana's iPhone", manifest.shots[0].frameFile, manifest.shots[0].sha256, "424242", "offer"] {
            #expect(wire.range(of: Data(secret.utf8)) == nil, "“\(secret)” travels unencrypted")
        }
        let photo = try Data(contentsOf: try folder.resolve(manifest.shots[1].frameFile))
        #expect(wire.range(of: photo.subdata(in: 1000..<1064)) == nil, "the bytes of a photo travel unencrypted")
    }
}

/// TCP relay that copies everything passing between the two ends.
private final class TapRelay: @unchecked Sendable {
    private let target: NWEndpoint
    private let queue = DispatchQueue(label: "scanit.tests.tap")
    private let lock = NSLock()
    private var listener: NWListener?
    private var bytes = Data()
    private var connections: [NWConnection] = []

    init(target: NWEndpoint) { self.target = target }

    var captured: Data { lock.withLock { bytes } }

    func start() async throws -> NWEndpoint {
        let listener = try NWListener(using: .tcp, on: .any)
        self.listener = listener
        let port: UInt16 = try await withCheckedThrowingContinuation { cont in
            let once = OnceBox(cont)
            listener.stateUpdateHandler = { [weak listener] state in
                if case .ready = state, let p = listener?.port?.rawValue { once.resume(.success(p)) }
                if case .failed(let e) = state { once.resume(.failure(e)) }
            }
            listener.newConnectionHandler = { [self] inbound in
                let outbound = NWConnection(to: target, using: .tcp)
                lock.withLock { connections += [inbound, outbound] }
                inbound.start(queue: queue)
                outbound.start(queue: queue)
                pump(from: inbound, to: outbound)
                pump(from: outbound, to: inbound)
            }
            listener.start(queue: queue)
        }
        return .hostPort(host: "127.0.0.1", port: .init(rawValue: port)!)
    }

    private func pump(from a: NWConnection, to b: NWConnection) {
        a.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [self] data, _, complete, error in
            if let data, !data.isEmpty {
                lock.withLock { bytes.append(data) }
                b.send(content: data, completion: .contentProcessed { _ in })
            }
            if complete || error != nil {
                a.cancel()
                b.cancel()
                return
            }
            pump(from: a, to: b)
        }
    }

    func stop() {
        listener?.cancel()
        lock.withLock { connections }.forEach { $0.cancel() }
    }
}

private final class OnceBox<T: Sendable>: @unchecked Sendable {
    private var c: CheckedContinuation<T, any Error>?
    private let lock = NSLock()
    init(_ c: CheckedContinuation<T, any Error>) { self.c = c }
    func resume(_ r: Result<T, any Error>) {
        lock.lock(); let k = c; c = nil; lock.unlock()
        k?.resume(with: r)
    }
}

private final class ProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: TransferProgress?
    var value: TransferProgress? {
        get { lock.lock(); defer { lock.unlock() }; return _value }
        set { lock.lock(); _value = newValue; lock.unlock() }
    }

    /// The Mac redoes the masks: when the scan is sent again, the iPhone does not overwrite the Mac's ones.
    @Test func theMacKeepsItsOwnMasks() throws {
        let root = try TestSupport.temporaryDirectory(), id = UUID()
        var manifest = SessionManifest(name: "P", captureMode: .heif48)
        manifest.sessionID = id
        let folder = try SessionFolder.create(at: root.appending(path: id.uuidString), manifest: manifest)
        let frame = Data([1, 2, 3]), mine = Data([7, 7]), theirs = Data([8, 8, 8]), path = "masks/0001_part.tif"
        try frame.write(to: folder.resolve("frames/0001.heic"))
        try mine.write(to: folder.resolve(path))
        var shot = ShotRecord(index: 1, frameFile: "frames/0001.heic", sha256: FileHasher.sha256Hex(of: frame), byteCount: 3, maskFile: path, ring: .low)
        shot.maskSHA256 = FileHasher.sha256Hex(of: mine)
        manifest.shots = [shot]
        try folder.writeManifest(manifest)

        let r = TransferReceiver(sessionsRoot: root, serverName: "Mac")
        _ = try r.handle(.hello(TransferHello(sessionID: id, sessionName: "P", deviceName: "iPhone", fileCount: 1, totalBytes: 3)), payload: Data())
        let offer = TransferMessage.offer(path: path, size: 3, sha256: FileHasher.sha256Hex(of: theirs))
        #expect(try r.handle(offer, payload: Data()) == [.offerReply(path: path, resumeFrom: 3)])
        #expect(try r.handle(.complete(path: path), payload: Data()) == [.fileResult(path: path, ok: true, error: nil)])
        #expect(try Data(contentsOf: folder.resolve(path)) == mine)
        // If the photo is a different one (it was retaken), its mask is replaced.
        try Data([4, 5, 6]).write(to: folder.resolve("frames/0001.heic"))
        #expect(try r.handle(offer, payload: Data()) == [.offerReply(path: path, resumeFrom: 0)])
    }
}
