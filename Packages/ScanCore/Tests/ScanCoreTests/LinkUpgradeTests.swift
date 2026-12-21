import Foundation
import Network
import Testing
@testable import ScanCore

@Suite("Link: own key, heartbeat and requested photos")
struct LinkUpgradeTests {
    final class Store: @unchecked Sendable {
        private let lock = NSLock()
        private var _data: Data?
        var data: Data? { lock.withLock { _data } }
        func save(_ d: Data) { lock.withLock { _data = d } }
    }

    /// The code is only used the first time; with a new code on the Mac, the key stops being valid.
    @Test(.timeLimit(.minutes(1)))
    func theCodeIsUsedOnlyOnce() async throws {
        let store = Store(), root = try TestSupport.temporaryDirectory()
        let (server, endpoint) = try await LiveLinkTests.startServer(root: root, code: "135790", log: .init(), keyring: LinkKeyring(saved: nil) { store.save($0) })
        let first = LiveLink(endpoint: endpoint, pairingCode: "135790", deviceName: "iPhone")
        try await first.connect()
        let key = try #require(await first.issuedKey)
        #expect(!key.isCode && key.secret.count == 32)
        // Photos already go with the new key on this same connection.
        let (folder, _) = try TestSupport.makeSession(at: try TestSupport.temporaryDirectory("phone"), count: 1, bytesPerFrame: 1000)
        #expect(try await first.sync(folder: folder)?.missing == [])
        await first.close()
        server.stop()

        // Another app launch: the keys come from the Keychain.
        let ring = LinkKeyring(saved: store.data) { store.save($0) }
        #expect(ring.deviceCount == 1)
        let (again, endpoint2) = try await LiveLinkTests.startServer(root: root, code: "135790", log: .init(), keyring: ring)
        let second = LiveLink(endpoint: endpoint2, key: key, deviceName: "iPhone")
        #expect(try await second.connect() == "Test Mac")
        #expect(await second.issuedKey == nil, "already had one")
        await second.close()
        again.stop()

        // "Generate a new code" kicks everyone out.
        ring.revokeAll()
        let (fresh, endpoint3) = try await LiveLinkTests.startServer(root: root, code: "222222", log: .init(), keyring: LinkKeyring(saved: store.data) { store.save($0) })
        defer { fresh.stop() }
        let third = LiveLink(endpoint: endpoint3, key: key, deviceName: "iPhone")
        await #expect(performing: { try await third.connect() }, throws: { if case TransferClientError.unknownDevice = $0 { true } else { false } })
    }

    @Test func theKeyringRemembersALimitedNumberOfPhones() {
        let store = Store(), ring = LinkKeyring(saved: nil) { store.save($0) }
        #expect(ring.issue() == nil, "no reserve until the receiver starts")
        var given: [LinkKey] = []
        for i in 0..<(LinkKeyring.maximumDevices + 2) {
            #expect(ring.accepted().count >= LinkKeyring.spares)
            given.append(ring.issue(now: Date(timeIntervalSince1970: Double(i)))!)
        }
        let known = Set(ring.accepted().map(\.identity))
        #expect(ring.deviceCount == LinkKeyring.maximumDevices)
        #expect(!known.contains(given[0].identity) && !known.contains(given[1].identity) && known.contains(given.last!.identity))
        #expect(Set(given.map(\.secret)).count == given.count)
    }

    /// A Mac that goes silent (the network drops without warning): the iPhone notices in seconds, not in half a minute.
    @Test(.timeLimit(.minutes(1)))
    func aSilentMacIsNoticedInSeconds() async throws {
        let (server, endpoint) = try await LiveLinkTests.startServer(root: try TestSupport.temporaryDirectory(), code: "135790", log: .init())
        defer { server.stop() }
        let relay = FreezingRelay(target: endpoint), relayed = try await relay.start()
        defer { relay.stop() }
        let link = LiveLink(endpoint: relayed, pairingCode: "135790", deviceName: "iPhone")
        try await link.connect()
        try await Task.sleep(for: .seconds(3))
        #expect(await link.isConnected, "while the Mac answers it is not cut")
        relay.freeze()
        let start = Date()
        for await _ in link.feedback {}
        let took = Date().timeIntervalSince(start)
        #expect(took > 4 && took < 13, "\(took) s")
        #expect(await !link.isConnected)
    }

