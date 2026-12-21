import Foundation
import Network

/// Enlace en vivo iPhone → Mac durante la captura.
///
/// Mantiene dos conexiones con ReconStudio:
/// - el **canal en vivo**: fotogramas de la vista previa y estado de la captura hacia el Mac, y de vuelta lo que
///   el Mac va viendo (fotos recibidas, reconstrucción previa, zonas que faltan);
/// - un **canal de archivos** por sesión: cada foto se sube en cuanto se guarda, así que al terminar de
///   fotografiar el Mac ya tiene la sesión entera y verificada.
///
/// Todo es reanudable: si la Wi‑Fi se corta, la siguiente sincronización reenvía solo lo que falte.
public actor LiveLink {
    public struct Feedback: Sendable {
        public var info: LiveFeedback
        /// JPEG opcional: render de la reconstrucción previa hecha en el Mac.
        public var image: Data?
    }

    public struct SyncReport: Sendable, Equatable {
        public var filesSent: Int
        public var bytesSent: Int64
        /// Fotos del manifest sincronizado.
        public var shots: Int
        /// Archivos que el Mac echa en falta tras la tanda (se reenvían en la siguiente).
        public var missing: [String]
    }

    public enum LinkError: Error, LocalizedError {
        case notConnected

        public var errorDescription: String? { "Sin enlace con el Mac" }
    }

    /// Nombre Bonjour del Mac hasta conectar; después, la dirección concreta del canal en vivo (los canales de
    /// archivos van a la misma, sin volver a resolver).
    private var endpoint: NWEndpoint
    /// El código, o la clave propia de este iPhone; en cuanto el Mac da una, se usa esa.
    private var key: LinkKey
    private let deviceName: String
    private let linkID = UUID()

    private var control: FramedConnection?
    private var readerTask: Task<Void, Never>?
    private var fileLane: (sessionID: UUID, connection: FramedConnection)?
    /// Archivos que el Mac ya confirmó en este enlace ("ruta|sha").
    private var confirmed: Set<String> = []
    private var previewBusy = false
    private var previewSequence = 0
    private var isSyncing = false
    private var pendingSync: SessionFolder?
    private var isConnecting = false
    private var pulse: Task<Void, Never>?
    private var lastHeard = ContinuousClock.now
    private var viable = true

    /// Lo que va diciendo el Mac. Termina cuando el enlace se cierra.
    public nonisolated let feedback: AsyncStream<Feedback>
    private let feedbackContinuation: AsyncStream<Feedback>.Continuation
    /// Fotos que pide el Mac, con una imagen por vista.
    public nonisolated let photoRequests: AsyncStream<(PhotoRequest, [Data])>
    private let requestContinuation: AsyncStream<(PhotoRequest, [Data])>.Continuation

    public init(endpoint: NWEndpoint, key: LinkKey, deviceName: String) {
        self.endpoint = endpoint
        self.key = key
        self.deviceName = deviceName
        (feedback, feedbackContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(4))
        (photoRequests, requestContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(4))
    }

    public init(endpoint: NWEndpoint, pairingCode: String, deviceName: String) {
        self.init(endpoint: endpoint, key: .code(pairingCode), deviceName: deviceName)
    }

    /// La clave propia que ha dado el Mac en esta conexión (para guardarla), si se entró con el código.
    public var issuedKey: LinkKey? { issued }
    private var issued: LinkKey?

    public var isConnected: Bool { control != nil }

    /// Abre el canal en vivo (una sola vez por enlace). Devuelve el nombre del Mac.
    @discardableResult
    public func connect(timeout: TimeInterval = 15) async throws -> String {
        precondition(control == nil && !isConnecting, "LiveLink.connect se llama una sola vez; para reconectar crea otro enlace")
        isConnecting = true
        defer { isConnecting = false }
        let hello = TransferHello(sessionID: linkID, sessionName: "", deviceName: deviceName, fileCount: 0, totalBytes: 0,
                                  role: .live, wantsKey: key.isCode)
        let (connection, welcome) = try await TransferClient.open(endpoint: endpoint, key: key, hello: hello, timeout: timeout)
        if let given = welcome.key { (issued, key) = (given, given) }
        control = connection
        endpoint = connection.connection.endpoint
        let continuation = feedbackContinuation, requests = requestContinuation
        readerTask = Task.detached { [weak self] in
            while let (message, payload) = try? await connection.receive() {
                await self?.heard()
                switch message {
                case .liveFeedback(let info): continuation.yield(Feedback(info: info, image: payload.isEmpty ? nil : payload))
                case .photoRequest(let request, let sizes):
                    if let images = PhotoRequest.split(payload, sizes: sizes) { requests.yield((request, images)) }
                default: break
                }
            }
            await self?.controlClosed(connection)
        }
        lastHeard = .now
        viable = true
        connection.onViability { [weak self] ok in Task { await self?.viability(ok, connection) } }
        if welcome.supports(.heartbeat) { startPulse(connection) }
        return welcome.serverName
    }

    // MARK: - Notar un corte

    /// Sin noticias del Mac durante este rato, el enlace está roto. TCP tardaba unos 25 s en darse cuenta.
    static let silenceLimit: Duration = .seconds(8)
    static let pulseInterval: Duration = .seconds(2)

    private func heard() { lastHeard = .now }

    /// Una señal cada dos segundos, y lo que sea que llegue vale de respuesta.
    private func startPulse(_ connection: FramedConnection) {
        pulse = Task { [weak self] in
            var n = 0, before = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pulseInterval)
                guard let self, !Task.isCancelled else { return }
                n += 1
                await self.beat(n, asleep: before.duration(to: .now) > Self.pulseInterval * 2, connection)
                before = .now
            }
        }
    }

    private func beat(_ n: Int, asleep: Bool, _ connection: FramedConnection) {
        guard control === connection else { return }
        // Con la app suspendida no corre nada: el silencio de ese rato no es del Mac. Se le da otra oportunidad.
        if asleep { lastHeard = .now }
        guard lastHeard.duration(to: .now) < Self.silenceLimit else { close(); return }
        Task { try? await connection.send(.ping(n)) }
    }

    /// La red dejó de servir (se fue la Wi‑Fi). A veces vuelve al momento, al cambiar de punto de acceso.
    private func viability(_ ok: Bool, _ connection: FramedConnection) async {
        guard control === connection else { return }
        viable = ok
        guard !ok else { return }
        try? await Task.sleep(for: .seconds(2))
        if !viable, control === connection { close() }
    }

    private func controlClosed(_ connection: FramedConnection) {
        guard control === connection else { return }
        close()
    }

    /// Corta el canal de archivos (la sincronización en curso falla y no sale nada más). Se usa al descartar un
    /// escaneo: así ningún archivo tardío vuelve a crear en el Mac la carpeta que acaba de ir a la Papelera.
    public func dropFileLane() {
        fileLane?.connection.cancel()
        fileLane = nil
        pendingSync = nil
    }

    /// Cierra el enlace. Después hay que crear otro `LiveLink`.
    public func close() {
        readerTask?.cancel()
        readerTask = nil
        pulse?.cancel()
        pulse = nil
        control?.cancel()
        control = nil
        fileLane?.connection.cancel()
        fileLane = nil
        feedbackContinuation.finish()
        requestContinuation.finish()
    }

    // MARK: - Canal en vivo

    public func send(state: LiveCaptureState) async throws {
        guard let control else { throw LinkError.notConnected }
        try await control.send(.liveState(state))
    }

    /// Manda un fotograma de la vista previa. Si el anterior aún no ha salido, este se descarta:
    /// con una red lenta baja el ritmo en vez de acumular retraso.
    public func sendPreview(jpeg: Data, width: Int, height: Int) async {
        guard let control, !previewBusy, jpeg.count <= TransferProtocol.maxPayloadBytes else { return }
        previewBusy = true
        previewSequence += 1
        try? await control.send(.livePreview(sequence: previewSequence, width: width, height: height), payload: jpeg)
        previewBusy = false
    }

    // MARK: - Sincronización de archivos

    /// Sube lo que al Mac le falte de la sesión (fotos, profundidad, máscaras) y después `session.json`.
    /// Si ya hay una sincronización en marcha, esta queda anotada, se hace al terminar la actual y devuelve `nil`.
    /// Si la que está en marcha falla, la anotada se pierde con ella: quien llama debe reintentar ante un error
    /// (`pendingFiles(for:)` dice cuánto queda).
    @discardableResult
    public func sync(folder: SessionFolder) async throws -> SyncReport? {
        if isSyncing {
            pendingSync = folder
            return nil
        }
        isSyncing = true
        defer { isSyncing = false }
        var current = folder
        var report: SyncReport
        repeat {
            pendingSync = nil
            do {
                report = try await syncOnce(current)
            } catch {
                // La conexión de archivos queda en un estado desconocido: se abre otra en el siguiente intento.
                fileLane?.connection.cancel()
                fileLane = nil
                throw error
            }
            if let next = pendingSync { current = next }
        } while pendingSync != nil
        return report
    }

    /// Archivos de la sesión que aún no están confirmados por el Mac.
    public func pendingFiles(for folder: SessionFolder) -> Int {
        guard let files = try? TransferPlan.prepare(folder).files else { return 0 }
        return files.filter { !confirmed.contains(Self.key($0)) }.count
    }

    private static func key(_ f: TransferFile) -> String { "\(f.path)|\(f.sha256)" }

    private func lane(for manifest: SessionManifest) async throws -> FramedConnection {
        if let fileLane, fileLane.sessionID == manifest.sessionID { return fileLane.connection }
        fileLane?.connection.cancel()
        fileLane = nil
        let hello = TransferHello(sessionID: manifest.sessionID, sessionName: manifest.name, deviceName: deviceName,
                                  fileCount: 0, totalBytes: 0, role: .files)
        let connection = try await TransferClient.open(endpoint: endpoint, key: key, hello: hello).0
        fileLane = (manifest.sessionID, connection)
        return connection
    }

    private func syncOnce(_ folder: SessionFolder) async throws -> SyncReport {
        let prepared = try TransferPlan.prepare(folder)
        let manifest = prepared.manifest, manifestData = prepared.manifestData
        let connection = try await lane(for: manifest)
        let files = prepared.files.filter { !confirmed.contains(Self.key($0)) }
        var bytes: Int64 = 0
        for file in files {
            try Task.checkCancellation()
            try await TransferClient.sendFile(file, from: folder, over: connection) { _ in }
            confirmed.insert(Self.key(file))
            bytes += file.size
        }
        let manifestFile = TransferFile(path: SessionManifest.fileName, size: Int64(manifestData.count),
                                        sha256: FileHasher.sha256Hex(of: manifestData))
        try await TransferClient.sendFile(manifestFile, from: folder, over: connection, data: manifestData) { _ in }
        try await connection.send(.finish)
        guard case .finished(_, let missing) = try await connection.receive(timeout: TransferClient.responseTimeout).0 else {
            throw TransferClientError.unexpected("se esperaba finished")
        }
        if !missing.isEmpty {
            // El Mac no tiene algo que dábamos por confirmado (p. ej. se borró allí): se vuelve a ofrecer.
            let lost = Set(missing)
            confirmed = confirmed.filter { key in !lost.contains(String(key.prefix { $0 != "|" })) }
        }
        return SyncReport(filesSent: files.count, bytesSent: bytes, shots: manifest.shots.count, missing: missing)
    }
}
