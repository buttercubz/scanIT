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

/// Estado de ReconStudio: biblioteca de sesiones, receptor Wi‑Fi, captura en vivo, QA, cola de reconstrucción y escala.
@MainActor
@Observable
public final class StudioModel {
    public struct SessionItem: Identifiable, Hashable, Sendable {
        public var id: URL { folder.root }
        public var folder: SessionFolder
        public var manifest: SessionManifest
        /// Hay una malla OBJ reconstruida (necesaria para escala, STL y diagnóstico).
        public var hasModel = false
        public var hasUSDZ = false
        /// Fecha de la malla: cambia con cada reconstrucción, y con ella todo lo que dependa de sus coordenadas.
        public var meshStamp: Date?
        /// Último proceso automático (`exports/auto.json`).
        public var autoReport: AutoReport?
        /// Ese proceso corresponde a la captura actual y el STL sigue ahí.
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
        /// Terminó, pero con avisos (alguna salida falló).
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

    /// Aviso inferior, con una acción opcional (p. ej. abrir la sesión recién recibida sin robar la selección).
    public struct Banner: Equatable {
        public var text: String
        public var actionTitle: String?
        public var action: BannerAction?
    }

    public enum BannerAction: Equatable {
        case openSession(URL)
        case showLive
        case reveal(URL)
        /// Devolver de la Papelera un escaneo recién movido allí (en la Papelera, a su sitio).
        case restoreFromTrash(trashed: URL, original: URL)
        case cancelProcessing(URL)
        /// Atender la petición de volver a procesar que dejó la IA.
        case acceptProcessingRequest(URL)
        case process(URL)
        /// Imprimir la reconstrucción nueva en lugar de la pieza que se conservó.
        case useNewScan(URL)
    }

    /// Lo que se ve en el centro de la ventana para la sesión elegida.
    public enum DetailMode: String, CaseIterable, Identifiable {
        case model, photos, diagnostics
        public var id: String { rawValue }
        public var title: String {
            switch self {
            case .model: "Modelo"
            case .photos: "Fotos"
            case .diagnostics: "Diagnóstico"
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

    /// Progreso del proceso automático de una sesión.
    public struct AutoProgress: Equatable {
        public var stage: AutoPipeline.Stage
        public var fraction: Double
        public var detail: String?
    }

    /// Carpeta de una transferencia que nunca llegó a completarse (sin `session.json`).
    public struct IncompleteTransfer: Identifiable, Equatable, Sendable {
        public var id: URL { url }
        public var url: URL
        public var bytes: Int64
    }

    /// Lo que se sabe de la captura que un iPhone está haciendo ahora mismo.
    public struct LiveCapture {
        public var deviceName: String
        public var isConnected = true
        public var state: LiveCaptureState?
        /// Carpeta de la sesión en el Mac, cuando ya ha llegado alguna foto.
        public var sessionRoot: URL?
        public var feedback: LiveFeedback?
        /// Mapa de cobertura de la última vista previa 3D.
        public var coverage: CGImage?
        public var previewRunning = false
        /// Cambia cuando hay un modelo de vista previa nuevo que cargar en el visor.
        public var previewModelStamp: Date?
        public var previewSeconds: Double?
        public var previewTriangles: Int?
    }

    // MARK: Biblioteca

    public var sessionsRoot: URL
    public var sessions: [SessionItem] = []
    public var selectedID: URL? {
        // El panel de la IA sigue montado al cambiar de escaneo: que enseñe el nuevo enseguida, sin esperar a la vigilancia.
        didSet { if selectedID != oldValue, let folder = selected?.folder { ai.load(folder: folder) } }
    }
    public var selected: SessionItem? { sessions.first { $0.id == selectedID } }
    public var banner: Banner?
    public var incompleteTransfers: [IncompleteTransfer] = []
    public var isImporting = false
    public var detailMode: DetailMode = .model {
        // Las pestañas siguen montadas al ocultarse: la evolución no debe seguir andando sin que se vea.
        didSet { if detailMode != .model, evolution?.playing == true { evolution?.playing = false } }
    }
    public var showInspector = true
    /// Puntos marcados en el visor para el calibre o una cota (coordenadas del modelo).
    public var pickedPoints: [SIMD3<Float>] = []

    // MARK: Proceso automático

    /// Procesar solo (de las fotos al STL) cada captura que el iPhone da por terminada.
    public var autoProcess = UserDefaults.standard.object(forKey: "autoProcess") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoProcess, forKey: "autoProcess") }
    }
    public var autoQueue: [URL] = []
    public private(set) var autoRunningID: URL?
    public var autoProgress: AutoProgress?
    private var autoRun: AutoPipeline.Run?
    private var lastFeedbackSent: (stage: AutoPipeline.Stage, fraction: Double)?

    // MARK: Receptor Wi‑Fi

    public var pairingCode: String
    public var serviceName: String
    public var isServerRunning = false
    public var serverStatus = "Detenido"
    public var transferLog: [TransferLine] = []
    public var receivedBytes: Int64 = 0
    var server: TransferServer?
    /// Conexiones de archivos abiertas por sesión (un envío usa varias; se registra una sola línea).
    private var fileLanes: [UUID: Int] = [:]
    private var didAutostart = false
    private var restartAttempts = 0

    // MARK: Captura en vivo

    /// Mallas y capas que el visor ya cargó (ver `ViewerCache`).
    @ObservationIgnored let viewerCache = ViewerCache()
    /// Conexión del enlace en vivo de ahora.
    @ObservationIgnored private var livePeer: String?
    /// Tarea del proceso automático (cancelarla para también los pasos que no son la reconstrucción).
    @ObservationIgnored private var autoTask: Task<Void, Never>?

    public var live: LiveCapture? {
        didSet {
            // Resúmenes que solo cambian cuando hay algo nuevo: la raíz y las filas de la barra lateral leen estos, no
            // `live` (que cambia con cada estado que manda el iPhone, varias veces por segundo).
            let active = live != nil
            if liveActive != active { liveActive = active }
            let root = live?.isConnected == true ? live?.sessionRoot : nil
            if liveCaptureRoot != root { liveCaptureRoot = root }
        }
    }
    public private(set) var liveActive = false
    /// Sesión que el iPhone está capturando ahora mismo (conectado).
    public private(set) var liveCaptureRoot: URL?
    /// Último fotograma de la cámara del iPhone. Va aparte de `live` a propósito: llega 8 veces por segundo y, dentro de
    /// `live`, cada fotograma volvía a dibujar la ventana entera (la raíz, la barra lateral y cada fila leen `live`).
    public var livePreviewImage: CGImage?
    /// El panel de detalle muestra la captura en vivo en vez de la sesión seleccionada.
    public var showLive = false {
        didSet { if showLive, !oldValue { decodePendingPreview() } }
    }
    /// Último fotograma sin decodificar mientras nadie mira la cámara (no se gasta nada en él).
    @ObservationIgnored private var pendingPreviewJPEG: Data?
    @ObservationIgnored private var decodingPreview = false
    private var coordinator: LiveCoordinator?
    private let reconBusy = BusyFlag()
    private let previewSlot = PreviewSlot()

    // MARK: QA

    public var quality: [Int: FrameQuality] = [:]
    public var qaProgress: Double?
    /// Recalculando las máscaras de la pieza (0…1).
    public var partMasksProgress: Double?

    // MARK: Reconstrucción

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
    /// Sesión que se está reconstruyendo (o cuyas escalas se están recalculando tras reconstruir).
    public private(set) var runningSessionID: URL?

    public let memoryTier = ReconSettings.memoryTier()

    /// Diagnóstico y actividad de la IA conectada en la sesión seleccionada.
    public let ai = AIModel()
    /// Lo que la IA conectada puede hacer (lo lee el servidor MCP en cada llamada).
    public var aiPermissions: AIPermissions {
        didSet { try? aiPermissions.save(sessionsRoot) }
    }
    /// Enseñar en el visor el borrador del modelo mientras la IA lo dibuja.
    public var followAI: Bool = UserDefaults.standard.object(forKey: "followAI") as? Bool ?? true {
        didSet { UserDefaults.standard.set(followAI, forKey: "followAI") }
    }
    /// La ventana para grabar un vídeo de demostración está abierta.
    public var showDemoVideo = false
    /// La ventana para conectar una IA está abierta.
    public var showConnectAI = false

