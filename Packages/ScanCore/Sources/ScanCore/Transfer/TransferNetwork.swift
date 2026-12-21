import CryptoKit
import Foundation
import Network
import Security

/// Cifrado del enlace iPhone ↔ Mac: TLS 1.2 con una clave precompartida (PSK). La primera vez ambos la derivan del código de
/// emparejamiento, que nunca viaja por la red: si no coincide, el handshake falla y no se intercambia nada. Después se usa la
/// clave propia de cada iPhone (`LinkKey`).
///
/// Suite `TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256` (RFC 7905). La parte ECDHE hace que grabar el tráfico
/// no baste para probar códigos sin conexión: el atacante tiene que hacerse pasar por el Mac y lograr que el
/// iPhone se le conecte. Ese ataque activo sí puede recorrer el millón de códigos en segundos, porque 6 dígitos
/// son poca entropía: por eso el código solo se usa la primera vez; ver el README ("Enlace en vivo").
public enum PairingTLS {
    public static let cipherSuite: UInt16 = 0xCCAC
    /// Clave de 32 bytes a partir del código (ver `LinkKey.code`).
    public static func key(for pairingCode: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(pairingCode.utf8)),
                               salt: Data("scanIT enlace iPhone-Mac".utf8), info: Data("TLS-PSK v3".utf8), outputByteCount: 32)
    }

    /// El receptor da todas las que acepta; quien se conecta, solo la suya.
    static func options(keys: [LinkKey]) -> NWProtocolTLS.Options {
        let tls = NWProtocolTLS.Options()
        let o = tls.securityProtocolOptions
        for k in keys {
            let psk = k.secret.withUnsafeBytes { DispatchData(bytes: $0) }
            let id = Data(k.identity.utf8).withUnsafeBytes { DispatchData(bytes: $0) }
            sec_protocol_options_add_pre_shared_key(o, psk as __DispatchData, id as __DispatchData)
        }
        sec_protocol_options_append_tls_ciphersuite(o, tls_ciphersuite_t(rawValue: cipherSuite)!)
        // Las suites PSK de Network.framework son de TLS 1.2: se fija para que no dependa de la versión del sistema.
        sec_protocol_options_set_min_tls_protocol_version(o, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(o, .TLSv12)
        // Sin reanudación de sesiones: una sesión reanudada no vuelve a usar la PSK, así que un iPhone que ya se
        // conectó entraría con un código viejo (o erróneo) después de que el Mac genere uno nuevo.
        sec_protocol_options_set_tls_resumption_enabled(o, false)
        sec_protocol_options_set_tls_tickets_enabled(o, false)
        return tls
    }

    /// Errores con los que termina el handshake cuando las dos claves no coinciden (visto en cada extremo:
    /// el cliente recibe la alerta `bad_record_mac`, el servidor la detecta al validar el `Finished`).
    static let wrongKeyStatuses: Set<OSStatus> = [errSSLPeerBadRecordMac, errSSLBadRecordMac,
                                                  errSSLPeerDecryptionFail, errSSLDecryptionFail]

    /// Suite negociada en una conexión lista (para tests y diagnóstico).
    public static func negotiatedSuite(of connection: NWConnection) -> UInt16? {
        guard let meta = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else { return nil }
        return sec_protocol_metadata_get_negotiated_tls_ciphersuite(meta.securityProtocolMetadata).rawValue
    }
}

extension NWParameters {
    /// Conexión cifrada con el código de emparejamiento o la clave del iPhone (receptor del Mac y clientes del iPhone).
    /// No hay variante sin cifrar: los tests también van por TLS.
    static func scanit(keys: [LinkKey], peerToPeer: Bool = true) -> NWParameters {
        let params = NWParameters(tls: PairingTLS.options(keys: keys), tcp: scanitTCP())
        params.includePeerToPeer = peerToPeer
        return params
    }

    /// Sin TLS ni código: para buscar Macs por Bonjour (`NWBrowser`) y para averiguar a qué dirección conectar
    /// (`TransferClient.locate`, que no llega a enviar nada).
    public static func scanitDiscovery(peerToPeer: Bool = true) -> NWParameters {
        let params = NWParameters(tls: nil, tcp: scanitTCP())
        params.includePeerToPeer = peerToPeer
        return params
    }

