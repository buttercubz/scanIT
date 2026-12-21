import CoreMotion
import Foundation
import ImageIO
import Network
import Observation
import ScanCore
import UIKit
import UniformTypeIdentifiers

/// Gravedad, rumbo y quietud del dispositivo, muestreados en el instante del disparo.
final class MotionSampler: @unchecked Sendable {
    private let manager = CMMotionManager()
    private let queue = OperationQueue()
    private let lock = NSLock()
    private var latest: CMDeviceMotion?

    func start() {
        guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
        manager.deviceMotionUpdateInterval = 1.0 / 60
        manager.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: queue) { [weak self] motion, _ in
            guard let self, let motion else { return }
            self.lock.withLock { self.latest = motion }
        }
    }

    func stop() { manager.stopDeviceMotionUpdates() }

    /// `frontCamera`: se fotografía con la frontal (TrueDepth), que mira por el lado de la pantalla.
    func snapshot(frontCamera: Bool = false) -> MotionSnapshot? {
        guard let m = lock.withLock({ latest }) else { return nil }
        let r = m.attitude.rotationMatrix
        let g = SIMD3(m.gravity.x, m.gravity.y, m.gravity.z)
        // El rumbo no sale de `attitude.yaw`: con el teléfono en vertical ese ángulo no está definido.
        guard let h = DeviceHeading.compute(rows: (SIMD3(r.m11, r.m12, r.m13), SIMD3(r.m21, r.m22, r.m23), SIMD3(r.m31, r.m32, r.m33)),
                                            gravity: g, frontCamera: frontCamera) else { return nil }
        let w = m.rotationRate, a = m.userAcceleration
        return MotionSnapshot(gravity: Vector3(x: g.x, y: g.y, z: g.z), headingDegrees: h.headingDegrees,
                              elevationDegrees: h.elevationDegrees,
                              rotationRate: (w.x * w.x + w.y * w.y + w.z * w.z).squareRoot(),
                              acceleration: (a.x * a.x + a.y * a.y + a.z * a.z).squareRoot())
    }
}

/// Máscaras de la pieza de una en una: dos fotos de 48 MP decodificándose a la vez bastan para que iOS
/// cierre la app por memoria en un iPhone de 6 GB.
final class MaskWorker: Sendable {
    struct Job: Sendable {
        var sessionID: UUID
        var folder: SessionFolder
        var index: Int
        var frameSHA: String
        var frameURL: URL
        var maskPath: String
        /// Dónde se espera la pieza en la foto (captura guiada) y si hay que buscar la hoja.
        var hint = PartSegmenter.Hint()
        var findSheet = false
        /// Mirar además si la lente está sucia (de paso: la foto ya está decodificada).
        var checkLens = false
        var front = false
    }

    private let continuation: AsyncStream<Job>.Continuation

    init(onLens: @escaping @Sendable (Job, Float) async -> Void, onDone: @escaping @Sendable (Job, Result<String?, any Error>) async -> Void) {
        let (stream, continuation) = AsyncStream<Job>.makeStream()
        self.continuation = continuation
        Task.detached(priority: .utility) {
            for await job in stream {
                do {
                    let image = try ForegroundMasker.decode(job.frameURL)
                    if job.checkLens, let dirt = await LensSmudge.confidence(in: image) { await onLens(job, dirt) }
                    guard let mask = try await ForegroundMasker.partMask(for: image, hint: job.hint, findSheet: job.findSheet) else {
                        await onDone(job, .success(nil))
                        continue
                    }
                    let url = try job.folder.resolve(job.maskPath)
                    try AuxiliaryImageIO.writeMaskTIFF(values: mask.values, width: mask.width, height: mask.height, to: url)
                    await onDone(job, .success(try FileHasher.sha256Hex(of: url)))
                } catch {
                    await onDone(job, .failure(error))
                }
            }
        }
    }

    func enqueue(_ job: Job) { continuation.yield(job) }
}

/// Lleva los fotogramas de la vista previa al enlace en vivo, fuera del hilo principal.
final class PreviewRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var link: LiveLink?
    private var encoding = false

    func setLink(_ link: LiveLink?) { lock.withLock { self.link = link } }

    func submit(_ image: CGImage) {
        let link: LiveLink? = lock.withLock {
            guard let link = self.link, !encoding else { return nil }
            encoding = true
            return link
        }
        guard let link else { return }
        defer { lock.withLock { encoding = false } }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.5] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return }
        let jpeg = data as Data, width = image.width, height = image.height
        Task { await link.sendPreview(jpeg: jpeg, width: width, height: height) }
    }
}

/// Estado de la app de captura.
@MainActor
@Observable
final class CaptureModel {
    // MARK: Cámara
    let camera: any CameraSource
    let motion = MotionSampler()
    private let scorer = try? SharpnessScorer(analysisLongSide: 1024)
    var cameraConfig: CameraConfiguration?
    var cameraError: String?
    let hasLiDAR: Bool
    var useLiDAR: Bool
    /// Sin LiDAR: profundidad de la cámara doble en el modo manual (para comprobar la escala).
    let hasStereo: Bool
    var useStereo: Bool = UserDefaults.standard.bool(forKey: "useStereoDepth") {
        didSet { UserDefaults.standard.set(useStereo, forKey: "useStereoDepth") }
    }
    /// Cámara frontal de Face ID con su profundidad infrarroja (métrica) en el modo manual.
    let hasTrueDepth: Bool
    var useTrueDepth: Bool = UserDefaults.standard.bool(forKey: "useTrueDepth") {
        didSet { UserDefaults.standard.set(useTrueDepth, forKey: "useTrueDepth") }
    }

    /// Fuente de la profundidad de las fotos manuales de ahora.
    var activeDepthSource: DepthSource {
        if frontPassActive { return .truedepth }
        // La elección de la frontal es del modo manual: las fotos de la cúpula son de la cámara trasera.
        // Las fotos que pide el Mac se hacen con la cámara de siempre, sin profundidad: solo tienen que verse bien.
        if requestCapture != nil { return .none }
        if captureStyle == .manual, useTrueDepth && hasTrueDepth { return .truedepth }
        if useLiDAR && hasLiDAR { return .lidar }
        if useStereo && hasStereo { return .stereo }
        return .none
    }
    var captureMode: CaptureMode = .heif48
    var generateMasks = true
    var isLocked = false
    var isCapturing = false
    /// Vista previa cuando no hay capa de AVFoundation (cámara simulada).
    var simulatedPreview: CGImage?

    // MARK: Sesión en curso
    var folder: SessionFolder?
    private(set) var manifest: SessionManifest?
    var ring: CaptureRing = .low {
        didSet { camera.setRing(ring) }
    }
    var message: String?
    var messageIsWarning = false
    /// Cada cuántas tomas se hace una con profundidad en modo alternado.
    var alternatingEvery = 3
    var live: MotionSnapshot?
    /// Dispara solo cuando el teléfono está quieto en una dirección sin foto.
    var autoShutterEnabled = false {
        didSet { if autoShutterEnabled, !oldValue { autoShutterArmedAt = ProcessInfo.processInfo.systemUptime } }
    }
    /// Cuándo se activó AUTO. En el disparo libre la primera foto espera unos segundos: al activarlo la cámara
    /// frontal te mira a ti, y hay que darle tiempo a girar la pantalla hacia la pieza.
    private var autoShutterArmedAt: TimeInterval = 0
    static let freeStartDelay: TimeInterval = 3
    /// Progreso (0…1) de la espera del disparo automático.
    var autoShutterProgress = 0.0
    private var autoShutter = AutoShutter()
    private var ringFollower = RingFollower()
    private let selectionHaptic = UISelectionFeedbackGenerator()
    private let warningHaptic = UINotificationFeedbackGenerator()
    private let shotHaptic = UIImpactFeedbackGenerator(style: .rigid)
    /// Toque suave al entrar en una vista sin foto (disparo libre): es el momento de pararse.
    private let newViewHaptic = UIImpactFeedbackGenerator(style: .soft)
    private var lastFreeCovered = true
    /// La cámara configurada es la frontal (TrueDepth).
    private(set) var cameraIsFront = false
    /// Ajustes de la última vez que se bloqueó la óptica (para la sesión que se cree después).
    private var lockedParameters: LockedCameraParameters?
    /// Direcciones de las fotos de la sesión (rumbo relativo + inclinación) por grupo de anillos, para el disparo libre:
    /// la pasada volteada ve otra cara de la pieza y el detalle mira de cerca, así que cada uno solo se compara con los suyos.
    private var viewDirections: [Int: [SIMD3<Double>]] = [:]
    /// Las de la frontal aparte: sus vistas no se comparan con las de la cúpula.
    private static func viewGroup(_ ring: CaptureRing, front: Bool) -> Int { (front ? 10 : 0) + (ring == .flipped ? 1 : ring == .detail ? 2 : 0) }
    private var currentViews: [SIMD3<Double>] { viewDirections[Self.viewGroup(ring, front: cameraIsFront), default: []] }