    /// Otra cosa que enseñar en el visor en lugar de la pieza actual: el borrador de la IA o la pieza en otro momento.
    public struct StagePreview: Equatable, Sendable {
        public enum Source: Hashable, Sendable {
            case draft, history(String)
            /// La pieza en un momento, pintada según cuánto cambió desde otro.
            case change(from: String, to: String)
        }
        public var session: URL
        public var source: Source
        public var title: String
    }
    /// Recorrido por los momentos de la pieza en el visor (nil: se ve la de ahora).
    public struct EvolutionView: Equatable, Sendable {
        public enum Mode: String, CaseIterable, Sendable { case shape, change, total }
        public var session: URL
        public var step: String
        public var mode: Mode = .shape
        public var playing = false
    }
    public var evolution: EvolutionView?

    /// Los momentos del escaneo que se ve.
    public var evolutionSteps: [EvolutionStep] { ai.folder == selected?.folder ? ai.steps : [] }

    /// Abre el recorrido en un momento (o desde el principio, andando).
    public func showEvolution(at step: String? = nil) {
        guard let id = selectedID, let first = evolutionSteps.first else { return }
        detailMode = .model
        evolution = .init(session: id, step: step ?? first.id, mode: evolution?.mode ?? .shape, playing: step == nil && evolutionSteps.count > 1)
    }

    /// Adelante o atrás; al llegar al final se para.
    public func moveEvolution(_ n: Int) {
        let steps = evolutionSteps
        guard let now = evolution, let i = steps.firstIndex(where: { $0.id == now.step }) else { return }
        let next = min(max(i + n, 0), steps.count - 1)
        evolution?.step = steps[next].id
        if next == steps.count - 1 { evolution?.playing = false }
    }
    /// Punto señalado en el visor (mm, sistema del STL).
    public var stageMark: SIMD3<Double>?

    /// Lo que manda en el visor: lo que eligió el usuario o, si la IA está dibujando, su borrador.
    public var stagePreview: StagePreview? {
        if let e = evolution, e.session == selectedID, let i = evolutionSteps.firstIndex(where: { $0.id == e.step }) {
            let steps = evolutionSteps
            // El primero no tiene con qué compararse.
            let source: StagePreview.Source = e.mode == .shape || i == 0 ? .history(e.step) : .change(from: steps[e.mode == .change ? i - 1 : 0].id, to: e.step)
            return StagePreview(session: e.session, source: source, title: steps[i].title)
        }
        guard followAI, let id = selectedID, ai.isLive, ai.draftStamp != nil,
              let last = ai.activity?.steps.last(where: { ["build_model", "edit_model", "fit_model", "apply_model", "use_model", "import_model", "undo_edit", "edit_mesh", "clean_remnants", "apply_print_fix", "perfect_shape"].contains($0.tool) }),
              // Mientras se aplica (unos segundos) sigue el borrador: es lo que va a quedar.
              ["build_model", "edit_model", "fit_model"].contains(last.tool) || (last.tool == "apply_model" && last.finishedAt == nil) else { return nil }
        return StagePreview(session: id, source: .draft, title: "Borrador de \(ai.activity?.clientName ?? "la IA")")
    }

    // MARK: Hoja de calibración y escala

    /// Medidas de la hoja impresa con el calibre (se recuerdan entre sesiones: es la misma hoja).
    public var sheetMeasuredHorizontal = UserDefaults.standard.string(forKey: "sheetMeasuredHorizontal") ?? "" {
        didSet { UserDefaults.standard.set(sheetMeasuredHorizontal, forKey: "sheetMeasuredHorizontal") }
    }
    public var sheetMeasuredVertical = UserDefaults.standard.string(forKey: "sheetMeasuredVertical") ?? "" {
        didSet { UserDefaults.standard.set(sheetMeasuredVertical, forKey: "sheetMeasuredVertical") }
    }
    public var markerProgress: Double?
    /// Asistente de la hoja de calibración abierto.
    public var showSheetWizard = false
    public var lidarBusy = false
    public var exportBusy = false

    public var sheetInfo: CalibrationSheetInfo {
        func parse(_ s: String) -> Double? { Double(s.replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: .whitespaces)) }
        return CalibrationSheetInfo(measuredHorizontalMillimeters: parse(sheetMeasuredHorizontal),
                                    measuredVerticalMillimeters: parse(sheetMeasuredVertical))
    }

    /// Texto de aviso si las medidas tecleadas de la hoja no son creíbles o se desvían mucho del nominal.
    public var sheetWarning: String? {
        let info = sheetInfo
        do { try info.validate() } catch { return error.localizedDescription }
        if let d = info.maxDeviation, d > 0.02 {
            return String(format: "La hoja se desvía un %.1f %% del tamaño nominal: comprueba la medida (lo habitual es 0,5–1,5 %%).", d * 100)
        }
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
        // `-serviceName` (argumento de arranque) da otro nombre en la red: una copia de pruebas no se confunde con la real.
        serviceName = defaults.string(forKey: "serviceName") ?? "ReconStudio · \(Host.current().localizedName ?? "Mac")"
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // Se deshizo un cambio o se corrigió una medida desde la app: STL, visor y estado de impresión al día.
        ai.onModelEdited = { [weak self] folder in
            guard let self else { return }
            // Lo cambió esta app: que la vigilancia de cambios de fuera no lo anuncie como de la IA.
            self.externalStamps[folder.root] = Self.externalStamps(folder)
            self.refresh(folder.root)
            self.cropRevision += 1
            if let item = self.sessions.first(where: { $0.id == folder.root }) { self.rebuildSTL(item, because: "el cambio en la pieza") }
        }
        // Carpetas de trabajo que RealityKit dejó de ejecuciones anteriores cerradas a medias.
        Task.detached(priority: .utility) { ReconRunner.sweepStaleWorkFolders() }
        reload()
        watchExternalChanges()
        watchSlicers()
        resumeInterrupted()
    }

    /// La app se cerró a mitad de un proceso: se retoma. Antes el escaneo se quedaba en «Error» sin decir por qué.
    private func resumeInterrupted() {
        for item in sessions {
            // Si no está terminado porque lo está haciendo otro (otra copia de la app, `scanit auto`), no es asunto nuestro.
            guard let r = item.autoReport, r.finishedAt == nil, !AutoPipeline.isRunning(item.folder) else { continue }
            if autoProcess, r.shouldResume, item.manifest.captureFinishedAt != nil || item.manifest.guided == nil {
                enqueueAuto(item.id, announce: false)
            } else {
                AutoPipeline.restorePrevious(item.folder)
                refresh(item.id)
            }
        }
    }

    // MARK: - Cambios desde fuera (la IA conectada por MCP, u otra copia de la app)

    /// Fechas de lo que cambia otro programa al retocar una sesión: el manifiesto (preparación, recorte, cotas), la lista
    /// de cambios de la IA y el STL.
    @ObservationIgnored private var externalStamps: [URL: [Date?]] = [:]
    @ObservationIgnored private var externalWatch: Task<Void, Never>?
    @ObservationIgnored private var externalTick = 0

    // MARK: Fotos que faltan (ver PhotoRequestViews)

    /// La petición de cada escaneo que la tiene.
    var photoRequests: [URL: PhotoRequest] = [:]
    var preparingPhotoRequest = false
    /// Ya mandadas al iPhone que está conectado.
    @ObservationIgnored var deliveredPhotoRequests: Set<UUID> = []
    /// Fotos pedidas que han llegado y esperan a sumarse a su escaneo.
    @ObservationIgnored var arrivedPhotos: Set<SessionFolder> = []

    nonisolated private static func externalStamps(_ folder: SessionFolder) -> [Date?] {
        [folder.manifestURL, AssistantEditLog.url(folder), folder.scaledSTLURL].map {
            try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        }
    }