    /// TCP sin Nagle (el protocolo es de mensajes cortos pregunta/respuesta: con Nagle cada archivo pequeño
    /// esperaba un ACK retrasado) y con keepalive para detectar en segundos un Mac dormido o un iPhone bloqueado.
    private static func scanitTCP() -> NWProtocolTCP.Options {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3
        return tcp
    }
}

/// Conexión TCP con tramas de `TransferProtocol` y API async.
/// Admite un único lector; los envíos pueden hacerse desde varias tareas (cada trama sale entera y en orden).
public final class FramedConnection: @unchecked Sendable {
    public let connection: NWConnection
    private let queue: DispatchQueue
    private var decoder = TransferFrameDecoder()
    private var pending: [(TransferMessage, Data)] = []

    public enum ConnectionError: Error, LocalizedError {
        case closed
        case failed(String)
        /// El handshake TLS falló porque cada extremo derivó una clave distinta: el código no coincide.
        case wrongPairingCode
        /// El Mac no conoce la clave de este iPhone (se generó un código nuevo, o es otro Mac con el mismo nombre).
        case unknownDevice
        /// El otro extremo cortó la conexión antes de terminar el handshake. El Mac lo hace mientras está en
        /// pausa tras varios códigos erróneos.
        case droppedDuringHandshake
        /// Fallo TLS que no es un código erróneo (p. ej. el otro equipo usa una versión de scanIT sin cifrado).
        case secureChannel(OSStatus)

        public var errorDescription: String? {
            switch self {
            case .closed: "La conexión se cerró"
            case .failed(let m): "Fallo de conexión: \(m)"
            case .wrongPairingCode: "Código de emparejamiento incorrecto"
            case .unknownDevice: "El Mac no reconoce este iPhone"
            case .droppedDuringHandshake:
                "El Mac cortó la conexión antes de comprobar el código. Si se probaron varios códigos erróneos, espera medio minuto"
            case .secureChannel(let status):
                "No se pudo cifrar la conexión (TLS \(status)): comprueba que scanIT y ReconStudio estén actualizados"
            }
        }

        /// Los fallos del handshake se dan por definitivos aunque Network los notifique como `.waiting`:
        /// reintentar con la misma clave no va a funcionar.
        static func handshake(_ error: NWError) -> ConnectionError? {
            switch error {
            case .tls(let status):
                if PairingTLS.wrongKeyStatuses.contains(status) {
                    .wrongPairingCode
                } else if status == errSSLUnknownPSKIdentity {
                    .unknownDevice
                } else if [errSSLClosedGraceful, errSSLClosedAbort, errSSLClosedNoNotify].contains(status) {
                    .droppedDuringHandshake
                } else {
                    .secureChannel(status)
                }
            case .posix(.ECONNRESET): .droppedDuringHandshake
            default: nil
            }
        }
    }

    public init(connection: NWConnection, label: String = "scanit.transfer") {
        self.connection = connection
        self.queue = DispatchQueue(label: label)
    }

    convenience init(endpoint: NWEndpoint, key: LinkKey) {
        self.init(connection: NWConnection(to: endpoint, using: .scanit(keys: [key])))
    }

    /// Avisa (`true`/`false`) cuando la red deja de servir para esta conexión o vuelve: se sabe al momento, mucho antes de que
    /// falle un envío.
    func onViability(_ handler: @escaping @Sendable (Bool) -> Void) { connection.viabilityUpdateHandler = handler }

    /// Arranca la conexión y espera a que esté lista (handshake TLS incluido).
    ///
    /// El estado `.waiting` no es un fallo: es lo que se ve mientras iOS muestra el permiso de red local o
    /// mientras la Wi‑Fi termina de asociarse. Se sigue esperando hasta `timeout`, salvo que la espera se deba
    /// a un handshake rechazado (código erróneo, Mac en pausa), que no se arregla esperando.
    public func start(timeout: TimeInterval = 15) async throws {
        try await waitUntilReady(timeout: timeout, waitingIsFailure: false)
    }

