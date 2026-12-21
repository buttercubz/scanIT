import CryptoKit
import Foundation
import Network
import Security

/// Encryption of the iPhone ↔ Mac link: TLS 1.2 with a pre-shared key (PSK). The first time, both derive it from the
/// pairing code, which never travels over the network: if it does not match, the handshake fails and nothing is exchanged.
/// After that, each iPhone's own key is used (`LinkKey`).
///
/// Suite `TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256` (RFC 7905). The ECDHE part means that recording the traffic is not
/// enough to test codes offline: the attacker has to pose as the Mac and get the iPhone to connect to them. That active
/// attack can indeed go through the million codes in seconds, because 6 digits are little entropy: that is why the code is
/// only used the first time; see the README ("Live link").
public enum PairingTLS {
    public static let cipherSuite: UInt16 = 0xCCAC
    /// 32-byte key from the code (see `LinkKey.code`). The salt is part of the protocol: changing it unpairs the apps.
    public static func key(for pairingCode: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(pairingCode.utf8)),
                               salt: Data("scanIT enlace iPhone-Mac".utf8), info: Data("TLS-PSK v3".utf8), outputByteCount: 32)
    }

    /// The receiver provides all the ones it accepts; whoever connects, only its own.
    static func options(keys: [LinkKey]) -> NWProtocolTLS.Options {
        let tls = NWProtocolTLS.Options()
        let o = tls.securityProtocolOptions
        for k in keys {
            let psk = k.secret.withUnsafeBytes { DispatchData(bytes: $0) }
            let id = Data(k.identity.utf8).withUnsafeBytes { DispatchData(bytes: $0) }
            sec_protocol_options_add_pre_shared_key(o, psk as __DispatchData, id as __DispatchData)
        }
        sec_protocol_options_append_tls_ciphersuite(o, tls_ciphersuite_t(rawValue: cipherSuite)!)
        // Network.framework's PSK suites are TLS 1.2: it is pinned so as not to depend on the system version.
        sec_protocol_options_set_min_tls_protocol_version(o, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(o, .TLSv12)
        // No session resumption: a resumed session does not use the PSK again, so an iPhone that had already connected
        // would get in with an old (or wrong) code after the Mac generates a new one.
        sec_protocol_options_set_tls_resumption_enabled(o, false)
        sec_protocol_options_set_tls_tickets_enabled(o, false)
        return tls
    }

    /// Errors the handshake ends with when the two keys do not match (seen at each end: the client receives the
    /// `bad_record_mac` alert, the server detects it when validating the `Finished`).
    static let wrongKeyStatuses: Set<OSStatus> = [errSSLPeerBadRecordMac, errSSLBadRecordMac,
                                                  errSSLPeerDecryptionFail, errSSLDecryptionFail]

    /// Suite negotiated on a ready connection (for tests and diagnostics).
    public static func negotiatedSuite(of connection: NWConnection) -> UInt16? {
        guard let meta = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else { return nil }
        return sec_protocol_metadata_get_negotiated_tls_ciphersuite(meta.securityProtocolMetadata).rawValue
    }
}

extension NWParameters {
    /// Connection encrypted with the pairing code or the iPhone's key (the Mac's receiver and the iPhone's clients). There
    /// is no unencrypted variant: tests also go over TLS.
    static func scanit(keys: [LinkKey], peerToPeer: Bool = true) -> NWParameters {
        let params = NWParameters(tls: PairingTLS.options(keys: keys), tcp: scanitTCP())
        params.includePeerToPeer = peerToPeer
        return params
    }

    /// No TLS and no code: to search for Macs over Bonjour (`NWBrowser`) and to find out which address to connect to
    /// (`TransferClient.locate`, which never gets to send anything).
    public static func scanitDiscovery(peerToPeer: Bool = true) -> NWParameters {
        let params = NWParameters(tls: nil, tcp: scanitTCP())
        params.includePeerToPeer = peerToPeer
        return params
    }

    /// TCP without Nagle (the protocol is short question/answer messages: with Nagle every small file waited for a delayed
    /// ACK) and with keepalive to detect within seconds a sleeping Mac or a locked iPhone.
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

/// TCP connection with `TransferProtocol` frames and an async API. It supports a single reader; sends can be made from
/// several tasks (each frame goes out whole and in order).
public final class FramedConnection: @unchecked Sendable {
    public let connection: NWConnection
    private let queue: DispatchQueue
    private var decoder = TransferFrameDecoder()
    private var pending: [(TransferMessage, Data)] = []