    /// Cada medio segundo mira la sesión en pantalla (y cada pocos segundos las demás) y, si otro programa la cambió, pone al día el visor,
    /// la comprobación para imprimir y la lista de cambios, y avisa de qué cambió. Lo que hace la propia app no cuenta.
    private func watchExternalChanges() {
        externalWatch?.cancel()
        externalWatch = Task { [weak self] in
            while !Task.isCancelled {
                // Medio segundo solo cuando importa: con la app delante o una IA trabajando. En segundo plano, cada dos.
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
            // Primera vez, sin cambios, o lo está cambiando esta app (proceso, STL): nada que hacer.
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
            let what = last.undone ? "deshizo \(last.id) «\(last.title)»" : "aplicó \(last.id) «\(last.title)»"
            let who = last.author ?? "La IA"
            let size = last.after.map(\.sizeMillimeters).flatMap { $0.count == 3 ? String(format: " · %.1f × %.1f × %.1f mm", $0[0], $0[1], $0[2]) : nil } ?? ""
            if item.id == selectedID {
                say("\(who) \(what)\(size)")
            } else {
                say("\(who) \(what) en «\(item.manifest.name)»", actionTitle: "Abrir", action: .openSession(item.id))
            }
        }
    }

    /// La IA pidió volver a procesar: se hace solo si el usuario le permite cambiar la pieza; si no,
    /// se le pregunta con un aviso.
    private func handle(_ request: ProcessingRequest, for item: SessionItem) {
        guard aiPermissions.edits else {
            var request = request
            request.status = .rejected
            request.message = "el usuario no permite que la IA cambie la pieza: decide él desde el aviso de la app"
            try? request.save(item.folder)
            say("La IA pide volver a procesar «\(item.manifest.name)»" + (request.reason.isEmpty ? "" : ": \(request.reason)"),
                actionTitle: "Procesar", action: .acceptProcessingRequest(item.id))
            return
        }
        acceptProcessingRequest(item.id, byUser: false)
    }

    func acceptProcessingRequest(_ id: URL, byUser: Bool) {
        guard let item = sessions.first(where: { $0.id == id }), var request = ProcessingRequest.load(item.folder) else { return }
        guard !isQueuedOrProcessing(id), runningSessionID != id else {
            request.status = .rejected
            request.message = "ya se estaba procesando: espera a que termine y vuelve a pedirlo si hace falta"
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
        request.message = byUser ? "el usuario la aceptó; en cola en ReconStudio" : "en cola en ReconStudio"
        try? request.save(item.folder)
        let what = "volver a procesar «\(item.manifest.name)»" + (request.detail.map { " (detalle \($0))" } ?? "")
            + (request.excludePhotos.isEmpty ? "" : " sin \(request.excludePhotos.count) foto(s)")
        log.append(LogLine(kind: .info, text: "IA → \(what)" + (request.reason.isEmpty ? "" : ": \(request.reason)")))
        process(id)
        say("La IA pidió \(what)", actionTitle: id == selectedID ? nil : "Abrir", action: id == selectedID ? nil : .openSession(id))
    }

    /// Añade las fotos (con su máscara y su profundidad) de otro escaneo de la misma pieza a este, para reconstruirlo todo
    /// junto: p. ej. un escaneo con el TrueDepth de la cámara frontal sobre el escaneo normal.
    func mergeSessions(into destination: URL, from source: URL) {
        guard !isQueuedOrProcessing(destination), runningSessionID != destination,
              let dest = sessions.first(where: { $0.id == destination }), let src = sessions.first(where: { $0.id == source }) else {
            say("No se puede combinar mientras se procesa")
            return
        }
        let to = dest.folder, from = src.folder
        Task {
            do {
                let report = try await Task.detached(priority: .userInitiated) { try SessionMerge.merge(into: to, from: from) }.value
                refresh(destination)
                ai.invalidate(folder: to)
                log.append(LogLine(kind: .info, text: "«\(dest.manifest.name)» ← «\(src.manifest.name)»: \(report.text)"))
                say("Añadidas a «\(dest.manifest.name)»: \(report.text). Procésalo para reconstruirlo todo junto",
                    actionTitle: "Procesar", action: .process(destination))
            } catch {
                say("No se pudo combinar: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Biblioteca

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
        // Las fotos que faltaban de otro escaneo no son un escaneo: se suman a él (salvo que ya no esté).
        let known = Set(all.map(\.manifest.sessionID))
        sessions = all.filter { $0.manifest.complements.map { !known.contains($0) } ?? true }
        arrivedPhotos = Set(all.filter { i in
            i.manifest.complements != nil && i.manifest.captureFinishedAt != nil && !sessions.contains(i) && !PhotoRequests.isAbsorbed(i.manifest, among: all.map(\.manifest))
        }.map(\.folder))
        for item in sessions { photoRequests[item.id] = PhotoRequest.load(item.folder) }
        scanIncompleteTransfers(dirs)
        if selected == nil {
            selectedID = nil
            select(sessions.first?.id) // carga también sus ajustes guardados
        } else {
            loadCachedQuality()
        }
    }

    /// Relee una sola sesión del disco (la añade si es nueva, la quita si ya no existe).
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

    /// Sesiones cuyo STL se está rehaciendo con la escala nueva.
    private var refreshingSTL: Set<URL> = []
    /// Escala con la que ya falló rehacer el STL de cada sesión: no se reintenta (ni se repite el aviso) con la misma.
    private var failedSTLRefresh: [URL: Double] = [:]

    /// Si la escala cambió después del proceso (hoja recalculada, calibre, otra fuente preferida), el STL se rehace
    /// solo en un segundo. Antes «Mostrar el STL» daba el archivo con la escala vieja mientras el inspector ya
    /// enseñaba la nueva, y solo ⌘E lo corregía.
    private func refreshSTLIfScaleChanged(_ item: SessionItem) {
        guard AutoPipeline.stlScaleIsStale(item.autoReport, manifest: item.manifest),
              failedSTLRefresh[item.id] != item.manifest.effectiveScale.factor else { return }
        rebuildSTL(item, because: "la escala nueva")
    }

    /// Rehace el STL del proceso (sin reconstruir, en un segundo) cuando cambia algo que lo define: la escala, el
    /// recorte de la pieza o cómo se apoya. Si no, «Mostrar el STL» daría el archivo de antes.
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
                log.append(LogLine(kind: .output, text: "STL rehecho con \(reason): \(size)" + (tolerance.map { " (\($0))" } ?? "")))
                say("STL actualizado con \(reason): \(size)")
                // Si el iPhone sigue mirando este escaneo, que vea la medida buena.
                server?.sendFeedback(LiveFeedback(sessionID: sessionID, receivedShots: shots,
                                                  status: "STL listo en el Mac · \(size)" + (tolerance.map { " · \($0)" } ?? ""),
                                                  hints: [], sizeMillimeters: stl.sizeMillimeters))
            } catch {
                failedSTLRefresh[id] = factor
                log.append(LogLine(kind: .warning, text: "No se pudo rehacer el STL con \(reason): \(error.localizedDescription). Usa Exportar para imprimir (⌘E)."))
            }
        }
    }

    public func select(_ id: URL?) {
        // Un clic en el hueco vacío de la lista no deselecciona: se quedaría la app sin nada que mostrar.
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
        // Cientos de `meta/*.json`: fuera del hilo principal.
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

    /// Importa una carpeta: una sesión completa (con `session.json`) o fotos sueltas (AirDrop, app Cámara).
    /// Copiar y calcular el SHA-256 de cientos de fotos tarda: se hace fuera del hilo principal.
    public func importFolder(_ url: URL) {
        guard !isImporting else { return }
        isImporting = true
        let destination = sessionsRoot.appending(path: "\(url.lastPathComponent)-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        say("Importando «\(url.lastPathComponent)»…")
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
                    try? fm.removeItem(at: destination) // nada a medias en la biblioteca
                    return .failure(error)
                }
            }.value
            isImporting = false
            switch result {
            case .success:
                refresh(destination.standardizedFileURL)
                select(destination.standardizedFileURL)
                say("Importada «\(url.lastPathComponent)»")
            case .failure(let error):
                say("No se pudo importar: \(error.localizedDescription)")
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

    // MARK: - Borrar escaneos

    /// Mueve el escaneo a la Papelera: se recupera con «Deshacer» o desde el Finder. No se puede mientras se procesa
    /// (la reconstrucción seguiría escribiendo en él) ni mientras llega del iPhone.
    public func trashSession(_ id: URL? = nil) {
        guard let id = id ?? selectedID, let item = sessions.first(where: { $0.id == id }) else { return }
        let name = item.manifest.name
        if runningSessionID == id {
            say("«\(name)» se está procesando: cancélalo antes de moverlo a la Papelera",
                actionTitle: "Cancelar proceso", action: .cancelProcessing(id))
            return
        }
        if live?.isConnected == true, live?.sessionRoot == id, live?.state?.cancelled != true {
            say("«\(name)» está llegando del iPhone ahora mismo: termina o cancela la captura antes")
            return
        }
        autoQueue.removeAll { $0 == id }
        queue.removeAll { $0 == id }
        let wasSelected = selectedID == id
        var trashed: NSURL?
        do {
            try FileManager.default.trashItem(at: id, resultingItemURL: &trashed)
        } catch {
            say("No se pudo mover «\(name)» a la Papelera: \(error.localizedDescription)")
            return
        }
        ai.invalidate(folder: item.folder)
        if wasSelected {
            // El siguiente de la lista (o el anterior si era el último), no el primero: como en el Finder o Fotos.
            let index = sessions.firstIndex { $0.id == id } ?? 0
            let rest = sessions.filter { $0.id != id }
            selectedID = nil
            select(rest.isEmpty ? nil : rest[min(index, rest.count - 1)].id)
        }
        refresh(id)
        if let trashed = trashed as URL? {
            say("«\(name)» está en la Papelera", actionTitle: "Deshacer", action: .restoreFromTrash(trashed: trashed, original: id))
        } else {
            say("«\(name)» está en la Papelera")
        }
    }

    private func restoreFromTrash(_ trashed: URL, to original: URL) {
        do {
            try FileManager.default.moveItem(at: trashed, to: original)
            refresh(original)
            select(original)
        } catch {
            say("No se pudo recuperar de la Papelera: \(error.localizedDescription). Está en la Papelera del Finder.",
                actionTitle: "Mostrar", action: .reveal(trashed))
        }
    }

    // MARK: - Transferencias incompletas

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

    /// Borra las carpetas de transferencias que se cortaron y nunca se completaron.
    ///
    /// La lista es de cuando se miró: desde entonces el iPhone puede haber seguido y terminado el envío, y entonces ya es un
    /// escaneo entero. Se comprueba otra vez, y van a la Papelera.
    public func deleteIncompleteTransfers() {
        let receiving = Set(fileLanes.keys.map(\.uuidString))
        let urls = incompleteTransfers.map(\.url).filter { !SessionFolder(root: $0).hasManifest && !receiving.contains($0.lastPathComponent) }
        incompleteTransfers = []
        Task.detached(priority: .utility) { for url in urls { try? FileManager.default.trashItem(at: url, resultingItemURL: nil) } }
    }

    // MARK: - Receptor Wi‑Fi

    /// Arranca el receptor al abrir la app, una sola vez (no cada vez que se abre una ventana).
    public func autostartReceiver() {
        guard !didAutostart else { return }
        didAutostart = true
        // `-autostartReceiver NO` al lanzar evita abrir el puerto (útil en pruebas).
        // Los argumentos de arranque llegan como texto ("NO"): `bool(forKey:)` los interpreta bien.
        let d = UserDefaults.standard
        if d.object(forKey: "autostartReceiver") == nil || d.bool(forKey: "autostartReceiver") { startServer() }
    }

    public func startServer() {
        guard server == nil else { return }
        let server = TransferServer(sessionsRoot: sessionsRoot, serviceName: serviceName, pairingCode: pairingCode, keyring: keyring)
        let slot = previewSlot
        // Para pruebas: `-advertiseReceiver NO` no anuncia por Bonjour y `-receiverPort N` fija el puerto.
        let defaults = UserDefaults.standard
        let advertise = defaults.object(forKey: "advertiseReceiver") == nil || defaults.bool(forKey: "advertiseReceiver")
        let port = UInt16(exactly: defaults.integer(forKey: "receiverPort")).flatMap { $0 > 0 ? NWEndpoint.Port(rawValue: $0) : nil } ?? .any
        do {
            try server.start(port: port, advertise: advertise) { [weak self, weak server] event in
                // Los fotogramas de la vista previa llegan varias veces por segundo: solo el último viaja al hilo principal.
                if case .receiver(let e, _) = event, case .livePreview(let jpeg, _, _) = e.kind {
                    if slot.put(jpeg) { Task { @MainActor in self?.consumePreview() } }
                    return
                }
                Task { @MainActor in
                    // Avisos de un receptor ya sustituido (p. ej. al regenerar el código) no cuentan.
                    guard let self, let server, self.server === server else { return }
                    self.handle(event)
                }
            }
            self.server = server
            isServerRunning = true
            serverStatus = "Iniciando…"
        } catch {
            serverStatus = "Error: \(error.localizedDescription)"
        }
    }

    public func stopServer() {
        server?.stop()
        server = nil
        isServerRunning = false
        serverStatus = "Detenido"
        fileLanes = [:]
        endLive()
    }

    /// Claves propias de los iPhones emparejados, en el Llavero.
    ///
    /// Solo con la app firmada por un equipo: con la firma suelta de una compilación de desarrollo, que cambia cada vez, macOS pide
    /// permiso al usuario para leer su propia clave y la app se queda parada hasta que conteste. Esas usan el código y ya está.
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
            serverStatus = "Escuchando" + (port.map { " en el puerto \($0)" } ?? "")
        case .stopped(let error):
            // Solo llega si el receptor se cae solo (cambio de red, reposo): se reintenta un par de veces.
            server?.stop()
            server = nil
            isServerRunning = false
            serverStatus = error.map { "Detenido: \($0)" } ?? "Detenido"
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
                    appendTransfer("● En vivo: \(hello.deviceName)")
                    if !showLive { say("\(hello.deviceName) está capturando en vivo", actionTitle: "Ver", action: .showLive) }
                    startCoordinator()
                    deliveredPhotoRequests = []
                    // El canal se da de alta justo después de este aviso.
                    Task { try? await Task.sleep(for: .milliseconds(600)); self.deliverPhotoRequests() }
                } else {
                    let lanes = fileLanes[hello.sessionID, default: 0]
                    fileLanes[hello.sessionID] = lanes + 1
                    if lanes == 0, live?.isConnected != true {
                        let size = hello.totalBytes > 0
                            ? " (\(hello.fileCount) archivos, \(ByteCountFormatter.string(fromByteCount: hello.totalBytes, countStyle: .file)))" : ""
                        appendTransfer("↓ \(hello.deviceName): «\(hello.sessionName)»\(size)")
                    }
                }
            case .rejected(let reason):
                appendTransfer("✗ Rechazado \(peer): \(reason)")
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
                break // se atiende en `consumePreview`
            case .disconnected(let hello):
                guard let hello else { break }
                if hello.isLive {
                    // Tras un corte breve el iPhone ya se ha vuelto a enlazar cuando el Mac da por muerto el enlace viejo: ese
                    // aviso tardío daba la captura por terminada con el iPhone aún disparando.
                    guard livePeer == nil || livePeer == peer else { break }
                    livePeer = nil
                    appendTransfer("○ Fin del enlace en vivo con \(hello.deviceName)")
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

    /// Una sesión terminó de llegar (envío completo) o de sincronizar una tanda (captura en vivo).
    private func sessionSynced(_ folder: SessionFolder) {
        // Fotos que se habían pedido: no son un escaneo nuevo, se suman al suyo cuando están todas.
        if let m = try? folder.readManifest(), let target = m.complements, sessions.contains(where: { $0.manifest.sessionID == target }) {
            guard m.captureFinishedAt != nil, !PhotoRequests.isAbsorbed(m, among: sessions.map(\.manifest)) else { return }
            arrivedPhotos.insert(folder)
            mergeRequestedPhotos()
            return
        }
        let isNew = !sessions.contains { $0.id == folder.root }
        refresh(folder.root)
        adoptSheetMeasurements(from: folder)
        // El iPhone dio la captura por terminada: de las fotos al STL sin que nadie toque nada.
        // Solo si estas fotos no se han procesado ya: volver a mandar un escaneo no rehace lo que se canceló aquí ni pisa una
        // reconstrucción hecha a mano.
        if autoProcess, let item = sessions.first(where: { $0.id == folder.root }), item.manifest.captureFinishedAt != nil,
           needsProcessing(item), autoRunningID != item.id, !autoQueue.contains(item.id) {
            enqueueAuto(item.id, announce: false)
        }
        let name = sessions.first { $0.id == folder.root }?.manifest.name ?? folder.root.lastPathComponent
        if live?.isConnected == true {
            // Captura en vivo: cada foto dispara este aviso. No se anuncia ni se cambia la selección.
            live?.sessionRoot = folder.root
            if let coordinator { Task { await coordinator.sessionSynced(folder) } }
            return
        }
        appendTransfer("✓ Sesión completa: \(name)")
        if selected == nil {
            select(folder.root)
            say("Sesión recibida del iPhone")
        } else if selectedID == folder.root {
            loadCachedQuality()
            say("«\(name)» actualizada desde el iPhone")
        } else {
            // No se roba la selección: puede haber puntos de calibre a medio marcar en otra sesión.
            say(isNew ? "Sesión recibida: «\(name)»" : "«\(name)» actualizada desde el iPhone", actionTitle: "Abrir", action: .openSession(folder.root))
        }
    }

    // MARK: - Captura en vivo

    /// Solo se decodifica si se está viendo la cámara, fuera del hilo principal y ya lista para dibujar; si llegan
    /// fotogramas mientras se decodifica uno, se salta al último.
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

    /// Rehace ahora la vista previa 3D de la captura en vivo.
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

    /// Cierra el panel en vivo y abre la sesión que se estaba capturando.
    public func openLiveSession() {
        guard let root = live?.sessionRoot else { showLive = false; return }
        refresh(root)
        select(root)
    }

    public func dismissLive() {
        showLive = false
        if live?.isConnected == false { live = nil }
    }

    // MARK: - QA y poda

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
                // El resultado es de la sesión para la que se lanzó, no de la que esté ahora en pantalla.
                if selectedID == id { quality = q }
                if prune {
                    var kept = 0, total = 0
                    // La poda se decide sobre el manifest actual (pudo cambiar durante el análisis) y se guarda en la
                    // misma operación.
                    try folder.updateManifest { m in
                        let decisions = Curation.prune(shots: m.shots, quality: q)
                        Curation.apply(decisions, to: &m)
                        total = m.shots.count
                        kept = m.shots.filter { !$0.excluded }.count
                    }
                    say("Poda automática: se quedan \(kept) de \(total) fotos")
                }
                refresh(id)
            } catch {
                say("QA falló: \(error.localizedDescription)")
            }
            qaProgress = nil
        }
    }

    // MARK: - Máscaras de la pieza

    /// Recalcula la máscara de la pieza de cada foto (no la de la hoja entera). Con una reconstrucción ya hecha, mira
    /// alrededor de la pieza reconstruida; si no, alrededor de lo que midió el iPhone. Se usan al volver a procesar.
    public func regeneratePartMasks() {
        guard let s = selected, partMasksProgress == nil, qaProgress == nil else { return }
        // La reconstrucción lee las máscaras foto a foto: cambiarlas a mitad mezclaría unas y otras.
        if case .running = phase {
            say("Espera a que termine el proceso en curso para aislar la pieza")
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
                    // Con las siluetas nuevas, la malla ya reconstruida pierde los restos de hoja pegados a la base.
                    return (r, try? SilhouetteCarve.build(folder: folder))
                }.value
                let total = r.shots.count + r.failed.count
                var text = r.failed.isEmpty ? "Pieza aislada en las \(total) fotos"
                    : "Pieza aislada en \(r.shots.count) de \(total) fotos (las demás conservan su máscara)"
                if let carve, carve.removedPartVertices > 0 {
                    text += "; quitados de la malla los restos de hoja pegados a la base"
                }
                say(text + ". Las máscaras se usarán al volver a procesar")
                refresh(id)
                if let carve, carve.removedPartVertices > 0 {
                    ai.invalidate(folder: folder)
                    cropRevision += 1
                    if let item = sessions.first(where: { $0.id == id }) { rebuildSTL(item, because: "sin restos de hoja") }
                }
            } catch {
                say("No se pudieron recalcular las máscaras: \(error.localizedDescription)")
            }
            partMasksProgress = nil
        }
    }

    /// Guarda un cambio en `session.json` de la sesión seleccionada; si falla, lo dice.
    @discardableResult
    private func mutateSelected(invalidating: Bool = false, _ body: (inout SessionManifest) -> Void) -> Bool {
        guard let s = selected else { return false }
        // Volver a poner el mismo valor (un selector que se reafirma al redibujarse) no es un cambio: no se guarda ni
        // se da por desfasado el diagnóstico.
        var probe = s.manifest
        body(&probe)
        if probe == s.manifest { return true }
        do {
            try s.folder.updateManifest(body)
            refresh(s.id)
            if invalidating { ai.invalidate(folder: s.folder) }
            return true
        } catch {
            say("No se pudo guardar el cambio: \(error.localizedDescription)")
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

    // MARK: - Cola de reconstrucción

    public var isReconstructing: Bool { if case .running = phase { true } else { false } }

    /// La sesión seleccionada es la que se está reconstruyendo: su malla va a cambiar.
    public var selectedIsReconstructing: Bool { runningSessionID != nil && runningSessionID == selectedID }

    public func enqueueRecon() {
        guard let s = selected else { return }
        do {
            try FileManager.default.createDirectory(at: s.folder.exportsDirectory, withIntermediateDirectories: true)
            try settings.save(to: s.folder.exportsDirectory.appending(path: "recon_settings.json"))
        } catch {
            say("No se pudieron guardar los ajustes: \(error.localizedDescription)")
        }
        if runningSessionID == s.id {
            say("«\(s.manifest.name)» ya se está reconstruyendo")
        } else if queue.contains(s.id) {
            say("«\(s.manifest.name)» ya está en la cola")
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
        log = [LogLine(kind: .info, text: "«\(item.manifest.name)»: \(settings.summary)")]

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
                    // La malla es nueva: el diagnóstico y lo calculado antes ya no vale.
                    ai.invalidate(folder: item.folder)
                    refresh(id)
                    // Las escalas se recalculan una detrás de otra y ANTES de pasar a la siguiente de la cola: en paralelo
                    // competirían por memoria con la siguiente reconstrucción y se pisarían al guardar.
                    if ReconOutputs.objURL(for: item.folder) != nil, settings.outputs.poses {
                        stage = "Calculando la escala"
                        if item.manifest.guided != nil {
                            // La escala de ARKit y el recorte de la pieza salen de esta alineación.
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
                        phase = .finishedWithWarnings("\(errors.count) salida(s) con error: \(errors[0])")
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
            if phase == .cancelled { log.append(LogLine(kind: .info, text: "Cancelada: se conserva el modelo anterior")) }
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
            log.append(LogLine(kind: .info, text: "\(n) fotos activas"))
        case .progress(let f, let s, let r):
            progress = f
            if let s { stage = s }
            remaining = r
        case .invalidSample(let id, let reason):
            log.append(LogLine(kind: .warning, text: "Foto #\(id) no válida: \(reason)"))
        case .skippedSample(let id):
            log.append(LogLine(kind: .warning, text: "Foto #\(id) omitida"))
        case .sampleLoadFailed(let id, let reason):
            log.append(LogLine(kind: .warning, text: "No se pudo cargar #\(id): \(reason)"))
        case .automaticDownsampling:
            downsamplingAlert = true
            log.append(LogLine(kind: .error, text: "RealityKit redujo las fotos por presión de memoria"))
        case .stitchingIncomplete:
            log.append(LogLine(kind: .warning, text: "Unión incompleta: faltan fotos que conecten partes del objeto"))
        case .outputWritten(let url):
            log.append(LogLine(kind: .output, text: url.lastPathComponent))
        case .requestFailed(let m):
            log.append(LogLine(kind: .error, text: m))
        case .log(let m):
            log.append(LogLine(kind: .info, text: m))
        case .finished(let record):
            lastBench = record
            if !record.cancelled {
                log.append(LogLine(kind: .info, text: String(format: "Terminado en %.0f s · memoria pico %.1f GB",
                                                             record.wallSeconds, Double(record.peakMemoryBytes) / 1_073_741_824)))
            }
        }
    }

    // MARK: - Proceso automático

    /// Procesa (de las fotos al STL) la sesión indicada o la seleccionada.
    // MARK: - Biblioteca: búsqueda y orden

    public enum LibrarySort: String, CaseIterable {
        case newest, oldest, name, status
        var title: String {
            switch self {
            case .newest: "Más recientes"
            case .oldest: "Más antiguos"
            case .name: "Nombre"
            case .status: "Estado (pendientes primero)"
            }
        }
    }

    public var librarySearch = ""
    public var librarySort = LibrarySort(rawValue: UserDefaults.standard.string(forKey: "librarySort") ?? "") ?? .newest {
        didSet { UserDefaults.standard.set(librarySort.rawValue, forKey: "librarySort") }
    }

    /// Escaneos de la barra lateral: filtrados por la búsqueda (nombre) y en el orden elegido.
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

    /// Detalle de reconstrucción pedido para el próximo proceso de una sesión (p. ej. por la IA).
    private var detailOverride: [URL: ReconSettings.Detail] = [:]

    /// Imprime la reconstrucción nueva en lugar de la pieza que se conservó al volver a procesar (se deshace en la línea de tiempo).
    public func useNewScan(_ id: URL) {
        guard let item = sessions.first(where: { $0.id == id }) else { return }
        let folder = item.folder
        evolution = nil
        Task {
            let result = await Task.detached(priority: .userInitiated) { Result { try AssistantEditLog.useNewScan(folder, author: "Tú") } }.value
            switch result {
            case .success:
                ai.invalidate(folder: folder)
                ai.onModelEdited?(folder)
                say("Se usa el escaneo nuevo. La pieza de antes sigue en la línea de tiempo")
            case .failure(let error): say("No se pudo cambiar al escaneo nuevo: \(error.localizedDescription)")
            }
        }
    }

    private func enqueueAuto(_ id: URL, announce: Bool) {
        guard sessions.contains(where: { $0.id == id }) else { return }
        if autoRunningID == id || autoQueue.contains(id) {
            if announce { say("Esta sesión ya se está procesando") }
            return
        }
        autoQueue.append(id)
        startNextIfIdle()
        if announce, autoRunningID != id { say("En cola para procesar") }
    }

    /// Cancela el proceso automático en marcha (o lo quita de la cola).
    public func cancelProcessing(_ id: URL? = nil) {
        let target = id ?? selectedID
        if let target, autoQueue.contains(target) {
            autoQueue.removeAll { $0 == target }
            return
        }
        autoRun?.cancel()
        autoTask?.cancel()
    }

    /// RealityKit usa toda la memoria que encuentra, y con poca reduce las fotos (sale peor modelo): se suelta lo que solo es
    /// para mirar y se para la vista previa en vivo, que es otra reconstrucción.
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
        if sheetInfo.isMeasured { options.sheet = sheetInfo }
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
        log = [LogLine(kind: .info, text: "«\(item.manifest.name)»: proceso automático")]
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
        // Al iPhone, si sigue enlazado: solo cambios de paso o avances de un 4 % (no saturar el canal en vivo).
        if lastFeedbackSent == nil || lastFeedbackSent!.stage != p.stage || p.fraction - lastFeedbackSent!.fraction >= 0.04 {
            lastFeedbackSent = (p.stage, p.fraction)
            server?.sendFeedback(LiveFeedback(sessionID: sessionID, receivedShots: shots,
                                              status: "Procesando en el Mac · \(p.stage.displayName) \(Int(p.fraction * 100)) %",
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
            let scale = report.scale.map { Self.scaleName($0.source).lowercased() } ?? "sin escala"
            // Precisión esperada sobre el lado mayor de la pieza, según de dónde salió la escala.
            let manifest = (try? item.folder.readManifest()) ?? item.manifest
            let precision = ScalePrecision.estimate(manifest)
            let tolerance = precision.map { p in report.stl.map { "±" + ScalePrecision.mm(p.millimeters(over: $0.sizeMillimeters.max() ?? 0)) } ?? "" } ?? ""
            log.append(LogLine(kind: .output, text: "STL listo: \(size) (escala: \(scale)\(tolerance.isEmpty ? "" : ", " + tolerance))"))
            if let precision, precision.sourcesDisagree {
                log.append(LogLine(kind: .warning, text: "Las fuentes de escala difieren un \(ScalePrecision.percent(precision.disagreement ?? 0)), más de lo esperable: revisa la hoja o el calibre en Escala"))
            }
            for w in report.warnings { log.append(LogLine(kind: .warning, text: w)) }
            if AssistantEditLog.newerScan(AssistantEditLog.load(item.folder)) {
                log.append(LogLine(kind: .info, text: "Se conserva la pieza que ya estaba hecha, recolocada sobre la reconstrucción nueva"))
                say("«\(name)» vuelta a procesar. Se conserva la pieza que ya estaba hecha", actionTitle: "Usar el escaneo nuevo", action: .useNewScan(id))
            } else {
                say("«\(name)» lista para imprimir: \(size)", actionTitle: "Mostrar STL", action: .reveal(item.folder.scaledSTLURL))
            }
            notify(title: "STL listo", body: "«\(name)» · \(size)\(tolerance.isEmpty ? "" : " " + tolerance) · escala \(scale)")
            server?.sendFeedback(LiveFeedback(sessionID: item.manifest.sessionID, receivedShots: item.manifest.shots.count,
                                              status: "STL listo en el Mac · \(size)\(tolerance.isEmpty ? "" : " · " + tolerance)", hints: report.warnings,
                                              sizeMillimeters: report.stl?.sizeMillimeters))
        case .failure(let error):
            let cancelled = error is CancellationError
            phase = cancelled ? .cancelled : .failed(error.localizedDescription)
            log.append(LogLine(kind: cancelled ? .info : .error, text: cancelled ? "Proceso cancelado" : error.localizedDescription))
            if !cancelled {
                say("No se pudo procesar «\(name)»: \(error.localizedDescription)", actionTitle: "Ver", action: .openSession(id))
                server?.sendFeedback(LiveFeedback(sessionID: item.manifest.sessionID, receivedShots: item.manifest.shots.count,
                                                  status: "No se pudo procesar en el Mac: \(error.localizedDescription)"))
            }
        }
        startNextIfIdle()
    }

    /// Aviso del sistema (solo con la app empaquetada: `swift run` no tiene identificador de bundle).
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

    /// El iPhone descartó el escaneo: la carpeta va a la Papelera (se puede recuperar desde el Finder).
    private func discardCancelled(sessionID: UUID, device: String?) {
        let url = sessionsRoot.appending(path: sessionID.uuidString, directoryHint: .isDirectory)
        let name = sessions.first { $0.id == url }?.manifest.name ?? "escaneo"
        if autoRunningID == url { autoRun?.cancel(); autoTask?.cancel() }
        autoQueue.removeAll { $0 == url }
        queue.removeAll { $0 == url }
        if live?.sessionRoot == url { live?.sessionRoot = nil }
        live?.state = nil
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            appendTransfer("🗑 \(device ?? "El iPhone") descartó «\(name)»: está en la Papelera")
            say("Escaneo descartado en el iPhone: «\(name)» está en la Papelera")
        } catch {
            appendTransfer("✗ No se pudo mover «\(name)» a la Papelera: \(error.localizedDescription)")
        }
        refresh(url)
    }

    /// Recortar (o no) la pieza con el volumen de la captura guiada al exportar y diagnosticar.
    public func setCropEnabled(_ enabled: Bool) {
        guard let s = selected else { return }
        do {
            try PartGeometry.setCropEnabled(enabled, folder: s.folder)
            ai.invalidate(folder: s.folder)
            refresh(s.id)
            cropRevision += 1
            if let item = sessions.first(where: { $0.id == s.id }) {
                rebuildSTL(item, because: enabled ? "la pieza aislada" : "la malla entera")
            }
        } catch {
            say("No se pudo guardar el recorte: \(error.localizedDescription)")
        }
    }

    /// Cambia cuando cambia el recorte (el visor recarga la capa de la pieza aislada).
    public var cropRevision = 0

    /// Lo consulta la interfaz cada vez que se dibuja: el guardado, si es de esta malla (calcularlo puede leerla entera).
    public func cropVolume(for item: SessionItem) -> CropVolume? {
        if let saved = CropVolume.load(item.folder), let mesh = item.meshStamp, saved.builtAt >= mesh { return saved }
        return PartGeometry.currentCrop(folder: item.folder, manifest: item.manifest, alignment: ARKitAlignmentFile.load(item.folder))
    }

    // MARK: - Escala y exportación

    public func estimateLiDARScale(for folder: SessionFolder? = nil, quiet: Bool = false) async {
        guard let folder = folder ?? selected?.folder, !lidarBusy else { return }
        lidarBusy = true
        defer { lidarBusy = false }
        do {
            let report = try await Task.detached { try DepthFusion.estimateAndStore(folder: folder) }.value
            let e = report.result.estimate
            let text = String(format: "Escala LiDAR ×%.4f · residuo RMS %.2f mm (P90 %.2f mm) · %d tomas",
                              e.factor, e.residualRMSMillimeters, e.residualP90Millimeters, e.shotsUsed)
            log.append(LogLine(kind: .info, text: text))
            if !quiet { say(text) }
            ai.invalidate(folder: folder)
            refresh(folder.root)
        } catch {
            log.append(LogLine(kind: .warning, text: "Escala LiDAR: \(error.localizedDescription)"))
            if !quiet { say("Escala LiDAR: \(error.localizedDescription)") }
        }
    }

    public func estimateMarkerScale(for folder: SessionFolder? = nil, quiet: Bool = false) async {
        guard let folder = folder ?? selected?.folder, markerProgress == nil else { return }
        // Sin medidas tecleadas aquí, se usan las guardadas en la sesión (si las hay).
        let sheet: CalibrationSheetInfo? = sheetInfo.isMeasured ? sheetInfo : nil
        markerProgress = 0
        defer { markerProgress = nil }
        let report: @Sendable (Int, Int) -> Void = { [weak self] done, total in
            Task { @MainActor in
                guard let self, self.markerProgress != nil else { return }
                self.markerProgress = Double(done) / Double(max(1, total))
            }
        }
        do {
            let r = try await MarkerFusion.estimateAndStore(folder: folder, sheet: sheet, progress: report)
            let e = r.result.estimate
            let text = String(format: "Escala por hoja ×%.5f · residuo %.2f mm · %d marcadores en %d fotos",
                              e.factor, e.residualRMSMillimeters, e.markersUsed, r.framesWithMarkers)
                + (e.checks.map { String(format: " · comprobada con marcadores apartados ±%.2f %%", $0.scaleRMS * 100) } ?? "")
            log.append(LogLine(kind: .info, text: text))
            if !quiet { say(text) }
            ai.invalidate(folder: folder)
            refresh(folder.root)
        } catch {
            log.append(LogLine(kind: .warning, text: "Hoja de calibración: \(error.localizedDescription)"))
            if !quiet { say("Hoja de calibración: \(error.localizedDescription)") }
        }
    }

    /// Si el iPhone midió la hoja y aquí aún no se ha medido, se adoptan sus medidas: es la misma hoja impresa.
    private func adoptSheetMeasurements(from folder: SessionFolder) {
        guard !sheetInfo.isMeasured, let remote = sessions.first(where: { $0.id == folder.root })?.manifest.calibrationSheet,
              remote.printCheck?.isUsable == true, let h = remote.measuredHorizontalMillimeters, let v = remote.measuredVerticalMillimeters
        else { return }
        sheetMeasuredHorizontal = String(format: "%.2f", h)
        sheetMeasuredVertical = String(format: "%.2f", v)
        log.append(LogLine(kind: .info, text: String(format: "Medidas de la hoja recibidas del iPhone: A–B %.2f mm · C–D %.2f mm", h, v)))
    }

    /// Precisión de la escala de una sesión sobre el lado mayor de su STL («±0,2 % · ±0,2 mm en 109 mm»).
    public static func precisionText(_ item: SessionItem) -> String? {
        guard let p = ScalePrecision.estimate(item.manifest) else { return nil }
        return p.describe(longestSide: item.autoReport?.stl?.sizeMillimeters.max())
    }

    public func saveSheetPDF(paper: CalibrationSheet.Paper) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "scanIT-hoja-calibracion-\(paper.rawValue).pdf"
        panel.allowedContentTypes = [.pdf]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try CalibrationSheet.writePDF(to: url, paper: paper)
            NSWorkspace.shared.open(url)
            say("Imprime la hoja al 100 % (tamaño real) y mide A–B y C–D")
        } catch {
            say("No se pudo guardar el PDF: \(error.localizedDescription)")
        }
    }

    // MARK: - Pieza de referencia (precisión sin calibre)

    public var referenceChecks: [URL: ReferencePart.Report] = [:]
    public var checkingReference: Set<URL> = []

    /// Guarda el STL de la pieza de referencia para imprimirla.
    public func saveReferenceSTL() {
        let panel = NSSavePanel()
        panel.title = "Pieza de referencia"
        panel.nameFieldStringValue = "scanIT-pieza-referencia.stl"
        panel.allowedContentTypes = [UTType(filenameExtension: "stl") ?? .data]
        panel.message = "Placa 70 × 45 × 12 mm con agujero Ø10 y resalte Ø16 × 14. Imprímela, píntale puntos con rotulador y escanéala sobre la hoja."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try ReferencePart.writeSTL(to: url)
            say("Pieza de referencia guardada: imprímela, píntale puntos con rotulador y escanéala con la captura guiada",
                actionTitle: "Mostrar", action: .reveal(url))
        } catch {
            say("No se pudo guardar el STL: \(error.localizedDescription)")
        }
    }

    public func referenceCheck(for item: SessionItem) -> ReferencePart.Report? {
        referenceChecks[item.id] ?? ReferencePart.load(item.folder)
    }

    /// Mide el escaneo de la pieza de referencia (el STL tal como se exporta) y lo compara con su diseño.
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
                    log.append(LogLine(kind: .output, text: String(format: "Pieza de referencia: error medio %.2f mm", e)))
                }
            } catch {
                say("No se pudo comparar: \(error.localizedDescription)")
            }
        }
    }

    public func calibrate(a: SIMD3<Float>, b: SIMD3<Float>, millimeters: Double) {
        guard selected != nil else { return }
        // Durante una reconstrucción la malla en pantalla es la antigua: sus coordenadas no valdrán para la nueva.
        guard !selectedIsReconstructing else { say("Espera a que termine la reconstrucción para calibrar"); return }
        do {
            let cal = try Calibration.make(pointA: a, pointB: b, measuredMillimeters: millimeters)
            guard mutateSelected(invalidating: true, { $0.calibration = cal }), let m = selected?.manifest else { return }
            var text = String(format: "Calibre: ×%.5f", cal.factor)
            if let other = m.availableScales.first(where: { $0.source != .caliper }), let d = m.scaleDifference(other.source, .caliper) {
                text += String(format: " · diferencia con %@ %.2f %%", Self.scaleName(other.source).lowercased(), d * 100)
            }
            say(text)
        } catch {
            say(error.localizedDescription)
        }
    }

    public static func scaleName(_ s: ScaleSource) -> String {
        switch s {
        case .none: "Sin escala (unidades de RealityKit)"
        case .markers: "Hoja de calibración"
        case .lidar: "Profundidad (LiDAR o TrueDepth)"
        case .caliper: "Calibre"
        case .arkit: "ARKit (trayectoria)"
        }
    }

    // MARK: - Cotas conocidas

    public func addKnownDimension(name: String, kind: KnownDimension.Kind, nominal: String, tolerance: String,
                                  anchors: [SIMD3<Float>], axis: String?) {
        guard let value = Double(nominal.replacingOccurrences(of: ",", with: ".")), value > 0 else { return }
        let tol = Double(tolerance.replacingOccurrences(of: ",", with: ".")) ?? 0.2
        let saved = mutateSelected(invalidating: true) { m in
            m.knownDimensions.append(KnownDimension(id: m.nextDimensionID, name: name, kind: kind, nominalMillimeters: value,
                                                    toleranceMillimeters: tol, anchors: anchors.map { Vector3($0) }, axis: axis))
        }
        if saved { say("Cota añadida: genera el diagnóstico para comprobarla") }
    }

    public func deleteKnownDimension(_ id: String) {
        mutateSelected(invalidating: true) { $0.knownDimensions.removeAll { $0.id == id } }
    }

    public func setPreferredScale(_ source: ScaleSource?) {
        // Elegir la que ya manda no cambia nada (antes se guardaba igualmente y borraba lo calculado).
        guard let current = selected?.manifest, source != current.effectiveScale.source else { return }
        mutateSelected(invalidating: true) { $0.preferredScaleSource = source }
    }

    /// Orientar la pieza como estaba sobre la hoja (se guarda en la sesión: STL y diagnóstico usan lo mismo).
    public func setAlignToSheet(_ align: Bool) {
        guard mutateSelected(invalidating: true, { $0.alignToSheet = align }),
              let item = selected else { return }
        rebuildSTL(item, because: align ? "la pieza apoyada como sobre la hoja" : "la orientación del modelo")
    }

    // MARK: - Imprimir: formato, material y ajustes

    public enum ExportFormat: String, CaseIterable, Identifiable, Sendable {
        case stl, threeMF = "3mf"
        public var id: String { rawValue }
        public var title: String { self == .stl ? "STL" : "3MF (en mm)" }
        public var fileExtension: String { rawValue }
    }

    public var exportFormat = ExportFormat(rawValue: UserDefaults.standard.string(forKey: "exportFormat") ?? "") ?? .threeMF {
        didSet { UserDefaults.standard.set(exportFormat.rawValue, forKey: "exportFormat") }
    }
    public var printMaterial = PrintMaterial(rawValue: UserDefaults.standard.string(forKey: "printMaterial") ?? "") ?? .pla {
        didSet { UserDefaults.standard.set(printMaterial.rawValue, forKey: "printMaterial") }
    }
    /// Contracción del material a compensar (%) y holgura XY (mm, como la «compensación XY» del laminador).
    public var shrinkXYPercent = UserDefaults.standard.double(forKey: "shrinkXYPercent") {
        didSet { UserDefaults.standard.set(shrinkXYPercent, forKey: "shrinkXYPercent") }
    }
    public var shrinkZPercent = UserDefaults.standard.double(forKey: "shrinkZPercent") {
        didSet { UserDefaults.standard.set(shrinkZPercent, forKey: "shrinkZPercent") }
    }
    public var xyOffsetMillimeters = UserDefaults.standard.double(forKey: "xyOffsetMillimeters") {
        didSet { UserDefaults.standard.set(xyOffsetMillimeters, forKey: "xyOffsetMillimeters") }
    }

    /// Preparación para imprimir de la sesión elegida (reparar, compensar la superficie, cotas, enderezar). Se guarda
    /// en la sesión y rehace el STL: el STL, el 3MF, la estimación y la IA usan siempre lo mismo.
    public func setPrintPrep(_ prep: PrintPrep) {
        guard let s = selected, (s.manifest.printPrep ?? PrintPrep()) != prep,
              mutateSelected(invalidating: true, { $0.printPrep = prep }),
              let item = sessions.first(where: { $0.id == s.id }) else { return }
        rebuildSTL(item, because: "la preparación para imprimir")
    }
    /// Pared mínima que sale sólida (0,8 mm = dos perímetros con boquilla de 0,4).
    public var minWallThickness = UserDefaults.standard.object(forKey: "minWallThickness") as? Double ?? 0.8 {
        didSet { UserDefaults.standard.set(minWallThickness, forKey: "minWallThickness") }
    }

    /// Comprobación para imprimir de cada sesión (y dónde están las paredes finas, en el sistema del modelo, para el visor).
    public struct PrintStatus: Sendable {
        public var check: MeshRepair.PrintCheck
        public var thinPointsInModel: [SIMD3<Float>]
        public var estimate: PrintEstimate.Result?
        public var prep: PrintPrepReport
    }
    public var printStatus: [URL: PrintStatus] = [:]
    /// Con qué ajustes se calculó cada `printStatus` (para no repetirlo al volver a la pestaña).
    @ObservationIgnored var printStatusKeys: [URL: AnyHashable] = [:]

    /// Calcula la comprobación (reparación + paredes finas) y la estimación con los ajustes de ahora, y deja la
    /// comprobación en `exports/print_check.json` (la IA la lee).
    nonisolated static func computePrintStatus(folder: SessionFolder, minWall: Double, material: PrintMaterial,
                                               adjust: PrintAdjust.Options) throws -> PrintStatus {
        let prepared = try PrintPart.prepare(folder: folder)
        let part = prepared.part
        let (repaired, check) = MeshRepair.printCheck(part.mesh, minWallThickness: minWall)
        try? ScanJSON.encoder().encode(check).write(to: folder.exportsDirectory.appending(path: "print_check.json"), options: .atomic)
        let frame = part.frame
        // La malla preparada está apoyada en la cama: se deshace ese apoyo para pintar cada marca donde está la pared fina
        // en el visor (antes salían desplazadas en altura lo que se bajó la pieza).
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

    /// Laminadores instalados (Bambu Studio, OrcaSlicer, PrusaSlicer, Cura); se consultan al abrir el panel.
    /// Se busca al arrancar y al volver a la app (se pudo instalar uno), no en cada dibujo: preguntar al sistema tarda unos milisegundos.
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

    /// Escribe la pieza para imprimir (mm, Z arriba, apoyada), con los ajustes de impresión.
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
                                            header: "scanIT \(part.name) mm" + (adjust.isIdentity ? "" : " ajustada"))
            let summary = try STLWriter.writeBinary(mesh: mesh, to: url, options: options)
            return (summary.size, summary.triangleCount, part.frame.source)
        }
    }

    /// Guarda la pieza donde elija el usuario, con el nombre del escaneo, en el formato elegido (STL o 3MF).
    public func exportSTL() {
        guard let s = selected, !exportBusy else { return }
        guard !selectedIsReconstructing else { say("Espera a que termine la reconstrucción para exportar"); return }
        let format = exportFormat
        let panel = NSSavePanel()
        panel.title = "Exportar para imprimir"
        panel.prompt = "Exportar"
        panel.allowedContentTypes = [UTType(filenameExtension: format.fileExtension) ?? .data]
        panel.nameFieldStringValue = Self.fileName(for: s.manifest.name) + "." + format.fileExtension
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.message = s.manifest.effectiveScale.source == .none
            ? "Sin escala métrica: las medidas no serán milímetros reales. Usa la hoja, el LiDAR o el calibre."
            : "\(format.title), en milímetros, Z arriba y apoyada en la cama" + (printAdjust.isIdentity ? "." : ", con tus ajustes de impresión.")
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
                log.append(LogLine(kind: .output, text: "«\(url.lastPathComponent)»: \(size) · \(r.triangles) triángulos"))
                if let then {
                    await then(url)
                } else {
                    say(r.source == .none ? "«\(url.lastPathComponent)» guardado (\(size)) — SIN escala métrica"
                                          : "«\(url.lastPathComponent)» guardado: \(size)",
                        actionTitle: reveal ? "Mostrar" : nil, action: reveal ? .reveal(url) : nil)
                }
            } catch {
                say("No se pudo exportar: \(error.localizedDescription)")
            }
        }
    }

    /// Exporta y abre en el laminador elegido (el archivo queda en la carpeta exports de la sesión).
    public func openInSlicer(_ app: SlicerApp) {
        guard let s = selected, !exportBusy else { return }
        let format = exportFormat
        let url = s.folder.exportsDirectory.appending(path: Self.fileName(for: s.manifest.name) + "." + format.fileExtension)
        writeForPrint(folder: s.folder, format: format, adjust: printAdjust, to: url, reveal: false) { [weak self] url in
            do {
                try await SlicerApps.open(url, with: app)
                self?.say("Abierto en \(app.name)")
            } catch {
                self?.say("No se pudo abrir \(app.name): \(error.localizedDescription)")
            }
        }
    }

    /// Nombre de archivo a partir del nombre del escaneo (sin «/» ni «:», que el Finder no admite).
    static func fileName(for name: String) -> String {
        let cleaned = name.map { "/:\\".contains($0) ? "-" : $0 }
        let text = String(cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "pieza" : text
    }
}

/// Indicador que se puede leer desde cualquier hilo (el coordinador en vivo pregunta si hay una reconstrucción en marcha).
final class BusyFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool {
        get { lock.withLock { flag } }
        set { lock.withLock { flag = newValue } }
    }
}

/// Último fotograma de la vista previa en vivo pendiente de mostrar.
final class PreviewSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: Data?
    private var scheduled = false

    /// Guarda el fotograma. Devuelve `true` si hay que avisar al hilo principal (no había ya un aviso pendiente).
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
    /// Tamaño en disco de una carpeta.
    static func bytes(_ url: URL) -> Int64 {
        guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let f as URL in e { total += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        return total
    }
}