    /// Para conexiones aceptadas por un `NWListener`: arranca y espera a que termine el handshake TLS.
    /// Del lado del Mac no hay nada que esperar: cualquier `.waiting` es un fallo.
    public func startAccepted(timeout: TimeInterval = 15) async throws {
        try await waitUntilReady(timeout: timeout, waitingIsFailure: true)
    }

    private func waitUntilReady(timeout: TimeInterval, waitingIsFailure: Bool) async throws {
        do {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
                let once = ResumeOnce(cont)
                let waitingReason = WaitingReason()
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready: once.resume(.success(()))
                    case .failed(let e):
                        once.resume(.failure(ConnectionError.handshake(e) ?? ConnectionError.failed(e.localizedDescription)))
                    case .cancelled: once.resume(.failure(ConnectionError.closed))
                    case .waiting(let e):
                        if let fatal = ConnectionError.handshake(e) {
                            once.resume(.failure(fatal))
                        } else if waitingIsFailure {
                            once.resume(.failure(ConnectionError.failed(e.localizedDescription)))
                        } else {
                            waitingReason.set(e.localizedDescription)
                        }
                    default: break
                    }
                }
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + timeout) {
                    let detail = waitingReason.get().map { " (\($0))" } ?? ""
                    once.resume(.failure(ConnectionError.failed("tiempo de espera agotado\(detail)")))
                }
            }
        } catch {
            connection.cancel()
            throw error
        }
    }

    /// Si la tarea se cancela mientras el envío espera (ventana TCP llena), la conexión se cierra.
    public func send(_ message: TransferMessage, payload: Data = Data()) async throws {
        let frame = try TransferFraming.encode(message, payload: payload)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
                connection.send(content: frame, completion: .contentProcessed { error in
                    if let error { cont.resume(throwing: ConnectionError.failed(error.localizedDescription)) } else { cont.resume() }
                })
            }
        } onCancel: {
            connection.cancel()
        }
    }

    /// Como `receive()`, pero falla (y cierra la conexión) si el otro equipo no contesta en `timeout` segundos.
    /// El keepalive detecta un equipo apagado; esto cubre uno que acepta la conexión y luego no responde.
    public func receive(timeout: TimeInterval) async throws -> (TransferMessage, Data) {
        try await withThrowingTaskGroup(of: (TransferMessage, Data).self) { group in
            group.addTask { try await self.receive() }
            group.addTask {
                try await Task.sleep(for: .seconds(timeout))
                throw ConnectionError.failed("el otro equipo no responde")
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    /// Espera el siguiente mensaje. Si la tarea se cancela, la conexión se cierra y la espera termina con error.
    public func receive() async throws -> (TransferMessage, Data) {
        while true {
            if !pending.isEmpty { return pending.removeFirst() }
            let data = try await withTaskCancellationHandler {
                try await receiveRaw()
            } onCancel: {
                connection.cancel()
            }
            pending.append(contentsOf: try decoder.append(data))
        }
    }

    public func cancel() { connection.cancel() }

    private func receiveRaw() async throws -> Data {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, any Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, isComplete, error in
                if let data, !data.isEmpty {
                    cont.resume(returning: data)
                } else if let error {
                    if case .posix(.ECANCELED) = error {
                        cont.resume(throwing: ConnectionError.closed)
                    } else {
                        cont.resume(throwing: ConnectionError.failed(error.localizedDescription))
                    }
                } else if isComplete {
                    cont.resume(throwing: ConnectionError.closed)
                } else {
                    cont.resume(returning: Data())
                }
            }
        }
    }
}

private final class WaitingReason: @unchecked Sendable {
    private var value: String?
    private let lock = NSLock()
    func set(_ v: String) { lock.withLock { value = v } }
    func get() -> String? { lock.withLock { value } }
}

/// Reanuda una continuación una sola vez aunque varios callbacks compitan.
private final class ResumeOnce<T: Sendable>: @unchecked Sendable {
    private var continuation: CheckedContinuation<T, any Error>?
    private let lock = NSLock()

    init(_ c: CheckedContinuation<T, any Error>) { continuation = c }

    func resume(_ result: Result<T, any Error>) {
        lock.lock()
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.resume(with: result)
    }
}

// MARK: - Servidor (ReconStudio, macOS)