    @Test(.timeLimit(.minutes(1)))
    func photoRequestsReachOnlyThePhonesThatUnderstandThem() async throws {
        let log = LiveLinkTests.EventLog()
        let (server, endpoint) = try await LiveLinkTests.startServer(root: try TestSupport.temporaryDirectory(), code: "135790", log: log)
        defer { server.stop() }
        let request = PhotoRequest(sessionID: UUID(), sessionName: "Can", author: "Claude", reason: "the base is not visible",
                                   views: [.init(id: 1, title: "The base", how: "Lay it on its side", azimuthDegrees: 0, elevationDegrees: -80),
                                           .init(id: 2, title: "The nozzle", azimuthDegrees: 90, elevationDegrees: 20)])
        #expect(await server.send(request, images: [Data([1]), Data([2, 2])]) == 0, "with nobody connected")

        // One from the previous version: it greets without `features` and must not receive a message that would cut its
        // connection.
        let old = TransferHello(sessionID: UUID(), sessionName: "", deviceName: "old", fileCount: 0, totalBytes: 0, role: .live, features: nil)
        let (legacy, _) = try await TransferClient.open(endpoint: endpoint, pairingCode: "135790", hello: old)
        defer { legacy.cancel() }
        let link = LiveLink(endpoint: endpoint, pairingCode: "135790", deviceName: "iPhone")
        try await link.connect()
        // `connect` returns with the greeting, an instant before the Mac can send: looking only at `hasLiveConnections` saw
        // the old one.
        #expect(await LiveLinkTests.waitUntil { Set(log.ready) == ["old", "iPhone"] })
        #expect(await server.send(request, images: [Data([1]), Data([2, 2])]) == 1)
        var got = link.photoRequests.makeAsyncIterator()
        let (received, images) = try #require(await got.next())
        #expect(received == request && images == [Data([1]), Data([2, 2])])
        await link.close()
    }

