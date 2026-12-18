import Foundation
import Network

/// Conexión TCP con tramas de `TransferProtocol` y API async.
/// Pensada para un único lector y un único escritor secuenciales por conexión.
public final class FramedConnection: @unchecked Sendable {
    public let connection: NWConnection
    private let queue: DispatchQueue
    private var decoder = TransferFrameDecoder()
    private var pending: [(TransferMessage, Data)] = []

    public enum ConnectionError: Error, LocalizedError {
        case closed
        case failed(String)

        public var errorDescription: String? {
            switch self {
            case .closed: "La conexión se cerró"
            case .failed(let m): "Fallo de conexión: \(m)"
            }
        }
    }

    public init(connection: NWConnection, label: String = "scanit.transfer") {
        self.connection = connection
        self.queue = DispatchQueue(label: label)
    }

    public convenience init(endpoint: NWEndpoint) {
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        self.init(connection: NWConnection(to: endpoint, using: params))
    }

    /// Arranca la conexión y espera a que esté lista.
    public func start(timeout: TimeInterval = 15) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            let once = ResumeOnce(cont)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: once.resume(.success(()))
                case .failed(let e): once.resume(.failure(ConnectionError.failed(e.localizedDescription)))
                case .cancelled: once.resume(.failure(ConnectionError.closed))
                case .waiting(let e): once.resume(.failure(ConnectionError.failed(e.localizedDescription)))
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) {
                once.resume(.failure(ConnectionError.failed("tiempo de espera agotado")))
            }
        }
    }

    /// Para conexiones aceptadas por un `NWListener`.
    public func startAccepted() {
        connection.start(queue: queue)
    }

    public func send(_ message: TransferMessage, payload: Data = Data()) async throws {
        let frame = try TransferFraming.encode(message, payload: payload)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            connection.send(content: frame, completion: .contentProcessed { error in
                if let error { cont.resume(throwing: ConnectionError.failed(error.localizedDescription)) } else { cont.resume() }
            })
        }
    }

    public func receive() async throws -> (TransferMessage, Data) {
        while true {
            if !pending.isEmpty { return pending.removeFirst() }
            let data = try await receiveRaw()
            pending.append(contentsOf: try decoder.append(data))
        }
    }

    public func cancel() { connection.cancel() }

    private func receiveRaw() async throws -> Data {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, any Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, isComplete, error in
                if let error {
                    cont.resume(throwing: ConnectionError.failed(error.localizedDescription))
                } else if let data, !data.isEmpty {
                    cont.resume(returning: data)
                } else if isComplete {
                    cont.resume(throwing: ConnectionError.closed)
                } else {
                    cont.resume(returning: Data())
                }
            }
        }
    }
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
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "scanit.transfer.server")
    private var connections: [ObjectIdentifier: FramedConnection] = [:]
    private let lock = NSLock()

    public init(sessionsRoot: URL, serviceName: String, pairingCode: String) {
        self.sessionsRoot = sessionsRoot
        self.serviceName = serviceName
        self.pairingCode = pairingCode
    }

    /// Código de 6 dígitos que el usuario teclea en el iPhone la primera vez.
    public static func makePairingCode() -> String {
        String(format: "%06d", Int.random(in: 0...999_999))
    }

    /// - Parameter advertise: anunciar por Bonjour (desactívalo en tests: se conecta por puerto).
    public func start(port: NWEndpoint.Port = .any, advertise: Bool = true, onEvent: @escaping @Sendable (Event) -> Void) throws {
        let params = NWParameters.tcp
        params.includePeerToPeer = advertise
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
            let conn = FramedConnection(connection: nw, label: "scanit.transfer.peer")
            self.track(conn)
            conn.startAccepted()
            let peer = "\(nw.endpoint)"
            let root = self.sessionsRoot, code = self.pairingCode, name = self.serviceName
            Task.detached {
                let receiver = TransferReceiver(sessionsRoot: root, pairingCode: code, serverName: name) { event in
                    onEvent(.receiver(event, peer: peer))
                }
                do {
                    while true {
                        let (message, payload) = try await conn.receive()
                        for reply in try receiver.handle(message, payload: payload) {
                            try await conn.send(reply)
                            if case .welcome(false, _, _) = reply { throw FramedConnection.ConnectionError.closed }
                        }
                    }
                } catch FramedConnection.ConnectionError.closed {
                    // fin normal
                } catch {
                    onEvent(.connectionError("\(peer): \(error.localizedDescription)"))
                }
                conn.cancel()
                self.untrack(conn)
            }
        }
        self.listener = listener
        listener.start(queue: queue)
    }

    public func stop() {
        listener?.cancel()
        listener = nil
        lock.lock()
        let all = connections.values
        connections.removeAll()
        lock.unlock()
        all.forEach { $0.cancel() }
    }

    private func track(_ c: FramedConnection) {
        lock.lock(); connections[ObjectIdentifier(c)] = c; lock.unlock()
    }

    private func untrack(_ c: FramedConnection) {
        lock.lock(); connections[ObjectIdentifier(c)] = nil; lock.unlock()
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

public enum TransferClientError: Error, LocalizedError {
    case rejected(String)
    case fileFailed(String)
    case incomplete([String])
    case unexpected(String)

    public var errorDescription: String? {
        switch self {
        case .rejected(let r): "El Mac rechazó la conexión: \(r)"
        case .fileFailed(let p): "No se pudo enviar \(p)"
        case .incomplete(let m): "Faltan \(m.count) archivos en el Mac"
        case .unexpected(let m): "Respuesta inesperada: \(m)"
        }
    }
}

public enum TransferClient {
    /// Envía la carpeta de sesión con `parallelism` conexiones; `session.json` va al final.
    public static func send(
        folder: SessionFolder,
        to endpoint: NWEndpoint,
        pairingCode: String,
        deviceName: String,
        parallelism: Int = 3,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws {
        let manifest = try folder.readManifest()
        let files = try TransferPlan.files(for: folder, manifest: manifest)
        let manifestData = try Data(contentsOf: folder.manifestURL)
        let totalBytes = files.reduce(Int64(manifestData.count)) { $0 + $1.size }
        let counter = ProgressCounter(total: totalBytes, files: files.count + 1, report: progress)
        let queue = WorkQueue(files)
        let hello = TransferHello(sessionID: manifest.sessionID, sessionName: manifest.name, deviceName: deviceName,
                                  pairingCode: pairingCode, fileCount: files.count + 1, totalBytes: totalBytes)

        let lanes = max(1, min(parallelism, files.count))
        var connections: [FramedConnection] = []
        for _ in 0..<lanes {
            let c = FramedConnection(endpoint: endpoint)
            try await c.start()
            try await c.send(.hello(hello))
            guard case .welcome(let ok, let reason, _) = try await c.receive().0 else {
                throw TransferClientError.unexpected("se esperaba welcome")
            }
            guard ok else { throw TransferClientError.rejected(reason ?? "sin motivo") }
            connections.append(c)
        }
        defer { connections.forEach { $0.cancel() } }

        try await withThrowingTaskGroup(of: Void.self) { group in
            for c in connections {
                group.addTask {
                    while let file = await queue.next() {
                        try await sendFile(file, from: folder, over: c, counter: counter)
                    }
                }
            }
            try await group.waitForAll()
        }

        // Manifest al final: el Mac solo considera la sesión completa cuando lo tiene.
        let first = connections[0]
        let manifestFile = TransferFile(path: SessionManifest.fileName, size: Int64(manifestData.count),
                                        sha256: FileHasher.sha256Hex(of: manifestData))
        try await sendFile(manifestFile, from: folder, over: first, counter: counter)
        try await first.send(.finish)
        guard case .finished(let ok, let missing) = try await first.receive().0 else {
            throw TransferClientError.unexpected("se esperaba finished")
        }
        guard ok else { throw TransferClientError.incomplete(missing) }
    }

    private static func sendFile(_ file: TransferFile, from folder: SessionFolder, over c: FramedConnection,
                                 counter: ProgressCounter, attempt: Int = 1) async throws {
        try await c.send(.offer(path: file.path, size: file.size, sha256: file.sha256))
        guard case .offerReply(_, let resumeFrom) = try await c.receive().0 else {
            throw TransferClientError.unexpected("se esperaba offerReply")
        }
        await counter.add(bytes: resumeFrom)
        if resumeFrom < file.size {
            let handle = try FileHandle(forReadingFrom: try folder.resolve(file.path))
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(resumeFrom))
            var offset = resumeFrom
            while offset < file.size, let data = try handle.read(upToCount: TransferProtocol.chunkSize), !data.isEmpty {
                try await c.send(.chunk(path: file.path, offset: offset), payload: data)
                offset += Int64(data.count)
                await counter.add(bytes: Int64(data.count))
            }
        }
        try await c.send(.complete(path: file.path))
        guard case .fileResult(_, let ok, _) = try await c.receive().0 else {
            throw TransferClientError.unexpected("se esperaba fileResult")
        }
        if !ok {
            guard attempt < 3 else { throw TransferClientError.fileFailed(file.path) }
            await counter.add(bytes: -file.size)
            try await sendFile(file, from: folder, over: c, counter: counter, attempt: attempt + 1)
            return
        }
        await counter.fileDone()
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