/// Receptor anunciado por Bonjour (`_scanit._tcp`). Cada conexión tiene su propio `TransferReceiver`.
public final class TransferServer: @unchecked Sendable {
    public enum Event: Sendable {
        case listening(port: UInt16?)
        case stopped(String?)
        case receiver(TransferReceiver.Event, peer: String)
        case connectionError(String)
    }

    public let sessionsRoot: URL
    public let serviceName: String
    public let pairingCode: String
    /// Claves propias de los iPhones ya emparejados; `nil`: solo con el código (`scanit serve`, tests).
    private let keyring: LinkKeyring?
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "scanit.transfer.server")
    private var connections: [ObjectIdentifier: FramedConnection] = [:]
    /// Canales en vivo abiertos, por id de enlace (`TransferHello.sessionID` del canal).
    private var liveConnections: [UUID: Live] = [:]
    private struct Live {
        var connection: FramedConnection
        var sender: LatestFeedbackSender
        var hello: TransferHello
    }
    private let verified = VerifiedFileCache()
    private let gate = PairingGate()
    private let lock = NSLock()
    #if os(macOS)
    /// Mientras hay un iPhone conectado, el Mac no entra en reposo ni frena la app en segundo plano.
    private var activity: (any NSObjectProtocol)?
    #endif

    public init(sessionsRoot: URL, serviceName: String, pairingCode: String, keyring: LinkKeyring? = nil) {
        self.sessionsRoot = sessionsRoot
        self.serviceName = serviceName
        self.pairingCode = pairingCode
        self.keyring = keyring
    }

    /// Código de 6 dígitos que el usuario teclea en el iPhone la primera vez.
    public static func makePairingCode() -> String {
        String(format: "%06d", Int.random(in: 0...999_999))
    }

    /// - Parameter advertise: anunciar por Bonjour (desactívalo en tests: se conecta por puerto).
    public func start(port: NWEndpoint.Port = .any, advertise: Bool = true, onEvent: @escaping @Sendable (Event) -> Void) throws {
        let params = NWParameters.scanit(keys: [.code(pairingCode)] + (keyring?.accepted() ?? []), peerToPeer: advertise)
        params.acceptLocalOnly = true // solo equipos de la red local
        let listener = try NWListener(using: params, on: port)
        if advertise {
            listener.service = NWListener.Service(name: serviceName, type: TransferProtocol.serviceType)
        }
        listener.stateUpdateHandler = { [weak listener] state in
            switch state {
            case .ready: onEvent(.listening(port: listener?.port?.rawValue))
            case .failed(let e): onEvent(.stopped(e.localizedDescription))
            case .cancelled: onEvent(.stopped(nil))
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] nw in
            guard let self else { nw.cancel(); return }
            let peer = "\(nw.endpoint)"
            // En pausa se corta antes del handshake: completarlo le diría al otro lado que acertó el código.
            if self.gate.isLocked() {
                nw.cancel()
                if self.gate.shouldAnnounceLockout() {
                    let pause = Int(PairingGate.lockout)
                    onEvent(.receiver(.init(kind: .rejected("receptor en pausa \(pause) s tras varios códigos incorrectos")), peer: peer))
                }
                return
            }
            let conn = FramedConnection(connection: nw, label: "scanit.transfer.peer")
            self.track(conn)
            let root = self.sessionsRoot, name = self.serviceName, verified = self.verified, gate = self.gate, keyring = self.keyring
            Task.detached {
                do {
                    try await conn.startAccepted()
                } catch {
                    conn.cancel()
                    self.untrack(conn)
                    if case FramedConnection.ConnectionError.wrongPairingCode = error {
                        gate.recordFailure()
                        onEvent(.receiver(.init(kind: .rejected("código de emparejamiento incorrecto")), peer: peer))
                    } else if case FramedConnection.ConnectionError.secureChannel = error {
                        onEvent(.connectionError("\(peer): \(error.localizedDescription)"))
                    }
                    return
                }
                let receiver = TransferReceiver(sessionsRoot: root, serverName: name, verified: verified, issueKey: { keyring?.issue() }) { event in
                    onEvent(.receiver(event, peer: peer))
                }
                do {
                    while true {
                        // Un iPhone que da señales de vida y deja de darlas se ha ido, aunque la red no lo sepa todavía.
                        let beats = receiver.hello.map { $0.isLive && $0.supports(.heartbeat) } ?? false
                        let (message, payload) = beats ? try await conn.receive(timeout: Self.silenceLimit) : try await conn.receive()
                        for reply in try receiver.handle(message, payload: payload) {
                            try await conn.send(reply)
                            if case .welcome(let accepted, _, _, _, _) = reply {
                                guard accepted else { throw FramedConnection.ConnectionError.closed }
                                if let h = receiver.hello, h.isLive { self.setLive(conn, h) }
                            }
                        }
                    }
                } catch FramedConnection.ConnectionError.closed {
                    // fin normal
                } catch {
                    onEvent(.connectionError("\(peer): \(error.localizedDescription)"))
                }
                conn.cancel()
                if let h = receiver.hello, h.isLive { self.setLive(nil, h) }
                self.untrack(conn)
                onEvent(.receiver(.init(kind: .disconnected(receiver.hello)), peer: peer))
            }
        }
        self.listener = listener
        listener.start(queue: queue)
    }

    /// Detiene el receptor. No emite `.stopped`: quien lo para ya lo sabe, y un aviso tardío del receptor viejo
    /// se confundiría con el estado de uno nuevo arrancado justo después (p. ej. al regenerar el código).
    public func stop() {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        lock.lock()
        let all = connections.values
        connections.removeAll()
        liveConnections.removeAll()
        lock.unlock()
        all.forEach { $0.cancel() }
        updateActivity()
    }

    deinit {
        listener?.cancel()
    }

    /// Hay algún iPhone con el canal en vivo abierto.
    public var hasLiveConnections: Bool { lock.withLock { !liveConnections.isEmpty } }

    /// Envía al iPhone lo que el Mac sabe de la captura. `image` es un JPEG opcional (render de la vista previa 3D).
    /// Si llegan varios avisos mientras el anterior aún no ha salido, solo se envía el último: nunca se acumulan
    /// ni llegan desordenados aunque el iPhone esté en segundo plano y no lea.
    public func sendFeedback(_ feedback: LiveFeedback, image: Data? = nil) {
        let targets = lock.withLock { liveConnections.values.map(\.sender) }
        let payload = (image?.count ?? 0) <= TransferProtocol.maxPayloadBytes ? (image ?? Data()) : Data()
        for sender in targets { sender.submit(feedback, payload: payload) }
    }

    private func setLive(_ c: FramedConnection?, _ hello: TransferHello) {
        lock.withLock { liveConnections[hello.sessionID] = c.map { Live(connection: $0, sender: LatestFeedbackSender($0), hello: hello) } }
    }

    /// Sin saber nada de un iPhone durante este rato, se da por ido.
    static let silenceLimit: TimeInterval = 20

    /// Pide fotos a los iPhones conectados que saben hacerlas (una imagen por vista). Devuelve a cuántos ha llegado.
    public func send(_ request: PhotoRequest, images: [Data]) async -> Int {
        let targets = lock.withLock { liveConnections.values.filter { $0.hello.supports(.photos) }.map(\.connection) }
        let payload = images.reduce(Data(), +)
        guard payload.count <= TransferProtocol.maxPayloadBytes else { return 0 }
        var reached = 0
        for c in targets where (try? await c.send(.photoRequest(request, imageSizes: images.map(\.count)), payload: payload)) != nil { reached += 1 }
        return reached
    }

    private func track(_ c: FramedConnection) {
        lock.lock(); connections[ObjectIdentifier(c)] = c; lock.unlock()
        updateActivity()
    }

    private func untrack(_ c: FramedConnection) {
        lock.lock(); connections[ObjectIdentifier(c)] = nil; lock.unlock()
        updateActivity()
    }

    private func updateActivity() {
        #if os(macOS)
        lock.withLock {
            if connections.isEmpty, let current = activity {
                ProcessInfo.processInfo.endActivity(current)
                activity = nil
            } else if !connections.isEmpty, activity == nil {
                activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled],
                                                                 reason: "Recibiendo una sesión de scanIT")
            }
        }
        #endif
    }
}

