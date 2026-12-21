import AppKit
import UniformTypeIdentifiers
import Foundation
import ImageIO
import Network
import Observation
import ReconEngine
import ScanCore
import simd
import UserNotifications

/// ReconStudio state: session library, Wi‑Fi receiver, live capture, QA, reconstruction queue and scale.
@MainActor
@Observable
public final class StudioModel {
    public struct SessionItem: Identifiable, Hashable, Sendable {
        public var id: URL { folder.root }
        public var folder: SessionFolder
        public var manifest: SessionManifest
        /// There is a reconstructed OBJ mesh (needed for scale, STL and diagnosis).
        public var hasModel = false
        public var hasUSDZ = false
        /// Mesh date: changes with every reconstruction, and with it everything that depends on its coordinates.
        public var meshStamp: Date?
        /// Last automatic processing (`exports/auto.json`).
        public var autoReport: AutoReport?
        /// That processing matches the current capture and the STL is still there.
        public var autoUpToDate = false
        public var hasSTL = false

        public var thumbnailShot: ShotRecord? { manifest.activeShots.first ?? manifest.shots.first }

        public static func == (a: SessionItem, b: SessionItem) -> Bool {
            a.id == b.id && a.manifest == b.manifest && a.hasModel == b.hasModel && a.hasUSDZ == b.hasUSDZ && a.meshStamp == b.meshStamp
                && a.autoReport == b.autoReport && a.autoUpToDate == b.autoUpToDate && a.hasSTL == b.hasSTL
        }

        public func hash(into h: inout Hasher) { h.combine(id) }
    }

    public enum ReconPhase: Equatable {
        case idle
        case running(label: String)
        case finished
        /// It finished, but with warnings (some output failed).
        case finishedWithWarnings(String)
        case cancelled
        case failed(String)
    }

    public struct LogLine: Identifiable {
        public enum Kind { case info, warning, error, output }
        public let id = UUID()
        public var time = Date()
        public var kind: Kind
        public var text: String
    }

    public struct TransferLine: Identifiable {
        public let id = UUID()
        public var text: String
    }

    /// Bottom notice, with an optional action (e.g. open the just-received session without stealing the selection).
    public struct Banner: Equatable {
        public var text: String
        public var actionTitle: String?
        public var action: BannerAction?
    }

    public enum BannerAction: Equatable {
        case openSession(URL)
        case showLive
        case reveal(URL)
        /// Bring back from the Trash a scan just moved there (in the Trash, to where it was).
        case restoreFromTrash(trashed: URL, original: URL)
        case cancelProcessing(URL)
        /// Handle the request to process again that the AI left.
        case acceptProcessingRequest(URL)
        case process(URL)
        /// Print the new reconstruction instead of the part that was kept.
        case useNewScan(URL)
    }

    /// What is shown in the center of the window for the selected session.
    public enum DetailMode: String, CaseIterable, Identifiable {
        case model, photos, diagnostics
        public var id: String { rawValue }
        public var title: String {
            switch self {
            case .model: "Model"
            case .photos: "Photos"
            case .diagnostics: "Diagnosis"
            }
        }
        public var symbol: String {
            switch self {
            case .model: "cube.transparent"
            case .photos: "photo.on.rectangle.angled"
            case .diagnostics: "stethoscope"
            }
        }
    }

    /// Progress of a session's automatic processing.
    public struct AutoProgress: Equatable {
        public var stage: AutoPipeline.Stage
        public var fraction: Double
        public var detail: String?
    }

    /// Folder of a transfer that never completed (without `session.json`).
    public struct IncompleteTransfer: Identifiable, Equatable, Sendable {
        public var id: URL { url }
        public var url: URL
        public var bytes: Int64
    }

    /// What is known about the capture an iPhone is doing right now.
    public struct LiveCapture {
        public var deviceName: String
        public var isConnected = true
        public var state: LiveCaptureState?
        /// Session folder on the Mac, once a photo has arrived.
        public var sessionRoot: URL?
        public var feedback: LiveFeedback?
        /// Coverage map of the last 3D preview.
        public var coverage: CGImage?
        public var previewRunning = false
        /// Changes when there is a new preview model to load in the viewer.
        public var previewModelStamp: Date?
        public var previewSeconds: Double?
        public var previewTriangles: Int?
    }

    // MARK: Library

    public var sessionsRoot: URL
    public var sessions: [SessionItem] = []
    public var selectedID: URL? {
        // The AI panel stays mounted when switching scans: have it show the new one right away, without waiting for the
        // watcher.
        didSet { if selectedID != oldValue, let folder = selected?.folder { ai.load(folder: folder) } }
    }
    public var selected: SessionItem? { sessions.first { $0.id == selectedID } }
    public var banner: Banner?
    public var incompleteTransfers: [IncompleteTransfer] = []
    public var isImporting = false
    public var detailMode: DetailMode = .model {
        // Tabs stay mounted when hidden: the evolution must not keep playing while not visible.
        didSet { if detailMode != .model, evolution?.playing == true { evolution?.playing = false } }
    }
    public var showInspector = true
    /// Points marked in the viewer for the calipers or a dimension (model coordinates).
    public var pickedPoints: [SIMD3<Float>] = []

    // MARK: Automatic processing