    /// Greetings from the previous version are still understood, and the previous one understands this one's (extra fields,
    /// no new cases).
    @Test func greetingsOfThePreviousVersionStillWork() throws {
        let hello = #"{"hello":{"_0":{"protocolVersion":3,"sessionID":"\#(UUID().uuidString)","sessionName":"a","deviceName":"b","fileCount":0,"totalBytes":0,"role":"live"}}}"#
        guard case .hello(let h) = try JSONDecoder().decode(TransferMessage.self, from: Data(hello.utf8)) else { Issue.record("not a hello"); return }
        #expect(!h.supports(.photos) && h.wantsKey == nil)
        let welcome = try JSONDecoder().decode(TransferMessage.self, from: Data(#"{"welcome":{"accepted":true,"serverName":"Mac"}}"#.utf8))
        #expect(welcome == .welcome(accepted: true, reason: nil, serverName: "Mac"))
    }

    @Test("Each app knows whether the other one is from another version")
    func versions() throws {
        let info: [String: Any] = ["CFBundleShortVersionString": "0.3", "CFBundleVersion": "98", "ScanITCommit": "3ead590+"]
        let mine = try #require(AppVersion(info: info))
        #expect(mine.text == "0.3 (98 · 3ead590+)" && AppVersion(info: [:]) == nil)
        #expect(AppVersion(version: "0.3", build: 98).text == "0.3 (98)", "built without git")
        #expect(AppVersion.difference(of: mine, from: mine) == nil)
        #expect(AppVersion.difference(of: .init(version: "0.3", build: 90), from: mine) == .older)
        #expect(AppVersion.difference(of: .init(version: "0.4", build: 120), from: mine) == .newer)
        #expect(AppVersion.difference(of: nil, from: mine) == .older, "from before they told each other")
        #expect(AppVersion.difference(of: mine, from: nil) == nil, "the command line tools carry no version")
        let greeting = TransferMessage.hello(.init(sessionID: UUID(), sessionName: "", deviceName: "iPhone", fileCount: 0, totalBytes: 0, appVersion: mine))
        #expect(try JSONDecoder().decode(TransferMessage.self, from: JSONEncoder().encode(greeting)) == greeting)
    }

    /// `ShotRecord` and `SessionManifest` keep the field list by hand: a missing one is lost on save without warning (it
    /// happened with `mergedFrom`, and the photos added from another scan disappeared on the next sync).
    @Test func everyFieldSurvivesTheDisk() throws {
        var shot = ShotRecord(index: 1001, frameFile: "frames/1001.heic", sha256: "a", byteCount: 1, ring: .mid)
        shot.mergedFrom = UUID()
        shot.requested = true
        shot.depthAccuracy = "absolute"
        shot.domeTarget = 3
        shot.excluded = true
        shot.exclusionReason = "x"
        var m = SessionManifest(name: "s", captureMode: .heif48, shots: [shot])
        m.complements = UUID()
        m.photoRequest = UUID()
        m.captureFinishedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let back = try ScanJSON.decoder().decode(SessionManifest.self, from: ScanJSON.encoder().encode(m))
        #expect(back.shots[0].mergedFrom == shot.mergedFrom && back.shots[0].requested == true)
        #expect(back.complements == m.complements && back.photoRequest == m.photoRequest)
        // No declared field is left out of what gets written.
        func missing<T: Encodable>(_ v: T) throws -> [String] {
            let written = try JSONSerialization.jsonObject(with: ScanJSON.encoder().encode(v)) as? [String: Any] ?? [:]
            return Mirror(reflecting: v).children.compactMap { c in
                guard let name = c.label, Mirror(reflecting: c.value).displayStyle != .optional || Mirror(reflecting: c.value).children.first != nil else { return nil }
                return written[name] == nil ? name : nil
            }
        }
        #expect(try missing(shot) == [])
        #expect(try missing(m) == [])
        // And a new sync from the iPhone does not wipe out the added photos.
        var phone = SessionManifest(sessionID: m.sessionID, name: "s", captureMode: .heif48)
        phone.shots = [ShotRecord(index: 1, frameFile: "frames/0001.heic", sha256: "b", byteCount: 1, ring: .mid)]
        #expect(back.mergingCapture(from: phone).shots.map(\.index) == [1, 1001])
    }

    @Test func imagesAreSplitOnlyIfTheSizesAddUp() {
        #expect(PhotoRequest.split(Data([1, 2, 3]), sizes: [1, 0, 2]) == [Data([1]), Data(), Data([2, 3])])
        #expect(PhotoRequest.split(Data([1, 2, 3]), sizes: [1, 1]) == nil)
        #expect(PhotoRequest.split(Data([1]), sizes: [2, -1]) == nil)
        #expect(PhotoRequest.split(Data(), sizes: [.max, .max]) == nil)
    }

    @Test func aRequestIsChangedOnlyWhileItWaits() throws {
        let folder = try SessionFolder.create(at: try TestSupport.temporaryDirectory().appending(path: "s"), manifest: SessionManifest(name: "s", captureMode: .heif48))
        let r = PhotoRequest(sessionID: UUID(), sessionName: "s", author: "", reason: "", views: [.init(id: 1, title: "a", azimuthDegrees: 0, elevationDegrees: 0)])
        try r.save(folder)
        #expect(PhotoRequest.load(folder) == r, "the date survives the disk")
        #expect(PhotoRequest.update(folder, id: UUID()) { $0.shotsDone = 1 } == nil, "it is another request")
        #expect(PhotoRequest.update(folder, id: r.id) { $0.status = .declined }?.status == .declined)
        #expect(PhotoRequest.update(folder, id: r.id) { $0.shotsDone = 2 } == nil, "no longer waiting")
    }
}

/// TCP relay that stops passing data without closing anything, like a Wi‑Fi that goes away.
private final class FreezingRelay: @unchecked Sendable {
    private let target: NWEndpoint, queue = DispatchQueue(label: "scanit.tests.freeze"), lock = NSLock()
    private var listener: NWListener?, connections: [NWConnection] = [], frozen = false
    init(target: NWEndpoint) { self.target = target }
    func freeze() { lock.withLock { frozen = true } }

    func start() async throws -> NWEndpoint {
        let l = try NWListener(using: .tcp, on: .any)
        listener = l
        l.newConnectionHandler = { [self] a in
            let b = NWConnection(to: target, using: .tcp)
            lock.withLock { connections += [a, b] }
            a.start(queue: queue); b.start(queue: queue)
            pump(a, b); pump(b, a)
        }
        let ready = AsyncStream<UInt16>.makeStream()
        l.stateUpdateHandler = { [weak l] in if case .ready = $0, let p = l?.port?.rawValue { ready.continuation.yield(p) } }
        l.start(queue: queue)
        var ports = ready.stream.makeAsyncIterator()
        return .hostPort(host: "127.0.0.1", port: .init(rawValue: await ports.next()!)!)
    }

    private func pump(_ a: NWConnection, _ b: NWConnection) {
        a.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [self] data, _, end, error in
            if let data, !data.isEmpty, !lock.withLock({ frozen }) { b.send(content: data, completion: .contentProcessed { _ in }) }
            if end || error != nil { a.cancel(); b.cancel(); return }
            pump(a, b)
        }
    }

    func stop() { listener?.cancel(); lock.withLock { connections }.forEach { $0.cancel() } }
}