/// Envía avisos por un canal en vivo de uno en uno, quedándose siempre con el más reciente que esté pendiente.
/// Una imagen pendiente no se pierde si después llega un aviso sin imagen.
final class LatestFeedbackSender: @unchecked Sendable {
    private let connection: FramedConnection
    private let lock = NSLock()
    private var pending: (LiveFeedback, Data)?
    private var sending = false

    init(_ connection: FramedConnection) { self.connection = connection }

    func submit(_ feedback: LiveFeedback, payload: Data) {
        let start: Bool = lock.withLock {
            var feedback = feedback
            // La imagen que hereda lleva también cómo se reparte.
            if payload.isEmpty, let old = pending, !old.1.isEmpty { feedback.imageSizes = old.0.imageSizes }
            pending = (feedback, payload.isEmpty ? (pending?.1 ?? Data()) : payload)
            if sending { return false }
            sending = true
            return true
        }
        guard start else { return }
        Task.detached { [self] in
            while let (feedback, payload) = lock.withLock({ () -> (LiveFeedback, Data)? in
                let next = pending
                pending = nil
                if next == nil { sending = false }
                return next
            }) {
                try? await connection.send(.liveFeedback(feedback), payload: payload)
            }
        }
    }
}

// MARK: - Cliente (CaptureApp, iOS)