    /// Disparo libre: con TrueDepth, la pantalla mira a la pieza y no se ve. En vez de anillos y sectores, AUTO dispara
    /// cada vez que el teléfono se para en una vista a más de 20° de todas las fotos hechas (`FreeViews`); el anillo
    /// sigue la inclinación solo para etiquetar las fotos.
    var freeCapture: Bool { frontPassActive || requestCapture == nil && captureStyle == .manual && (cameraIsFront || Self.forceFreeCapture) }
    /// Pasada TrueDepth dentro de un escaneo guiado: la cámara de fotos (frontal) está abierta y ARKit, parado.
    private(set) var frontPassActive = false
    /// Primera foto de la tanda TrueDepth en marcha: al retomar la pasada, el rumbo empieza de cero y las vistas de la tanda
    /// anterior no se pueden comparar con las nuevas. Contándolas, «Completar TrueDepth» no disparaba nunca.
    @ObservationIgnored private var frontFirstIndex = 0
    /// Fotos descartadas al empezar la tanda por no tener la pieza delante.
    @ObservationIgnored private var frontMisses = 0
    /// Fotos que salieron con otra exposición que la bloqueada (en esta pasada).
    private(set) var exposureLostShots = 0
    /// Solo para pruebas en el simulador (no tiene TrueDepth): `-forceFreeCapture YES`.
    static let forceFreeCapture = UserDefaults.standard.bool(forKey: "forceFreeCapture")
    /// El anillo sigue la inclinación del teléfono (bajo, 45°, superior); volteada y detalle se eligen a mano.
    var ringFollowsTilt = UserDefaults.standard.object(forKey: "ringFollowsTilt") as? Bool ?? true {
        didSet { UserDefaults.standard.set(ringFollowsTilt, forKey: "ringFollowsTilt") }
    }
    /// Otra app tiene la cámara (o se paró por calor): no se dispara hasta que vuelva.
    private(set) var cameraInterrupted = false

    // MARK: Hoja de calibración
    /// La hoja impresa del usuario, con A–B y C–D medidos con calibre. Se mide una vez y viaja con cada escaneo.
    var sheetProfile: CalibrationSheetInfo? = CaptureModel.loadSheetProfile() {
        didSet {
            UserDefaults.standard.set(sheetProfile.flatMap { try? JSONEncoder().encode($0) }, forKey: "sheetProfile")
            // Una sesión abierta también se beneficia de las medidas nuevas.
            if let folder, var manifest, let sheetProfile, sheetProfile.isMeasured {
                manifest.calibrationSheet = sheetProfile
                try? folder.writeManifest(manifest)
                store(manifest)
                requestSync()
            }
        }
    }
    var sheetPaper = CalibrationSheet.Paper(rawValue: UserDefaults.standard.string(forKey: "sheetPaper") ?? "") ?? .a4 {
        didSet { UserDefaults.standard.set(sheetPaper.rawValue, forKey: "sheetPaper") }
    }

    private static func loadSheetProfile() -> CalibrationSheetInfo? {
        UserDefaults.standard.data(forKey: "sheetProfile").flatMap { try? JSONDecoder().decode(CalibrationSheetInfo.self, from: $0) }
    }

    /// Hoja medida y válida.
    var sheetReady: Bool { sheetProfile?.printCheck?.isUsable == true }
    private var sharpnessHistory: [Double] = []
    private var blurryInARow = 0
    private var yawReference: Double?
    private var lastIssuedIndex = 0
    private var coverage: [CaptureRing: Set<Int>] = [:]
    private var ringCounts: [CaptureRing: Int] = [:]
    private var started = false
    private var maskWorker: MaskWorker?
    private var maskFailuresInARow = 0

    // MARK: Modo de captura
    enum CaptureStyle: String, CaseIterable, Identifiable {
        /// Grabación guiada con ARKit: la app dispara sola en cada punto de la cúpula.
        case guided
        /// Foto a foto con la cámara a 48 MP (o RAW) y anillos elegidos a mano.
        case manual
        var id: String { rawValue }
    }

    var captureStyle: CaptureStyle = CaptureStyle(rawValue: UserDefaults.standard.string(forKey: "captureStyle") ?? "") ?? .guided {
        didSet {
            UserDefaults.standard.set(captureStyle.rawValue, forKey: "captureStyle")
            if captureStyle != oldValue { Task { await applyStyle() } }
        }
    }
    let guided = GuidedController()
    /// Lo que se está usando ahora: las fotos que pide el Mac van con la cámara, sea cual sea el modo elegido.
    var activeStyle: CaptureStyle { requestCapture == nil ? captureStyle : .manual }

    // MARK: Fotos que pide el Mac (ver RequestedPhotos)
    /// Petición por atender.
    var photoOffer: PhotoOffer?
    var requestCapture: RequestCapture?
    @ObservationIgnored var declinedRequest: UUID?
    /// Las hechas o rechazadas: el Mac puede volver a mandarlas antes de enterarse.
    @ObservationIgnored var answeredRequests: [UUID] = (UserDefaults.standard.stringArray(forKey: "answeredRequests") ?? []).compactMap(UUID.init) {
        didSet { UserDefaults.standard.set(answeredRequests.map(\.uuidString), forKey: "answeredRequests") }
    }
    /// Se pulsó «Terminar»: la sesión sigue abierta hasta que termine de subir y se empiece otra.
    private(set) var scanFinished = false
    /// Último escaneo terminado y lo que el Mac dice de él (procesando, STL listo), aunque ya se escanee otra pieza.
    var lastFinished: (id: UUID, name: String)?
    private(set) var processingNote: String?
    private(set) var processingDone = false

    static let sectorsPerRing = 24
    static let ringTargets: [CaptureRing: Int] = [.low: 40, .mid: 48, .high: 32, .flipped: 40]
    static let sessionTarget = 150...200
    /// Espacio libre mínimo para seguir disparando (una foto de 48 MP con profundidad y máscara ronda los 15 MB).
    static let minimumFreeBytes: Int64 = 200 * 1024 * 1024

    // MARK: Mac (enlace en vivo y envío)
    enum LinkStatus: Equatable {
        case off
        case searching
        case connecting(String)
        case connected(String)
        case failed(String)
    }

    var browserResults: [NWBrowser.Result] = []
    var pairingCode = UserDefaults.standard.string(forKey: "pairingCode") ?? "" {
        didSet {
            UserDefaults.standard.set(pairingCode, forKey: "pairingCode")
            guard pairingCode != oldValue, pairingCode.count == 6 else { return }
            // Teclear un código es querer emparejar con él, aunque ya hubiera una clave guardada.
            codeTypedFor = linkedMacName
            // Un código distinto del rechazado puede ser el bueno: se vuelve a intentar solo.
            if rejectedPairing != nil || refusedBy != nil {
                rejectedPairing = nil
                refusedBy = nil
                autoConnect()
            }
        }
    }
    /// Mac y código que ese Mac rechazó. Con ellos no se reconecta solo: cada intento fallido cuenta para la pausa
    /// del Mac, así que reintentar en bucle lo dejaría bloqueado. Tocar el Mac en la lista sí lo intenta. Es por Mac:
    /// que otro Mac rechace el código no impide volver a conectar con el elegido (antes sí, y para siempre).
    private var rejectedPairing: (mac: String, code: String)?
    /// El Mac elegido rechazó el código que hay escrito ahora mismo.
    var pairingCodeRejected: Bool { isRejected(mac: linkedMacName) }

    private func isRejected(mac: String?) -> Bool {
        guard let rejectedPairing, let mac else { return false }
        return rejectedPairing.mac == mac && rejectedPairing.code == pairingCode
    }
    // Clave propia que da cada Mac al emparejar, en el Llavero (ver `LinkKey`): el código solo hace falta la primera vez.
    private static let keyService = "dev.scanit.capture.enlace"
    /// El usuario ha tecleado un código para este Mac: vale más que la clave guardada.
    private var codeTypedFor: String?
    /// Este Mac no reconoce la clave (se generó un código nuevo en él): hay que volver a teclear el código. No se prueba el código
    /// guardado por su cuenta: si fuera otro equipo con el mismo nombre, se lo estaríamos dando a adivinar.
    private(set) var refusedBy: String?
    var needsNewCode: Bool { refusedBy != nil && refusedBy == linkedMacName }

    private static func savedKey(_ mac: String) -> LinkKey? {
        LinkKeychain.load(service: keyService, account: mac).flatMap { try? JSONDecoder().decode(LinkKey.self, from: $0) }
    }

    /// Con qué conectar a este Mac: su clave o, si aún no hay, el código.
    func linkKey(for mac: String) -> LinkKey? {
        if codeTypedFor != mac, let saved = Self.savedKey(mac) { return refusedBy == mac ? nil : saved }
        return pairingCode.count == 6 ? .code(pairingCode) : nil
    }

    func isPaired(with mac: String?) -> Bool { mac.map { codeTypedFor != $0 && refusedBy != $0 && Self.savedKey($0) != nil } ?? false }

