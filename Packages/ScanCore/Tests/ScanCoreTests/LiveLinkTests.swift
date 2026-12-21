import Foundation
import Network
import Testing
@testable import ScanCore

@Suite("Live link")
struct LiveLinkTests {
    /// Server events collected from any thread.
    final class EventLog: @unchecked Sendable {
        private let lock = NSLock()
        private var _states: [LiveCaptureState] = []
        private var _previews: [(Data, Int, Int)] = []
        private var _completed = 0
        private var _disconnectedLive = 0
        private var _ready: [String] = []
        private var _acceptedRoles: [TransferHello.Role?] = []
        private var _rejections: [String] = []
        private var _connectionErrors: [String] = []

        func record(_ event: TransferServer.Event) {
            guard case .receiver(let e, _) = event else { return }
            lock.withLock {
                switch e.kind {
                case .liveState(let s): _states.append(s)
                case .livePreview(let jpeg, let w, let h): _previews.append((jpeg, w, h))
                case .sessionCompleted: _completed += 1
                case .accepted(let h): _acceptedRoles.append(h.role)
                case .disconnected(let h): if h?.isLive == true { _disconnectedLive += 1 }
                case .liveReady(let h): _ready.append(h.deviceName)
                case .rejected(let reason): _rejections.append(reason)
                default: break
                }
            }
        }

        var states: [LiveCaptureState] { lock.withLock { _states } }
        var previews: [(Data, Int, Int)] { lock.withLock { _previews } }
        var completed: Int { lock.withLock { _completed } }
        /// Names of the iPhones that can already be sent things.
        var ready: [String] { lock.withLock { _ready } }
        var disconnectedLive: Int { lock.withLock { _disconnectedLive } }
        var acceptedRoles: [TransferHello.Role?] { lock.withLock { _acceptedRoles } }
        var rejections: [String] { lock.withLock { _rejections } }
        var connectionErrors: [String] { lock.withLock { _connectionErrors } }
        func noteConnectionError(_ m: String) { lock.withLock { _connectionErrors.append(m) } }
    }

    static func startServer(root: URL, code: String, log: EventLog,
                            port fixed: NWEndpoint.Port = .any, keyring: LinkKeyring? = nil) async throws -> (TransferServer, NWEndpoint) {
        let server = TransferServer(sessionsRoot: root, serviceName: "Test Mac", pairingCode: code, keyring: keyring)
        let port: UInt16 = try await withCheckedThrowingContinuation { cont in
            let once = Once(cont)
            do {
                try server.start(port: fixed, advertise: false) { event in
                    log.record(event)
                    if case .listening(let p?) = event { once.resume(.success(p)) }
                    if case .stopped(let e) = event { once.resume(.failure(TransferClientError.unexpected(e ?? "parado"))) }
                }
            } catch { once.resume(.failure(error)) }
        }
        return (server, .hostPort(host: "127.0.0.1", port: .init(rawValue: port)!))
    }