public struct TransferProgress: Sendable, Equatable {
    public var bytesSent: Int64
    public var totalBytes: Int64
    public var filesDone: Int
    public var totalFiles: Int

    public var fraction: Double { totalBytes > 0 ? Double(bytesSent) / Double(totalBytes) : 0 }
}

/// Errores que no se arreglan reintentando solos (el iPhone no reconecta automáticamente tras ellos).
public enum TransferClientError: Error, LocalizedError {
    case rejected(String)
    case fileFailed(String, reason: String?)
    case incomplete([String])
    case unexpected(String)
    /// El handshake TLS falló: el código tecleado no es el que muestra el Mac.
    case wrongPairingCode
    /// El Mac no reconoce la clave que le dio a este iPhone.
    case unknownDevice
    /// TLS falló por otro motivo (p. ej. versiones de scanIT y ReconStudio que no se entienden).
    case secureChannel(String)

    public var errorDescription: String? {
        switch self {
        case .rejected(let r): "El Mac rechazó la conexión: \(r)"
        case .fileFailed(let p, let reason): "No se pudo enviar \(p)" + (reason.map { ": \($0)" } ?? "")
        case .incomplete(let m): "Faltan \(m.count) archivos en el Mac"
        case .unexpected(let m): "Respuesta inesperada: \(m)"
        case .wrongPairingCode: "Código de emparejamiento incorrecto: revisa el que muestra ReconStudio en el Mac"
        case .unknownDevice: "El Mac ya no reconoce este iPhone: teclea el código que muestra ReconStudio"
        case .secureChannel(let m): m
        }
    }
}

public enum TransferClient {
    /// Dirección concreta (IP y puerto) a la que conectar con TLS.
    ///
    /// Un nombre Bonjour resuelve a varias direcciones (IPv4, IPv6, AWDL…) y Network las prueba en carrera. Si el
    /// handshake TLS falla en una, pasa en silencio a la siguiente: un código erróneo se quedaba en «conectando…»
    /// hasta agotar el plazo (visto en el simulador y en macOS), y en el Mac podía contar como varios intentos.
    /// Por eso una conexión TCP sin TLS (que no llega a saludar) encuentra primero la dirección que responde, y el
    /// handshake va solo a esa: un código erróneo falla una vez y al momento.
    static func locate(_ endpoint: NWEndpoint, timeout: TimeInterval = 15) async throws -> NWEndpoint {
        guard case .service = endpoint else { return endpoint }
        let probe = FramedConnection(connection: NWConnection(to: endpoint, using: .scanitDiscovery()), label: "scanit.locate")
        try await probe.start(timeout: timeout)
        defer { probe.cancel() }
        return probe.connection.currentPath?.remoteEndpoint ?? endpoint
    }

