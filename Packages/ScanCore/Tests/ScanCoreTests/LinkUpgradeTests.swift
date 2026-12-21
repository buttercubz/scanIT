import Foundation
import Network
import Testing
@testable import ScanCore

@Suite("Enlace: clave propia, señal de vida y fotos pedidas")
struct LinkUpgradeTests {
    final class Store: @unchecked Sendable {
        private let lock = NSLock()
        private var _data: Data?
        var data: Data? { lock.withLock { _data } }
        func save(_ d: Data) { lock.withLock { _data = d } }
    }

    /// El código solo se usa la primera vez; con un código nuevo en el Mac, la clave deja de valer.
    @Test(.timeLimit(.minutes(1)))
    func theCodeIsUsedOnlyOnce() async throws {
        let store = Store(), root = try TestSupport.temporaryDirectory()
        let (server, endpoint) = try await LiveLinkTests.startServer(root: root, code: "135790", log: .init(), keyring: LinkKeyring(saved: nil) { store.save($0) })
        let first = LiveLink(endpoint: endpoint, pairingCode: "135790", deviceName: "iPhone")
        try await first.connect()
        let key = try #require(await first.issuedKey)
        #expect(!key.isCode && key.secret.count == 32)
        // Las fotos ya van con la clave nueva en esta misma conexión.
        let (folder, _) = try TestSupport.makeSession(at: try TestSupport.temporaryDirectory("phone"), count: 1, bytesPerFrame: 1000)
        #expect(try await first.sync(folder: folder)?.missing == [])
        await first.close()
        server.stop()

        // Otro arranque de la app: las claves salen del Llavero.
        let ring = LinkKeyring(saved: store.data) { store.save($0) }
        #expect(ring.deviceCount == 1)
        let (again, endpoint2) = try await LiveLinkTests.startServer(root: root, code: "135790", log: .init(), keyring: ring)
        let second = LiveLink(endpoint: endpoint2, key: key, deviceName: "iPhone")
        #expect(try await second.connect() == "Mac de pruebas")
        #expect(await second.issuedKey == nil, "ya tenía una")
        await second.close()
        again.stop()

        // «Generar código nuevo» echa a todos.
        ring.revokeAll()
        let (fresh, endpoint3) = try await LiveLinkTests.startServer(root: root, code: "222222", log: .init(), keyring: LinkKeyring(saved: store.data) { store.save($0) })
        defer { fresh.stop() }
        let third = LiveLink(endpoint: endpoint3, key: key, deviceName: "iPhone")
        await #expect(performing: { try await third.connect() }, throws: { if case TransferClientError.unknownDevice = $0 { true } else { false } })
    }