    public enum ConnectionError: Error, LocalizedError {
        case closed
        case failed(String)
        /// The TLS handshake failed because each end derived a different key: the code does not match.
        case wrongPairingCode
        /// The Mac does not know this iPhone's key (a new code was generated, or it is another Mac with the same name).
        case unknownDevice
        /// The other end cut the connection before finishing the handshake. The Mac does this while it is paused after
        /// several wrong codes.
        case droppedDuringHandshake
        /// TLS failure that is not a wrong code (e.g. the other device is running a version of scanIT without encryption).
        case secureChannel(OSStatus)

        public var errorDescription: String? {
            switch self {
            case .closed: "The connection closed"
            case .failed(let m): "Connection failed: \(m)"
            case .wrongPairingCode: "Wrong pairing code"
            case .unknownDevice: "The Mac does not recognize this iPhone"
            case .droppedDuringHandshake:
                "The Mac cut the connection before checking the code. If several wrong codes were tried, wait half a minute"
            case .secureChannel(let status):
                "Could not encrypt the connection (TLS \(status)): check that scanIT and ReconStudio are up to date"
            }
        }

        /// Handshake failures are treated as final even if Network reports them as `.waiting`: retrying with the same key
        /// is not going to work.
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

    /// Notifies (`true`/`false`) when the network stops working for this connection or comes back: it is known right away,
    /// long before a send fails.
    func onViability(_ handler: @escaping @Sendable (Bool) -> Void) { connection.viabilityUpdateHandler = handler }

    /// Starts the connection and waits until it is ready (TLS handshake included).
    ///
    /// The `.waiting` state is not a failure: it is what is seen while iOS shows the local network permission or while the
    /// Wi‑Fi finishes associating. Waiting continues until `timeout`, unless the wait is due to a rejected handshake (wrong
    /// code, Mac paused), which waiting does not fix.
    public func start(timeout: TimeInterval = 15) async throws {
        try await waitUntilReady(timeout: timeout, waitingIsFailure: false)
    }

    /// For connections accepted by an `NWListener`: starts and waits for the TLS handshake to finish. On the Mac side there
    /// is nothing to wait for: any `.waiting` is a failure.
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
                    once.resume(.failure(ConnectionError.failed("timed out\(detail)")))
                }
            }
        } catch {
            connection.cancel()
            throw error
        }
    }

    /// If the task is cancelled while the send is waiting (TCP window full), the connection is closed.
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

    /// Like `receive()`, but fails (and closes the connection) if the other device does not answer within `timeout`
    /// seconds. Keepalive detects a device that is off; this covers one that accepts the connection and then does not
    /// respond.
    public func receive(timeout: TimeInterval) async throws -> (TransferMessage, Data) {
        try await withThrowingTaskGroup(of: (TransferMessage, Data).self) { group in
            group.addTask { try await self.receive() }
            group.addTask {
                try await Task.sleep(for: .seconds(timeout))
                throw ConnectionError.failed("the other device is not responding")
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    /// Waits for the next message. If the task is cancelled, the connection is closed and the wait ends with an error.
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

/// Resumes a continuation only once even if several callbacks compete.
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

// MARK: - Server (ReconStudio, macOS)

/// Receiver advertised over Bonjour (`_scanit._tcp`). Each connection has its own `TransferReceiver`.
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
    /// Own keys of the already paired iPhones; `nil`: with the code only (`scanit serve`, tests).
    private let keyring: LinkKeyring?
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "scanit.transfer.server")
    private var connections: [ObjectIdentifier: FramedConnection] = [:]
    /// Open live channels, by link id (the channel's `TransferHello.sessionID`).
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
    /// While an iPhone is connected, the Mac does not go to sleep or throttle the app in the background.
    private var activity: (any NSObjectProtocol)?
    #endif

    public init(sessionsRoot: URL, serviceName: String, pairingCode: String, keyring: LinkKeyring? = nil) {
        self.sessionsRoot = sessionsRoot
        self.serviceName = serviceName
        self.pairingCode = pairingCode
        self.keyring = keyring
    }

    /// 6-digit code that the user types on the iPhone the first time.
    public static func makePairingCode() -> String {
        String(format: "%06d", Int.random(in: 0...999_999))
    }

    /// - Parameter advertise: advertise over Bonjour (turn it off in tests: connection is by port).
    public func start(port: NWEndpoint.Port = .any, advertise: Bool = true, onEvent: @escaping @Sendable (Event) -> Void) throws {
        let params = NWParameters.scanit(keys: [.code(pairingCode)] + (keyring?.accepted() ?? []), peerToPeer: advertise)
        params.acceptLocalOnly = true // local network devices only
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
            // While paused, the connection is cut before the handshake: completing it would tell the other side it got the
            // code right.
            if self.gate.isLocked() {
                nw.cancel()
                if self.gate.shouldAnnounceLockout() {
                    let pause = Int(PairingGate.lockout)
                    onEvent(.receiver(.init(kind: .rejected("receiver paused \(pause) s after several wrong codes")), peer: peer))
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
                        onEvent(.receiver(.init(kind: .rejected("wrong pairing code")), peer: peer))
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
                        // An iPhone that gives signs of life and then stops has gone, even if the network does not know it
                        // yet.
                        let beats = receiver.hello.map { $0.isLive && $0.supports(.heartbeat) } ?? false
                        let (message, payload) = beats ? try await conn.receive(timeout: Self.silenceLimit) : try await conn.receive()
                        for reply in try receiver.handle(message, payload: payload) {
                            try await conn.send(reply)
                            if case .welcome(let accepted, _, _, _, _, _) = reply {
                                guard accepted else { throw FramedConnection.ConnectionError.closed }
                                if let h = receiver.hello, h.isLive {
                                    self.setLive(conn, h)
                                    onEvent(.receiver(.init(kind: .liveReady(h)), peer: peer))
                                }
                            }
                        }
                    }
                } catch FramedConnection.ConnectionError.closed {
                    // normal end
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

    /// Stops the receiver. Does not emit `.stopped`: whoever stops it already knows, and a late notice from the old
    /// receiver would be confused with the state of a new one started right after (e.g. when regenerating the code).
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

    /// There is some iPhone with the live channel open.
    public var hasLiveConnections: Bool { lock.withLock { !liveConnections.isEmpty } }

    /// Sends the iPhone what the Mac knows about the capture. `image` is an optional JPEG (render of the 3D preview). If
    /// several notices arrive while the previous one has not gone out yet, only the last one is sent: they never pile up or
    /// arrive out of order, even if the iPhone is in the background and not reading.
    public func sendFeedback(_ feedback: LiveFeedback, image: Data? = nil) {
        let targets = lock.withLock { liveConnections.values.map(\.sender) }
        let payload = (image?.count ?? 0) <= TransferProtocol.maxPayloadBytes ? (image ?? Data()) : Data()
        for sender in targets { sender.submit(feedback, payload: payload) }
    }

    private func setLive(_ c: FramedConnection?, _ hello: TransferHello) {
        lock.withLock { liveConnections[hello.sessionID] = c.map { Live(connection: $0, sender: LatestFeedbackSender($0), hello: hello) } }
    }

    /// With no word from an iPhone for this long, it is considered gone.
    static let silenceLimit: TimeInterval = 20

    /// Requests photos from the connected iPhones that know how to take them (one image per view). Returns how many it
    /// reached.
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
                                                                 reason: "Receiving a scanIT session")
            }
        }
        #endif
    }
}