    /// Nombre Bonjour del Mac elegido; con él la app se reconecta sola.
    var linkedMacName = UserDefaults.standard.string(forKey: "linkedMac") {
        didSet { UserDefaults.standard.set(linkedMacName, forKey: "linkedMac") }
    }
    var liveLinkEnabled = UserDefaults.standard.object(forKey: "liveLink") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(liveLinkEnabled, forKey: "liveLink")
            if liveLinkEnabled { autoConnect() } else { disconnectLink() }
        }
    }
    var linkStatus: LinkStatus = .off
    var macFeedback: LiveFeedback?
    /// La pieza según la vista previa del Mac, con sus colores, y el mapa de lo que falta por fotografiar.
    var macImage: UIImage?
    var macCoverageImage: UIImage?
    var pendingUploads = 0 { didSet { if (pendingUploads == 0) != (oldValue == 0) { updateIdleTimer() } } }
    var sendProgress: TransferProgress?
    var sendStatus: String?
    var isSending = false
    private var sendingFolder: SessionFolder?
    private var browser: NWBrowser?
    private var browsingForSheet = false
    private var link: LiveLink?
    private var linkTask: Task<Void, Never>?
    /// Sesiones por subir al Mac: la abierta y las terminadas que aún no están enteras allí. Se recuerda entre
    /// arranques: un escaneo terminado llega al Mac aunque la app se cierre antes de acabar de subirlo.
    private var syncQueue = SyncQueue.restore(names: UserDefaults.standard.stringArray(forKey: "syncQueue") ?? [],
                                              in: CaptureModel.sessionsRoot) {
        didSet {
            if syncQueue.persistedNames != oldValue.persistedNames {
                UserDefaults.standard.set(syncQueue.persistedNames, forKey: "syncQueue")
            }
        }
    }
    private var syncWorker: Task<Void, Never>?
    private var syncWorkerID = UUID()
    private var sendTask: Task<Void, Never>?
    private let previewRelay = PreviewRelay()
    private var lastStateSent = LiveCaptureState()
    private var lastStateTime = Date.distantPast

    static var sessionsRoot: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appending(path: "Sessions", directoryHint: .isDirectory)
    }

    init() {
        #if targetEnvironment(simulator)
        let camera: any CameraSource = SimulatedCamera()
        #else
        let camera: any CameraSource = CameraController()
        #endif
        self.camera = camera
        hasLiDAR = camera.hasLiDAR
        useLiDAR = camera.hasLiDAR
        hasStereo = camera.hasStereo
        hasTrueDepth = camera.hasTrueDepth
        guided.model = self
    }

    // MARK: - Arranque

    func start() async {
        guard !started else { return }
        started = true
        #if !targetEnvironment(simulator)
        guard await CameraController.requestAccess() else {
            cameraError = CameraError.notAuthorized.localizedDescription
            return
        }
        #endif
        camera.setStatusHandler { [weak self] status in
            Task { @MainActor in self?.cameraStatusChanged(status) }
        }
        if captureStyle == .guided { guided.activate() } else { await reconfigureCamera() }
        // El giroscopio solo hace falta en el modo manual: en el guiado la pose la da ARKit.
        if captureStyle == .manual { motion.start() }
        autoConnect()
        watchNetwork()
        UIDevice.current.isBatteryMonitoringEnabled = true
        Task { [weak self] in
            while !Task.isCancelled {
                // El giro y la inclinación solo mandan en el modo manual y en la pasada TrueDepth; en la cúpula lo lleva ARKit.
                let fast = self?.activeStyle == .manual || self?.freeCapture == true || self?.autoShutterEnabled == true
                try? await Task.sleep(for: .milliseconds(fast ? 60 : 300))
                guard let self else { return }
                self.tick()
                self.noteUsage()
            }
        }
    }

    /// Cambia entre la cámara de fotos (manual) y ARKit (guiada): no pueden usar la cámara a la vez.
    func applyStyle() async {
        guard started else { return }
        switch activeStyle {
        case .guided:
            camera.setPreviewHandler(nil)
            camera.stop()
            motion.stop()
            isLocked = false
            guided.activate()
        case .manual:
            guided.deactivate()
            motion.start()
            await reconfigureCamera()
        }
    }

    private func cameraStatusChanged(_ status: CameraStatus) {
        switch status {
        case .interrupted(let text):
            cameraInterrupted = true
            say(text, warning: true)
        case .resumed:
            cameraInterrupted = false
            say("Cámara lista de nuevo")
        case .overheating:
            say("El iPhone se está calentando: si la cámara se para, déjalo enfriar un momento", warning: true)
        }
    }

    func reconfigureCamera() async {
        do {
            let plain = requestCapture != nil
            let config = try await camera.configure(useLiDAR: useLiDAR && hasLiDAR && !plain, useStereo: useStereo && hasStereo && !plain,
                                                    useTrueDepth: useTrueDepth && hasTrueDepth && !plain)
            cameraConfig = config
            cameraIsFront = useTrueDepth && hasTrueDepth && !plain
            autoShutter.configuration = freeCapture ? .free() : AutoShutter.Configuration()
            // Al cambiar de cámara con AUTO ya activo, la primera foto libre también espera.
            autoShutterArmedAt = ProcessInfo.processInfo.systemUptime
            updatePreviewHandler()
            camera.setRing(ring)
            camera.start()
            isLocked = false
            if captureMode == .bayerRaw12, !config.bayerRAWAvailable { captureMode = .heif48 }
        } catch {
            cameraConfig = nil
            cameraIsFront = false
            cameraError = error.localizedDescription
        }
    }

    var depthStrategy: DepthStrategy? {
        guard activeDepthSource != .none, let support = cameraConfig?.depthSupport else { return nil }
        // TrueDepth: todas las fotos con profundidad (si la cámara no la da a ese tamaño, cambia de formato en cada foto).
        if activeDepthSource == .truedepth, support != .none { return .perPhoto }
        switch support {
        case .none: return nil
        // El Bayer RAW no lleva profundidad: con RAW siempre se alterna con tomas HEIF con LiDAR.
        case .perPhoto: return captureMode == .bayerRaw12 ? .alternating : .perPhoto
        case .alternating: return .alternating
        }
    }

    /// Movimiento actual: el de CoreMotion o, en el simulador, el de la cámara simulada.
    private func currentMotion() -> MotionSnapshot? { camera.simulatedMotion() ?? motion.snapshot(frontCamera: cameraIsFront) }

    /// Bucle de ~16 Hz: guía en pantalla, disparo automático y estado hacia el Mac.
    /// Cada 10 s de escaneo, lo que gasta la app. Se guarda con la siguiente foto y al terminar.
    private func noteUsage() {
        guard let manifest, !scanFinished else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if usageSession != manifest.sessionID {
            usageSession = manifest.sessionID
            usage = manifest.usage ?? CaptureUsage()
            usageMeter = UsageMeter()
            usageStart = now - (usage.samples.last?.time ?? 0)
            usageNext = now + 10
        }
        guard now >= usageNext else { return }
        usageNext = now + 10
        let read = usageMeter.read()
        let level = Double(UIDevice.current.batteryLevel)
        let battery: Double? = level < 0 ? nil : (level * 100).rounded() / 100
        let time = ((now - usageStart) * 10).rounded() / 10
        let cpu = (read.cpu * 100).rounded() / 100
        usage.add(CaptureUsage.Sample(time: time, megabytes: read.megabytes, cpu: cpu, thermal: ProcessInfo.processInfo.thermalState.rawValue,
                                      battery: battery, shots: manifest.shots.count))
    }
    @ObservationIgnored private var usage = CaptureUsage()
    @ObservationIgnored private var usageMeter = UsageMeter()
    @ObservationIgnored private var usageSession: UUID?
    @ObservationIgnored private var usageStart = 0.0
    @ObservationIgnored private var usageNext = 0.0
    private func usage(of id: UUID) -> CaptureUsage? { usageSession == id && !usage.samples.isEmpty ? usage : nil }

    private func tick() {
        let snapshot = currentMotion()
        // Solo se publica si cambia algo visible: cada asignación redibuja el HUD.
        if let s = snapshot {
            if let old = live {
                let turn = DeviceHeading.relative(s.headingDegrees, to: old.headingDegrees)
                if min(turn, 360 - turn) >= 1 || abs(s.elevationDegrees - old.elevationDegrees) >= 1 { live = s }
            } else {
                live = s
            }
        } else if live != nil {
            live = nil
        }
        // Anillo según la inclinación (modo manual): lo marcado coincide con lo que se fotografía.
        if activeStyle == .manual && ringFollowsTilt || freeCapture, let s = snapshot,
           let next = ringFollower.update(elevation: s.elevationDegrees, time: ProcessInfo.processInfo.systemUptime, current: ring) {
            ring = next
            selectionHaptic.selectionChanged()
        }
        if autoShutterEnabled, let s = snapshot {
            let now = ProcessInfo.processInfo.systemUptime
            let sector: Int?, covered: Bool
            if frontPassActive, s.elevationDegrees > FrontPassGuide.highestLook {
                // Mirando hacia arriba no está la pieza: es la cara al girar el teléfono para ver la pantalla.
                sector = nil
                covered = false
            } else if freeCapture {
                // El «sector» es el número de fotos: cambia con cada foto guardada, así que no se repite la misma vista
                // mientras la última aún se guarda. La primera no hace falta hacerla a mano (ni crear antes la sesión).
                let first = frontPassActive ? currentViews.isEmpty : shotCount == 0
                sector = first && now - autoShutterArmedAt < Self.freeStartDelay ? nil : shotCount
                // Sin rumbo de referencia solo se dispara la primera (una sesión retomada espera a una foto a mano).
                covered = yawReference == nil ? !first
                    : !FreeViews.isNew(FreeViews.direction(yawDegrees: relativeYaw(s.headingDegrees), elevationDegrees: s.elevationDegrees),
                                       among: currentViews,
                                       minimumSeparationDegrees: frontPassActive ? FrontPassGuide.separationDegrees : FreeViews.minimumSeparationDegrees)
            } else {
                sector = self.sector(for: s)
                covered = sector.map { coverage[ring, default: []].contains($0) } ?? true
            }
            if freeCapture, sector != nil {
                if lastFreeCovered, !covered, !isCapturing { newViewHaptic.impactOccurred(intensity: 0.6) }
                lastFreeCovered = covered
            }
            let fire = autoShutter.update(.init(
                time: now, rotationRate: s.rotationRate, acceleration: s.acceleration, sector: sector,
                sectorCovered: covered,
                busy: isCapturing || cameraConfig == nil || (folder == nil && !freeCapture) || cameraInterrupted))
            let progress = (autoShutter.steadiness(at: now) * 10).rounded() / 10
            if progress != autoShutterProgress { autoShutterProgress = progress }
            if fire { Task { await capture() } }
        } else if autoShutterProgress != 0 {
            autoShutterProgress = 0
        }
        pushState()
    }

    // MARK: - Sesión

    private func store(_ manifest: SessionManifest?) {
        self.manifest = manifest
        var sectors: [CaptureRing: Set<Int>] = [:], counts: [CaptureRing: Int] = [:]
        viewDirections = [:]
        for shot in manifest?.shots ?? [] {
            guard let yaw = shot.yawDegrees, let pitch = shot.pitchDegrees else { continue }
            if frontPassActive, shot.isFrontCamera, shot.index < frontFirstIndex { continue }
            viewDirections[Self.viewGroup(shot.ring, front: shot.isFrontCamera), default: []].append(FreeViews.direction(yawDegrees: yaw, elevationDegrees: pitch))
        }
        for shot in manifest?.shots ?? [] {
            counts[shot.ring, default: 0] += 1
            if let yaw = shot.yawDegrees { sectors[shot.ring, default: []].insert(DeviceHeading.sector(of: yaw, count: Self.sectorsPerRing)) }
        }
        coverage = sectors
        ringCounts = counts
        updateIdleTimer()
    }

    /// La pantalla no se apaga mientras se captura o se sube; con el escaneo terminado y ya en el Mac, sí.
    private func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = isSending || manifest != nil && !(scanFinished && pendingUploads == 0)
    }

    func newSession(guided: Bool = false) throws {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm"
        let name = requestCapture.map { "Fotos para «\($0.request.sessionName)»" } ?? "Pieza \(formatter.string(from: Date()))"
        let depth = guided ? nil : depthStrategy
        var manifest = SessionManifest(
            name: name, captureMode: captureMode,
            depthSource: depth == nil ? .none : activeDepthSource, depthStrategy: depth,
            source: "CaptureApp \(UIDevice.current.model)\(guided ? " · guiada" : "")"
        )
        if guided { manifest.guided = GuidedCaptureInfo() }
        if let request = requestCapture?.request { (manifest.complements, manifest.photoRequest) = (request.sessionID, request.id) }
        // Óptica bloqueada antes de la primera foto (aún sin sesión): sus ajustes también van al escaneo. Sin esto el
        // Mac no sabía la focal ni el foco de esas fotos (escaneo TrueDepth de las 18.36).
        if !guided, isLocked, let lockedParameters { manifest.camera = lockedParameters }
        // Con la hoja medida, el Mac usa estas medidas para la escala (±0,2 %) sin tener que teclearlas allí.
        if let sheetProfile, sheetReady { manifest.calibrationSheet = sheetProfile }
        let root = Self.sessionsRoot.appending(path: manifest.sessionID.uuidString, directoryHint: .isDirectory)
        folder = try SessionFolder.create(at: root, manifest: manifest)
        store(manifest)
        sharpnessHistory = []
        blurryInARow = 0
        yawReference = nil
        lastIssuedIndex = 0
        macFeedback = nil
        macImage = nil
        macCoverageImage = nil
        ring = .low
        scanFinished = false
        say("Sesión nueva: \(name)")
    }

    func closeSession() {
        let closing = folder
        folder = nil
        if let closing, syncQueue.contains(closing) {
            // Ya no es la abierta: se comprueba una vez más con el Mac y sale de la cola cuando la tenga entera.
            syncQueue.request(closing)
            runSyncQueue()
        }
        scanFinished = false
        store(nil)
        camera.unlockOptics()
        isLocked = false
        autoShutterEnabled = false
        pendingUploads = 0
        pushState(force: true)
    }

    func lockOptics() async {
        do {
            var params = try await camera.lockOptics()
            params.photoDimensions = captureMode == .heif48 ? (cameraConfig?.highResDimensions ?? params.photoDimensions) : params.photoDimensions
            isLocked = true
            lockedParameters = params
            // Disparo automático: con exposición larga hay que estar más quieto para que la foto no salga movida.
            let focalPixels = params.focalLength35mmEquivalent.map {
                Double($0) / 36 * Double(max(params.photoDimensions.width, params.photoDimensions.height))
            } ?? 0
            if freeCapture {
                autoShutter.configuration = .free(exposureSeconds: params.exposureDurationSeconds, focalPixels: focalPixels)
            } else {
                autoShutter.configuration = AutoShutter.Configuration()
                autoShutter.configuration.limitMotionBlur(exposureSeconds: params.exposureDurationSeconds, focalPixels: focalPixels)
            }
            // Los ajustes del escaneo son los de la cámara trasera: los de la pasada frontal no los pisan.
            if let folder, var manifest, !frontPassActive {
                manifest.camera = params
                try folder.writeManifest(manifest)
                store(manifest)
            }
            if !frontPassActive { say("Óptica bloqueada: foco \(String(format: "%.2f", params.lensPosition)) · 1/\(Int(1 / max(params.exposureDurationSeconds, 0.0001))) s · ISO \(Int(params.iso))") }
        } catch {
            say(error.localizedDescription, warning: true)
        }
    }

    func unlockOptics() {
        camera.unlockOptics()
        isLocked = false
    }

    // MARK: - Disparo

    var shotCount: Int { manifest?.shots.count ?? 0 }

    var nextShotNeedsDepth: Bool {
        switch depthStrategy {
        case .perPhoto?: true
        case .alternating?: shotCount % max(1, alternatingEvery) == max(1, alternatingEvery) - 1
        case nil: false
        }
    }

    static func freeBytes() -> Int64? {
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
    }

    /// Disparo con un botón físico (subir o bajar volumen, o el Control de Cámara): pulsarlo mueve el teléfono, así que
    /// se espera a que se quede quieto (lo mismo que pide AUTO), como mucho 0,8 s, antes de hacer la foto.
    func captureFromHardwareButton() async {
        guard !isCapturing, cameraConfig != nil, !scanFinished else { return }
        let limits = autoShutter.configuration
        let deadline = ProcessInfo.processInfo.systemUptime + 0.8
        try? await Task.sleep(for: .milliseconds(120)) // el propio clic
        while ProcessInfo.processInfo.systemUptime < deadline {
            if let m = currentMotion(), m.rotationRate <= limits.maxRotationRate, m.acceleration <= limits.maxAcceleration { break }
            try? await Task.sleep(for: .milliseconds(40))
        }
        await capture()
    }

    func capture() async {
        guard !isCapturing, cameraConfig != nil else { return }
        guard !cameraInterrupted else { say("La cámara está en pausa: vuelve a scanIT o cierra la otra app", warning: true); return }
        isCapturing = true
        let shotsBefore = shotCount
        defer {
            isCapturing = false
            // Disparo libre: si la foto no llegó a guardarse, la misma vista puede volver a intentarse.
            if freeCapture, shotCount == shotsBefore { autoShutter.allowRetry() }
        }
        do {
            if let free = Self.freeBytes(), free < Self.minimumFreeBytes {
                autoShutterEnabled = false
                say("Queda poco espacio en el iPhone (\(ByteCountFormatter.string(fromByteCount: free, countStyle: .file))): envía o borra sesiones", warning: true)
                return
            }
            if folder == nil { try newSession() }
            if !isLocked {
                if cameraIsFront { await camera.meterCenter() }
                await lockOptics()
            }
            guard let folder, let sessionID = manifest?.sessionID else { return }
            let wantsDepth = nextShotNeedsDepth
            let motionAtShutter = currentMotion()
            let ringAtShutter = ring
            let frontAtShutter = cameraIsFront, passAtShutter = frontPassActive

            let photo = try await camera.capture(mode: captureMode, depthShot: wantsDepth)
            // Con la pantalla hacia la pieza no se ve el visor: en cuanto la foto está hecha se nota en la mano y ya se
            // puede ir a la siguiente vista (guardarla tarda algo más).
            if freeCapture { shotHaptic.impactOccurred() }
            // La sesión pudo cerrarse mientras la cámara procesaba la foto.
            guard manifest?.sessionID == sessionID else { return }
            // «Terminar TrueDepth» con una foto a medias: suele ser la cara, y ya no hay cámara frontal que la describa.
            guard frontPassActive == passAtShutter else { return }
            if frontPassActive, !seesPart(photo) { return }

            // QA en vivo con MPS (~1024 px en GPU, unos milisegundos): si sale movida se pide repetirla.
            var softWarning: String?
            if isLocked, let expected = lockedParameters?.exposureDurationSeconds, let actual = photo.exposureSeconds,
               !ExposureLock.holds(lockedSeconds: expected, photoSeconds: actual) {
                exposureLostShots += 1
                softWarning = "salió a 1/\(Int((1 / actual).rounded())) s en vez de 1/\(Int((1 / expected).rounded())): se vuelve a bloquear la exposición"
            }
            switch sharpnessVerdict(photo) {
            case .retry(let message):
                autoShutter.allowRetry()
                say(message, warning: true)
                return
            case .soft(let message): softWarning = message
            case .ok: break
            }

            guard let shot = try await storeShot(photo, ring: ringAtShutter, front: frontAtShutter, sessionID: sessionID, folder: folder, configure: { shot in
                if let m = motionAtShutter {
                    if self.yawReference == nil { self.yawReference = m.headingDegrees }
                    shot.gravity = m.gravity
                    shot.yawDegrees = self.relativeYaw(m.headingDegrees)
                    shot.pitchDegrees = m.elevationDegrees
                }
            }, update: { m in
                guard self.frontPassActive else { return }
                if m.depthSource == .none { m.depthSource = .truedepth }
                if m.depthStrategy == nil { m.depthStrategy = .perPhoto }
            }) else { return }
            if requestCapture != nil { requestedPhotoStored() }
            if frontPassActive { guided.frontShotStored(elevationDegrees: shot.pitchDegrees ?? 0, distance: photo.depth?.partDistance()) }

            if wantsDepth, shot.depthFile == nil {
                say("#\(shot.index) guardada, pero sin profundidad \(activeDepthSource.displayName)", warning: true)
            } else if let softWarning {
                say("#\(shot.index) guardada: \(softWarning)", warning: true)
            } else {
                say("#\(shot.index) \(ringAtShutter.displayName)\(shot.depthFile != nil ? " + " + activeDepthSource.displayName : "")")
            }
            if UIAccessibility.isVoiceOverRunning {
                AccessibilityNotification.Announcement("Foto \(shot.index), anillo \(ringAtShutter.displayName)").post()
            }
        } catch {
            say(error.localizedDescription, warning: true)
        }
    }

    /// ¿Hay algo a la distancia de la pieza delante de la cámara frontal? La primera foto fija el foco y la exposición de toda la
    /// tanda: si se hacía antes de apuntar, salían todas enfocadas a la habitación.
    private func seesPart(_ photo: CapturedPhoto) -> Bool {
        let distance = photo.depth?.partDistance()
        if let distance, distance <= FrontPassGuide.farthest { frontMisses = 0; return true }
        let first = currentViews.isEmpty
        // Sin medida (pieza negra que no devuelve el infrarrojo) no se insiste: a la tercera se da por buena.
        if distance == nil, !first || frontMisses >= 2 { return true }
        frontMisses += 1
        if first { unlockOptics() }
        autoShutter.allowRetry()
        say(distance == nil ? "No veo la pieza: ponla delante de la pantalla, a un palmo" : "Acércate: la pieza está lejos", warning: true)
        return false
    }

    enum SharpnessVerdict: Equatable {
        case ok
        /// Movida: repetirla (la primera vez).
        case retry(String)
        /// Dos seguidas poco nítidas: quizá esa vista tiene poca textura de verdad. Se guarda y el Mac decide.
        case soft(String)
    }

    func sharpnessVerdict(_ photo: CapturedPhoto) -> SharpnessVerdict {
        guard let variance = sharpness(of: photo) else { return .ok }
        let sorted = sharpnessHistory.sorted()
        if sorted.count >= 5, variance < 0.5 * sorted[sorted.count / 2] {
            let percent = variance / sorted[sorted.count / 2] * 100
            if blurryInARow == 0 {
                blurryInARow = 1
                return .retry(String(format: "Foto movida o desenfocada (%.0f %% de lo normal): repítela", percent))
            }
            blurryInARow = 0
            return .soft(String(format: "parece poco nítida (%.0f %%); el Mac la revisará", percent))
        }
        sharpnessHistory.append(variance)
        if sharpnessHistory.count > 40 { sharpnessHistory.removeFirst() }
        blurryInARow = 0
        return .ok
    }

    /// Guarda una foto en la sesión abierta (escritura y SHA-256 fuera del hilo principal), la añade al manifest,
    /// encarga su máscara y la sube al Mac. `nil` si la sesión se cerró mientras tanto.
    /// - Parameter front: la hizo la cámara frontal (lo de ahora puede haber cambiado mientras se guardaba).
    private func storeShot(_ photo: CapturedPhoto, ring: CaptureRing, front: Bool, sessionID: UUID, folder: SessionFolder,
                           configure: (inout ShotRecord) -> Void,
                           update: ((inout SessionManifest) -> Void)? = nil) async throws -> ShotRecord? {
        // Índice que no se reutiliza aunque se deshaga una toma: ninguna máscara tardía puede acabar en otra foto.
        let index = max(lastIssuedIndex + 1, manifest?.nextShotIndex ?? 1)
        lastIssuedIndex = index
        let framePath = "frames/\(SessionFolder.padded(index)).\(photo.fileExtension)"
        let frameURL = try folder.resolve(framePath)
        let depthPath = photo.depth == nil ? nil : SessionFolder.depthFileName(index: index)
        let depthURL = try depthPath.map { try folder.resolve($0) }

        let stored = try await Task.detached(priority: .userInitiated) { () throws -> (sha: String, depthSHA: String?) in
            try photo.fileData.write(to: frameURL, options: .atomic)
            var depthSHA: String?
            if let depth = photo.depth, let depthURL {
                try depth.write(to: depthURL)
                depthSHA = try FileHasher.sha256Hex(of: depthURL)
            }
            return (FileHasher.sha256Hex(of: photo.fileData), depthSHA)
        }.value

        // Se relee el manifest actual: una máscara puede haberse añadido mientras tanto.
        guard var manifest, manifest.sessionID == sessionID else {
            for url in [frameURL, depthURL].compactMap({ $0 }) { try? FileManager.default.removeItem(at: url) }
            return nil
        }
        var shot = ShotRecord(index: index, frameFile: framePath, sha256: stored.sha, byteCount: Int64(photo.fileData.count),
                              imageSize: photo.uprightSize, ring: ring)
        shot.intrinsics = photo.depth?.intrinsics ?? photo.intrinsics
        if let depthPath {
            shot.depthFile = depthPath
            shot.depthSHA256 = stored.depthSHA
            shot.depthAccuracy = photo.depth?.accuracy
            shot.depthSource = front ? .truedepth : activeDepthSource == .none ? nil : activeDepthSource
        }
        // También sin mapa: dice que la foto es de la frontal (gravedad y vistas).
        if front { shot.depthSource = .truedepth }
        configure(&shot)
        manifest.shots.append(shot)
        manifest.usage = usage(of: manifest.sessionID) ?? manifest.usage
        update?(&manifest)
        try folder.writeManifest(manifest)
        store(manifest)

        if generateMasks { scheduleMask(sessionID: sessionID, folder: folder, shot: shot, frameURL: frameURL) }
        pushState(force: true)
        requestSync()
        return shot
    }

    // MARK: - Captura guiada

    func setCameraParameters(_ params: LockedCameraParameters) {
        guard let folder, var manifest else { return }
        manifest.camera = params
        try? folder.writeManifest(manifest)
        store(manifest)
        isLocked = true
    }

    func beginGuidedPass(_ pass: GuidedCaptureInfo.Pass) {
        guard let folder, var manifest else { return }
        var info = manifest.guided ?? GuidedCaptureInfo()
        info.passes.removeAll { $0.id == pass.id }
        info.passes.append(pass)
        manifest.guided = info
        try? folder.writeManifest(manifest)
        store(manifest)
        pushState(force: true)
        requestSync()
    }

    /// Tamaño de la pieza ajustado a mano (cúpula): el Mac lo usa para aislar la pieza.
    func updateGuidedSize(pass: Int, radius: Double, height: Double) {
        guard let folder, var manifest, let i = manifest.guided?.passes.firstIndex(where: { $0.id == pass }) else { return }
        manifest.guided?.passes[i].radius = radius
        manifest.guided?.passes[i].height = height
        try? folder.writeManifest(manifest)
        store(manifest)
        requestSync()
    }

    /// Puntos que se saltaron en la pasada (no se llegaba), para el Mac y el diagnóstico.
    // MARK: Pasada TrueDepth

    /// Abre la cámara frontal en el escaneo abierto (ARKit ya está parado) y empieza a disparar sola.
    func enterFrontPass() async throws {
        guard folder != nil, hasTrueDepth else { throw CameraError.configuration("este iPhone no tiene cámara TrueDepth") }
        frontPassActive = true
        do {
            cameraConfig = try await camera.configure(useLiDAR: false, useStereo: false, useTrueDepth: true)
        } catch {
            exitFrontPass()
            throw error
        }
        // «Saltar» mientras se abría la cámara: no se deja encendida.
        guard frontPassActive else {
            cameraConfig = nil
            camera.stop()
            throw CancellationError()
        }
        cameraIsFront = true
        isLocked = false
        exposureLostShots = 0
        // Otra cámara y otra altura: ni la nitidez ni el rumbo de la cúpula sirven de referencia.
        sharpnessHistory = []
        blurryInARow = 0
        yawReference = nil
        frontFirstIndex = max(lastIssuedIndex + 1, manifest?.nextShotIndex ?? 1)
        frontMisses = 0
        store(manifest)
        lastFreeCovered = true
        ring = .low
        camera.setRing(.low)
        autoShutter = AutoShutter(configuration: .free())
        motion.start()
        updatePreviewHandler()
        camera.start()
    }

    /// Empieza a disparar sola: la primera foto espera a que gires el teléfono.
    func armFrontPass() {
        autoShutterEnabled = false
        autoShutterEnabled = true
    }

    func exitFrontPass() {
        guard frontPassActive else { return }
        autoShutterEnabled = false
        frontPassActive = false
        camera.setPreviewHandler(nil)
        camera.unlockOptics()
        camera.stop()
        motion.stop()
        cameraIsFront = false
        cameraConfig = nil
        isLocked = false
        simulatedPreview = nil
        sharpnessHistory = []
    }

    /// Repetir puntos de la cúpula: sus fotos (movidas) dejan de contar.
    func discardGuidedShots(pass: Int, targets: Set<Int>) {
        guard let folder, var manifest else { return }
        for i in manifest.shots.indices where manifest.shots[i].arkit?.pass == pass && manifest.shots[i].domeTarget.map(targets.contains) == true {
            manifest.shots[i].excluded = true
            manifest.shots[i].exclusionReason = ShotRecord.repeatedReason
        }
        if let i = manifest.guided?.passes.firstIndex(where: { $0.id == pass }) {
            manifest.guided?.passes[i].capturedTargets.removeAll(where: targets.contains)
        }
        try? folder.writeManifest(manifest)
        store(manifest)
    }

    func updateGuidedSkipped(pass: Int, skipped: [Int]) {
        guard let folder, var manifest, let i = manifest.guided?.passes.firstIndex(where: { $0.id == pass }) else { return }
        manifest.guided?.passes[i].skippedTargets = skipped.isEmpty ? nil : skipped
        try? folder.writeManifest(manifest)
        store(manifest)
    }

    func updateGuidedCenter(pass: Int, center: SIMD3<Double>) {
        guard let folder, var manifest, let i = manifest.guided?.passes.firstIndex(where: { $0.id == pass }) else { return }
        manifest.guided?.passes[i].center = center.vector3
        try? folder.writeManifest(manifest)
        store(manifest)
    }

    func storeGuidedShot(_ shot: GuidedShot, target: Int, view: ViewDirection, ring: CaptureRing, pass: Int, photoSize: PixelSize?) async throws {
        guard let folder, let sessionID = manifest?.sessionID else { throw CameraError.captureFailed("no hay ningún escaneo abierto") }
        if let free = Self.freeBytes(), free < Self.minimumFreeBytes {
            throw CameraError.captureFailed("queda poco espacio en el iPhone: envía o borra sesiones")
        }
        let stored = try await storeShot(shot.photo, ring: ring, front: false, sessionID: sessionID, folder: folder, configure: { s in
            s.arkit = ARKitShotPose(pass: pass, position: shot.position.vector3, forward: shot.forward.vector3,
                                    transform: shot.transform.array, tracking: shot.tracking)
            s.domeTarget = target
            // Rumbo alrededor de la pieza y picado de la cámara, como en la captura manual.
            s.yawDegrees = view.azimuthDegrees
            s.pitchDegrees = -view.elevationDegrees
        }, update: { m in
            if m.guided == nil { m.guided = GuidedCaptureInfo() }
            if let photoSize { m.guided?.photoSize = photoSize }
            if let i = m.guided?.passes.firstIndex(where: { $0.id == pass }), m.guided?.passes[i].capturedTargets.contains(target) == false {
                m.guided?.passes[i].capturedTargets.append(target)
            }
        })
        guard stored != nil else { throw CameraError.captureFailed("el escaneo se cerró") }
    }

    /// Ejes ópticos de las fotos de una pasada (para afinar dónde está la pieza).
    func guidedRays(pass: Int) -> [(origin: SIMD3<Double>, direction: SIMD3<Double>)] {
        (manifest?.shots ?? []).compactMap { s in
            guard let a = s.arkit, a.pass == pass else { return nil }
            return (SIMD3(a.position.x, a.position.y, a.position.z), SIMD3(a.forward.x, a.forward.y, a.forward.z))
        }
    }

    /// Fotogramas de la captura guiada hacia el Mac (la codificación JPEG va fuera del hilo principal).
    func relayPreview(_ image: CGImage) {
        guard link != nil else { return }
        let relay = previewRelay
        Task.detached(priority: .utility) { relay.submit(image) }
    }

    // MARK: - Terminar o descartar

    /// «Terminar»: marca la captura como completa (el Mac la procesa solo) y la sube.
    func finishScan() {
        guard let folder, var manifest else { return }
        manifest.captureFinishedAt = Date()
        manifest.usage = usage(of: manifest.sessionID) ?? manifest.usage
        try? folder.writeManifest(manifest)
        store(manifest)
        autoShutterEnabled = false
        scanFinished = true
        updateIdleTimer()
        lastFinished = (manifest.sessionID, manifest.name)
        processingNote = nil
        processingDone = false
        if case .connected = linkStatus {
            say("Escaneo terminado: el Mac lo procesará y te avisará con el STL")
        } else if liveLinkEnabled, let mac = linkedMacName {
            say("Escaneo terminado: se subirá a «\(mac)» en cuanto esté a la vista, y lo procesará solo")
        } else {
            say("Escaneo terminado. Envíalo al Mac desde Sesiones cuando lo tengas a mano")
        }
        pushState(force: true)
        requestSync()
    }

    /// Un escaneo que se quedó a medias porque la app se cerró: se marca como terminado (el Mac no procesa los que no lo están)
    /// y se sube.
    func finishOrphan(_ orphan: SessionFolder) -> Bool {
        guard orphan != folder, (try? orphan.updateManifest { $0.captureFinishedAt = $0.shots.map(\.capturedAt).max() ?? Date() }) != nil else { return false }
        syncQueue.request(orphan)
        runSyncQueue()
        return true
    }

    /// «Nuevo escaneo» tras terminar: libera la sesión.
    func startNewScan() {
        closeSession()
        // Entre un escaneo y otro se toca el teléfono: se vuelve a mirar.
        rearLens = LensCheck()
        frontLens = LensCheck()
        guided.reset()
        say("Listo para otra pieza")
    }

    /// «Cancelar escaneo»: borra las fotos del iPhone y le pide al Mac que mande su copia a la Papelera.
    func cancelScan() {
        guard let folder, let manifest else { closeSession(); return }
        let name = manifest.name
        syncQueue.remove(folder)
        if let link, case .connected = linkStatus {
            var state = captureState
            state.cancelled = true
            // Primero se corta la subida: un archivo tardío recrearía en el Mac la carpeta que va a la Papelera.
            Task {
                await link.dropFileLane()
                try? await link.send(state: state)
            }
        }
        if lastFinished?.id == manifest.sessionID { lastFinished = nil; processingNote = nil }
        closeSession()
        try? FileManager.default.removeItem(at: folder.root)
        say("Escaneo «\(name)» descartado")
    }

    private func sharpness(of photo: CapturedPhoto) -> Double? {
        guard let scorer else { return nil }
        if let buffer = photo.preview { return try? scorer.score(pixelBuffer: buffer).laplacianVariance }
        if let image = photo.previewImage { return try? scorer.score(cgImage: image).laplacianVariance }
        return nil
    }

    private func scheduleMask(sessionID: UUID, folder: SessionFolder, shot: ShotRecord, frameURL: URL) {
        if maskWorker == nil {
            maskWorker = MaskWorker(onLens: { [weak self] job, dirt in
                await self?.lensRead(dirt, front: job.front, sessionID: job.sessionID)
            }, onDone: { [weak self] job, result in
                await self?.maskFinished(job, result)
            })
        }
        // En la captura guiada se sabe dónde está la pieza (el cilindro que se midió al empezar, visto desde la pose de
        // ARKit de esta foto): Vision mira solo alrededor y la hoja queda como fondo.
        var hint = PartSegmenter.Hint()
        if let pose = shot.arkit, let pass = manifest?.guided?.passes.first(where: { $0.id == pose.pass }) {
            hint.region = ShotCamera(shot: shot)?.region(for: pass)
        }
        let findSheet = manifest?.calibrationSheet != nil || manifest?.guided != nil
        maskWorker?.enqueue(.init(sessionID: sessionID, folder: folder, index: shot.index, frameSHA: shot.sha256,
                                  frameURL: frameURL, maskPath: SessionFolder.partMaskFileName(index: shot.index),
                                  hint: hint, findSheet: findSheet,
                                  checkLens: (shot.isFrontCamera ? frontLens : rearLens).isDue(shot.index), front: shot.isFrontCamera))
    }

    // MARK: Lente sucia

    private(set) var rearLens = LensCheck()
    private(set) var frontLens = LensCheck()

    /// Aviso que se enseña mientras la lente de la cámara en uso siga sucia.
    var lensWarning: String? {
        if cameraIsFront { return frontLens.isDirty ? "Parece que la cámara frontal está sucia: límpiala con un paño suave" : nil }
        return rearLens.isDirty ? "Parece que la lente está sucia: límpiala con un paño suave" : nil
    }

    /// Una lectura del detector, de una foto (`sessionID`) o del visor mientras se apunta.
    func lensRead(_ confidence: Float, front: Bool, sessionID: UUID? = nil) {
        if let sessionID, sessionID != manifest?.sessionID { return }
        let change = front ? frontLens.add(confidence) : rearLens.add(confidence)
        guard change == .dirty, let text = lensWarning else { return }
        warningHaptic.notificationOccurred(.warning)
        // Con la pantalla hacia la pieza no se puede leer: se dice.
        if frontPassActive { guided.speak(text) }
        if UIAccessibility.isVoiceOverRunning { AccessibilityNotification.Announcement(text).post() }
    }

    private func maskFinished(_ job: MaskWorker.Job, _ result: Result<String?, any Error>) {
        switch result {
        case .failure(let error):
            // Vision no siempre está disponible (p. ej. en el simulador): tras dos fallos seguidos se desactivan
            // las máscaras en vez de avisar en cada foto. No son imprescindibles: el Mac recorta por su cuenta.
            maskFailuresInARow += 1
            if maskFailuresInARow == 2, generateMasks {
                generateMasks = false
                say("Máscaras desactivadas: Vision no está disponible aquí (\(error.localizedDescription))", warning: true)
            }
        case .success(nil):
            maskFailuresInARow = 0
        case .success(let sha?):
            maskFailuresInARow = 0
            // La máscara es de esta foto solo si índice y contenido coinciden (la toma pudo deshacerse).
            func attach(_ m: inout SessionManifest) -> Bool {
                guard let i = m.shots.firstIndex(where: { $0.index == job.index && $0.sha256 == job.frameSHA }) else { return false }
                m.shots[i].maskFile = job.maskPath
                m.shots[i].maskSHA256 = sha
                return true
            }
            var attached = false
            if var current = manifest, current.sessionID == job.sessionID {
                attached = attach(&current)
                if attached {
                    try? job.folder.writeManifest(current)
                    store(current)
                    requestSync()
                }
            } else {
                // La sesión ya no es la que está abierta: nadie más escribe su manifest.
                try? job.folder.updateManifest { attached = attach(&$0) }
            }
            if !attached, let url = try? job.folder.resolve(job.maskPath) { try? FileManager.default.removeItem(at: url) }
        }
    }

    func undoLast() {
        guard let folder, var manifest, let last = manifest.shots.last else { return }
        for path in [last.frameFile, last.maskFile, last.depthFile].compactMap({ $0 }) {
            if let url = try? folder.resolve(path) { try? FileManager.default.removeItem(at: url) }
        }
        manifest.shots.removeLast()
        try? folder.writeManifest(manifest)
        store(manifest)
        autoShutter.allowRetry()
        say("Toma #\(last.index) eliminada")
        pushState(force: true)
        requestSync()
    }

    // MARK: - Cobertura

    func relativeYaw(_ heading: Double) -> Double {
        guard let ref = yawReference else { return 0 }
        return DeviceHeading.relative(heading, to: ref)
    }

    private func sector(for snapshot: MotionSnapshot) -> Int? {
        guard yawReference != nil else { return nil }
        return DeviceHeading.sector(of: relativeYaw(snapshot.headingDegrees), count: Self.sectorsPerRing)
    }

    func coveredSectors(_ ring: CaptureRing) -> Set<Int> { coverage[ring, default: []] }

    func count(_ ring: CaptureRing) -> Int { ringCounts[ring, default: 0] }

    /// Anillo sugerido por la inclinación actual del teléfono.
    var suggestedRing: CaptureRing? {
        guard let e = live?.elevationDegrees else { return nil }
        if ring == .flipped || ring == .detail { return nil }
        return e > -22 ? .low : e > -57 ? .mid : .high
    }

    var currentSector: Int? { live.flatMap(sector(for:)) }

    func say(_ text: String, warning: Bool = false) {
        message = text
        messageIsWarning = warning
        // Con la pantalla hacia la pieza un aviso escrito no lo ve nadie.
        if warning, frontPassActive { guided.speak(text) }
    }

    func clearMessage() { message = nil; messageIsWarning = false }

    // MARK: - Enlace en vivo con el Mac

    /// La cámara real solo entrega fotogramas mientras hay un Mac enlazado; la simulada, siempre (es la vista previa).
    private func updatePreviewHandler() {
        // En la captura guiada los fotogramas los manda ARKit (`relayPreview`).
        guard activeStyle == .manual || frontPassActive else { camera.setPreviewHandler(nil); return }
        let simulated = cameraConfig?.isSimulated == true
        guard simulated || link != nil else {
            camera.setPreviewHandler(nil)
            return
        }
        let relay = previewRelay
        camera.setPreviewHandler { [weak self] image in
            relay.submit(image)
            if simulated { Task { @MainActor in self?.simulatedPreview = image } }
        }
    }

    func startBrowsing(forSheet: Bool = false) {
        if forSheet { browsingForSheet = true }
        guard browser == nil else { return }
        let b = NWBrowser(for: .bonjour(type: TransferProtocol.serviceType, domain: nil), using: .scanitDiscovery())
        b.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor in
                guard let self else { return }
                self.browserResults = results.sorted { Self.name(of: $0) < Self.name(of: $1) }
                self.autoConnect()
            }
        }
        b.start(queue: .main)
        browser = b
        if linkStatus == .off, liveLinkEnabled, linkedMacName != nil { linkStatus = .searching }
    }

    func stopBrowsing(forSheet: Bool = false) {
        if forSheet { browsingForSheet = false }
        // Con un Mac elegido se sigue buscando para reconectar sola; si no, solo mientras la hoja está abierta.
        guard !browsingForSheet, !(liveLinkEnabled && linkedMacName != nil) else { return }
        browser?.cancel()
        browser = nil
        browserResults = []
    }

    static func name(of result: NWBrowser.Result) -> String {
        if case .service(let name, _, _, _) = result.endpoint { return name }
        return "\(result.endpoint)"
    }

    /// Conecta con el Mac recordado en cuanto aparece en la red.
    private func autoConnect() {
        guard liveLinkEnabled, let name = linkedMacName, link == nil, let key = linkKey(for: name),
              !(key.isCode && isRejected(mac: name)) else { return }
        if browser == nil { startBrowsing() }
        if case .failed = linkStatus {} else if linkStatus != .searching { linkStatus = .searching }
        if let result = browserResults.first(where: { Self.name(of: $0) == name }) { connectLink(to: result) }
    }

    func connectLink(to result: NWBrowser.Result) {
        let name = Self.name(of: result)
        guard let key = linkKey(for: name) else { return }
        disconnectLink()
        linkedMacName = name
        linkStatus = .connecting(name)
        let code = pairingCode, hurry = reconnects > 0
        let link = LiveLink(endpoint: result.endpoint, key: key, deviceName: UIDevice.current.name)
        self.link = link
        linkTask = Task { [weak self] in
            do {
                _ = try await link.connect(timeout: hurry ? 6 : 15)
            } catch {
                await link.close()
                if case TransferClientError.wrongPairingCode = error { self?.rejectedPairing = (name, code) }
                if case TransferClientError.unknownDevice = error { self?.refusedBy = name }
                self?.linkEnded(link, reason: error.localizedDescription, retry: !(error is TransferClientError))
                return
            }
            guard let self, self.link === link else { await link.close(); return }
            self.rejectedPairing = nil
            self.refusedBy = nil
            if let given = await link.issuedKey, let data = try? JSONEncoder().encode(given),
               LinkKeychain.save(data, service: Self.keyService, account: name) { self.codeTypedFor = nil }
            self.connectedAt = Date()
            Task { [weak self] in for await (request, images) in link.photoRequests { self?.received(request, images: images) } }
            self.linkStatus = .connected(name)
            self.previewRelay.setLink(link)
            self.updatePreviewHandler()
            self.pushState(force: true)
            // Tras reconectar se repasa todo lo pendiente: el Mac pudo perder algo y hay escaneos que esperaban.
            self.syncQueue.requestAll()
            self.requestSync()
            for await feedback in link.feedback { self.apply(feedback) }
            self.linkEnded(link, reason: "Se perdió el enlace con el Mac", retry: true)
        }
    }

    /// Intentos seguidos de recuperar el enlace, y desde cuándo aguanta el actual.
    @ObservationIgnored private var reconnects = 0
    @ObservationIgnored private var connectedAt: Date?
    @ObservationIgnored private var pathMonitor: NWPathMonitor?

    private func linkEnded(_ ended: LiveLink, reason: String, retry: Bool) {
        guard link === ended else { return }
        link = nil
        previewRelay.setLink(nil)
        updatePreviewHandler()
        stopSyncQueue()
        // Si llevaba un rato bien, es un corte suelto: se vuelve casi al momento. Si no, cada vez se espera un poco más.
        if let connectedAt, Date().timeIntervalSince(connectedAt) > 10 { reconnects = 0 }
        connectedAt = nil
        guard retry, liveLinkEnabled else { linkStatus = .failed(reason); return }
        reconnects += 1
        linkStatus = reconnects <= 4 ? .connecting(linkedMacName ?? "") : .failed(reason)
        let wait = min(8, 0.4 * pow(2, Double(reconnects - 1)))
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            self?.autoConnect()
        }
    }

    /// Vuelve la app a primer plano o vuelve la red: no se espera al siguiente intento.
    func linkMayBeBack() {
        guard started, liveLinkEnabled, linkedMacName != nil, link == nil else { return }
        // Tras un rato suspendida, la lista de Macs a la vista puede ser vieja: se busca de nuevo.
        browser?.cancel()
        browser = nil
        browserResults = []
        autoConnect()
    }

    private func watchNetwork() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in self?.linkMayBeBack() }
        }
        monitor.start(queue: .main)
        pathMonitor = monitor
    }

    func disconnectLink() {
        linkTask?.cancel()
        linkTask = nil
        stopSyncQueue()
        if let link {
            self.link = nil
            Task { await link.close() }
        }
        previewRelay.setLink(nil)
        updatePreviewHandler()
        linkStatus = liveLinkEnabled && linkedMacName != nil ? .searching : .off
    }

    func forgetMac() {
        if let linkedMacName { LinkKeychain.delete(service: Self.keyService, account: linkedMacName) }
        refusedBy = nil
        linkedMacName = nil
        disconnectLink()
        linkStatus = .off
        stopBrowsing()
    }

    private func apply(_ feedback: LiveLink.Feedback) {
        // Lo que el Mac dice del último escaneo terminado sigue llegando mientras lo procesa.
        if let id = feedback.info.sessionID, let finished = lastFinished, id == finished.id, let status = feedback.info.status {
            processingNote = "«\(finished.name)»: \(status)"
            processingDone = status.hasPrefix("STL listo")
            if id != manifest?.sessionID { return }
        }
        // Del resto, solo interesa lo que dice de la sesión abierta.
        if let id = feedback.info.sessionID, id != manifest?.sessionID { return }
        macFeedback = feedback.info
        if let data = feedback.image {
            let images = feedback.info.images(in: data).compactMap { UIImage(data: $0) }
            if let first = images.first { (macImage, macCoverageImage) = (first, images.dropFirst().first) }
        }
    }

    private var captureState: LiveCaptureState {
        var state = LiveCaptureState(
            sessionID: manifest?.sessionID, sessionName: manifest?.name, shotCount: shotCount, ring: ring,
            ringCounts: Dictionary(uniqueKeysWithValues: ringCounts.map { ($0.key.rawValue, $0.value) }),
            coveredSectors: Dictionary(uniqueKeysWithValues: coverage.map { ($0.key.rawValue, $0.value.sorted()) }),
            sectorsPerRing: Self.sectorsPerRing, currentSector: currentSector,
            elevationDegrees: live.map { $0.elevationDegrees.rounded() }, opticsLocked: isLocked, captureMode: captureMode,
            depthStrategy: depthStrategy, autoShutter: autoShutterEnabled, message: message, messageIsWarning: messageIsWarning,
            pendingUploads: pendingUploads,
            domePass: guidedActive ? guided.pass : nil, domeFlipped: guidedActive ? guided.flipped : nil,
            domeCaptured: guidedActive ? guided.captured.sorted() : nil)
        state.photoRequest = requestCapture?.request.id
        state.photoRequestShots = requestCapture == nil ? nil : shotCount
        state.photoRequestDeclined = declinedRequest
        return state
    }

    private var guidedActive: Bool { activeStyle == .guided && guided.shutter != nil && !frontPassActive }

    /// Manda el estado al Mac si ha cambiado (como mucho ~3 veces por segundo).
    func pushState(force: Bool = false) {
        guard let link, case .connected = linkStatus else { return }
        let state = captureState
        guard state != lastStateSent, force || Date().timeIntervalSince(lastStateTime) > 0.3 else { return }
        lastStateSent = state
        lastStateTime = Date()
        Task { try? await link.send(state: state) }
    }

    /// Anota que la sesión abierta tiene algo nuevo para el Mac y arranca la subida si no está en marcha.
    ///
    /// Nunca corta una subida en curso (antes, cada foto nueva cancelaba la anterior a medio archivo): la tarea de
    /// subida recoge lo anotado al acabar. Sube de una sesión en una, en orden, y la que falla pasa al final.
    func requestSync() {
        if let folder { syncQueue.request(folder) }
        runSyncQueue()
    }

    private func runSyncQueue() {
        guard syncWorker == nil, let link, case .connected = linkStatus, syncQueue.hasWork else { return }
        let id = UUID()
        syncWorkerID = id
        // Bloquear el iPhone nada más terminar cortaba la subida: se pide el rato que da iOS para acabarla.
        let background = UIApplication.shared.beginBackgroundTask(withName: "Subir al Mac")
        syncWorker = Task { [weak self] in
            defer { if background != .invalid { UIApplication.shared.endBackgroundTask(background) } }
            var delay = 2.0
            while !Task.isCancelled {
                guard let self, self.link === link, let folder = self.syncQueue.next() else { break }
                do {
                    let report = try await link.sync(folder: folder)
                    let pending = await link.pendingFiles(for: folder)
                    let complete = pending == 0 && (report?.missing.isEmpty ?? true)
                    self.syncQueue.finished(folder, complete: complete, isOpen: folder == self.folder)
                    if folder == self.folder { self.pendingUploads = pending }
                    delay = 2
                } catch {
                    if Task.isCancelled { break }
                    self.syncQueue.failed(folder)
                    if folder == self.folder { self.pendingUploads = await link.pendingFiles(for: folder) }
                    try? await Task.sleep(for: .seconds(delay))
                    delay = min(delay * 2, 30)
                }
            }
            if self?.syncWorkerID == id { self?.syncWorker = nil }
        }
    }

    private func stopSyncQueue() {
        syncWorker?.cancel()
        syncWorker = nil
        syncWorkerID = UUID()
    }

    // MARK: - Envío manual de una sesión guardada

    func send(_ folder: SessionFolder, to result: NWBrowser.Result) {
        guard !isSending else { return }
        if syncQueue.contains(folder), case .connected = linkStatus {
            // El enlace en vivo ya la está subiendo: un segundo envío a la vez escribiría los mismos archivos.
            sendStatus = folder == self.folder && pendingUploads > 0
                ? "Esta sesión se está sincronizando en vivo: faltan \(pendingUploads) archivos"
                : "El enlace en vivo ya la está subiendo al Mac"
            return
        }
        isSending = true
        sendingFolder = folder
        sendStatus = "Conectando con \(Self.name(of: result))…"
        sendProgress = nil
        UIApplication.shared.isIdleTimerDisabled = true
        guard let key = linkKey(for: Self.name(of: result)) else { isSending = false; return }
        let device = UIDevice.current.name
        let report: @Sendable (TransferProgress) -> Void = { [weak self] p in
            Task { @MainActor in
                guard let self, self.isSending else { return }
                self.sendProgress = p
                self.sendStatus = "Enviando \(p.filesDone)/\(p.totalFiles) archivos"
            }
        }
        sendTask = Task { [weak self] in
            let status: String
            do {
                try await TransferClient.send(folder: folder, to: result.endpoint, key: key, deviceName: device, progress: report)
                status = "Enviado y verificado (SHA-256) ✓"
            } catch is CancellationError {
                status = "Envío cancelado; se reanudará donde quedó"
            } catch {
                status = Task.isCancelled ? "Envío cancelado; se reanudará donde quedó" : error.localizedDescription
            }
            guard let self else { return }
            self.isSending = false
            self.sendStatus = status
            UIApplication.shared.isIdleTimerDisabled = self.manifest != nil
        }
    }

    func cancelSend() { sendTask?.cancel() }

    // MARK: - Sesiones guardadas

    func savedSessions() -> [(SessionFolder, SessionManifest)] { Self.loadSessions(root: Self.sessionsRoot) }

    /// Lee todos los `session.json` (con fotos, cientos de KB cada uno): mejor fuera del hilo principal.
    func savedSessionsAsync() async -> [(SessionFolder, SessionManifest)] {
        let root = Self.sessionsRoot
        return await Task.detached(priority: .userInitiated) { Self.loadSessions(root: root) }.value
    }

    nonisolated static func loadSessions(root: URL) -> [(SessionFolder, SessionManifest)] {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return dirs.compactMap { url in
            let f = SessionFolder(root: url)
            guard let m = try? f.readManifest() else { return nil }
            return (f, m)
        }
        .sorted { $0.1.createdAt > $1.1.createdAt }
    }

    /// Borra el escaneo del iPhone (las fotos, para siempre). La copia del Mac no se toca.
    /// Si es el abierto, se cierra como con «Nuevo escaneo», también a mitad de captura.
    func delete(_ folder: SessionFolder) {
        if isSending, sendingFolder == folder { cancelSend() }
        syncQueue.remove(folder)
        if self.folder == folder {
            closeSession()
            guided.reset()
        }
        if lastFinished?.id == (try? folder.readManifest())?.sessionID { lastFinished = nil; processingNote = nil }
        try? FileManager.default.removeItem(at: folder.root)
    }

    func delete(_ folders: some Sequence<SessionFolder>) {
        for f in folders { delete(f) }
    }

    /// Aún no está entero en el Mac (el enlace en vivo lo tiene en cola): borrarlo ahora perdería lo que falta.
    func isPendingUpload(_ folder: SessionFolder) -> Bool { syncQueue.contains(folder) }
}