    @Test func theKeyringRemembersALimitedNumberOfPhones() {
        let store = Store(), ring = LinkKeyring(saved: nil) { store.save($0) }
        #expect(ring.issue() == nil, "sin reserva hasta que arranca el receptor")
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

    /// Un Mac que se queda mudo (la red se corta sin avisar): el iPhone lo nota en segundos, no en medio minuto.
    @Test(.timeLimit(.minutes(1)))
    func aSilentMacIsNoticedInSeconds() async throws {
        let (server, endpoint) = try await LiveLinkTests.startServer(root: try TestSupport.temporaryDirectory(), code: "135790", log: .init())
        defer { server.stop() }
        let relay = FreezingRelay(target: endpoint), relayed = try await relay.start()
        defer { relay.stop() }
        let link = LiveLink(endpoint: relayed, pairingCode: "135790", deviceName: "iPhone")
        try await link.connect()
        try await Task.sleep(for: .seconds(3))
        #expect(await link.isConnected, "con el Mac contestando no se corta")
        relay.freeze()
        let start = Date()
        for await _ in link.feedback {}
        let took = Date().timeIntervalSince(start)
        #expect(took > 4 && took < 13, "\(took) s")
        #expect(await !link.isConnected)
    }

    @Test(.timeLimit(.minutes(1)))
    func photoRequestsReachOnlyThePhonesThatUnderstandThem() async throws {
        let (server, endpoint) = try await LiveLinkTests.startServer(root: try TestSupport.temporaryDirectory(), code: "135790", log: .init())
        defer { server.stop() }
        let request = PhotoRequest(sessionID: UUID(), sessionName: "Bote", author: "Claude", reason: "la base no se ve",
                                   views: [.init(id: 1, title: "La base", how: "Túmbalo", azimuthDegrees: 0, elevationDegrees: -80),
                                           .init(id: 2, title: "La boquilla", azimuthDegrees: 90, elevationDegrees: 20)])
        #expect(await server.send(request, images: [Data([1]), Data([2, 2])]) == 0, "sin nadie conectado")

        // Uno de la versión anterior: saluda sin `features` y no debe recibir un mensaje que cortaría su conexión.
        let old = TransferHello(sessionID: UUID(), sessionName: "", deviceName: "viejo", fileCount: 0, totalBytes: 0, role: .live, features: nil)
        let (legacy, _) = try await TransferClient.open(endpoint: endpoint, pairingCode: "135790", hello: old)
        defer { legacy.cancel() }
        let link = LiveLink(endpoint: endpoint, pairingCode: "135790", deviceName: "iPhone")
        try await link.connect()
        #expect(await LiveLinkTests.waitUntil { server.hasLiveConnections })
        #expect(await server.send(request, images: [Data([1]), Data([2, 2])]) == 1)
        var got = link.photoRequests.makeAsyncIterator()
        let (received, images) = try #require(await got.next())
        #expect(received == request && images == [Data([1]), Data([2, 2])])
        await link.close()
    }

    /// Los saludos de la versión anterior se siguen entendiendo, y los de esta los entiende la anterior (campos de más, sin casos nuevos).
    @Test func greetingsOfThePreviousVersionStillWork() throws {
        let hello = #"{"hello":{"_0":{"protocolVersion":3,"sessionID":"\#(UUID().uuidString)","sessionName":"a","deviceName":"b","fileCount":0,"totalBytes":0,"role":"live"}}}"#
        guard case .hello(let h) = try JSONDecoder().decode(TransferMessage.self, from: Data(hello.utf8)) else { Issue.record("no es hello"); return }
        #expect(!h.supports(.photos) && h.wantsKey == nil)
        let welcome = try JSONDecoder().decode(TransferMessage.self, from: Data(#"{"welcome":{"accepted":true,"serverName":"Mac"}}"#.utf8))
        #expect(welcome == .welcome(accepted: true, reason: nil, serverName: "Mac"))
    }

    /// `ShotRecord` y `SessionManifest` llevan la lista de campos a mano: uno que falte se pierde al guardar sin avisar (pasó con
    /// `mergedFrom`, y las fotos sumadas de otro escaneo desaparecían al volver a sincronizar).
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
        // Ningún campo declarado se queda fuera de lo que se escribe.
        func missing<T: Encodable>(_ v: T) throws -> [String] {
            let written = try JSONSerialization.jsonObject(with: ScanJSON.encoder().encode(v)) as? [String: Any] ?? [:]
            return Mirror(reflecting: v).children.compactMap { c in
                guard let name = c.label, Mirror(reflecting: c.value).displayStyle != .optional || Mirror(reflecting: c.value).children.first != nil else { return nil }
                return written[name] == nil ? name : nil
            }
        }
        #expect(try missing(shot) == [])
        #expect(try missing(m) == [])
        // Y una nueva sincronización del iPhone no se lleva por delante las fotos sumadas.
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
        #expect(PhotoRequest.load(folder) == r, "la fecha sobrevive al disco")
        #expect(PhotoRequest.update(folder, id: UUID()) { $0.shotsDone = 1 } == nil, "es otra petición")
        #expect(PhotoRequest.update(folder, id: r.id) { $0.status = .declined }?.status == .declined)
        #expect(PhotoRequest.update(folder, id: r.id) { $0.shotsDone = 2 } == nil, "ya no espera")
    }
}

/// Relé TCP que deja de pasar datos sin cerrar nada, como una Wi‑Fi que se va.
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
