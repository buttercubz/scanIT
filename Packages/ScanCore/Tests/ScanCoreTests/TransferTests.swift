import Foundation
import Network
import Testing
@testable import ScanCore

@Suite("Transferencia Wi‑Fi")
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

    @Test func receiverRejectsWrongPairingCodeAndTraversal() throws {
        let root = try TestSupport.temporaryDirectory()
        let r = TransferReceiver(sessionsRoot: root, pairingCode: "123456", serverName: "Mac")
        let hello = TransferHello(sessionID: UUID(), sessionName: "s", deviceName: "iPhone", pairingCode: "000000", fileCount: 1, totalBytes: 1)
        #expect(try r.handle(.hello(hello), payload: Data()) == [.welcome(accepted: false, reason: "Código de emparejamiento incorrecto", serverName: "Mac")])
        var ok = hello
        ok.pairingCode = "123456"
        #expect(try r.handle(.hello(ok), payload: Data()) == [.welcome(accepted: true, reason: nil, serverName: "Mac")])
        #expect(throws: ScanCoreError.self) { try r.handle(.offer(path: "../../evil", size: 1, sha256: "x"), payload: Data()) }
    }

    @Test func receiverStoresResumesAndVerifies() throws {
        let src = try TestSupport.temporaryDirectory()
        let (folder, manifest) = try TestSupport.makeSession(at: src, count: 2, bytesPerFrame: 3000)
        let root = try TestSupport.temporaryDirectory()
        let r = TransferReceiver(sessionsRoot: root, pairingCode: nil, serverName: "Mac")
        _ = try r.handle(.hello(TransferHello(sessionID: manifest.sessionID, sessionName: "s", deviceName: "i",
                                              pairingCode: "", fileCount: 3, totalBytes: 0)), payload: Data())
        let shot = manifest.shots[0]
        let bytes = try Data(contentsOf: try folder.resolve(shot.frameFile))

        // Primer intento: llega la mitad y se corta.
        #expect(try r.handle(.offer(path: shot.frameFile, size: shot.byteCount, sha256: shot.sha256), payload: Data())
                == [.offerReply(path: shot.frameFile, resumeFrom: 0)])
        _ = try r.handle(.chunk(path: shot.frameFile, offset: 0), payload: bytes.prefix(1000))

        // Reconexión: un receptor nuevo reanuda desde 1000.
        let r2 = TransferReceiver(sessionsRoot: root, pairingCode: nil, serverName: "Mac")
        _ = try r2.handle(.hello(r.hello!), payload: Data())
        #expect(try r2.handle(.offer(path: shot.frameFile, size: shot.byteCount, sha256: shot.sha256), payload: Data())
                == [.offerReply(path: shot.frameFile, resumeFrom: 1000)])
        #expect(throws: ScanCoreError.self) { try r2.handle(.chunk(path: shot.frameFile, offset: 0), payload: Data([1])) }
        _ = try r2.handle(.chunk(path: shot.frameFile, offset: 1000), payload: bytes.suffix(from: 1000))
        #expect(try r2.handle(.complete(path: shot.frameFile), payload: Data()) == [.fileResult(path: shot.frameFile, ok: true, error: nil)])

        // Un archivo corrupto se rechaza.
        let s2 = manifest.shots[1]
        _ = try r2.handle(.offer(path: s2.frameFile, size: s2.byteCount, sha256: s2.sha256), payload: Data())
        _ = try r2.handle(.chunk(path: s2.frameFile, offset: 0), payload: Data(repeating: 0, count: Int(s2.byteCount)))
        #expect(try r2.handle(.complete(path: s2.frameFile), payload: Data()) == [.fileResult(path: s2.frameFile, ok: false, error: "SHA-256 distinto")])

        // Sin manifest la sesión no está completa.
        #expect(try r2.handle(.finish, payload: Data()) == [.finished(ok: false, missing: ["session.json"])])
    }

    @Test(.timeLimit(.minutes(1)))
    func endToEndOverLoopback() async throws {
        let src = try TestSupport.temporaryDirectory()
        var (folder, manifest) = try TestSupport.makeSession(at: src, count: 7, bytesPerFrame: 2_500_000)
        // Una toma con profundidad LiDAR para comprobar que depth/ también viaja.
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

        // Reenvío: todo ya está, no se transfiere de nuevo (resumeFrom == size).
        try await TransferClient.send(folder: folder, to: .hostPort(host: "127.0.0.1", port: .init(rawValue: port)!),
                                      pairingCode: "424242", deviceName: "test") { _ in }

        await #expect(throws: TransferClientError.self) {
            try await TransferClient.send(folder: folder, to: .hostPort(host: "127.0.0.1", port: .init(rawValue: port)!),
                                          pairingCode: "999999", deviceName: "intruso") { _ in }
        }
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
}