    /// Process on its own (from photos to STL) every capture the iPhone marks as finished.
    public var autoProcess = UserDefaults.standard.object(forKey: "autoProcess") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoProcess, forKey: "autoProcess") }
    }
    public var autoQueue: [URL] = []
    public private(set) var autoRunningID: URL?
    public var autoProgress: AutoProgress?
    private var autoRun: AutoPipeline.Run?
    private var lastFeedbackSent: (stage: AutoPipeline.Stage, fraction: Double)?

    // MARK: Wi‑Fi receiver

    public var pairingCode: String
    public var serviceName: String
    public var isServerRunning = false
    public var serverStatus = "Stopped"
    public var transferLog: [TransferLine] = []
    public var receivedBytes: Int64 = 0
    var server: TransferServer?
    /// File connections open per session (one transfer uses several; a single line is logged).
    private var fileLanes: [UUID: Int] = [:]
    private var didAutostart = false
    private var restartAttempts = 0

    // MARK: Live capture

    /// Meshes and layers the viewer already loaded (see `ViewerCache`).
    @ObservationIgnored let viewerCache = ViewerCache()
    /// Current live link connection.
    @ObservationIgnored private var livePeer: String?
    /// Automatic processing task (cancelling it also stops the steps that are not the reconstruction).
    @ObservationIgnored private var autoTask: Task<Void, Never>?

    public var live: LiveCapture? {
        didSet {
            // Summaries that only change when there is something new: the root and the sidebar rows read these, not `live`
            // (which changes with every state the iPhone sends, several times per second).
            let active = live != nil
            if liveActive != active { liveActive = active }
            let root = live?.isConnected == true ? live?.sessionRoot : nil
            if liveCaptureRoot != root { liveCaptureRoot = root }
        }
    }
    public private(set) var liveActive = false
    /// Session the iPhone is capturing right now (connected).
    public private(set) var liveCaptureRoot: URL?
    /// Last frame from the iPhone camera. Kept apart from `live` on purpose: it arrives 8 times per second and, inside
    /// `live`, every frame redrew the whole window (the root, the sidebar and every row read `live`).
    public var livePreviewImage: CGImage?
    /// The detail panel shows the live capture instead of the selected session.
    public var showLive = false {
        didSet { if showLive, !oldValue { decodePendingPreview() } }
    }
    /// Last undecoded frame while nobody is watching the camera (nothing is spent on it).
    @ObservationIgnored private var pendingPreviewJPEG: Data?
    @ObservationIgnored private var decodingPreview = false
    private var coordinator: LiveCoordinator?
    private let reconBusy = BusyFlag()
    private let previewSlot = PreviewSlot()

    // MARK: QA

    public var quality: [Int: FrameQuality] = [:]
    public var qaProgress: Double?
    /// Recomputing the part masks (0…1).
    public var partMasksProgress: Double?

    // MARK: Reconstruction

    public var settings = ReconSettings.defaults()
    public var phase: ReconPhase = .idle
    public var progress: Double = 0
    public var stage: String?
    public var remaining: TimeInterval?
    public var downsamplingAlert = false
    public var log: [LogLine] = []
    public var lastBench: BenchRecord?
    public var queue: [URL] = []
    private var runner: ReconRunner?
    /// Session being reconstructed (or whose scales are being recomputed after reconstructing).
    public private(set) var runningSessionID: URL?

    public let memoryTier = ReconSettings.memoryTier()

    /// Diagnosis and activity of the connected AI in the selected session.
    public let ai = AIModel()
    /// What the connected AI is allowed to do (the MCP server reads it on every call).
    public var aiPermissions: AIPermissions {
        didSet { try? aiPermissions.save(sessionsRoot) }
    }
    /// Show the model draft in the viewer while the AI draws it.
    public var followAI: Bool = UserDefaults.standard.object(forKey: "followAI") as? Bool ?? true {
        didSet { UserDefaults.standard.set(followAI, forKey: "followAI") }
    }
    /// The window for recording a demo video is open.
    public var showDemoVideo = false
    /// The window for connecting an AI is open.
    public var showConnectAI = false

    /// Something else to show in the viewer instead of the current part: the AI's draft or the part at another moment.
    public struct StagePreview: Equatable, Sendable {
        public enum Source: Hashable, Sendable {
            case draft, history(String)
            /// The part at one moment, painted by how much it changed since another.
            case change(from: String, to: String)
        }
        public var session: URL
        public var source: Source
        public var title: String
    }
    /// Walk through the part's moments in the viewer (nil: the current one is shown).
    public struct EvolutionView: Equatable, Sendable {
        public enum Mode: String, CaseIterable, Sendable { case shape, change, total }
        public var session: URL
        public var step: String
        public var mode: Mode = .shape
        public var playing = false
    }
    public var evolution: EvolutionView?

    /// The moments of the scan being viewed.
    public var evolutionSteps: [EvolutionStep] { ai.folder == selected?.folder ? ai.steps : [] }

    /// Opens the walkthrough at a moment (or from the beginning, playing).
    public func showEvolution(at step: String? = nil) {
        guard let id = selectedID, let first = evolutionSteps.first else { return }
        detailMode = .model
        evolution = .init(session: id, step: step ?? first.id, mode: evolution?.mode ?? .shape, playing: step == nil && evolutionSteps.count > 1)
    }

    /// Forward or back; it stops on reaching the end.
    public func moveEvolution(_ n: Int) {
        let steps = evolutionSteps
        guard let now = evolution, let i = steps.firstIndex(where: { $0.id == now.step }) else { return }
        let next = min(max(i + n, 0), steps.count - 1)
        evolution?.step = steps[next].id
        if next == steps.count - 1 { evolution?.playing = false }
    }
    /// Point marked in the viewer (mm, STL system).
    public var stageMark: SIMD3<Double>?

    /// What rules in the viewer: what the user chose or, if the AI is drawing, its draft.
    public var stagePreview: StagePreview? {
        if let e = evolution, e.session == selectedID, let i = evolutionSteps.firstIndex(where: { $0.id == e.step }) {
            let steps = evolutionSteps
            // The first one has nothing to compare with.
            let source: StagePreview.Source = e.mode == .shape || i == 0 ? .history(e.step) : .change(from: steps[e.mode == .change ? i - 1 : 0].id, to: e.step)
            return StagePreview(session: e.session, source: source, title: steps[i].title)
        }
        guard followAI, let id = selectedID, ai.isLive, ai.draftStamp != nil,
              let last = ai.activity?.steps.last(where: { ["build_model", "edit_model", "fit_model", "apply_model", "use_model", "import_model", "undo_edit", "edit_mesh", "clean_remnants", "apply_print_fix", "perfect_shape"].contains($0.tool) }),
              // While it is being applied (a few seconds) the draft stays: it is what will remain.
              ["build_model", "edit_model", "fit_model"].contains(last.tool) || (last.tool == "apply_model" && last.finishedAt == nil) else { return nil }
        return StagePreview(session: id, source: .draft, title: "Draft by \(ai.activity?.clientName ?? "the AI")")
    }

    // MARK: Calibration sheet and scale

    /// Measurements of the printed sheet (remembered across sessions: it is the same sheet).
    public var sheetMeasuredHorizontal = UserDefaults.standard.string(forKey: "sheetMeasuredHorizontal") ?? "" {
        didSet {
            UserDefaults.standard.set(sheetMeasuredHorizontal, forKey: "sheetMeasuredHorizontal")
            sheetTyped()
        }
    }
    public var sheetMeasuredVertical = UserDefaults.standard.string(forKey: "sheetMeasuredVertical") ?? "" {
        didSet {
            UserDefaults.standard.set(sheetMeasuredVertical, forKey: "sheetMeasuredVertical")
            sheetTyped()
        }
    }
    /// What they were measured with (`nil`: from before it was asked).
    public var sheetMethod = UserDefaults.standard.string(forKey: "sheetMethod").flatMap(SheetMeasureMethod.init(rawValue:)) {
        didSet { UserDefaults.standard.set(sheetMethod?.rawValue, forKey: "sheetMethod") }
    }
    /// Typing over a calculated size makes it a measured one.
    private func sheetTyped() { if sheetMethod == .estimated { sheetMethod = .ruler } }
    public var markerProgress: Double?
    /// Calibration sheet assistant open.
    public var showSheetWizard = false
    public var lidarBusy = false
    public var exportBusy = false

    public var sheetInfo: CalibrationSheetInfo {
        func parse(_ s: String) -> Double? { Double(s.replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: .whitespaces)) }
        return CalibrationSheetInfo(measuredHorizontalMillimeters: parse(sheetMeasuredHorizontal),
                                    measuredVerticalMillimeters: parse(sheetMeasuredVertical), method: sheetMethod)
    }

    /// The sheet a session is computed with: a measurement made by hand (here, or on the iPhone) before a calculated size.
    private func sheet(for folder: SessionFolder) -> CalibrationSheetInfo? {
        if sheetInfo.isMeasuredByHand { return sheetInfo }
        if let own = (try? folder.readManifest())?.calibrationSheet, own.isMeasuredByHand { return own }
        return sheetInfo.isMeasured ? sheetInfo : nil
    }

    private func remember(_ sheet: CalibrationSheetInfo) {
        guard let h = sheet.measuredHorizontalMillimeters, let v = sheet.measuredVerticalMillimeters else { return }
        sheetMeasuredHorizontal = String(format: "%.2f", h)
        sheetMeasuredVertical = String(format: "%.2f", v)
        sheetMethod = sheet.method
    }

    /// Uses the size that depth or ARKit give the sheet, until someone measures it.
    public func useCalculatedSheet(_ sheet: CalibrationSheetInfo, for folder: SessionFolder) async {
        remember(sheet)
        await estimateMarkerScale(for: folder, using: sheet)
    }

    /// Warning text if the typed sheet measurements are not believable or deviate far from nominal.
    public var sheetWarning: String? {
        let info = sheetInfo
        do { try info.validate() } catch { return error.localizedDescription }
        if case .suspicious? = info.printCheck { return info.printCheck?.message }
        return nil
    }

    static let main = StudioModel()

    public init(sessionsRoot: URL? = nil) {
        let defaults = UserDefaults.standard
        let root = sessionsRoot
            ?? defaults.string(forKey: "sessionsRoot").map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appending(path: "ReconStudio/Sessions", directoryHint: .isDirectory)
        self.sessionsRoot = root
        aiPermissions = AIPermissions.load(root)
        let code = defaults.string(forKey: "pairingCode") ?? TransferServer.makePairingCode()
        defaults.set(code, forKey: "pairingCode")
        pairingCode = code
        // `-serviceName` (launch argument) gives another name on the network: a test copy is not confused with the real
        // one.
        serviceName = defaults.string(forKey: "serviceName") ?? "ReconStudio · \(Host.current().localizedName ?? "Mac")"
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // A change was undone or a measurement corrected from the app: STL, viewer and print status up to date.
        ai.onModelEdited = { [weak self] folder in
            guard let self else { return }
            // This app changed it: keep the watcher for outside changes from announcing it as the AI's.
            self.externalStamps[folder.root] = Self.externalStamps(folder)
            self.refresh(folder.root)
            self.cropRevision += 1
            if let item = self.sessions.first(where: { $0.id == folder.root }) { self.rebuildSTL(item, because: "the change to the part") }
        }
        // Working folders that RealityKit left behind from earlier runs that closed midway.
        Task.detached(priority: .utility) { ReconRunner.sweepStaleWorkFolders() }
        reload()
        watchExternalChanges()
        watchSlicers()
        resumeInterrupted()
    }

    /// The app closed in the middle of processing: it is resumed. Before, the scan stayed in "Error" without saying why.
    private func resumeInterrupted() {
        for item in sessions {
            // If it is not finished because someone else is doing it (another copy of the app, `scanit auto`), it is none
            // of our business.
            guard let r = item.autoReport, r.finishedAt == nil, !AutoPipeline.isRunning(item.folder) else { continue }
            if autoProcess, r.shouldResume, item.manifest.captureFinishedAt != nil || item.manifest.guided == nil {
                enqueueAuto(item.id, announce: false)
            } else {
                AutoPipeline.restorePrevious(item.folder)
                refresh(item.id)
            }
        }
    }

    // MARK: - Outside changes (the AI connected over MCP, or another copy of the app)

    /// Dates of what another program changes when touching up a session: the manifest (preparation, crop, dimensions), the
    /// AI's change list and the STL.
    @ObservationIgnored private var externalStamps: [URL: [Date?]] = [:]
    @ObservationIgnored private var externalWatch: Task<Void, Never>?
    @ObservationIgnored private var externalTick = 0

    // MARK: Missing photos (see PhotoRequestViews)

    /// The request of each scan that has one.
    var photoRequests: [URL: PhotoRequest] = [:]
    var preparingPhotoRequest = false
    /// Already sent to the connected iPhone.
    @ObservationIgnored var deliveredPhotoRequests: Set<UUID> = []
    /// Requested photos that have arrived and are waiting to be added to their scan.
    @ObservationIgnored var arrivedPhotos: Set<SessionFolder> = []

    nonisolated private static func externalStamps(_ folder: SessionFolder) -> [Date?] {
        [folder.manifestURL, AssistantEditLog.url(folder), folder.scaledSTLURL].map {
            try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        }
    }

    /// Every half second it looks at the session on screen (and every few seconds the others) and, if another program
    /// changed it, updates the viewer, the print check and the change list, and reports what changed. What the app itself
    /// does does not count.
    private func watchExternalChanges() {
        externalWatch?.cancel()
        externalWatch = Task { [weak self] in
            while !Task.isCancelled {
                // Half a second only when it matters: with the app in front or an AI working. In the background, every two.
                try? await Task.sleep(for: .seconds(NSApp?.isActive == true || self?.ai.isLive == true ? 0.5 : 2))
                if let folder = self?.selected?.folder { self?.ai.load(folder: folder) }
                self?.ai.poll()
                self?.checkExternalChanges()
            }
        }
    }

    func checkExternalChanges() {
        externalTick += 1
        if !arrivedPhotos.isEmpty { mergeRequestedPhotos() }
        let all = externalTick % (NSApp?.isActive == true ? 12 : 3) == 0
        for item in sessions where all || item.id == selectedID {
            if let request = ProcessingRequest.load(item.folder), request.status == .pending { handle(request, for: item) }
            if let request = PhotoRequest.load(item.folder), request != photoRequests[item.id] { photoRequestChanged(request, for: item) }
            let now = Self.externalStamps(item.folder)
            let before = externalStamps[item.id]
            externalStamps[item.id] = now
            // First time, no changes, or this app is changing it (processing, STL): nothing to do.
            guard let before, before != now, !refreshingSTL.contains(item.id), !isQueuedOrProcessing(item.id),
                  runningSessionID != item.id else { continue }
            let editsChanged = before[1] != now[1]
            refresh(item.id)
            guard editsChanged else { continue }
            let log = AssistantEditLog.load(item.folder)
            if item.id == selectedID {
                cropRevision += 1
            }
            guard let last = log.last else { continue }
            let what = last.undone ? "undid \(last.id) “\(last.title)”" : "applied \(last.id) “\(last.title)”"
            let who = last.author ?? "The AI"
            let size = last.after.map(\.sizeMillimeters).flatMap { $0.count == 3 ? String(format: " · %.1f × %.1f × %.1f mm", $0[0], $0[1], $0[2]) : nil } ?? ""
            if item.id == selectedID {
                say("\(who) \(what)\(size)")
            } else {
                say("\(who) \(what) in “\(item.manifest.name)”", actionTitle: "Open", action: .openSession(item.id))
            }
        }
    }

    /// The AI asked to process again: it is done on its own only if the user allows it to change the part; otherwise, the
    /// user is asked with a notice.
    private func handle(_ request: ProcessingRequest, for item: SessionItem) {
        guard aiPermissions.edits else {
            var request = request
            request.status = .rejected
            request.message = "the user does not allow the AI to change the part: the user decides from the app's notice"
            try? request.save(item.folder)
            say("The AI asks to process “\(item.manifest.name)” again" + (request.reason.isEmpty ? "" : ": \(request.reason)"),
                actionTitle: "Process", action: .acceptProcessingRequest(item.id))
            return
        }
        acceptProcessingRequest(item.id, byUser: false)
    }

    func acceptProcessingRequest(_ id: URL, byUser: Bool) {
        guard let item = sessions.first(where: { $0.id == id }), var request = ProcessingRequest.load(item.folder) else { return }
        guard !isQueuedOrProcessing(id), runningSessionID != id else {
            request.status = .rejected
            request.message = "it was already processing: wait for it to finish and ask again if needed"
            try? request.save(item.folder)
            return
        }
        if !request.excludePhotos.isEmpty {
            let wanted = Set(request.excludePhotos)
            try? item.folder.updateManifest { m in
                for i in m.shots.indices where wanted.contains(m.shots[i].index) {
                    m.shots[i].excluded = true
                    m.shots[i].exclusionReason = Curation.manualExclusionReason
                }
            }
            refresh(id)
            ai.invalidate(folder: item.folder)
        }
        if let detail = request.detail.flatMap(ReconSettings.Detail.init(rawValue:)) { detailOverride[id] = detail }
        request.status = .accepted
        request.message = byUser ? "the user accepted it; queued in ReconStudio" : "queued in ReconStudio"
        try? request.save(item.folder)
        let what = "process “\(item.manifest.name)” again" + (request.detail.map { " (detail \($0))" } ?? "")
            + (request.excludePhotos.isEmpty ? "" : " without \(request.excludePhotos.count) photo(s)")
        log.append(LogLine(kind: .info, text: "AI → \(what)" + (request.reason.isEmpty ? "" : ": \(request.reason)")))
        process(id)
        say("The AI asked to \(what)", actionTitle: id == selectedID ? nil : "Open", action: id == selectedID ? nil : .openSession(id))
    }

    /// Adds the photos (with their mask and depth) from another scan of the same part to this one, to reconstruct
    /// everything together: e.g. a scan with the front camera's TrueDepth on top of the normal scan.
    func mergeSessions(into destination: URL, from source: URL) {
        guard !isQueuedOrProcessing(destination), runningSessionID != destination,
              let dest = sessions.first(where: { $0.id == destination }), let src = sessions.first(where: { $0.id == source }) else {
            say("Cannot combine while processing")
            return
        }
        let to = dest.folder, from = src.folder
        Task {
            do {
                let report = try await Task.detached(priority: .userInitiated) { try SessionMerge.merge(into: to, from: from) }.value
                refresh(destination)
                ai.invalidate(folder: to)
                log.append(LogLine(kind: .info, text: "“\(dest.manifest.name)” ← “\(src.manifest.name)”: \(report.text)"))
                say("Added to “\(dest.manifest.name)”: \(report.text). Process it to reconstruct everything together",
                    actionTitle: "Process", action: .process(destination))
            } catch {
                say("Could not combine: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Library

    private static func makeItem(_ url: URL) -> SessionItem? {
        let folder = SessionFolder(root: url)
        guard let manifest = try? folder.readManifest() else { return nil }
        var item = SessionItem(folder: folder, manifest: manifest)
        if let obj = ReconOutputs.objURL(for: folder) {
            item.hasModel = true
            item.meshStamp = try? obj.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        }
        item.hasUSDZ = FileManager.default.fileExists(atPath: folder.modelUSDZURL.path)
        item.hasSTL = FileManager.default.fileExists(atPath: folder.scaledSTLURL.path)
        item.autoReport = AutoPipeline.loadReport(folder)
        item.autoUpToDate = item.autoReport.map { $0.succeeded && $0.fingerprint == AutoPipeline.fingerprint(manifest) && item.hasSTL } ?? false
        return item
    }

    public func reload() {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: sessionsRoot, includingPropertiesForKeys: [.isDirectoryKey],
                                                                 options: [.skipsHiddenFiles])) ?? []
        let all = dirs.compactMap(Self.makeItem).sorted { $0.manifest.createdAt > $1.manifest.createdAt }
        // The missing photos from another scan are not a scan: they are added to it (unless it no longer exists).
        let known = Set(all.map(\.manifest.sessionID))
        sessions = all.filter { $0.manifest.complements.map { !known.contains($0) } ?? true }
        arrivedPhotos = Set(all.filter { i in
            i.manifest.complements != nil && i.manifest.captureFinishedAt != nil && !sessions.contains(i) && !PhotoRequests.isAbsorbed(i.manifest, among: all.map(\.manifest))
        }.map(\.folder))
        for item in sessions { photoRequests[item.id] = PhotoRequest.load(item.folder) }
        scanIncompleteTransfers(dirs)
        if selected == nil {
            selectedID = nil
            select(sessions.first?.id) // also loads its saved settings
        } else {
            loadCachedQuality()
        }
    }

    /// Rereads a single session from disk (adds it if new, removes it if it no longer exists).
    public func refresh(_ id: URL) {
        let index = sessions.firstIndex { $0.id == id }
        guard let item = Self.makeItem(id), !(item.manifest.complements.map { target in sessions.contains { $0.manifest.sessionID == target } } ?? false) else {
            if let index {
                sessions.remove(at: index)
                if selectedID == id {
                    selectedID = nil
                    select(sessions.first?.id)
                }
            }
            return
        }
        if let index {
            if sessions[index] != item { sessions[index] = item }
        } else {
            sessions.append(item)
            sessions.sort { $0.manifest.createdAt > $1.manifest.createdAt }
        }
        refreshSTLIfScaleChanged(item)
    }

    /// Sessions whose STL is being rebuilt with the new scale.
    private var refreshingSTL: Set<URL> = []
    /// Scale at which rebuilding each session's STL already failed: not retried (nor is the notice repeated) with the same
    /// one.
    private var failedSTLRefresh: [URL: Double] = [:]

    /// If the scale changed after processing (sheet recomputed, calipers, another preferred source), the STL is rebuilt on
    /// its own in a second. Before, "Show the STL" gave the file with the old scale while the inspector already showed the
    /// new one, and only ⌘E fixed it.
    private func refreshSTLIfScaleChanged(_ item: SessionItem) {
        guard AutoPipeline.stlScaleIsStale(item.autoReport, manifest: item.manifest),
              failedSTLRefresh[item.id] != item.manifest.effectiveScale.factor else { return }
        rebuildSTL(item, because: "the new scale")
    }

    /// Rebuilds the processing STL (without reconstructing, in a second) when something that defines it changes: the scale,
    /// the part crop or how it rests. Otherwise, "Show the STL" would give the previous file.
    private func rebuildSTL(_ item: SessionItem, because reason: String) {
        guard item.hasSTL, item.autoReport?.succeeded == true, !refreshingSTL.contains(item.id),
              !isQueuedOrProcessing(item.id), runningSessionID != item.id else { return }
        refreshingSTL.insert(item.id)
        let factor = item.manifest.effectiveScale.factor
        let folder = item.folder, id = item.id, sessionID = item.manifest.sessionID, shots = item.manifest.shots.count
        Task {
            defer { refreshingSTL.remove(id) }
            do {
                let report = try await Task.detached { try AutoPipeline.refreshSTL(folder: folder) }.value
                failedSTLRefresh[id] = nil
                refresh(id)
                guard let stl = report.stl, let current = sessions.first(where: { $0.id == id }) else { return }
                let size = String(format: "%.1f × %.1f × %.1f mm", stl.sizeMillimeters[0], stl.sizeMillimeters[1], stl.sizeMillimeters[2])
                let tolerance = ScalePrecision.estimate(current.manifest)
                    .map { "±" + ScalePrecision.mm($0.millimeters(over: stl.sizeMillimeters.max() ?? 0)) }
                log.append(LogLine(kind: .output, text: "STL rebuilt with \(reason): \(size)" + (tolerance.map { " (\($0))" } ?? "")))
                say("STL updated with \(reason): \(size)")
                // If the iPhone is still looking at this scan, let it see the right measurement.
                server?.sendFeedback(LiveFeedback(sessionID: sessionID, receivedShots: shots,
                                                  status: "STL ready on the Mac · \(size)" + (tolerance.map { " · \($0)" } ?? ""),
                                                  hints: [], sizeMillimeters: stl.sizeMillimeters))
            } catch {
                failedSTLRefresh[id] = factor
                log.append(LogLine(kind: .warning, text: "Could not rebuild the STL with \(reason): \(error.localizedDescription). Use Export for printing (⌘E)."))
            }
        }
    }

    public func select(_ id: URL?) {
        // A click on the empty space of the list does not deselect: the app would be left with nothing to show.
        guard let id else {
            if sessions.isEmpty { selectedID = nil; quality = [:] }
            return
        }
        showLive = false
        guard id != selectedID else { return }
        selectedID = id
        pickedPoints = []
        evolution = nil
        stageMark = nil
        if let folder = selected?.folder { ai.load(folder: folder) }
        loadCachedQuality()
        if let s = selected, let saved = ReconSettings.load(from: s.folder.exportsDirectory.appending(path: "recon_settings.json")) {
            settings = saved
        }
    }

    private func loadCachedQuality() {
        guard let s = selected else { quality = [:]; return }
        let folder = s.folder, shots = s.manifest.shots, id = s.id
        // Hundreds of `meta/*.json`: off the main thread.
        Task {
            let loaded = await Task.detached(priority: .userInitiated) { () -> [Int: FrameQuality] in
                var q: [Int: FrameQuality] = [:]
                for shot in shots {
                    if let meta = folder.readMeta(index: shot.index), meta.frameSHA256 == shot.sha256, let quality = meta.quality {
                        q[shot.index] = quality
                    }
                }
                return q
            }.value
            if selectedID == id { quality = loaded }
        }
    }

    /// Imports a folder: a complete session (with `session.json`) or loose photos (AirDrop, Camera app). Copying and
    /// computing the SHA-256 of hundreds of photos takes a while: it is done off the main thread.
    public func importFolder(_ url: URL) {
        guard !isImporting else { return }
        isImporting = true
        let destination = sessionsRoot.appending(path: "\(url.lastPathComponent)-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        say("Importing “\(url.lastPathComponent)”…")
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> Result<Void, any Error> in
                let fm = FileManager.default
                do {
                    if SessionFolder(root: url).hasManifest {
                        try fm.copyItem(at: url, to: destination)
                    } else {
                        try SessionFolder.importLooseImages(from: url, into: destination, name: url.lastPathComponent)
                    }
                    return .success(())
                } catch {
                    try? fm.removeItem(at: destination) // nothing half-done in the library
                    return .failure(error)
                }
            }.value
            isImporting = false
            switch result {
            case .success:
                refresh(destination.standardizedFileURL)
                select(destination.standardizedFileURL)
                say("Imported “\(url.lastPathComponent)”")
            case .failure(let error):
                say("Could not import: \(error.localizedDescription)")
            }
        }
    }

    public func reveal(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    public func say(_ text: String, actionTitle: String? = nil, action: BannerAction? = nil) {
        banner = Banner(text: text, actionTitle: actionTitle, action: action)
    }

    public func perform(_ action: BannerAction) {
        switch action {
        case .openSession(let id): select(id)
        case .showLive: showLive = true
        case .reveal(let url): reveal(url)
        case .useNewScan(let id): useNewScan(id)
        case .restoreFromTrash(let trashed, let original): restoreFromTrash(trashed, to: original)
        case .cancelProcessing(let id): cancelProcessing(id)
        case .acceptProcessingRequest(let id): acceptProcessingRequest(id, byUser: true)
        case .process(let id): process(id)
        }
        banner = nil
    }

    // MARK: - Deleting scans

    /// Moves the scan to the Trash: it is recovered with "Undo" or from the Finder. Not possible while it is processing
    /// (the reconstruction would keep writing into it) or while it is arriving from the iPhone.
    public func trashSession(_ id: URL? = nil) {
        guard let id = id ?? selectedID, let item = sessions.first(where: { $0.id == id }) else { return }
        let name = item.manifest.name
        if runningSessionID == id {
            say("“\(name)” is processing: cancel it before moving it to the Trash",
                actionTitle: "Cancel processing", action: .cancelProcessing(id))
            return
        }
        if live?.isConnected == true, live?.sessionRoot == id, live?.state?.cancelled != true {
            say("“\(name)” is arriving from the iPhone right now: finish or cancel the capture first")
            return
        }
        autoQueue.removeAll { $0 == id }
        queue.removeAll { $0 == id }
        let wasSelected = selectedID == id
        var trashed: NSURL?
        do {
            try FileManager.default.trashItem(at: id, resultingItemURL: &trashed)
        } catch {
            say("Could not move “\(name)” to the Trash: \(error.localizedDescription)")
            return
        }
        ai.invalidate(folder: item.folder)
        if wasSelected {
            // The next one in the list (or the previous if it was the last), not the first: as in the Finder or Photos.
            let index = sessions.firstIndex { $0.id == id } ?? 0
            let rest = sessions.filter { $0.id != id }
            selectedID = nil
            select(rest.isEmpty ? nil : rest[min(index, rest.count - 1)].id)
        }
        refresh(id)
        if let trashed = trashed as URL? {
            say("“\(name)” is in the Trash", actionTitle: "Undo", action: .restoreFromTrash(trashed: trashed, original: id))
        } else {
            say("“\(name)” is in the Trash")
        }
    }

    private func restoreFromTrash(_ trashed: URL, to original: URL) {
        do {
            try FileManager.default.moveItem(at: trashed, to: original)
            refresh(original)
            select(original)
        } catch {
            say("Could not recover from the Trash: \(error.localizedDescription). It is in the Finder's Trash.",
                actionTitle: "Show", action: .reveal(trashed))
        }
    }

    // MARK: - Incomplete transfers

    private func scanIncompleteTransfers(_ dirs: [URL]) {
        let receiving = Set(fileLanes.keys.map(\.uuidString))
        let candidates = dirs.filter {
            !SessionFolder(root: $0).hasManifest && !receiving.contains($0.lastPathComponent) && UUID(uuidString: $0.lastPathComponent) != nil
        }
        guard !candidates.isEmpty else { incompleteTransfers = []; return }
        Task {
            let found = await Task.detached(priority: .utility) {
                candidates.map { IncompleteTransfer(url: $0, bytes: FolderSize.bytes($0)) }.filter { $0.bytes > 0 }
            }.value
            incompleteTransfers = found
        }
    }

    /// Deletes the folders of transfers that were cut off and never completed.
    ///
    /// The list is from when it was looked at: since then the iPhone may have gone on and finished sending, and then it is
    /// a whole scan. It is checked again, and they go to the Trash.
    public func deleteIncompleteTransfers() {
        let receiving = Set(fileLanes.keys.map(\.uuidString))
        let urls = incompleteTransfers.map(\.url).filter { !SessionFolder(root: $0).hasManifest && !receiving.contains($0.lastPathComponent) }
        incompleteTransfers = []
        Task.detached(priority: .utility) { for url in urls { try? FileManager.default.trashItem(at: url, resultingItemURL: nil) } }
    }

    // MARK: - Wi‑Fi receiver

    /// Starts the receiver when the app opens, only once (not every time a window opens).
    public func autostartReceiver() {
        guard !didAutostart else { return }
        didAutostart = true
        // `-autostartReceiver NO` at launch avoids opening the port (useful in tests). Launch arguments arrive as text
        // ("NO"): `bool(forKey:)` interprets them correctly.
        let d = UserDefaults.standard
        if d.object(forKey: "autostartReceiver") == nil || d.bool(forKey: "autostartReceiver") { startServer() }
    }

    public func startServer() {
        guard server == nil else { return }
        let server = TransferServer(sessionsRoot: sessionsRoot, serviceName: serviceName, pairingCode: pairingCode, keyring: keyring)
        let slot = previewSlot
        // For tests: `-advertiseReceiver NO` does not advertise over Bonjour and `-receiverPort N` sets the port.
        let defaults = UserDefaults.standard
        let advertise = defaults.object(forKey: "advertiseReceiver") == nil || defaults.bool(forKey: "advertiseReceiver")
        let port = UInt16(exactly: defaults.integer(forKey: "receiverPort")).flatMap { $0 > 0 ? NWEndpoint.Port(rawValue: $0) : nil } ?? .any
        do {
            try server.start(port: port, advertise: advertise) { [weak self, weak server] event in
                // Preview frames arrive several times per second: only the latest travels to the main thread.
                if case .receiver(let e, _) = event, case .livePreview(let jpeg, _, _) = e.kind {
                    if slot.put(jpeg) { Task { @MainActor in self?.consumePreview() } }
                    return
                }
                Task { @MainActor in
                    // Notices from an already replaced receiver (e.g. after regenerating the code) do not count.
                    guard let self, let server, self.server === server else { return }
                    self.handle(event)
                }
            }
            self.server = server
            isServerRunning = true
            serverStatus = "Starting…"
        } catch {
            serverStatus = "Error: \(error.localizedDescription)"
        }
    }

    public func stopServer() {
        server?.stop()
        server = nil
        isServerRunning = false
        serverStatus = "Stopped"
        fileLanes = [:]
        endLive()
    }

    /// Own keys of the paired iPhones, in the Keychain.
    ///
    /// Only with the app signed by a team: with the ad hoc signature of a development build, which changes every time,
    /// macOS asks the user for permission to read its own key and the app stays stopped until they answer. Those use the
    /// code and that's it.
    @ObservationIgnored private lazy var keyring: LinkKeyring = {
        guard let id = Bundle.main.bundleIdentifier, LinkKeychain.isTeamSigned else { return LinkKeyring(saved: nil) { _ in } }
        let service = "\(id).enlace", account = "iphones"
        return LinkKeyring(saved: LinkKeychain.load(service: service, account: account)) { LinkKeychain.save($0, service: service, account: account) }
    }()

    public func regeneratePairingCode() {
        pairingCode = TransferServer.makePairingCode()
        UserDefaults.standard.set(pairingCode, forKey: "pairingCode")
        keyring.revokeAll()
        if isServerRunning { stopServer(); startServer() }
    }

    private func handle(_ event: TransferServer.Event) {
        switch event {
        case .listening(let port):
            restartAttempts = 0
            serverStatus = "Listening" + (port.map { " on port \($0)" } ?? "")
        case .stopped(let error):
            // Only arrives if the receiver stops on its own (network change, sleep): it is retried a couple of times.
            server?.stop()
            server = nil
            isServerRunning = false
            serverStatus = error.map { "Stopped: \($0)" } ?? "Stopped"
            fileLanes = [:]
            endLive()
            if error != nil, restartAttempts < 3 {
                restartAttempts += 1
                Task {
                    try? await Task.sleep(for: .seconds(2))
                    if self.server == nil { self.startServer() }
                }
            }
        case .connectionError(let m):
            appendTransfer("✗ \(m)")
        case .receiver(let e, let peer):
            switch e.kind {
            case .accepted(let hello):
                if hello.isLive {
                    livePeer = peer
                    live = LiveCapture(deviceName: hello.deviceName)
                    appendTransfer("● Live: \(hello.deviceName)")
                    if let gap = AppVersion.difference(of: hello.appVersion) {
                        // Each one is installed on its own, and updating only one is easy to miss.
                        let which = hello.appVersion.map { " (\($0.text))" } ?? ""
                        let text = gap == .older ? "scanIT on \(hello.deviceName) is older than this ReconStudio\(which): update it too"
                            : "scanIT on \(hello.deviceName) is newer than this ReconStudio\(which): update ReconStudio too"
                        appendTransfer("⚠︎ \(text)")
                        say(text, actionTitle: showLive ? nil : "View live", action: showLive ? nil : .showLive)
                    } else if !showLive {
                        say("\(hello.deviceName) is capturing live", actionTitle: "View", action: .showLive)
                    }
                    startCoordinator()
                    deliveredPhotoRequests = []
                } else {
                    let lanes = fileLanes[hello.sessionID, default: 0]
                    fileLanes[hello.sessionID] = lanes + 1
                    if lanes == 0, live?.isConnected != true {
                        let size = hello.totalBytes > 0
                            ? " (\(hello.fileCount) files, \(ByteCountFormatter.string(fromByteCount: hello.totalBytes, countStyle: .file)))" : ""
                        appendTransfer("↓ \(hello.deviceName): “\(hello.sessionName)”\(size)")
                    }
                }
            case .rejected(let reason):
                appendTransfer("✗ Rejected \(peer): \(reason)")
            case .chunk(let bytes):
                receivedBytes += Int64(bytes)
            case .fileStored:
                break
            case .fileFailed(let path, let reason):
                appendTransfer("✗ \(path): \(reason)")
            case .sessionCompleted(let folder):
                sessionSynced(folder)
            case .liveState(let state):
                if state.cancelled == true, let id = state.sessionID {
                    discardCancelled(sessionID: id, device: live?.deviceName)
                } else {
                    live?.state = state
                    photoRequestProgress(state)
                }
            case .livePreview:
                break // handled in `consumePreview`
            case .liveReady:
                deliverPhotoRequests()
            case .disconnected(let hello):
                guard let hello else { break }
                if hello.isLive {
                    // After a brief drop the iPhone has already reconnected by the time the Mac gives up on the old link:
                    // that late notice ended the capture with the iPhone still shooting.
                    guard livePeer == nil || livePeer == peer else { break }
                    livePeer = nil
                    appendTransfer("○ Live link with \(hello.deviceName) ended")
                    endLive()
                } else if let lanes = fileLanes[hello.sessionID] {
                    fileLanes[hello.sessionID] = lanes > 1 ? lanes - 1 : nil
                }
            }
        }
    }

    private func appendTransfer(_ s: String) {
        transferLog.insert(TransferLine(text: s), at: 0)
        if transferLog.count > 50 { transferLog.removeLast() }
    }

    private func needsProcessing(_ item: SessionItem) -> Bool {
        guard let r = item.autoReport else { return true }
        let now = AutoPipeline.fingerprint(item.manifest)
        return r.shouldResume || (r.fingerprint != now && r.skippedFingerprint != now)
    }

    /// A session finished arriving (full transfer) or syncing a batch (live capture).
    private func sessionSynced(_ folder: SessionFolder) {
        // Photos that had been requested: they are not a new scan, they are added to theirs once all are in.
        if let m = try? folder.readManifest(), let target = m.complements, sessions.contains(where: { $0.manifest.sessionID == target }) {
            guard m.captureFinishedAt != nil, !PhotoRequests.isAbsorbed(m, among: sessions.map(\.manifest)) else { return }
            arrivedPhotos.insert(folder)
            mergeRequestedPhotos()
            return
        }
        let isNew = !sessions.contains { $0.id == folder.root }
        refresh(folder.root)
        adoptSheetMeasurements(from: folder)
        // The iPhone marked the capture as finished: from photos to STL without anyone touching anything. Only if these
        // photos have not been processed already: sending a scan again does not redo what was cancelled here or overwrite a
        // reconstruction done by hand.
        if autoProcess, let item = sessions.first(where: { $0.id == folder.root }), item.manifest.captureFinishedAt != nil,
           needsProcessing(item), autoRunningID != item.id, !autoQueue.contains(item.id) {
            enqueueAuto(item.id, announce: false)
        }
        let name = sessions.first { $0.id == folder.root }?.manifest.name ?? folder.root.lastPathComponent
        if live?.isConnected == true {
            // Live capture: every photo fires this notice. It is not announced and the selection does not change.
            live?.sessionRoot = folder.root
            if let coordinator { Task { await coordinator.sessionSynced(folder) } }
            return
        }
        appendTransfer("✓ Session complete: \(name)")
        if selected == nil {
            select(folder.root)
            say("Session received from the iPhone")
        } else if selectedID == folder.root {
            loadCachedQuality()
            say("“\(name)” updated from the iPhone")
        } else {
            // The selection is not stolen: there may be caliper points half marked in another session.
            say(isNew ? "Session received: “\(name)”" : "“\(name)” updated from the iPhone", actionTitle: "Open", action: .openSession(folder.root))
        }
    }

    // MARK: - Live capture

    /// Decoded only if the camera is being watched, off the main thread and ready to draw; if frames arrive while one is
    /// being decoded, it skips to the latest.
    private func consumePreview() {
        guard let jpeg = previewSlot.take(), live != nil else { return }
        pendingPreviewJPEG = jpeg
        if showLive { decodePendingPreview() }
    }

    private func decodePendingPreview() {
        guard !decodingPreview, let jpeg = pendingPreviewJPEG else { return }
        pendingPreviewJPEG = nil
        decodingPreview = true
        Task {
            let image = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil) else { return nil }
                return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
            }.value
            decodingPreview = false
            if live != nil, let image { livePreviewImage = image }
            if showLive, pendingPreviewJPEG != nil { decodePendingPreview() }
        }
    }

    private func startCoordinator() {
        guard coordinator == nil else { return }
        let busy = reconBusy
        coordinator = LiveCoordinator(isBusy: { busy.value }) { [weak self] update in
            Task { @MainActor in self?.apply(update) }
        }
    }

    private func apply(_ update: LiveCoordinator.Update) {
        guard live != nil else { return }
        live?.feedback = update.feedback
        live?.previewRunning = update.isRunning
        live?.sessionRoot = update.folder.root
        if let data = update.result?.coverageJPEG, let source = CGImageSourceCreateWithData(data as CFData, nil),
           let image = CGImageSourceCreateImageAtIndex(source, 0, nil) {
            live?.coverage = image
        }
        if let result = update.result {
            live?.previewModelStamp = Date()
            live?.previewSeconds = result.seconds
            live?.previewTriangles = result.triangles
        }
        server?.sendFeedback(update.feedback, image: update.image)
    }

    /// Rebuilds the 3D preview of the live capture now.
    public func refreshLivePreview() {
        guard let coordinator else { return }
        Task { await coordinator.refresh() }
    }

    private func endLive() {
        guard live != nil else { return }
        live?.isConnected = false
        livePreviewImage = nil
        pendingPreviewJPEG = nil
        live?.previewRunning = false
        if let coordinator { Task { await coordinator.cancel() } }
        coordinator = nil
    }

    /// Closes the live panel and opens the session that was being captured.
    public func openLiveSession() {
        guard let root = live?.sessionRoot else { showLive = false; return }
        refresh(root)
        select(root)
    }

    public func dismissLive() {
        showLive = false
        if live?.isConnected == false { live = nil }
    }

    // MARK: - QA and pruning

    public func runQA(prune: Bool) {
        guard let s = selected, qaProgress == nil else { return }
        qaProgress = 0
        let folder = s.folder, id = s.id
        let report: @Sendable (QualityAnalyzer.Progress) -> Void = { [weak self] p in
            Task { @MainActor in
                guard let self, self.qaProgress != nil else { return }
                self.qaProgress = Double(p.done) / Double(max(1, p.total))
            }
        }
        Task {
            do {
                let q = try await Task.detached(priority: .userInitiated) {
                    try QualityAnalyzer.analyze(folder: folder, progress: report)
                }.value
                // The result belongs to the session it was launched for, not to the one now on screen.
                if selectedID == id { quality = q }
                if prune {
                    var kept = 0, total = 0
                    // Pruning is decided on the current manifest (it may have changed during the analysis) and saved in the
                    // same operation.
                    try folder.updateManifest { m in
                        let decisions = Curation.prune(shots: m.shots, quality: q)
                        Curation.apply(decisions, to: &m)
                        total = m.shots.count
                        kept = m.shots.filter { !$0.excluded }.count
                    }
                    say("Automatic pruning: \(kept) of \(total) photos kept")
                }
                refresh(id)
            } catch {
                say("QA failed: \(error.localizedDescription)")
            }
            qaProgress = nil
        }
    }

    // MARK: - Part masks

    /// Recomputes the part mask of each photo (not that of the whole sheet). With a reconstruction already done, it looks
    /// around the reconstructed part; otherwise, around what the iPhone measured. They are used when processing again.
    public func regeneratePartMasks() {
        guard let s = selected, partMasksProgress == nil, qaProgress == nil else { return }
        // The reconstruction reads the masks photo by photo: changing them midway would mix old and new.
        if case .running = phase {
            say("Wait for the current processing to finish before isolating the part")
            return
        }
        partMasksProgress = 0
        let folder = s.folder, id = s.id
        let report: @Sendable (Int, Int) -> Void = { [weak self] done, total in
            Task { @MainActor in
                guard let self, self.partMasksProgress != nil else { return }
                self.partMasksProgress = Double(done) / Double(max(1, total))
            }
        }
        Task {
            do {
                let (r, carve) = try await Task.detached(priority: .userInitiated) {
                    let r = try await PartMasks.regenerate(folder: folder, progress: report)
                    // With the new silhouettes, the already reconstructed mesh loses the sheet remnants stuck to the base.
                    return (r, try? SilhouetteCarve.build(folder: folder))
                }.value
                let total = r.shots.count + r.failed.count
                var text = r.failed.isEmpty ? "Part isolated in all \(total) photos"
                    : "Part isolated in \(r.shots.count) of \(total) photos (the rest keep their mask)"
                if let carve, carve.removedPartVertices > 0 {
                    text += "; sheet remnants stuck to the base removed from the mesh"
                }
                say(text + ". The masks will be used when processing again")
                refresh(id)
                if let carve, carve.removedPartVertices > 0 {
                    ai.invalidate(folder: folder)
                    cropRevision += 1
                    if let item = sessions.first(where: { $0.id == id }) { rebuildSTL(item, because: "without sheet remnants") }
                }
            } catch {
                say("Could not recompute the masks: \(error.localizedDescription)")
            }
            partMasksProgress = nil
        }
    }

    /// Saves a change to the selected session's `session.json`; if it fails, it says so.
    @discardableResult
    private func mutateSelected(invalidating: Bool = false, _ body: (inout SessionManifest) -> Void) -> Bool {
        guard let s = selected else { return false }
        // Setting the same value again (a picker that reasserts itself on redraw) is not a change: it is not saved and the
        // diagnosis is not marked stale.
        var probe = s.manifest
        body(&probe)
        if probe == s.manifest { return true }
        do {
            try s.folder.updateManifest(body)
            refresh(s.id)
            if invalidating { ai.invalidate(folder: s.folder) }
            return true
        } catch {
            say("Could not save the change: \(error.localizedDescription)")
            return false
        }
    }

    public func toggleExcluded(_ index: Int) {
        mutateSelected { m in
            guard let i = m.shots.firstIndex(where: { $0.index == index }) else { return }
            m.shots[i].excluded.toggle()
            m.shots[i].exclusionReason = m.shots[i].excluded ? Curation.manualExclusionReason : nil
        }
    }

    public func includeAll() {
        mutateSelected { m in
            for i in m.shots.indices { m.shots[i].excluded = false; m.shots[i].exclusionReason = nil }
        }
    }

    // MARK: - Reconstruction queue

    public var isReconstructing: Bool { if case .running = phase { true } else { false } }

    /// The selected session is the one being reconstructed: its mesh is going to change.
    public var selectedIsReconstructing: Bool { runningSessionID != nil && runningSessionID == selectedID }

    public func enqueueRecon() {
        guard let s = selected else { return }
        do {
            try FileManager.default.createDirectory(at: s.folder.exportsDirectory, withIntermediateDirectories: true)
            try settings.save(to: s.folder.exportsDirectory.appending(path: "recon_settings.json"))
        } catch {
            say("Could not save the settings: \(error.localizedDescription)")
        }
        if runningSessionID == s.id {
            say("“\(s.manifest.name)” is already being reconstructed")
        } else if queue.contains(s.id) {
            say("“\(s.manifest.name)” is already in the queue")
        } else {
            queue.append(s.id)
        }
        startNextIfIdle()
    }

    public func removeFromQueue(_ id: URL) {
        queue.removeAll { $0 == id }
    }

    public func cancelRecon() {
        runner?.cancel()
    }

    private func startNextIfIdle() {
        guard !isReconstructing, runningSessionID == nil else { return }
        guard !queue.isEmpty else { startNextAuto(); return }
        let id = queue.removeFirst()
        guard let item = sessions.first(where: { $0.id == id }) else { startNextIfIdle(); return }
        let settings = ReconSettings.load(from: item.folder.exportsDirectory.appending(path: "recon_settings.json")) ?? self.settings
        makeRoomForReconstruction()
        let runner = ReconRunner(folder: item.folder, settings: settings, label: item.manifest.name)
        self.runner = runner
        runningSessionID = id
        reconBusy.value = true
        phase = .running(label: item.manifest.name)
        progress = 0
        stage = nil
        remaining = nil
        downsamplingAlert = false
        log = [LogLine(kind: .info, text: "“\(item.manifest.name)”: \(settings.summary)")]

        Task {
            var record: BenchRecord?
            do {
                for try await event in runner.run() {
                    if case .finished(let r) = event { record = r }
                    apply(event)
                }
                if record?.cancelled == true {
                    phase = .cancelled
                } else {
                    // The mesh is new: the diagnosis and anything computed before are no longer valid.
                    ai.invalidate(folder: item.folder)
                    refresh(id)
                    // Scales are recomputed one after another and BEFORE moving to the next in the queue: in parallel they
                    // would compete for memory with the next reconstruction and overwrite each other when saving.
                    if ReconOutputs.objURL(for: item.folder) != nil, settings.outputs.poses {
                        stage = "Computing the scale"
                        if item.manifest.guided != nil {
                            // The ARKit scale and the part crop come from this alignment.
                            let folder = item.folder
                            _ = await Task.detached(priority: .userInitiated) { try? ARKitScale.estimateAndStore(folder: folder) }.value
                            refresh(id)
                        }
                        if item.manifest.hasDepth { await estimateLiDARScale(for: item.folder, quiet: true) }
                        if await MarkerFusion.sessionHasSheet(folder: item.folder, manifest: item.manifest) {
                            await estimateMarkerScale(for: item.folder, quiet: true)
                        }
                    }
                    if let errors = record?.errors, !errors.isEmpty {
                        phase = .finishedWithWarnings("\(errors.count) output(s) with errors: \(errors[0])")
                    } else {
                        phase = .finished
                    }
                }
            } catch is CancellationError {
                phase = .cancelled
            } catch {
                phase = .failed(error.localizedDescription)
                log.append(LogLine(kind: .error, text: error.localizedDescription))
            }
            if phase == .cancelled { log.append(LogLine(kind: .info, text: "Cancelled: the previous model is kept")) }
            self.runner = nil
            runningSessionID = nil
            reconBusy.value = false
            refresh(id)
            startNextIfIdle()
        }
    }

    private func apply(_ event: ReconEvent) {
        switch event {
        case .started(let n, _):
            log.append(LogLine(kind: .info, text: "\(n) active photos"))
        case .progress(let f, let s, let r):
            progress = f
            if let s { stage = s }
            remaining = r
        case .invalidSample(let id, let reason):
            log.append(LogLine(kind: .warning, text: "Photo #\(id) not valid: \(reason)"))
        case .skippedSample(let id):
            log.append(LogLine(kind: .warning, text: "Photo #\(id) skipped"))
        case .sampleLoadFailed(let id, let reason):
            log.append(LogLine(kind: .warning, text: "Could not load #\(id): \(reason)"))
        case .automaticDownsampling:
            downsamplingAlert = true
            log.append(LogLine(kind: .error, text: "RealityKit downsized the photos due to memory pressure"))
        case .stitchingIncomplete:
            log.append(LogLine(kind: .warning, text: "Incomplete stitching: photos connecting parts of the object are missing"))
        case .outputWritten(let url):
            log.append(LogLine(kind: .output, text: url.lastPathComponent))
        case .requestFailed(let m):
            log.append(LogLine(kind: .error, text: m))
        case .log(let m):
            log.append(LogLine(kind: .info, text: m))
        case .finished(let record):
            lastBench = record
            if !record.cancelled {
                log.append(LogLine(kind: .info, text: String(format: "Finished in %.0f s · peak memory %.1f GB",
                                                             record.wallSeconds, Double(record.peakMemoryBytes) / 1_073_741_824)))
            }
        }
    }

    // MARK: - Automatic processing

    /// Processes (from photos to STL) the given session or the selected one.
    // MARK: - Library: search and sort

    public enum LibrarySort: String, CaseIterable {
        case newest, oldest, name, status
        var title: String {
            switch self {
            case .newest: "Newest first"
            case .oldest: "Oldest first"
            case .name: "Name"
            case .status: "Status (pending first)"
            }
        }
    }

    public var librarySearch = ""
    public var librarySort = LibrarySort(rawValue: UserDefaults.standard.string(forKey: "librarySort") ?? "") ?? .newest {
        didSet { UserDefaults.standard.set(librarySort.rawValue, forKey: "librarySort") }
    }

    /// Sidebar scans: filtered by the search (name) and in the chosen order.
    public var visibleSessions: [SessionItem] {
        let query = librarySearch.trimmingCharacters(in: .whitespaces)
        let found = query.isEmpty ? sessions : sessions.filter { $0.manifest.name.localizedStandardContains(query) }
        switch librarySort {
        case .newest: return found.sorted { $0.manifest.createdAt > $1.manifest.createdAt }
        case .oldest: return found.sorted { $0.manifest.createdAt < $1.manifest.createdAt }
        case .name: return found.sorted { $0.manifest.name.localizedStandardCompare($1.manifest.name) == .orderedAscending }
        case .status: return found.sorted { ($0.hasSTL ? 1 : 0, $1.manifest.createdAt) < ($1.hasSTL ? 1 : 0, $0.manifest.createdAt) }
        }
    }

    public func process(_ id: URL? = nil) {
        guard let id = id ?? selectedID else { return }
        enqueueAuto(id, announce: true)
    }

    /// Reconstruction detail requested for a session's next processing (e.g. by the AI).
    private var detailOverride: [URL: ReconSettings.Detail] = [:]

    /// Prints the new reconstruction instead of the part that was kept when processing again (undone in the timeline).
    public func useNewScan(_ id: URL) {
        guard let item = sessions.first(where: { $0.id == id }) else { return }
        let folder = item.folder
        evolution = nil
        Task {
            let result = await Task.detached(priority: .userInitiated) { Result { try AssistantEditLog.useNewScan(folder, author: "You") } }.value
            switch result {
            case .success:
                ai.invalidate(folder: folder)
                ai.onModelEdited?(folder)
                say("Using the new scan. The previous part is still in the timeline")
            case .failure(let error): say("Could not switch to the new scan: \(error.localizedDescription)")
            }
        }
    }

    private func enqueueAuto(_ id: URL, announce: Bool) {
        guard sessions.contains(where: { $0.id == id }) else { return }
        if autoRunningID == id || autoQueue.contains(id) {
            if announce { say("This session is already processing") }
            return
        }
        autoQueue.append(id)
        startNextIfIdle()
        if announce, autoRunningID != id { say("Queued for processing") }
    }

    /// Cancels the running automatic processing (or removes it from the queue).
    public func cancelProcessing(_ id: URL? = nil) {
        let target = id ?? selectedID
        if let target, autoQueue.contains(target) {
            autoQueue.removeAll { $0 == target }
            return
        }
        autoRun?.cancel()
        autoTask?.cancel()
    }

    /// RealityKit uses all the memory it finds, and with little it downsizes the photos (the model comes out worse): what
    /// is only for viewing is released and the live preview, which is another reconstruction, is stopped.
    private func makeRoomForReconstruction() {
        viewerCache.clear()
        if let coordinator { Task { await coordinator.cancel() } }
    }

    public func isQueuedOrProcessing(_ id: URL) -> Bool { autoRunningID == id || autoQueue.contains(id) }

    private func startNextAuto() {
        guard runningSessionID == nil, !autoQueue.isEmpty else { return }
        let id = autoQueue.removeFirst()
        guard let item = sessions.first(where: { $0.id == id }) else { startNextAuto(); return }
        var options = AutoPipeline.Options()
        options.sheet = sheet(for: item.folder)
        options.detail = detailOverride.removeValue(forKey: id)
        makeRoomForReconstruction()
        let run = AutoPipeline.Run(folder: item.folder, options: options)
        autoRun = run
        autoRunningID = id
        runningSessionID = id
        reconBusy.value = true
        phase = .running(label: item.manifest.name)
        progress = 0
        stage = AutoPipeline.Stage.quality.displayName
        remaining = nil
        downsamplingAlert = false
        autoProgress = AutoProgress(stage: .quality, fraction: 0, detail: nil)
        lastFeedbackSent = nil
        log = [LogLine(kind: .info, text: "“\(item.manifest.name)”: automatic processing")]
        let sessionID = item.manifest.sessionID, shots = item.manifest.shots.count
        autoTask = Task {
            var outcome: Result<AutoReport, any Error>
            do {
                let report = try await run.run(progress: { p in
                    Task { @MainActor in self.autoAdvanced(p, sessionID: sessionID, shots: shots) }
                }, reconEvents: { event in
                    Task { @MainActor in self.apply(event) }
                })
                outcome = .success(report)
            } catch {
                outcome = .failure(error)
            }
            autoFinished(item, outcome: outcome)
        }
    }

    private func autoAdvanced(_ p: AutoPipeline.Progress, sessionID: UUID, shots: Int) {
        guard autoRunningID != nil else { return }
        autoProgress = AutoProgress(stage: p.stage, fraction: p.fraction, detail: p.detail)
        progress = p.fraction
        stage = p.stage.displayName + (p.detail.map { " · \($0)" } ?? "")
        // To the iPhone, if still paired: only step changes or 4% advances (do not saturate the live channel).
        if lastFeedbackSent == nil || lastFeedbackSent!.stage != p.stage || p.fraction - lastFeedbackSent!.fraction >= 0.04 {
            lastFeedbackSent = (p.stage, p.fraction)
            server?.sendFeedback(LiveFeedback(sessionID: sessionID, receivedShots: shots,
                                              status: "Processing on the Mac · \(p.stage.displayName) \(Int(p.fraction * 100))%",
                                              previewProgress: p.fraction))
        }
    }

    private func autoFinished(_ item: SessionItem, outcome: Result<AutoReport, any Error>) {
        let id = item.id
        autoRun = nil
        autoRunningID = nil
        autoProgress = nil
        runningSessionID = nil
        reconBusy.value = false
        ai.invalidate(folder: item.folder)
        refresh(id)
        if selectedID == id { pickedPoints = [] }
        let name = item.manifest.name
        switch outcome {
        case .success(let report):
            phase = report.warnings.isEmpty ? .finished : .finishedWithWarnings(report.warnings[0])
            let size = report.stl.map { String(format: "%.1f × %.1f × %.1f mm", $0.sizeMillimeters[0], $0.sizeMillimeters[1], $0.sizeMillimeters[2]) } ?? ""
            let scale = report.scale.map { Self.scaleName($0.source).lowercased() } ?? "no scale"
            // Expected accuracy on the part's longest side, based on where the scale came from.
            let manifest = (try? item.folder.readManifest()) ?? item.manifest
            let precision = ScalePrecision.estimate(manifest)
            let tolerance = precision.map { p in report.stl.map { "±" + ScalePrecision.mm(p.millimeters(over: $0.sizeMillimeters.max() ?? 0)) } ?? "" } ?? ""
            log.append(LogLine(kind: .output, text: "STL ready: \(size) (scale: \(scale)\(tolerance.isEmpty ? "" : ", " + tolerance))"))
            if let precision, precision.sourcesDisagree {
                log.append(LogLine(kind: .warning, text: "The scale sources differ by \(ScalePrecision.percent(precision.disagreement ?? 0)), more than expected: check the sheet or the calipers in Scale"))
            }
            for w in report.warnings { log.append(LogLine(kind: .warning, text: w)) }
            if AssistantEditLog.newerScan(AssistantEditLog.load(item.folder)) {
                log.append(LogLine(kind: .info, text: "The part that was already made is kept, repositioned on the new reconstruction"))
                say("“\(name)” processed again. The part that was already made is kept", actionTitle: "Use the new scan", action: .useNewScan(id))
            } else {
                say("“\(name)” ready to print: \(size)", actionTitle: "Show STL", action: .reveal(item.folder.scaledSTLURL))
            }
            notify(title: "STL ready", body: "“\(name)” · \(size)\(tolerance.isEmpty ? "" : " " + tolerance) · scale \(scale)")
            server?.sendFeedback(LiveFeedback(sessionID: item.manifest.sessionID, receivedShots: item.manifest.shots.count,
                                              status: "STL ready on the Mac · \(size)\(tolerance.isEmpty ? "" : " · " + tolerance)", hints: report.warnings,
                                              sizeMillimeters: report.stl?.sizeMillimeters))
        case .failure(let error):
            let cancelled = error is CancellationError
            phase = cancelled ? .cancelled : .failed(error.localizedDescription)
            log.append(LogLine(kind: cancelled ? .info : .error, text: cancelled ? "Processing cancelled" : error.localizedDescription))
            if !cancelled {
                say("Could not process “\(name)”: \(error.localizedDescription)", actionTitle: "View", action: .openSession(id))
                server?.sendFeedback(LiveFeedback(sessionID: item.manifest.sessionID, receivedShots: item.manifest.shots.count,
                                                  status: "Could not process on the Mac: \(error.localizedDescription)"))
            }
        }
        startNextIfIdle()
    }

    /// System notification (only with the packaged app: `swift run` has no bundle identifier).
    private func notify(title: String, body: String) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    /// The iPhone discarded the scan: the folder goes to the Trash (it can be recovered from the Finder).
    private func discardCancelled(sessionID: UUID, device: String?) {
        let url = sessionsRoot.appending(path: sessionID.uuidString, directoryHint: .isDirectory)
        let name = sessions.first { $0.id == url }?.manifest.name ?? "scan"
        if autoRunningID == url { autoRun?.cancel(); autoTask?.cancel() }
        autoQueue.removeAll { $0 == url }
        queue.removeAll { $0 == url }
        if live?.sessionRoot == url { live?.sessionRoot = nil }
        live?.state = nil
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            appendTransfer("🗑 \(device ?? "The iPhone") discarded “\(name)”: it is in the Trash")
            say("Scan discarded on the iPhone: “\(name)” is in the Trash")
        } catch {
            appendTransfer("✗ Could not move “\(name)” to the Trash: \(error.localizedDescription)")
        }
        refresh(url)
    }

    /// Crop (or not) the part with the guided capture volume when exporting and diagnosing.
    public func setCropEnabled(_ enabled: Bool) {
        guard let s = selected else { return }
        do {
            try PartGeometry.setCropEnabled(enabled, folder: s.folder)
            ai.invalidate(folder: s.folder)
            refresh(s.id)
            cropRevision += 1
            if let item = sessions.first(where: { $0.id == s.id }) {
                rebuildSTL(item, because: enabled ? "the isolated part" : "the whole mesh")
            }
        } catch {
            say("Could not save the crop: \(error.localizedDescription)")
        }
    }

    /// Changes when the crop changes (the viewer reloads the isolated part layer).
    public var cropRevision = 0

    /// The interface queries it every time it draws: the saved one, if it is for this mesh (computing it may read the whole
    /// mesh).
    public func cropVolume(for item: SessionItem) -> CropVolume? {
        if let saved = CropVolume.load(item.folder), let mesh = item.meshStamp, saved.builtAt >= mesh { return saved }
        return PartGeometry.currentCrop(folder: item.folder, manifest: item.manifest, alignment: ARKitAlignmentFile.load(item.folder))
    }

    // MARK: - Scale and export

    public func estimateLiDARScale(for folder: SessionFolder? = nil, quiet: Bool = false) async {
        guard let folder = folder ?? selected?.folder, !lidarBusy else { return }
        lidarBusy = true
        defer { lidarBusy = false }
        do {
            let report = try await Task.detached { try DepthFusion.estimateAndStore(folder: folder) }.value
            let e = report.result.estimate
            let text = String(format: "LiDAR scale ×%.4f · RMS residual %.2f mm (P90 %.2f mm) · %d shots",
                              e.factor, e.residualRMSMillimeters, e.residualP90Millimeters, e.shotsUsed)
            log.append(LogLine(kind: .info, text: text))
            if !quiet { say(text) }
            ai.invalidate(folder: folder)
            refresh(folder.root)
        } catch {
            log.append(LogLine(kind: .warning, text: "LiDAR scale: \(error.localizedDescription)"))
            if !quiet { say("LiDAR scale: \(error.localizedDescription)") }
        }
    }

    public func estimateMarkerScale(for folder: SessionFolder? = nil, quiet: Bool = false, using chosen: CalibrationSheetInfo? = nil) async {
        guard let folder = folder ?? selected?.folder, markerProgress == nil else { return }
        // Without measurements typed here, those saved in the session are used (if any).
        let sheet = chosen ?? sheet(for: folder)
        markerProgress = 0
        defer { markerProgress = nil }
        let report: @Sendable (Int, Int) -> Void = { [weak self] done, total in
            Task { @MainActor in
                guard let self, self.markerProgress != nil else { return }
                self.markerProgress = Double(done) / Double(max(1, total))
            }
        }
        do {
            let r: MarkerFusion.Report, warning: String?
            if chosen != nil { (r, warning) = (try await MarkerFusion.estimateAndStore(folder: folder, sheet: sheet, progress: report), nil) }
            else { (r, warning) = try await MarkerFusion.estimateCheckingSize(folder: folder, sheet: sheet, progress: report) }
            let e = r.result.estimate
            let text = String(format: "Sheet scale ×%.5f · residual %.2f mm · %d markers in %d photos",
                              e.factor, e.residualRMSMillimeters, e.markersUsed, r.framesWithMarkers)
                + (e.checks.map { String(format: " · checked with held-out markers ±%.2f%%", $0.scaleRMS * 100) } ?? "")
            log.append(LogLine(kind: .info, text: text))
            if let warning { log.append(LogLine(kind: .warning, text: warning)) }
            if !quiet { say(warning ?? text) }
            ai.invalidate(folder: folder)
            refresh(folder.root)
        } catch {
            log.append(LogLine(kind: .warning, text: "Calibration sheet: \(error.localizedDescription)"))
            if !quiet { say("Calibration sheet: \(error.localizedDescription)") }
        }
    }

    /// If the iPhone measured the sheet and it has not been measured here yet, its measurements are adopted: it is the same
    /// printed sheet.
    private func adoptSheetMeasurements(from folder: SessionFolder) {
        guard !sheetInfo.isMeasuredByHand, let remote = sessions.first(where: { $0.id == folder.root })?.manifest.calibrationSheet,
              remote.isMeasuredByHand, remote.printCheck?.isUsable == true, let h = remote.measuredHorizontalMillimeters, let v = remote.measuredVerticalMillimeters
        else { return }
        remember(remote)
        log.append(LogLine(kind: .info, text: String(format: "Sheet measurements received from the iPhone: A–B %.2f mm · C–D %.2f mm", h, v)))
    }

    /// Accuracy of a session's scale on the longest side of its STL ("±0.2% · ±0.2 mm in 109 mm").
    public static func precisionText(_ item: SessionItem) -> String? {
        guard let p = ScalePrecision.estimate(item.manifest) else { return nil }
        return p.describe(longestSide: item.autoReport?.stl?.sizeMillimeters.max())
    }

    public func saveSheetPDF(paper: CalibrationSheet.Paper) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "scanIT-calibration-sheet-\(paper.rawValue).pdf"
        panel.allowedContentTypes = [.pdf]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try CalibrationSheet.writePDF(to: url, paper: paper)
            NSWorkspace.shared.open(url)
            say("Print the sheet at 100% (actual size) and measure A–B and C–D")
        } catch {
            say("Could not save the PDF: \(error.localizedDescription)")
        }
    }

    // MARK: - Reference part (accuracy without calipers)

    public var referenceChecks: [URL: ReferencePart.Report] = [:]
    public var checkingReference: Set<URL> = []

    /// Saves the reference part STL to print it.
    public func saveReferenceSTL() {
        let panel = NSSavePanel()
        panel.title = "Reference part"
        panel.nameFieldStringValue = "scanIT-reference-part.stl"
        panel.allowedContentTypes = [UTType(filenameExtension: "stl") ?? .data]
        panel.message = "70 × 45 × 12 mm plate with a Ø10 hole and a Ø16 × 14 boss. Print it, mark dots on it with a marker pen and scan it on the sheet."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try ReferencePart.writeSTL(to: url)
            say("Reference part saved: print it, mark dots on it with a marker pen and scan it with guided capture",
                actionTitle: "Show", action: .reveal(url))
        } catch {
            say("Could not save the STL: \(error.localizedDescription)")
        }
    }

    /// Saves the three risers to print them.
    public func saveRisersSTL() {
        let panel = NSSavePanel()
        panel.title = "Risers"
        panel.nameFieldStringValue = String(format: "scanIT-risers-%.0fmm.stl", Risers.suggestedHeight)
        panel.allowedContentTypes = [UTType(filenameExtension: "stl") ?? .data]
        panel.message = "Three posts that lift the part off the sheet, so the paper doesn't stick to its base in the model. Print them in white."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try Risers.writeSTL(to: url)
            say("Risers saved: when scanning, turn on “The part goes on risers” on the iPhone", actionTitle: "Show", action: .reveal(url))
        } catch {
            say("Could not save the STL: \(error.localizedDescription)")
        }
    }

    public func referenceCheck(for item: SessionItem) -> ReferencePart.Report? {
        referenceChecks[item.id] ?? ReferencePart.load(item.folder)
    }

    /// Measures the reference part scan (the STL as exported) and compares it with its design.
    public func compareWithReference(_ item: SessionItem) {
        guard !checkingReference.contains(item.id) else { return }
        checkingReference.insert(item.id)
        let folder = item.folder, id = item.id
        Task {
            defer { checkingReference.remove(id) }
            do {
                let report = try await Task.detached(priority: .userInitiated) { try ReferencePart.compare(folder: folder) }.value
                referenceChecks[id] = report
                ai.invalidate(folder: folder)
                if let e = report.meanAbsoluteError {
                    log.append(LogLine(kind: .output, text: String(format: "Reference part: mean error %.2f mm", e)))
                }
            } catch {
                say("Could not compare: \(error.localizedDescription)")
            }
        }
    }

    public func calibrate(a: SIMD3<Float>, b: SIMD3<Float>, millimeters: Double) {
        guard selected != nil else { return }
        // During a reconstruction the mesh on screen is the old one: its coordinates will not be valid for the new one.
        guard !selectedIsReconstructing else { say("Wait for the reconstruction to finish before calibrating"); return }
        do {
            let cal = try Calibration.make(pointA: a, pointB: b, measuredMillimeters: millimeters)
            guard mutateSelected(invalidating: true, { $0.calibration = cal }), let m = selected?.manifest else { return }
            var text = String(format: "Calipers: ×%.5f", cal.factor)
            if let other = m.availableScales.first(where: { $0.source != .caliper }), let d = m.scaleDifference(other.source, .caliper) {
                text += String(format: " · difference from %@ %.2f%%", Self.scaleName(other.source).lowercased(), d * 100)
            }
            say(text)
        } catch {
            say(error.localizedDescription)
        }
    }

    public static func scaleName(_ s: ScaleSource) -> String {
        switch s {
        case .none: "No scale (RealityKit units)"
        case .markers: "Calibration sheet"
        case .lidar: "Depth (LiDAR or TrueDepth)"
        case .caliper: "Calipers"
        case .arkit: "ARKit (trajectory)"
        }
    }

    // MARK: - Known dimensions

    public func addKnownDimension(name: String, kind: KnownDimension.Kind, nominal: String, tolerance: String,
                                  anchors: [SIMD3<Float>], axis: String?) {
        guard let value = Double(nominal.replacingOccurrences(of: ",", with: ".")), value > 0 else { return }
        let tol = Double(tolerance.replacingOccurrences(of: ",", with: ".")) ?? 0.2
        let saved = mutateSelected(invalidating: true) { m in
            m.knownDimensions.append(KnownDimension(id: m.nextDimensionID, name: name, kind: kind, nominalMillimeters: value,
                                                    toleranceMillimeters: tol, anchors: anchors.map { Vector3($0) }, axis: axis))
        }
        if saved { say("Dimension added: run the diagnosis to check it") }
    }

    public func deleteKnownDimension(_ id: String) {
        mutateSelected(invalidating: true) { $0.knownDimensions.removeAll { $0.id == id } }
    }

    public func setPreferredScale(_ source: ScaleSource?) {
        // Choosing the one already in charge changes nothing (before, it was saved anyway and discarded what had been
        // computed).
        guard let current = selected?.manifest, source != current.effectiveScale.source else { return }
        mutateSelected(invalidating: true) { $0.preferredScaleSource = source }
    }

    /// Orient the part as it was on the sheet (saved in the session: STL and diagnosis use the same).
    public func setAlignToSheet(_ align: Bool) {
        guard mutateSelected(invalidating: true, { $0.alignToSheet = align }),
              let item = selected else { return }
        rebuildSTL(item, because: align ? "the part resting as on the sheet" : "the model orientation")
    }

    /// Height of the risers the part was on; `nil` if it rested on the sheet.
    public func setRaised(_ millimeters: Double?) {
        if let millimeters, !Risers.allowedHeights.contains(millimeters) {
            say("Risers between \(Int(Risers.allowedHeights.lowerBound)) and \(Int(Risers.allowedHeights.upperBound)) mm")
            return
        }
        guard mutateSelected(invalidating: true, { $0.raisedMillimeters = millimeters }), let item = selected else { return }
        cropRevision += 1
        rebuildSTL(item, because: millimeters.map { String(format: "the part on %.1f mm risers", $0) } ?? "the part resting on the sheet")
    }

    // MARK: - Printing: format, material and settings

    public enum ExportFormat: String, CaseIterable, Identifiable, Sendable {
        case stl, threeMF = "3mf"
        public var id: String { rawValue }
        public var title: String { self == .stl ? "STL" : "3MF (in mm)" }
        public var fileExtension: String { rawValue }
    }

    public var exportFormat = ExportFormat(rawValue: UserDefaults.standard.string(forKey: "exportFormat") ?? "") ?? .threeMF {
        didSet { UserDefaults.standard.set(exportFormat.rawValue, forKey: "exportFormat") }
    }
    public var printMaterial = PrintMaterial(rawValue: UserDefaults.standard.string(forKey: "printMaterial") ?? "") ?? .pla {
        didSet { UserDefaults.standard.set(printMaterial.rawValue, forKey: "printMaterial") }
    }
    /// Material shrinkage to compensate (%) and XY clearance (mm, like the slicer's "XY compensation").
    public var shrinkXYPercent = UserDefaults.standard.double(forKey: "shrinkXYPercent") {
        didSet { UserDefaults.standard.set(shrinkXYPercent, forKey: "shrinkXYPercent") }
    }
    public var shrinkZPercent = UserDefaults.standard.double(forKey: "shrinkZPercent") {
        didSet { UserDefaults.standard.set(shrinkZPercent, forKey: "shrinkZPercent") }
    }
    public var xyOffsetMillimeters = UserDefaults.standard.double(forKey: "xyOffsetMillimeters") {
        didSet { UserDefaults.standard.set(xyOffsetMillimeters, forKey: "xyOffsetMillimeters") }
    }

    /// Print preparation of the selected session (repair, compensate the surface, dimensions, straighten). Saved in the
    /// session and rebuilds the STL: the STL, the 3MF, the estimate and the AI always use the same.
    public func setPrintPrep(_ prep: PrintPrep) {
        guard let s = selected, (s.manifest.printPrep ?? PrintPrep()) != prep,
              mutateSelected(invalidating: true, { $0.printPrep = prep }),
              let item = sessions.first(where: { $0.id == s.id }) else { return }
        rebuildSTL(item, because: "the print preparation")
    }
    /// Minimum wall that comes out solid (0.8 mm = two perimeters with a 0.4 nozzle).
    public var minWallThickness = UserDefaults.standard.object(forKey: "minWallThickness") as? Double ?? 0.8 {
        didSet { UserDefaults.standard.set(minWallThickness, forKey: "minWallThickness") }
    }

    /// Print check of each session (and where the thin walls are, in the model system, for the viewer).
    public struct PrintStatus: Sendable {
        public var check: MeshRepair.PrintCheck
        public var thinPointsInModel: [SIMD3<Float>]
        public var estimate: PrintEstimate.Result?
        public var prep: PrintPrepReport
    }
    public var printStatus: [URL: PrintStatus] = [:]
    /// The settings each `printStatus` was computed with (so as not to repeat it when returning to the tab).
    @ObservationIgnored var printStatusKeys: [URL: AnyHashable] = [:]

    /// Computes the check (repair + thin walls) and the estimate with the current settings, and leaves the check in
    /// `exports/print_check.json` (the AI reads it).
    nonisolated static func computePrintStatus(folder: SessionFolder, minWall: Double, material: PrintMaterial,
                                               adjust: PrintAdjust.Options) throws -> PrintStatus {
        let prepared = try PrintPart.prepare(folder: folder)
        let part = prepared.part
        let (repaired, check) = MeshRepair.printCheck(part.mesh, minWallThickness: minWall)
        try? ScanJSON.encoder().encode(check).write(to: folder.exportsDirectory.appending(path: "print_check.json"), options: .atomic)
        let frame = part.frame
        // The prepared mesh rests on the bed: that resting is undone to paint each mark where the thin wall is in the
        // viewer (before, they came out shifted in height by however much the part was lowered).
        let thin = check.thinRegions.map { r -> SIMD3<Float> in
            let q = SIMD3<Double>(r.thinnestPoint.x, r.thinnestPoint.y, r.thinnestPoint.z + prepared.bedShift)
            return SIMD3<Float>(frame.rotation.inverse.act(q - frame.translation) / frame.scale)
        }
        var mesh = prepared.report.prep.repair ? repaired.mesh : part.mesh
        if !adjust.isIdentity { mesh = PrintAdjust.apply(mesh, options: adjust) }
        let estimate = PrintEstimate.estimate(mesh: mesh, analysis: MeshAnalyzer.analyze(mesh), material: material)
        return PrintStatus(check: check, thinPointsInModel: thin, estimate: estimate, prep: prepared.report)
    }

    public func refreshPrintStatus(_ item: SessionItem) async {
        let folder = item.folder, minWall = minWallThickness, material = printMaterial, adjust = printAdjust
        if let status = try? await Task.detached(priority: .utility, operation: {
            try Self.computePrintStatus(folder: folder, minWall: minWall, material: material, adjust: adjust)
        }).value {
            printStatus[item.id] = status
        } else {
            printStatus[item.id] = nil
        }
    }

    public var printAdjust: PrintAdjust.Options {
        .compensatingShrinkage(xyPercent: shrinkXYPercent, zPercent: shrinkZPercent, xyOffset: xyOffsetMillimeters)
    }

    /// Installed slicers (Bambu Studio, OrcaSlicer, PrusaSlicer, Cura); queried when the panel opens. Searched at launch
    /// and on returning to the app (one may have been installed), not on every draw: asking the system takes a few
    /// milliseconds.
    public private(set) var installedSlicers: [SlicerApps.Installed] = SlicerApps.installed()

    private func watchSlicers() {
        Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: NSApplication.didBecomeActiveNotification).map({ _ in () }) {
                let now = await Task.detached(priority: .utility) { SlicerApps.installed() }.value
                guard let self else { return }
                if now != self.installedSlicers { self.installedSlicers = now }
            }
        }
    }

    /// Writes the part for printing (mm, Z up, resting on the bed), with the print settings.
    nonisolated static func writePrintFile(folder: SessionFolder, format: ExportFormat, adjust: PrintAdjust.Options,
                                           to url: URL) throws -> (size: SIMD3<Float>, triangles: Int, source: ScaleSource) {
        let part = try PrintPart.prepare(folder: folder).part
        let mesh = adjust.isIdentity ? part.mesh : PrintAdjust.apply(part.mesh, options: adjust)
        var lo = SIMD3<Float>(repeating: .infinity), hi = -lo
        for v in mesh.positions { lo = simd_min(lo, v); hi = simd_max(hi, v) }
        switch format {
        case .threeMF:
            let summary = try ThreeMFWriter.write(mesh: mesh, name: part.name, to: url)
            return (hi - lo, summary.triangleCount, part.frame.source)
        case .stl:
            let options = STLWriter.Options(scale: 1, convertYUpToZUp: false, placeOnBed: false,
                                            header: "scanIT \(part.name) mm" + (adjust.isIdentity ? "" : " fitted"))
            let summary = try STLWriter.writeBinary(mesh: mesh, to: url, options: options)
            return (summary.size, summary.triangleCount, part.frame.source)
        }
    }

    /// Saves the part wherever the user chooses, with the scan name, in the chosen format (STL or 3MF).
    public func exportSTL() {
        guard let s = selected, !exportBusy else { return }
        guard !selectedIsReconstructing else { say("Wait for the reconstruction to finish before exporting"); return }
        let format = exportFormat
        let panel = NSSavePanel()
        panel.title = "Export for printing"
        panel.prompt = "Export"
        panel.allowedContentTypes = [UTType(filenameExtension: format.fileExtension) ?? .data]
        panel.nameFieldStringValue = Self.fileName(for: s.manifest.name) + "." + format.fileExtension
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.message = s.manifest.effectiveScale.source == .none
            ? "No metric scale: measurements will not be real millimeters. Use the sheet, the LiDAR or the calipers."
            : "\(format.title), in millimeters, Z up and resting on the bed" + (printAdjust.isIdentity ? "." : ", with your print settings.")
        let folder = s.folder, adjust = printAdjust
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in self?.writeForPrint(folder: folder, format: format, adjust: adjust, to: url, reveal: true) }
        }
    }

    private func writeForPrint(folder: SessionFolder, format: ExportFormat, adjust: PrintAdjust.Options, to url: URL, reveal: Bool,
                               then: ((URL) async -> Void)? = nil) {
        exportBusy = true
        Task {
            defer { exportBusy = false }
            do {
                let r = try await Task.detached { try Self.writePrintFile(folder: folder, format: format, adjust: adjust, to: url) }.value
                let size = String(format: "%.1f × %.1f × %.1f mm", r.size.x, r.size.y, r.size.z)
                log.append(LogLine(kind: .output, text: "“\(url.lastPathComponent)”: \(size) · \(r.triangles) triangles"))
                if let then {
                    await then(url)
                } else {
                    say(r.source == .none ? "“\(url.lastPathComponent)” saved (\(size)) — NO metric scale"
                                          : "“\(url.lastPathComponent)” saved: \(size)",
                        actionTitle: reveal ? "Show" : nil, action: reveal ? .reveal(url) : nil)
                }
            } catch {
                say("Could not export: \(error.localizedDescription)")
            }
        }
    }

    /// Exports and opens in the chosen slicer (the file stays in the session's exports folder).
    public func openInSlicer(_ app: SlicerApp) {
        guard let s = selected, !exportBusy else { return }
        let format = exportFormat
        let url = s.folder.exportsDirectory.appending(path: Self.fileName(for: s.manifest.name) + "." + format.fileExtension)
        writeForPrint(folder: s.folder, format: format, adjust: printAdjust, to: url, reveal: false) { [weak self] url in
            do {
                try await SlicerApps.open(url, with: app)
                self?.say("Opened in \(app.name)")
            } catch {
                self?.say("Could not open \(app.name): \(error.localizedDescription)")
            }
        }
    }

    /// File name from the scan name (without "/" or ":", which the Finder does not allow).
    static func fileName(for name: String) -> String {
        let cleaned = name.map { "/:\\".contains($0) ? "-" : $0 }
        let text = String(cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "part" : text
    }
}

/// Flag that can be read from any thread (the live coordinator asks whether a reconstruction is running).
final class BusyFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool {
        get { lock.withLock { flag } }
        set { lock.withLock { flag = newValue } }
    }
}

/// Latest live preview frame pending display.
final class PreviewSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: Data?
    private var scheduled = false

    /// Stores the frame. Returns `true` if the main thread needs to be notified (there was no notice already pending).
    func put(_ data: Data) -> Bool {
        lock.withLock {
            latest = data
            if scheduled { return false }
            scheduled = true
            return true
        }
    }

    func take() -> Data? {
        lock.withLock {
            scheduled = false
            defer { latest = nil }
            return latest
        }
    }
}

enum FolderSize {
    /// Size on disk of a folder.
    static func bytes(_ url: URL) -> Int64 {
        guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let f as URL in e { total += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        return total
    }
}