    /// Abre una conexión cifrada con el código, saluda y devuelve el nombre del servidor.
    /// Si algo falla, la conexión queda cerrada. `connection.endpoint` es la dirección concreta usada:
    /// sirve para abrir más conexiones al mismo Mac sin volver a resolver.
    static func open(endpoint: NWEndpoint, pairingCode: String, hello: TransferHello,
                     timeout: TimeInterval = 15) async throws -> (FramedConnection, String) {
        let (c, welcome) = try await open(endpoint: endpoint, key: .code(pairingCode), hello: hello, timeout: timeout)
        return (c, welcome.serverName)
    }

    struct Welcome: Sendable {
        var serverName: String
        var features: [String]
        /// Clave propia que acaba de dar el Mac.
        var key: LinkKey?
        func supports(_ f: LinkFeature) -> Bool { features.contains(f.rawValue) }
    }

    static func open(endpoint: NWEndpoint, key: LinkKey, hello: TransferHello, timeout: TimeInterval = 15) async throws -> (FramedConnection, Welcome) {
        let c = FramedConnection(endpoint: try await locate(endpoint, timeout: timeout), key: key)
        do {
            do {
                try await c.start(timeout: timeout)
            } catch FramedConnection.ConnectionError.wrongPairingCode {
                throw key.isCode ? TransferClientError.wrongPairingCode : .unknownDevice
            } catch FramedConnection.ConnectionError.unknownDevice {
                throw TransferClientError.unknownDevice
            } catch let e as FramedConnection.ConnectionError {
                if case .secureChannel = e { throw TransferClientError.secureChannel(e.localizedDescription) }
                throw e
            }
            try await c.send(.hello(hello))
            guard case .welcome(let ok, let reason, let server, let features, let given) = try await c.receive(timeout: timeout).0 else {
                throw TransferClientError.unexpected("se esperaba welcome")
            }
            guard ok else { throw TransferClientError.rejected(reason ?? "sin motivo") }
            return (c, Welcome(serverName: server, features: features ?? [], key: given))
        } catch {
            c.cancel()
            throw error
        }
    }