/// Sends notices over a live channel one at a time, always keeping the most recent pending one. A pending image is not lost
/// if a notice without an image arrives afterwards.
final class LatestFeedbackSender: @unchecked Sendable {
    private let connection: FramedConnection
    private let lock = NSLock()
    private var pending: (LiveFeedback, Data)?
    private var sending = false

    init(_ connection: FramedConnection) { self.connection = connection }

    func submit(_ feedback: LiveFeedback, payload: Data) {
        let start: Bool = lock.withLock {
            var feedback = feedback
            // The inherited image also carries how it is split.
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

// MARK: - Client (CaptureApp, iOS)

public struct TransferProgress: Sendable, Equatable {
    public var bytesSent: Int64
    public var totalBytes: Int64
    public var filesDone: Int
    public var totalFiles: Int

    public var fraction: Double { totalBytes > 0 ? Double(bytesSent) / Double(totalBytes) : 0 }
}

/// Errors that are not fixed by retrying automatically (the iPhone does not reconnect on its own after them).
public enum TransferClientError: Error, LocalizedError {
    case rejected(String)
    case fileFailed(String, reason: String?)
    case incomplete([String])
    case unexpected(String)
    /// The TLS handshake failed: the typed code is not the one the Mac shows.
    case wrongPairingCode
    /// The Mac does not recognize the key it gave this iPhone.
    case unknownDevice
    /// TLS failed for another reason (e.g. versions of scanIT and ReconStudio that do not understand each other).
    case secureChannel(String)

    public var errorDescription: String? {
        switch self {
        case .rejected(let r): "The Mac rejected the connection: \(r)"
        case .fileFailed(let p, let reason): "Could not send \(p)" + (reason.map { ": \($0)" } ?? "")
        case .incomplete(let m): "\(m.count) files are missing on the Mac"
        case .unexpected(let m): "Unexpected response: \(m)"
        case .wrongPairingCode: "Wrong pairing code: check the one ReconStudio shows on the Mac"
        case .unknownDevice: "The Mac no longer recognizes this iPhone: type the code that ReconStudio shows"
        case .secureChannel(let m): m
        }
    }
}

public enum TransferClient {
    /// Concrete address (IP and port) to connect to with TLS.
    ///
    /// A Bonjour name resolves to several addresses (IPv4, IPv6, AWDL…) and Network races them. If the TLS handshake fails
    /// on one, it silently moves on to the next: a wrong code stayed at "connecting…" until the time limit ran out (seen in
    /// the simulator and on macOS), and on the Mac it could count as several attempts. So a TCP connection without TLS
    /// (which never gets to say hello) first finds the address that responds, and the handshake goes only to that one: a
    /// wrong code fails once and right away.
    static func locate(_ endpoint: NWEndpoint, timeout: TimeInterval = 15) async throws -> NWEndpoint {
        guard case .service = endpoint else { return endpoint }
        let probe = FramedConnection(connection: NWConnection(to: endpoint, using: .scanitDiscovery()), label: "scanit.locate")
        try await probe.start(timeout: timeout)
        defer { probe.cancel() }
        return probe.connection.currentPath?.remoteEndpoint ?? endpoint
    }

    /// Opens a connection encrypted with the code, says hello and returns the server's name. If anything fails, the
    /// connection is left closed. `connection.endpoint` is the concrete address used: it serves to open more connections to
    /// the same Mac without resolving again.
    static func open(endpoint: NWEndpoint, pairingCode: String, hello: TransferHello,
                     timeout: TimeInterval = 15) async throws -> (FramedConnection, String) {
        let (c, welcome) = try await open(endpoint: endpoint, key: .code(pairingCode), hello: hello, timeout: timeout)
        return (c, welcome.serverName)
    }

    struct Welcome: Sendable {
        var serverName: String
        var features: [String]
        /// Own key the Mac has just given.
        var key: LinkKey?
        var app: AppVersion?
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
            guard case .welcome(let ok, let reason, let server, let features, let given, let app) = try await c.receive(timeout: timeout).0 else {
                throw TransferClientError.unexpected("expected welcome")
            }
            guard ok else { throw TransferClientError.rejected(reason ?? "no reason given") }
            return (c, Welcome(serverName: server, features: features ?? [], key: given, app: app))
        } catch {
            c.cancel()
            throw error
        }
    }

    /// Sends the session folder with `parallelism` connections; `session.json` goes last. Cancelling the task cuts the
    /// connections; what was already sent is resumed on the next attempt.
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
        // The manifest is read only once: the file list and the bytes sent come from the same read.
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

        // Manifest last: the Mac only considers the session complete once it has it.
        let first = connections[0]
        let manifestFile = TransferFile(path: SessionManifest.fileName, size: Int64(manifestData.count),
                                        sha256: FileHasher.sha256Hex(of: manifestData))
        try await sendFile(manifestFile, from: folder, over: first, data: manifestData) { await counter.add(bytes: $0) }
        await counter.fileDone()
        try await first.send(.finish)
        guard case .finished(let ok, let missing) = try await first.receive(timeout: responseTimeout).0 else {
            throw TransferClientError.unexpected("expected finished")
        }
        guard ok else { throw TransferClientError.incomplete(missing) }
    }

    /// Time limit for each response from the Mac. Generous: when finishing, the Mac may take a while to verify a large
    /// session.
    static let responseTimeout: TimeInterval = 120

    /// Offers a file and sends whatever the Mac is missing. `data`, if passed, is the exact content to send (for
    /// `session.json`, which can change on disk between computing the SHA and sending).
    /// - Parameter onBytes: confirmed bytes (negative if the file has to be repeated).
    static func sendFile(_ file: TransferFile, from folder: SessionFolder, over c: FramedConnection, data: Data? = nil,
                         attempt: Int = 1, onBytes: @Sendable (Int64) async -> Void) async throws {
        try await c.send(.offer(path: file.path, size: file.size, sha256: file.sha256))
        guard case .offerReply(_, let resumeFrom) = try await c.receive(timeout: responseTimeout).0 else {
            throw TransferClientError.unexpected("expected offerReply")
        }
        guard resumeFrom >= 0, resumeFrom <= file.size else {
            throw TransferClientError.unexpected("resume offset out of range in \(file.path)")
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
            throw TransferClientError.unexpected("expected fileResult")
        }
        if !ok {
            // A mismatched SHA can be a one-off failure and is retried; any other reason (disk full, unreadable manifest)
            // is not going to change by repeating.
            guard attempt < 3, reason == nil || reason == "SHA-256 mismatch" else {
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