    static func waitUntil(_ timeout: TimeInterval = 5, _ condition: @Sendable () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    static func addShot(_ index: Int, to folder: SessionFolder, bytes: Int = 200_000) throws {
        let path = "frames/\(SessionFolder.padded(index)).heic"
        var data = Data(count: bytes)
        data.withUnsafeMutableBytes { raw in
            for i in 0..<raw.count { raw[i] = UInt8(truncatingIfNeeded: i &* 31 &+ index) }
        }
        try data.write(to: try folder.resolve(path))
        try folder.updateManifest {
            $0.shots.append(ShotRecord(index: index, frameFile: path, sha256: FileHasher.sha256Hex(of: data),
                                       byteCount: Int64(bytes), ring: .mid))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func previewStateIncrementalSyncAndFeedback() async throws {
        let log = EventLog()
        let root = try TestSupport.temporaryDirectory()
        let (server, endpoint) = try await Self.startServer(root: root, code: "135790", log: log)
        defer { server.stop() }

        let phone = try TestSupport.temporaryDirectory("phone")
        let (folder, manifest) = try TestSupport.makeSession(at: phone, count: 3, bytesPerFrame: 300_000)
        let link = LiveLink(endpoint: endpoint, pairingCode: "135790", deviceName: "Test iPhone")
        #expect(try await link.connect() == "Test Mac")
        #expect(await Self.waitUntil { server.hasLiveConnections })

        // Live channel: status and preview reach the Mac.
        try await link.send(state: LiveCaptureState(sessionID: manifest.sessionID, sessionName: manifest.name, shotCount: 3,
                                                    ring: .mid, ringCounts: ["mid": 3], coveredSectors: ["mid": [0, 1, 2]],
                                                    currentSector: 2, opticsLocked: true))
        let jpeg = Data([0xFF, 0xD8, 1, 2, 3, 0xFF, 0xD9])
        await link.sendPreview(jpeg: jpeg, width: 4, height: 3)
        #expect(await Self.waitUntil { log.states.count == 1 && log.previews.count == 1 })
        #expect(log.states.first?.coveredSectors["mid"] == [0, 1, 2])
        #expect(log.previews.first?.0 == jpeg)

        // First batch: the 3 photos and the manifest.
        let first = try #require(try await link.sync(folder: folder))
        #expect(first.filesSent == 3 && first.shots == 3 && first.missing.isEmpty)
        let received = SessionFolder(root: root.appending(path: manifest.sessionID.uuidString))
        #expect(try received.readManifest().shots.count == 3)
        #expect(await Self.waitUntil { log.completed == 1 })
        // The live channel does not create any folder: only the session's exists.
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).count == 1)

        // The Mac works on the session while the iPhone keeps capturing.
        try received.updateManifest {
            $0.shots[0].excluded = true
            $0.shots[0].exclusionReason = "Excluded by hand"
            $0.calibration = ScaleCalibration(pointA: .init(x: 0, y: 0, z: 0), pointB: .init(x: 0.05, y: 0, z: 0),
                                              measuredMillimeters: 50, factor: 1)
            $0.knownDimensions = [KnownDimension(id: "D1", name: "Height", kind: .overall, nominalMillimeters: 42,
                                                 toleranceMillimeters: 0.2, anchors: [], axis: "z")]
        }

        // Second batch: only the new photo travels and what was done on the Mac survives.
        try Self.addShot(4, to: folder)
        let second = try #require(try await link.sync(folder: folder))
        #expect(second.filesSent == 1 && second.shots == 4 && second.missing.isEmpty)
        let merged = try received.readManifest()
        #expect(merged.shots.count == 4)
        #expect(merged.shots[0].excluded && merged.shots[0].exclusionReason == "Excluded by hand")
        #expect(merged.calibration?.measuredMillimeters == 50)
        #expect(merged.knownDimensions.map(\.id) == ["D1"])
        #expect(received.verifyIntegrity(merged).isEmpty)

        // No changes: no photo is resent.
        let third = try #require(try await link.sync(folder: folder))
        #expect(third.filesSent == 0 && third.missing.isEmpty)
        #expect(await link.pendingFiles(for: folder) == 0)

        // If a photo goes missing on the Mac, the batch detects it and the next one restores it.
        try FileManager.default.removeItem(at: try received.resolve(manifest.shots[1].frameFile))
        let fourth = try #require(try await link.sync(folder: folder))
        #expect(fourth.missing == [manifest.shots[1].frameFile])
        let fifth = try #require(try await link.sync(folder: folder))
        #expect(fifth.filesSent == 1 && fifth.missing.isEmpty)

        // From the Mac to the iPhone.
        server.sendFeedback(LiveFeedback(sessionID: manifest.sessionID, receivedShots: 4, status: "3D preview with 4 photos",
                                         hints: ["The base is missing"], coverageWellSeen: 0.8), image: Data([9, 9, 9]))
        var iterator = link.feedback.makeAsyncIterator()
        let feedback = try #require(await iterator.next())
        #expect(feedback.info.receivedShots == 4 && feedback.info.hints == ["The base is missing"])
        #expect(feedback.image == Data([9, 9, 9]))

        await link.close()
        #expect(await Self.waitUntil { log.disconnectedLive == 1 })
        #expect(!server.hasLiveConnections)
        #expect(log.acceptedRoles.contains(.live) && log.acceptedRoles.contains(.files))
    }

    @Test(.timeLimit(.minutes(1)))
    func linkRejectsWrongCodeAndReportsDroppedServer() async throws {
        let log = EventLog()
        let root = try TestSupport.temporaryDirectory()
        let (server, endpoint) = try await Self.startServer(root: root, code: "111111", log: log)

        let intruder = LiveLink(endpoint: endpoint, pairingCode: "222222", deviceName: "intruder")
        let error = await #expect(throws: TransferClientError.self) { try await intruder.connect() }
        guard case .wrongPairingCode? = error else { Issue.record("expected wrong code: \(String(describing: error))"); return }
        #expect(await !intruder.isConnected)
        #expect(await Self.waitUntil { log.rejections == ["wrong pairing code"] })
        #expect(log.acceptedRoles.isEmpty) // the intruder never even got to say hello

        let link = LiveLink(endpoint: endpoint, pairingCode: "111111", deviceName: "iPhone")
        try await link.connect()
        server.stop() // the Mac closes: the link must notice and the response stream must end
        var iterator = link.feedback.makeAsyncIterator()
        #expect(await iterator.next() == nil)
        #expect(await Self.waitUntil { true })
        #expect(await !link.isConnected)
        await #expect(throws: LiveLink.LinkError.self) { try await link.send(state: LiveCaptureState()) }
    }

    /// After `PairingGate.maxFailures` wrong codes the Mac cuts connections before the handshake: not even the right code
    /// gets in, so a correct guess during the pause cannot be told apart from a failure.
    @Test(.timeLimit(.minutes(1)))
    func repeatedWrongCodesPauseTheReceiverBeforeTheHandshake() async throws {
        let log = EventLog()
        let root = try TestSupport.temporaryDirectory()
        let (server, endpoint) = try await Self.startServer(root: root, code: "424242", log: log)
        defer { server.stop() }
        let hello = TransferHello(sessionID: UUID(), sessionName: "", deviceName: "iPhone", fileCount: 0, totalBytes: 0, role: .live)

        // With the right code the ECDHE-PSK suite is negotiated and the greeting gets in.
        let (good, _) = try await TransferClient.open(endpoint: endpoint, pairingCode: "424242", hello: hello)
        #expect(PairingTLS.negotiatedSuite(of: good.connection) == PairingTLS.cipherSuite)
        good.cancel()

        for attempt in 1...PairingGate.maxFailures {
            let error = await #expect(throws: TransferClientError.self) {
                try await TransferClient.open(endpoint: endpoint, pairingCode: String(format: "%06d", attempt), hello: hello)
            }
            guard case .wrongPairingCode? = error else { Issue.record("attempt \(attempt): \(String(describing: error))"); return }
            // The Mac records the failure when it closes its side of the handshake, which may arrive an instant later.
            #expect(await Self.waitUntil { log.rejections.count == attempt })
        }
        let paused = await #expect(throws: FramedConnection.ConnectionError.self) {
            try await TransferClient.open(endpoint: endpoint, pairingCode: "424242", hello: hello)
        }
        guard case .droppedDuringHandshake? = paused else { Issue.record("paused: \(String(describing: paused))"); return }
        #expect(paused?.localizedDescription.contains("wait half a minute") == true)
        #expect(await Self.waitUntil { log.rejections.last?.contains("paused") == true })
    }

    /// Regenerating the code on the Mac locks out an iPhone that had already connected (even if the new receiver listens on
    /// the same port): without TLS session resumption, each connection proves the code again.
    @Test(.timeLimit(.minutes(1)))
    func newCodeLocksOutPhonesThatAlreadyConnected() async throws {
        let log = EventLog()
        let root = try TestSupport.temporaryDirectory()
        let (old, endpoint) = try await Self.startServer(root: root, code: "111111", log: log)
        let hello = TransferHello(sessionID: UUID(), sessionName: "", deviceName: "iPhone", fileCount: 0, totalBytes: 0, role: .live)
        let (first, _) = try await TransferClient.open(endpoint: endpoint, pairingCode: "111111", hello: hello)
        first.cancel()
        old.stop()
        guard case .hostPort(_, let port) = endpoint else { Issue.record("no port"); return }
        // The old receiver takes a moment to release the port.
        var restarted: TransferServer?
        for _ in 0..<60 where restarted == nil {
            restarted = try? await Self.startServer(root: root, code: "222222", log: log, port: port).0
            if restarted == nil { try await Task.sleep(for: .milliseconds(50)) }
        }
        let new = try #require(restarted)
        defer { new.stop() }

        let error = await #expect(throws: TransferClientError.self) {
            try await TransferClient.open(endpoint: endpoint, pairingCode: "111111", hello: hello)
        }
        guard case .wrongPairingCode? = error else { Issue.record("old code: \(String(describing: error))"); return }
        let (again, _) = try await TransferClient.open(endpoint: endpoint, pairingCode: "222222", hello: hello)
        again.cancel()
    }

    /// As the iPhone does it: the Mac is reached by its Bonjour name, which resolves to several addresses. A wrong code has
    /// to fail right away and count as a single attempt on the Mac, not stay "connecting".
    @Test(.timeLimit(.minutes(1)))
    func wrongCodeOverBonjourFailsFastAndCountsOnce() async throws {
        let log = EventLog()
        let root = try TestSupport.temporaryDirectory()
        let name = "scanIT tests \(UUID().uuidString.prefix(8))"
        let server = TransferServer(sessionsRoot: root, serviceName: name, pairingCode: "424242")
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            let once = Once(cont)
            do {
                try server.start(advertise: true) { event in
                    log.record(event)
                    if case .listening = event { once.resume(.success(())) }
                    if case .connectionError(let m) = event { log.noteConnectionError(m) }
                }
            } catch { once.resume(.failure(error)) }
        }
        defer { server.stop() }
        let endpoint = NWEndpoint.service(name: name, type: TransferProtocol.serviceType, domain: "local.", interface: nil)
        let hello = TransferHello(sessionID: UUID(), sessionName: "", deviceName: "iPhone", fileCount: 0, totalBytes: 0, role: .live)

        let started = Date()
        let error = await #expect(throws: TransferClientError.self) {
            try await TransferClient.open(endpoint: endpoint, pairingCode: "000000", hello: hello)
        }
        guard case .wrongPairingCode? = error else { Issue.record("via Bonjour: \(String(describing: error))"); return }
        #expect(Date().timeIntervalSince(started) < 5)
        #expect(await Self.waitUntil { log.rejections.count == 1 })
        try await Task.sleep(for: .milliseconds(300))
        #expect(log.rejections.count == 1, "one attempt counted several times: \(log.rejections)")

        let (good, server2) = try await TransferClient.open(endpoint: endpoint, pairingCode: "424242", hello: hello)
        #expect(server2 == name)
        good.cancel()
        #expect(log.connectionErrors.isEmpty, "\(log.connectionErrors)")
    }

    @Test func manifestMergeKeepsMacWorkAndTakesCaptureFromPhone() {
        var mac = SessionManifest(name: "Part", captureMode: .heif48)
        mac.shots = [
            ShotRecord(index: 1, frameFile: "frames/0001.heic", sha256: "aaa", byteCount: 1, ring: .low, excluded: true, exclusionReason: "Blurry"),
            ShotRecord(index: 2, frameFile: "frames/0002.heic", sha256: "bbb", byteCount: 1, ring: .low, excluded: true),
        ]
        mac.preferredScaleSource = .caliper
        mac.notes = "note"
        var phone = mac
        phone.name = "Renamed part"
        phone.preferredScaleSource = nil
        phone.notes = nil
        phone.shots = [
            ShotRecord(index: 1, frameFile: "frames/0001.heic", sha256: "aaa", byteCount: 1, ring: .low),
            // Index 2 was undone and repeated on the iPhone: it is another photo, it does not inherit the exclusion.
            ShotRecord(index: 2, frameFile: "frames/0002.heic", sha256: "ccc", byteCount: 1, ring: .low),
            ShotRecord(index: 3, frameFile: "frames/0003.heic", sha256: "ddd", byteCount: 1, ring: .mid),
        ]
        let merged = mac.mergingCapture(from: phone)
        #expect(merged.name == "Renamed part")
        #expect(merged.shots.map(\.sha256) == ["aaa", "ccc", "ddd"])
        #expect(merged.shots.map(\.excluded) == [true, false, false])
        #expect(merged.shots[0].exclusionReason == "Blurry")
        #expect(merged.preferredScaleSource == .caliper && merged.notes == "note")
    }

    /// "New scan" on the iPhone sends the previous one again: what was done with it on the Mac cannot be lost.
    @Test func resendingAScanKeepsWhatTheMacDidWithIt() {
        var mac = SessionManifest(name: "Part", captureMode: .heif48)
        mac.shots = [ShotRecord(index: 1, frameFile: "frames/0001.heic", sha256: "a", byteCount: 1, ring: .low),
                     ShotRecord(index: 2, frameFile: "frames/0002.heic", sha256: "b", byteCount: 1, ring: .low)]
        let phone = mac
        mac.printPrep = PrintPrep()
        mac.printPrep?.exactModel = "M2"
        mac.shots[0].maskFile = "masks/0001_part.tif"
        mac.shots[0].maskSHA256 = "from-mac"
        var added = ShotRecord(index: 1001, frameFile: "frames/1001.heic", sha256: "c", byteCount: 1, depthFile: "depth/1001_depth.tif", ring: .mid)
        added.mergedFrom = UUID()
        mac.shots.append(added)
        mac.depthSource = .truedepth

        var again = phone
        again.shots[0].maskFile = "masks/0001_part.tif"
        again.shots[0].maskSHA256 = "from-iphone"
        again.shots.append(ShotRecord(index: 3, frameFile: "frames/0003.heic", sha256: "d", byteCount: 1, ring: .low))
        let merged = mac.mergingCapture(from: again)
        #expect(merged.printPrep?.exactModel == "M2")
        #expect(merged.shots.map(\.index) == [1, 2, 3, 1001] && merged.depthSource == .truedepth)
        #expect(merged.shots[0].maskSHA256 == "from-mac")
    }

    /// A photo retaken on the iPhone because it came out blurry stays out even if the Mac considered it good.
    @Test func photosRepeatedOnThePhoneStayOut() {
        var mac = SessionManifest(name: "Part", captureMode: .heif48)
        mac.shots = [ShotRecord(index: 1, frameFile: "frames/0001.heic", sha256: "a", byteCount: 1, ring: .low)]
        var phone = mac
        phone.shots[0].excluded = true
        phone.shots[0].exclusionReason = ShotRecord.repeatedReason
        let merged = mac.mergingCapture(from: phone)
        #expect(merged.shots[0].excluded && merged.shots[0].exclusionReason == ShotRecord.repeatedReason)
        #expect(merged.mergingCapture(from: phone).shots[0].excluded)
    }

    @Test func feedbackCarriesSeveralImages() throws {
        let a = Data([0xFF, 0xD8, 1]), b = Data([0xFF, 0xD8, 2, 3]), both = a + b
        var f = LiveFeedback(receivedShots: 3)
        #expect(f.images(in: a) == [a] && f.images(in: Data()).isEmpty) // previous Mac: a single image
        f.imageSizes = [3, 4]
        #expect(f.images(in: both) == [a, b])
        #expect(f.images(in: Data([9]) + both).count == 1) // sizes that do not add up: not split
        f.imageSizes = [-1, 8]
        #expect(f.images(in: both) == [both])
        // A Mac or an iPhone without this field understand each other all the same.
        let old = try JSONDecoder().decode(LiveFeedback.self, from: Data(#"{"receivedShots":2,"hints":[],"flaggedShots":[]}"#.utf8))
        #expect(old.imageSizes == nil)
    }

    /// Two processes (the app and the MCP server) do not clobber each other's `session.json`.
    @Test func manifestUpdatesWaitForOtherProcesses() async throws {
        let (folder, _) = try TestSupport.makeSession(at: TestSupport.temporaryDirectory(), count: 1, bytesPerFrame: 10)
        let fd = open(folder.root.path, O_RDONLY) // another one holding it
        #expect(flock(fd, LOCK_EX) == 0)
        let done = Task.detached { try folder.updateManifest { $0.notes = "mine" }; return Date() }
        usleep(150_000) // without releasing the thread: with the machine heavily loaded, a task sleep lasted longer than the lock's patience
        #expect(try folder.readManifest().notes == nil)
        let released = Date()
        flock(fd, LOCK_UN)
        close(fd)
        #expect(try await done.value >= released && folder.readManifest().notes == "mine")
    }

    /// Whoever holds the lock is stopped (a suspended AI): proceed without it, the app does not hang.
    @Test func aStoppedProcessDoesNotHangTheApp() throws {
        let (folder, _) = try TestSupport.makeSession(at: TestSupport.temporaryDirectory(), count: 1, bytesPerFrame: 10)
        let fd = open(folder.root.path, O_RDONLY), start = Date()
        defer { close(fd) }
        #expect(flock(fd, LOCK_EX) == 0)
        let value = SessionFolder.exclusively(folder.root, patience: 0.2) { 7 }
        #expect(value == 7 && Date().timeIntervalSince(start) >= 0.2 && Date().timeIntervalSince(start) < 2)
    }

    @Test func verifiedCacheNoticesChangedFiles() throws {
        let dir = try TestSupport.temporaryDirectory()
        let url = dir.appending(path: "a.bin")
        try Data([1, 2, 3]).write(to: url)
        let cache = VerifiedFileCache()
        let first = try cache.sha256(of: url)
        #expect(first == FileHasher.sha256Hex(of: Data([1, 2, 3])))
        #expect(try cache.sha256(of: url) == first)
        // Different content and different size: the cache cannot return the old SHA.
        try Data([1, 2, 3, 4]).write(to: url)
        #expect(try cache.sha256(of: url) == FileHasher.sha256Hex(of: Data([1, 2, 3, 4])))
        try FileManager.default.removeItem(at: url)
        #expect(throws: (any Error).self) { try cache.sha256(of: url) }
    }
}

private final class Once<T: Sendable>: @unchecked Sendable {
    private var c: CheckedContinuation<T, any Error>?
    private let lock = NSLock()
    init(_ c: CheckedContinuation<T, any Error>) { self.c = c }
    func resume(_ r: Result<T, any Error>) {
        lock.lock(); let k = c; c = nil; lock.unlock()
        k?.resume(with: r)
    }
}
