import Foundation
import Network

/// Live iPhone → Mac link during capture.
///
/// It keeps two connections with ReconStudio:
/// - the **live channel**: preview frames and capture state to the Mac, and back again what the Mac is seeing (photos
///   received, preview reconstruction, missing areas);
/// - one **file channel** per session: each photo is uploaded as soon as it is saved, so by the time the shooting ends the
///   Mac already has the whole session, verified.
///
/// Everything is resumable: if the Wi‑Fi drops, the next sync resends only what is missing.
public actor LiveLink {
    public struct Feedback: Sendable {
        public var info: LiveFeedback
        /// Optional JPEG: render of the preview reconstruction made on the Mac.
        public var image: Data?
    }

    public struct SyncReport: Sendable, Equatable {
        public var filesSent: Int
        public var bytesSent: Int64
        /// Photos in the synced manifest.
        public var shots: Int
        /// Files the Mac finds missing after the batch (they are resent in the next one).
        public var missing: [String]
    }

    public enum LinkError: Error, LocalizedError {
        case notConnected

        public var errorDescription: String? { "No link to the Mac" }
    }

    /// Bonjour name of the Mac until connected; afterwards, the concrete address of the live channel (the file channels go
    /// to the same one, without resolving again).
    private var endpoint: NWEndpoint
    /// The code, or this iPhone's own key; as soon as the Mac gives one, that is what is used.
    private var key: LinkKey
    private let deviceName: String
    private let linkID = UUID()

    private var control: FramedConnection?
    private var readerTask: Task<Void, Never>?
    private var fileLane: (sessionID: UUID, connection: FramedConnection)?
    /// Files the Mac has already confirmed on this link ("path|sha").
    private var confirmed: Set<String> = []
    private var previewBusy = false
    private var previewSequence = 0
    private var isSyncing = false
    private var pendingSync: SessionFolder?
    private var isConnecting = false
    private var pulse: Task<Void, Never>?
    private var lastHeard = ContinuousClock.now
    private var viable = true

    /// What the Mac keeps saying. Ends when the link closes.
    public nonisolated let feedback: AsyncStream<Feedback>
    private let feedbackContinuation: AsyncStream<Feedback>.Continuation
    /// Photos the Mac requests, with one image per view.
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

    /// The own key the Mac gave on this connection (to save it), if the connection was made with the code.
    public var issuedKey: LinkKey? { issued }
    private var issued: LinkKey?

    public var isConnected: Bool { control != nil }

    /// Version of ReconStudio on the other side; `nil` in the ones from before it was sent.
    public private(set) var macVersion: AppVersion?

    /// Opens the live channel (only once per link). Returns the Mac's name.
    @discardableResult
    public func connect(timeout: TimeInterval = 15) async throws -> String {
        precondition(control == nil && !isConnecting, "LiveLink.connect is called only once; to reconnect, create another link")
        isConnecting = true
        defer { isConnecting = false }
        let hello = TransferHello(sessionID: linkID, sessionName: "", deviceName: deviceName, fileCount: 0, totalBytes: 0,
                                  role: .live, wantsKey: key.isCode)
        let (connection, welcome) = try await TransferClient.open(endpoint: endpoint, key: key, hello: hello, timeout: timeout)
        if let given = welcome.key { (issued, key) = (given, given) }
        macVersion = welcome.app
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

    // MARK: - Noticing a dropout

    /// No news from the Mac for this long means the link is broken. TCP took about 25 s to notice.
    static let silenceLimit: Duration = .seconds(8)
    static let pulseInterval: Duration = .seconds(2)

    private func heard() { lastHeard = .now }

    /// One signal every two seconds, and whatever arrives counts as a reply.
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
        // With the app suspended nothing runs: the silence during that time is not the Mac's fault. It gets another chance.
        if asleep { lastHeard = .now }
        guard lastHeard.duration(to: .now) < Self.silenceLimit else { close(); return }
        Task { try? await connection.send(.ping(n)) }
    }

    /// The network stopped working (the Wi‑Fi went away). Sometimes it comes right back, when switching access points.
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

    /// Cuts the file channel (the sync in progress fails and nothing else goes out). Used when a scan is discarded: that
    /// way no late file recreates on the Mac the folder that has just gone to the Trash.
    public func dropFileLane() {
        fileLane?.connection.cancel()
        fileLane = nil
        pendingSync = nil
    }

    /// Closes the link. After that, another `LiveLink` has to be created.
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

    // MARK: - Live channel

    public func send(state: LiveCaptureState) async throws {
        guard let control else { throw LinkError.notConnected }
        try await control.send(.liveState(state))
    }

    /// Sends a preview frame. If the previous one has not gone out yet, this one is dropped: on a slow network the rate
    /// drops instead of lag piling up.
    public func sendPreview(jpeg: Data, width: Int, height: Int) async {
        guard let control, !previewBusy, jpeg.count <= TransferProtocol.maxPayloadBytes else { return }
        previewBusy = true
        previewSequence += 1
        try? await control.send(.livePreview(sequence: previewSequence, width: width, height: height), payload: jpeg)
        previewBusy = false
    }

    // MARK: - File sync

    /// Uploads whatever the Mac is missing from the session (photos, depth, masks) and then `session.json`. If a sync is
    /// already in progress, this one is noted, runs when the current one ends and returns `nil`. If the one in progress
    /// fails, the noted one is lost with it: the caller must retry on error (`pendingFiles(for:)` says how much is left).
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
                // The file connection is left in an unknown state: another one is opened on the next attempt.
                fileLane?.connection.cancel()
                fileLane = nil
                throw error
            }
            if let next = pendingSync { current = next }
        } while pendingSync != nil
        return report
    }

    /// Session files not yet confirmed by the Mac.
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
            throw TransferClientError.unexpected("expected finished")
        }
        if !missing.isEmpty {
            // The Mac is missing something we took as confirmed (e.g. it was deleted there): it is offered again.
            let lost = Set(missing)
            confirmed = confirmed.filter { key in !lost.contains(String(key.prefix { $0 != "|" })) }
        }
        return SyncReport(filesSent: files.count, bytesSent: bytes, shots: manifest.shots.count, missing: missing)
    }
}
