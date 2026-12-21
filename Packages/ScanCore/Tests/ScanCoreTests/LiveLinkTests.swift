import Foundation
import Network
import Testing
@testable import ScanCore

@Suite("Enlace en vivo")
struct LiveLinkTests {
    /// Eventos del servidor recogidos desde cualquier hilo.
    final class EventLog: @unchecked Sendable {
        private let lock = NSLock()
        private var _states: [LiveCaptureState] = []
        private var _previews: [(Data, Int, Int)] = []
        private var _completed = 0
        private var _disconnectedLive = 0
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
                case .rejected(let reason): _rejections.append(reason)
                default: break
                }
            }
        }

        var states: [LiveCaptureState] { lock.withLock { _states } }
        var previews: [(Data, Int, Int)] { lock.withLock { _previews } }
        var completed: Int { lock.withLock { _completed } }
        var disconnectedLive: Int { lock.withLock { _disconnectedLive } }
        var acceptedRoles: [TransferHello.Role?] { lock.withLock { _acceptedRoles } }
        var rejections: [String] { lock.withLock { _rejections } }
        var connectionErrors: [String] { lock.withLock { _connectionErrors } }
        func noteConnectionError(_ m: String) { lock.withLock { _connectionErrors.append(m) } }
    }

    static func startServer(root: URL, code: String, log: EventLog,
                            port fixed: NWEndpoint.Port = .any, keyring: LinkKeyring? = nil) async throws -> (TransferServer, NWEndpoint) {
        let server = TransferServer(sessionsRoot: root, serviceName: "Mac de pruebas", pairingCode: code, keyring: keyring)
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
        let link = LiveLink(endpoint: endpoint, pairingCode: "135790", deviceName: "iPhone de pruebas")
        #expect(try await link.connect() == "Mac de pruebas")
        #expect(server.hasLiveConnections)

        // Canal en vivo: estado y vista previa llegan al Mac.
        try await link.send(state: LiveCaptureState(sessionID: manifest.sessionID, sessionName: manifest.name, shotCount: 3,
                                                    ring: .mid, ringCounts: ["mid": 3], coveredSectors: ["mid": [0, 1, 2]],
                                                    currentSector: 2, opticsLocked: true))
        let jpeg = Data([0xFF, 0xD8, 1, 2, 3, 0xFF, 0xD9])
        await link.sendPreview(jpeg: jpeg, width: 4, height: 3)
        #expect(await Self.waitUntil { log.states.count == 1 && log.previews.count == 1 })
        #expect(log.states.first?.coveredSectors["mid"] == [0, 1, 2])
        #expect(log.previews.first?.0 == jpeg)

        // Primera tanda: las 3 fotos y el manifest.
        let first = try #require(try await link.sync(folder: folder))
        #expect(first.filesSent == 3 && first.shots == 3 && first.missing.isEmpty)
        let received = SessionFolder(root: root.appending(path: manifest.sessionID.uuidString))
        #expect(try received.readManifest().shots.count == 3)
        #expect(await Self.waitUntil { log.completed == 1 })
        // El canal en vivo no crea ninguna carpeta: solo existe la de la sesión.
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).count == 1)

        // El Mac trabaja sobre la sesión mientras el iPhone sigue capturando.
        try received.updateManifest {
            $0.shots[0].excluded = true
            $0.shots[0].exclusionReason = "Excluida a mano"
            $0.calibration = ScaleCalibration(pointA: .init(x: 0, y: 0, z: 0), pointB: .init(x: 0.05, y: 0, z: 0),
                                              measuredMillimeters: 50, factor: 1)
            $0.knownDimensions = [KnownDimension(id: "D1", name: "Alto", kind: .overall, nominalMillimeters: 42,
                                                 toleranceMillimeters: 0.2, anchors: [], axis: "z")]
        }

        // Segunda tanda: solo viaja la foto nueva y lo hecho en el Mac sobrevive.
        try Self.addShot(4, to: folder)
        let second = try #require(try await link.sync(folder: folder))
        #expect(second.filesSent == 1 && second.shots == 4 && second.missing.isEmpty)
        let merged = try received.readManifest()
        #expect(merged.shots.count == 4)
        #expect(merged.shots[0].excluded && merged.shots[0].exclusionReason == "Excluida a mano")
        #expect(merged.calibration?.measuredMillimeters == 50)
        #expect(merged.knownDimensions.map(\.id) == ["D1"])
        #expect(received.verifyIntegrity(merged).isEmpty)

        // Sin cambios: no se reenvía ninguna foto.
        let third = try #require(try await link.sync(folder: folder))
        #expect(third.filesSent == 0 && third.missing.isEmpty)
        #expect(await link.pendingFiles(for: folder) == 0)

        // Si al Mac le desaparece una foto, la tanda lo detecta y la siguiente la repone.
        try FileManager.default.removeItem(at: try received.resolve(manifest.shots[1].frameFile))
        let fourth = try #require(try await link.sync(folder: folder))
        #expect(fourth.missing == [manifest.shots[1].frameFile])
        let fifth = try #require(try await link.sync(folder: folder))
        #expect(fifth.filesSent == 1 && fifth.missing.isEmpty)

        // Del Mac al iPhone.
        server.sendFeedback(LiveFeedback(sessionID: manifest.sessionID, receivedShots: 4, status: "Vista previa 3D con 4 fotos",
                                         hints: ["Falta la base"], coverageWellSeen: 0.8), image: Data([9, 9, 9]))
        var iterator = link.feedback.makeAsyncIterator()
        let feedback = try #require(await iterator.next())
        #expect(feedback.info.receivedShots == 4 && feedback.info.hints == ["Falta la base"])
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

        let intruder = LiveLink(endpoint: endpoint, pairingCode: "222222", deviceName: "intruso")
        let error = await #expect(throws: TransferClientError.self) { try await intruder.connect() }
        guard case .wrongPairingCode? = error else { Issue.record("se esperaba código incorrecto: \(String(describing: error))"); return }
        #expect(await !intruder.isConnected)
        #expect(await Self.waitUntil { log.rejections == ["código de emparejamiento incorrecto"] })
        #expect(log.acceptedRoles.isEmpty) // el intruso no llegó ni a saludar

        let link = LiveLink(endpoint: endpoint, pairingCode: "111111", deviceName: "iPhone")
        try await link.connect()
        server.stop() // el Mac se cierra: el enlace debe enterarse y el flujo de respuestas terminar
        var iterator = link.feedback.makeAsyncIterator()
        #expect(await iterator.next() == nil)
        #expect(await Self.waitUntil { true })
        #expect(await !link.isConnected)
        await #expect(throws: LiveLink.LinkError.self) { try await link.send(state: LiveCaptureState()) }
    }

    /// Tras `PairingGate.maxFailures` códigos erróneos el Mac corta las conexiones antes del handshake: ni el código
    /// bueno entra, así que un acierto durante la pausa no se puede distinguir de un fallo.
    @Test(.timeLimit(.minutes(1)))
    func repeatedWrongCodesPauseTheReceiverBeforeTheHandshake() async throws {
        let log = EventLog()
        let root = try TestSupport.temporaryDirectory()
        let (server, endpoint) = try await Self.startServer(root: root, code: "424242", log: log)
        defer { server.stop() }
        let hello = TransferHello(sessionID: UUID(), sessionName: "", deviceName: "iPhone", fileCount: 0, totalBytes: 0, role: .live)

        // Con el código bueno se negocia la suite ECDHE-PSK y el saludo entra.
        let (good, _) = try await TransferClient.open(endpoint: endpoint, pairingCode: "424242", hello: hello)
        #expect(PairingTLS.negotiatedSuite(of: good.connection) == PairingTLS.cipherSuite)
        good.cancel()

        for attempt in 1...PairingGate.maxFailures {
            let error = await #expect(throws: TransferClientError.self) {
                try await TransferClient.open(endpoint: endpoint, pairingCode: String(format: "%06d", attempt), hello: hello)
            }
            guard case .wrongPairingCode? = error else { Issue.record("intento \(attempt): \(String(describing: error))"); return }
            // El Mac anota el fallo al cerrar su lado del handshake, que puede llegar un instante después.
            #expect(await Self.waitUntil { log.rejections.count == attempt })
        }
        let paused = await #expect(throws: FramedConnection.ConnectionError.self) {
            try await TransferClient.open(endpoint: endpoint, pairingCode: "424242", hello: hello)
        }
        guard case .droppedDuringHandshake? = paused else { Issue.record("en pausa: \(String(describing: paused))"); return }
        #expect(paused?.localizedDescription.contains("espera medio minuto") == true)
        #expect(await Self.waitUntil { log.rejections.last?.contains("en pausa") == true })
    }

    /// Regenerar el código en el Mac deja fuera a un iPhone que ya se había conectado (aunque el receptor nuevo
    /// escuche en el mismo puerto): sin reanudación de sesiones TLS, cada conexión vuelve a demostrar el código.
    @Test(.timeLimit(.minutes(1)))
    func newCodeLocksOutPhonesThatAlreadyConnected() async throws {
        let log = EventLog()
        let root = try TestSupport.temporaryDirectory()
        let (old, endpoint) = try await Self.startServer(root: root, code: "111111", log: log)
        let hello = TransferHello(sessionID: UUID(), sessionName: "", deviceName: "iPhone", fileCount: 0, totalBytes: 0, role: .live)
        let (first, _) = try await TransferClient.open(endpoint: endpoint, pairingCode: "111111", hello: hello)
        first.cancel()
        old.stop()
        guard case .hostPort(_, let port) = endpoint else { Issue.record("sin puerto"); return }
        // El receptor viejo tarda un instante en soltar el puerto.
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
        guard case .wrongPairingCode? = error else { Issue.record("código viejo: \(String(describing: error))"); return }
        let (again, _) = try await TransferClient.open(endpoint: endpoint, pairingCode: "222222", hello: hello)
        again.cancel()
    }

    /// Como lo hace el iPhone: al Mac se llega por su nombre Bonjour, que resuelve a varias direcciones. Un código
    /// erróneo tiene que fallar enseguida y contar como un solo intento en el Mac, no quedarse «conectando».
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
        guard case .wrongPairingCode? = error else { Issue.record("por Bonjour: \(String(describing: error))"); return }
        #expect(Date().timeIntervalSince(started) < 5)
        #expect(await Self.waitUntil { log.rejections.count == 1 })
        try await Task.sleep(for: .milliseconds(300))
        #expect(log.rejections.count == 1, "un intento contó varias veces: \(log.rejections)")

        let (good, server2) = try await TransferClient.open(endpoint: endpoint, pairingCode: "424242", hello: hello)
        #expect(server2 == name)
        good.cancel()
        #expect(log.connectionErrors.isEmpty, "\(log.connectionErrors)")
    }

    @Test func manifestMergeKeepsMacWorkAndTakesCaptureFromPhone() {
        var mac = SessionManifest(name: "Pieza", captureMode: .heif48)
        mac.shots = [
            ShotRecord(index: 1, frameFile: "frames/0001.heic", sha256: "aaa", byteCount: 1, ring: .low, excluded: true, exclusionReason: "Movida"),
            ShotRecord(index: 2, frameFile: "frames/0002.heic", sha256: "bbb", byteCount: 1, ring: .low, excluded: true),
        ]
        mac.preferredScaleSource = .caliper
        mac.notes = "nota"
        var phone = mac
        phone.name = "Pieza renombrada"
        phone.preferredScaleSource = nil
        phone.notes = nil
        phone.shots = [
            ShotRecord(index: 1, frameFile: "frames/0001.heic", sha256: "aaa", byteCount: 1, ring: .low),
            // El índice 2 se deshizo y se repitió en el iPhone: es otra foto, no hereda la exclusión.
            ShotRecord(index: 2, frameFile: "frames/0002.heic", sha256: "ccc", byteCount: 1, ring: .low),
            ShotRecord(index: 3, frameFile: "frames/0003.heic", sha256: "ddd", byteCount: 1, ring: .mid),
        ]
        let merged = mac.mergingCapture(from: phone)
        #expect(merged.name == "Pieza renombrada")
        #expect(merged.shots.map(\.sha256) == ["aaa", "ccc", "ddd"])
        #expect(merged.shots.map(\.excluded) == [true, false, false])
        #expect(merged.shots[0].exclusionReason == "Movida")
        #expect(merged.preferredScaleSource == .caliper && merged.notes == "nota")
    }

    /// «Nuevo escaneo» en el iPhone vuelve a mandar el anterior: lo que se hizo con él en el Mac no se puede perder.
    @Test func resendingAScanKeepsWhatTheMacDidWithIt() {
        var mac = SessionManifest(name: "Pieza", captureMode: .heif48)
        mac.shots = [ShotRecord(index: 1, frameFile: "frames/0001.heic", sha256: "a", byteCount: 1, ring: .low),
                     ShotRecord(index: 2, frameFile: "frames/0002.heic", sha256: "b", byteCount: 1, ring: .low)]
        let phone = mac
        mac.printPrep = PrintPrep()
        mac.printPrep?.exactModel = "M2"
        mac.shots[0].maskFile = "masks/0001_part.tif"
        mac.shots[0].maskSHA256 = "del-mac"
        var added = ShotRecord(index: 1001, frameFile: "frames/1001.heic", sha256: "c", byteCount: 1, depthFile: "depth/1001_depth.tif", ring: .mid)
        added.mergedFrom = UUID()
        mac.shots.append(added)
        mac.depthSource = .truedepth

        var again = phone
        again.shots[0].maskFile = "masks/0001_part.tif"
        again.shots[0].maskSHA256 = "del-iphone"
        again.shots.append(ShotRecord(index: 3, frameFile: "frames/0003.heic", sha256: "d", byteCount: 1, ring: .low))
        let merged = mac.mergingCapture(from: again)
        #expect(merged.printPrep?.exactModel == "M2")
        #expect(merged.shots.map(\.index) == [1, 2, 3, 1001] && merged.depthSource == .truedepth)
        #expect(merged.shots[0].maskSHA256 == "del-mac")
    }

    /// Una foto repetida en el iPhone por salir movida queda fuera aunque el Mac la diera por buena.
    @Test func photosRepeatedOnThePhoneStayOut() {
        var mac = SessionManifest(name: "Pieza", captureMode: .heif48)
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
        #expect(f.images(in: a) == [a] && f.images(in: Data()).isEmpty) // Mac anterior: una sola imagen
        f.imageSizes = [3, 4]
        #expect(f.images(in: both) == [a, b])
        #expect(f.images(in: Data([9]) + both).count == 1) // tamaños que no cuadran: no se parte
        f.imageSizes = [-1, 8]
        #expect(f.images(in: both) == [both])
        // Un Mac o un iPhone sin este campo se entienden igual.
        let old = try JSONDecoder().decode(LiveFeedback.self, from: Data(#"{"receivedShots":2,"hints":[],"flaggedShots":[]}"#.utf8))
        #expect(old.imageSizes == nil)
    }

    /// Dos procesos (la app y el servidor MCP) no se pisan `session.json`.
    @Test func manifestUpdatesWaitForOtherProcesses() async throws {
        let (folder, _) = try TestSupport.makeSession(at: TestSupport.temporaryDirectory(), count: 1, bytesPerFrame: 10)
        let fd = open(folder.root.path, O_RDONLY) // otro que lo tiene cogido
        #expect(flock(fd, LOCK_EX) == 0)
        let done = Task.detached { try folder.updateManifest { $0.notes = "mío" }; return Date() }
        usleep(150_000) // sin soltar el hilo: con la máquina muy cargada, una espera de tarea duraba más que la paciencia del cerrojo
        #expect(try folder.readManifest().notes == nil)
        let released = Date()
        flock(fd, LOCK_UN)
        close(fd)
        #expect(try await done.value >= released && folder.readManifest().notes == "mío")
    }

    /// Quien retiene el cerrojo está parado (una IA suspendida): se sigue sin él, no se cuelga la app.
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
        // Otro contenido y otro tamaño: el caché no puede devolver el SHA antiguo.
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