    /// Envía la carpeta de sesión con `parallelism` conexiones; `session.json` va al final.
    /// Cancelar la tarea corta las conexiones; lo ya enviado se reanuda en el siguiente intento.
    public static func send(
        folder: SessionFolder,
        to endpoint: NWEndpoint,
        pairingCode: String,
        deviceName: String,
        parallelism: Int = 3,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws {
        try await send(folder: folder, to: endpoint, key: .code(pairingCode), deviceName: deviceName, parallelism: parallelism, progress: progress)
    }

    public static func send(
        folder: SessionFolder,
        to endpoint: NWEndpoint,
        key: LinkKey,
        deviceName: String,
        parallelism: Int = 3,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws {
        // El manifest se lee una sola vez: la lista de archivos y los bytes enviados salen de la misma lectura.
        let prepared = try TransferPlan.prepare(folder)
        let manifest = prepared.manifest, files = prepared.files, manifestData = prepared.manifestData
        let totalBytes = files.reduce(Int64(manifestData.count)) { $0 + $1.size }
        let counter = ProgressCounter(total: totalBytes, files: files.count + 1, report: progress)
        let queue = WorkQueue(files)
        let hello = TransferHello(sessionID: manifest.sessionID, sessionName: manifest.name, deviceName: deviceName,
                                  fileCount: files.count + 1, totalBytes: totalBytes, role: .files)

        let lanes = max(1, min(parallelism, files.count))
        var connections: [FramedConnection] = []
        defer { connections.forEach { $0.cancel() } }
        let target = try await locate(endpoint)
        for _ in 0..<lanes {
            connections.append(try await open(endpoint: target, key: key, hello: hello).0)
        }

        try await withThrowingTaskGroup(of: Void.self) { group in
            for c in connections {
                group.addTask {
                    while let file = await queue.next() {
                        try Task.checkCancellation()
                        try await sendFile(file, from: folder, over: c) { await counter.add(bytes: $0) }
                        await counter.fileDone()
                    }
                }
            }
            try await group.waitForAll()
        }

        // Manifest al final: el Mac solo considera la sesión completa cuando lo tiene.
        let first = connections[0]
        let manifestFile = TransferFile(path: SessionManifest.fileName, size: Int64(manifestData.count),
                                        sha256: FileHasher.sha256Hex(of: manifestData))
        try await sendFile(manifestFile, from: folder, over: first, data: manifestData) { await counter.add(bytes: $0) }
        await counter.fileDone()
        try await first.send(.finish)
        guard case .finished(let ok, let missing) = try await first.receive(timeout: responseTimeout).0 else {
            throw TransferClientError.unexpected("se esperaba finished")
        }
        guard ok else { throw TransferClientError.incomplete(missing) }
    }

    /// Plazo para cada respuesta del Mac. Holgado: al terminar, el Mac puede tardar en verificar una sesión grande.
    static let responseTimeout: TimeInterval = 120

    /// Ofrece un archivo y manda lo que le falte al Mac. `data`, si se pasa, es el contenido exacto a enviar
    /// (para `session.json`, que puede cambiar en disco entre el cálculo del SHA y el envío).
    /// - Parameter onBytes: bytes confirmados (negativo si hay que repetir el archivo).
    static func sendFile(_ file: TransferFile, from folder: SessionFolder, over c: FramedConnection, data: Data? = nil,
                         attempt: Int = 1, onBytes: @Sendable (Int64) async -> Void) async throws {
        try await c.send(.offer(path: file.path, size: file.size, sha256: file.sha256))
        guard case .offerReply(_, let resumeFrom) = try await c.receive(timeout: responseTimeout).0 else {
            throw TransferClientError.unexpected("se esperaba offerReply")
        }
        guard resumeFrom >= 0, resumeFrom <= file.size else {
            throw TransferClientError.unexpected("reanudación fuera de rango en \(file.path)")
        }
        await onBytes(resumeFrom)
        var sent = resumeFrom
        if resumeFrom < file.size {
            if let data {
                var offset = Int(resumeFrom)
                while offset < data.count {
                    let end = min(data.count, offset + TransferProtocol.chunkSize)
                    try await c.send(.chunk(path: file.path, offset: Int64(offset)), payload: data.subdata(in: offset..<end))
                    await onBytes(Int64(end - offset))
                    offset = end
                }
                sent = Int64(offset)
            } else {
                let handle = try FileHandle(forReadingFrom: try folder.resolve(file.path))
                defer { try? handle.close() }
                try handle.seek(toOffset: UInt64(resumeFrom))
                while sent < file.size, let chunk = try handle.read(upToCount: Int(min(Int64(TransferProtocol.chunkSize), file.size - sent))),
                      !chunk.isEmpty {
                    try await c.send(.chunk(path: file.path, offset: sent), payload: chunk)
                    sent += Int64(chunk.count)
                    await onBytes(Int64(chunk.count))
                }
            }
        }
        try await c.send(.complete(path: file.path))
        guard case .fileResult(_, let ok, let reason) = try await c.receive(timeout: responseTimeout).0 else {
            throw TransferClientError.unexpected("se esperaba fileResult")
        }
        if !ok {
            // Un SHA distinto puede ser un fallo puntual y se reintenta; cualquier otro motivo (disco lleno,
            // manifest ilegible) no va a cambiar repitiendo.
            guard attempt < 3, reason == nil || reason == "SHA-256 distinto" else {
                throw TransferClientError.fileFailed(file.path, reason: reason)
            }
            await onBytes(-sent)
            try await sendFile(file, from: folder, over: c, data: data, attempt: attempt + 1, onBytes: onBytes)
        }
    }

    private actor WorkQueue {
        private var items: [TransferFile]
        init(_ items: [TransferFile]) { self.items = items.reversed() }
        func next() -> TransferFile? { items.popLast() }
    }

    private actor ProgressCounter {
        private var state: TransferProgress
        private let report: @Sendable (TransferProgress) -> Void

        init(total: Int64, files: Int, report: @escaping @Sendable (TransferProgress) -> Void) {
            state = TransferProgress(bytesSent: 0, totalBytes: total, filesDone: 0, totalFiles: files)
            self.report = report
        }

        func add(bytes: Int64) {
            state.bytesSent = max(0, state.bytesSent + bytes)
            report(state)
        }

        func fileDone() {
            state.filesDone += 1
            report(state)
        }
    }
}
