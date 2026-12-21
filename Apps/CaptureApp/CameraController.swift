@preconcurrency import AVFoundation
import CoreImage
import ImageIO
import ScanCore

/// Cliente de captura determinista sobre AVFoundation.
///
/// - Sin LiDAR (iPhone 15 Plus): solo `builtInWideAngleCamera` física (26 mm). Nunca un dispositivo virtual
///   multicámara: cambiaría de lente y bloquearía el control manual.
/// - Con LiDAR (modo combinado): `builtInLiDARDepthCamera`, que usa la misma gran angular más el sensor LiDAR.
///   Si la salida admite profundidad a 48 MP, cada foto la trae (`perPhoto`). Si solo la admite a menor tamaño
///   (o en otro formato), se intercalan tomas con LiDAR (`alternating`).
final class CameraController: NSObject, CameraSource, @unchecked Sendable {
    /// Formato y tamaño de foto de un tipo de toma.
    private struct ShotPlan {
        var format: AVCaptureDevice.Format
        var dimensions: CMVideoDimensions
    }

    let session = AVCaptureSession()
    private let photoOutput = AVCapturePhotoOutput()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "scanit.camera")
    private let videoQueue = DispatchQueue(label: "scanit.camera.preview", qos: .utility)
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private var device: AVCaptureDevice?
    private var highRes: ShotPlan?
    private var depthShot: ShotPlan?
    private var depthSupport: DepthSupport = .none
    private var locked: LockedCameraParameters?
    private var processors: [Int64: PhotoProcessor] = [:]
    private var observers: [any NSObjectProtocol] = []
    private let statusLock = NSLock()
    private var statusHandler: (@Sendable (CameraStatus) -> Void)?
    private var pressureObservation: NSKeyValueObservation?

    // Vista previa para el enlace en vivo (solo en `videoQueue`, salvo el manejador, protegido por `previewLock`).
    private let previewLock = NSLock()
    private var previewHandler: (@Sendable (CGImage) -> Void)?
    private var lastPreviewTime = CMTime.zero
    static let previewInterval = CMTime(value: 1, timescale: 8)
    static let previewLongSide: CGFloat = 640

    var captureSession: AVCaptureSession? { session }

    var hasLiDAR: Bool {
        AVCaptureDevice.default(.builtInLiDARDepthCamera, for: .video, position: .back) != nil
    }

    var hasStereo: Bool {
        !hasLiDAR && AVCaptureDevice.default(.builtInDualWideCamera, for: .video, position: .back) != nil
    }

    var hasTrueDepth: Bool {
        AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front) != nil
    }

    /// La cámara activa es la frontal (TrueDepth).
    private(set) var isFront = false

    static func requestAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: true
        case .notDetermined: await AVCaptureDevice.requestAccess(for: .video)
        default: false
        }
    }

    override init() {
        super.init()
        // Tras una interrupción (llamada, otra app con la cámara) o un reinicio de los servicios multimedia,
        // el bloqueo óptico puede perderse: se vuelve a aplicar en cuanto la sesión arranca de nuevo.
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVCaptureSession.didStartRunningNotification, object: session, queue: nil) { [weak self] _ in
            self?.reapplyLock()
        })
        observers.append(center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] note in
            guard let self, let error = note.userInfo?[AVCaptureSessionErrorKey] as? AVError, error.code == .mediaServicesWereReset else { return }
            self.start()
        })
        // Sin estos avisos, la vista previa se congelaba sin explicación cuando otra app tomaba la cámara.
        observers.append(center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil) { [weak self] note in
            let raw = (note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? NSNumber)?.intValue
            let text: String
            switch raw.flatMap(AVCaptureSession.InterruptionReason.init(rawValue:)) {
            case .videoDeviceInUseByAnotherClient?: text = "Otra app está usando la cámara"
            case .videoDeviceNotAvailableWithMultipleForegroundApps?: text = "La cámara no está disponible con varias apps en pantalla"
            case .videoDeviceNotAvailableDueToSystemPressure?: text = "El iPhone está demasiado caliente: la cámara se ha pausado"
            default: text = "La cámara se ha interrumpido"
            }
            self?.report(.interrupted(text))
        })
        observers.append(center.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: nil) { [weak self] _ in
            self?.report(.resumed)
        })
    }

    func setStatusHandler(_ handler: (@Sendable (CameraStatus) -> Void)?) {
        statusLock.withLock { statusHandler = handler }
    }

    private func report(_ status: CameraStatus) {
        statusLock.withLock { statusHandler }?(status)
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    // MARK: - Configuración

    func configure(useLiDAR: Bool, useStereo: Bool, useTrueDepth: Bool) async throws -> CameraConfiguration {
        try await onQueue { try self.configureOnQueue(useLiDAR: useLiDAR, useStereo: useStereo, useTrueDepth: useTrueDepth) }
    }

    private func configureOnQueue(useLiDAR: Bool, useStereo: Bool, useTrueDepth: Bool) throws -> CameraConfiguration {
        // TrueDepth (la cámara frontal de Face ID): luz estructurada infrarroja, profundidad en metros de 20 a 50 cm.
        let trueDepth = useTrueDepth ? AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front) : nil
        let lidar = trueDepth == nil && useLiDAR ? AVCaptureDevice.default(.builtInLiDARDepthCamera, for: .video, position: .back) : nil
        // Sin LiDAR: la cámara doble (principal + gran angular) calcula profundidad por disparidad, como el modo Retrato.
        let stereo = trueDepth == nil && lidar == nil && useStereo
            ? AVCaptureDevice.default(.builtInDualWideCamera, for: .video, position: .back) : nil
        guard let device = trueDepth ?? lidar ?? stereo ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
            throw CameraError.noCamera
        }
        isFront = trueDepth != nil
        let depthDevice = trueDepth ?? lidar ?? stereo
        self.device = device
        locked = nil
        // Calor: la cámara baja la calidad o se para; se avisa antes de que pase.
        pressureObservation = device.observe(\.systemPressureState, options: [.new]) { [weak self] device, _ in
            let level = device.systemPressureState.level
            if level == .serious || level == .critical { self?.report(.overheating) }
        }

        let fullRange = device.formats.filter {
            CMFormatDescriptionGetMediaSubType($0.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        }
        let candidates = fullRange.isEmpty ? device.formats : fullRange
        guard let high = candidates.max(by: { Self.area(Self.maxDims($0)) < Self.area(Self.maxDims($1)) }) else {
            throw CameraError.configuration("sin formatos")
        }
        var highPlan = ShotPlan(format: high, dimensions: Self.maxDims(high))

        // 1. Entradas, salidas y formato de máxima resolución.
        session.beginConfiguration()
        do {
            session.inputs.forEach { session.removeInput($0) }
            session.outputs.forEach { session.removeOutput($0) }
            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input), session.canAddOutput(photoOutput) else {
                throw CameraError.configuration("entrada o salida no compatibles")
            }
            session.addInput(input)
            session.addOutput(photoOutput)
            try activate(highPlan, depth: depthDevice != nil, on: device)
            photoOutput.maxPhotoQualityPrioritization = .quality
        } catch {
            session.commitConfiguration()
            throw error
        }
        session.commitConfiguration()

        // 2. ¿Con qué tamaño de foto admite la salida profundidad LiDAR? Se prueba de mayor a menor,
        //    primero en el formato de 48 MP y, si no, en el mayor formato con profundidad.
        var support: DepthSupport = .none
        var depthPlan: ShotPlan?
        if depthDevice != nil {
            if let dims = probeDepthDimensions(in: high) {
                depthPlan = ShotPlan(format: high, dimensions: dims)
                support = Self.area(dims) >= Self.area(highPlan.dimensions) ? .perPhoto : .alternating
            } else if let other = candidates.filter({ $0 != high && !$0.supportedDepthDataFormats.isEmpty })
                .max(by: { Self.area(Self.maxDims($0)) < Self.area(Self.maxDims($1)) }) {
                session.beginConfiguration()
                try? activate(ShotPlan(format: other, dimensions: Self.maxDims(other)), depth: true, on: device)
                session.commitConfiguration()
                if let dims = probeDepthDimensions(in: other) {
                    depthPlan = ShotPlan(format: other, dimensions: dims)
                    support = .alternating
                }
            }
        }

        // TrueDepth: esas fotos valen por su profundidad (el detalle lo pone el escaneo normal con la trasera), así que
        // todas la llevan, al mayor tamaño que la admite, en vez de una de cada tres.
        if trueDepth != nil, support == .alternating, let depthPlan {
            highPlan = depthPlan
            support = .perPhoto
        }

        // 3. Estado final: máxima resolución; la profundidad queda activada solo si va en todas las fotos.
        session.beginConfiguration()
        do {
            try activate(highPlan, depth: support == .perPhoto, on: device)
        } catch {
            session.commitConfiguration()
            throw error
        }
        if let c = photoOutput.connection(with: .video), c.isVideoRotationAngleSupported(90) {
            c.videoRotationAngle = 90 // la app trabaja en vertical: las fotos llevan EXIF 6
        }
        // La cámara frontal da las fotos en espejo por defecto: una foto en espejo es otra pieza (simétrica) y no se
        // uniría con las de la cámara trasera.
        if let c = photoOutput.connection(with: .video), c.isVideoMirroringSupported {
            c.automaticallyAdjustsVideoMirroring = false
            c.isVideoMirrored = false
        }
        // La cámara doble empieza en la gran angular (0,5×): se pasa a la principal (1×), que es la que da detalle; la
        // gran angular sigue sirviendo de segunda cámara para la profundidad.
        if stereo != nil, let wide = device.virtualDeviceSwitchOverVideoZoomFactors.first, (try? device.lockForConfiguration()) != nil {
            device.videoZoomFactor = CGFloat(truncating: wide)
            device.unlockForConfiguration()
        }
        session.commitConfiguration()
        // `isDepthDataDeliverySupported` solo refleja lo confirmado: si dentro de la transacción aún decía que no, se
        // vuelve a intentar ya con el formato activo.
        if support == .perPhoto, !photoOutput.isDepthDataDeliveryEnabled, photoOutput.isDepthDataDeliverySupported {
            session.beginConfiguration()
            photoOutput.isDepthDataDeliveryEnabled = true
            session.commitConfiguration()
        }
        if support == .perPhoto, !photoOutput.isDepthDataDeliveryEnabled {
            // La salida no llegó a activar la profundidad a 48 MP: se alterna con el tamaño que sí funcionó.
            support = depthPlan == nil ? .none : .alternating
        }

        highRes = highPlan
        depthShot = support == .alternating ? depthPlan : nil
        depthSupport = support
        attachVideoOutputIfNeeded()

        return CameraConfiguration(
            depthSupport: support,
            deviceType: device.deviceType.rawValue,
            highResDimensions: Self.pixelSize(highPlan.dimensions),
            depthShotDimensions: support == .alternating ? depthPlan.map { Self.pixelSize($0.dimensions) } : nil,
            bayerRAWAvailable: photoOutput.availableRawPhotoPixelFormatTypes.contains { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) },
            manualFocus: device.isLockingFocusWithCustomLensPositionSupported,
            manualExposure: device.isExposureModeSupported(.custom)
        )
    }

    /// Aplica formato, tamaño máximo de foto y entrega de profundidad. Llamar entre `begin/commitConfiguration`.
    private func activate(_ plan: ShotPlan, depth: Bool, on device: AVCaptureDevice) throws {
        try device.lockForConfiguration()
        if device.activeFormat != plan.format { device.activeFormat = plan.format }
        if depth, let depthFormat = Self.bestDepthFormat(plan.format) {
            device.activeDepthDataFormat = depthFormat
        }
        device.unlockForConfiguration()
        photoOutput.maxPhotoDimensions = plan.dimensions
        let enable = depth && photoOutput.isDepthDataDeliverySupported
        if photoOutput.isDepthDataDeliveryEnabled != enable { photoOutput.isDepthDataDeliveryEnabled = enable }
    }

    /// Mayor tamaño de foto del formato activo con el que la salida admite profundidad.
    /// `isDepthDataDeliverySupported` refleja la configuración ya confirmada, así que cada prueba es una transacción.
    private func probeDepthDimensions(in format: AVCaptureDevice.Format) -> CMVideoDimensions? {
        guard !format.supportedDepthDataFormats.isEmpty else { return nil }
        for dims in format.supportedMaxPhotoDimensions.sorted(by: { Self.area($0) > Self.area($1) }) {
            session.beginConfiguration()
            photoOutput.maxPhotoDimensions = dims
            session.commitConfiguration()
            if photoOutput.isDepthDataDeliverySupported { return dims }
        }
        return nil
    }

    func start() { queue.async { if !self.session.isRunning { self.session.startRunning() } } }
    func stop() { queue.async { if self.session.isRunning { self.session.stopRunning() } } }

    /// Enfoque y exposición automáticos en el punto tocado (antes de bloquear).
    func focus(at devicePoint: CGPoint) {
        queue.async {
            guard let d = self.device, (try? d.lockForConfiguration()) != nil else { return }
            if d.isFocusPointOfInterestSupported { d.focusPointOfInterest = devicePoint }
            if d.isFocusModeSupported(.autoFocus) { d.focusMode = .autoFocus }
            if d.isExposurePointOfInterestSupported { d.exposurePointOfInterest = devicePoint }
            if d.isExposureModeSupported(.autoExpose) { d.exposureMode = .autoExpose }
            d.unlockForConfiguration()
        }
    }

    /// Exposición y foco sobre el centro (la pieza), no sobre toda la escena: una pieza oscura sobre la hoja blanca salía
    /// casi negra (soplador: brillo 31 de 255).
    func meterCenter() async {
        focus(at: CGPoint(x: 0.5, y: 0.5))
        try? await Task.sleep(for: .milliseconds(250))
        for _ in 0..<12 {
            let busy = (try? await onQueue { self.device.map { $0.isAdjustingExposure || $0.isAdjustingFocus } ?? false }) ?? false
            if !busy { return }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Antes de cada foto: si la exposición bloqueada se perdió (la cámara volvió a automático al añadir la salida de vídeo
    /// del enlace, tras una interrupción…), se vuelve a aplicar. En un escaneo TrueDepth real las 100 fotos salieron a
    /// 1/24 s con el ISO cambiando y nadie avisó.
    private func ensureLock() async {
        let reapplied = (try? await onQueue { () -> Bool in
            guard let d = self.device, let p = self.locked else { return false }
            let automatic = d.exposureMode == .continuousAutoExposure || d.exposureMode == .autoExpose
            guard automatic || !ExposureLock.holds(lockedSeconds: p.exposureDurationSeconds,
                                                   photoSeconds: CMTimeGetSeconds(d.exposureDuration)) else { return false }
            try self.apply(p, to: d)
            return true
        }) ?? false
        if reapplied { try? await Task.sleep(for: .milliseconds(250)) }
    }

    /// Bloqueo óptico total con los valores actuales: foco (lensPosition), exposición (duración + ISO) y balance de blancos.
    /// Así los intrínsecos y el color no cambian entre disparos.
    func lockOptics() async throws -> LockedCameraParameters {
        try await onQueue {
            guard let d = self.device else { throw CameraError.noCamera }
            let params = LockedCameraParameters(
                deviceModel: Self.modelIdentifier(),
                deviceType: d.deviceType.rawValue,
                lensPosition: d.lensPosition,
                exposureDurationSeconds: CMTimeGetSeconds(d.exposureDuration),
                iso: d.iso,
                whiteBalanceGains: .init(red: d.deviceWhiteBalanceGains.redGain, green: d.deviceWhiteBalanceGains.greenGain,
                                         blue: d.deviceWhiteBalanceGains.blueGain),
                photoDimensions: Self.pixelSize(self.highRes?.dimensions ?? self.photoOutput.maxPhotoDimensions),
                // Campo de visión horizontal del formato → focal equivalente (36 mm de ancho), con el zoom: en la cámara
                // doble el formato es el de la gran angular y se fotografía con la principal (2×).
                focalLength35mmEquivalent: d.activeFormat.videoFieldOfView > 0
                    ? Float(18 / tan(Double(d.activeFormat.videoFieldOfView) * .pi / 360) * Double(d.videoZoomFactor)) : nil
            )
            var locked = params
            // Cámara frontal (TrueDepth): se sostiene al revés y tiembla más. Exposición de 1/100 s como mucho, subiendo
            // el ISO para que la foto quede igual de clara: nítida aunque la mano no esté del todo quieta. La
            // profundidad infrarroja no depende de esto.
            if self.isFront, d.isExposureModeSupported(.custom), locked.exposureDurationSeconds > Self.frontMaxExposure, locked.iso > 0 {
                let light = locked.exposureDurationSeconds * Double(locked.iso)
                let iso = min(Double(d.activeFormat.maxISO), light / Self.frontMaxExposure)
                locked.iso = Float(iso)
                locked.exposureDurationSeconds = light / iso
            }
            try self.apply(locked, to: d)
            self.locked = locked
            return locked
        }
    }

    static let frontMaxExposure = 0.01

    func unlockOptics() {
        queue.async {
            self.locked = nil
            guard let d = self.device, (try? d.lockForConfiguration()) != nil else { return }
            if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
            if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
            if d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { d.whiteBalanceMode = .continuousAutoWhiteBalance }
            d.unlockForConfiguration()
        }
    }

    private func reapplyLock() {
        queue.async {
            guard let d = self.device, let p = self.locked else { return }
            try? self.apply(p, to: d)
        }
    }

    private func apply(_ p: LockedCameraParameters, to d: AVCaptureDevice) throws {
        try d.lockForConfiguration()
        defer { d.unlockForConfiguration() }
        if d.isLockingFocusWithCustomLensPositionSupported {
            d.setFocusModeLocked(lensPosition: min(max(p.lensPosition, 0), 1))
        } else if d.isFocusModeSupported(.locked) {
            d.focusMode = .locked
        }
        if d.isExposureModeSupported(.custom) {
            let duration = CMTime(seconds: p.exposureDurationSeconds, preferredTimescale: 1_000_000)
            let clampedDuration = CMTimeClampToRange(duration, range: CMTimeRange(start: d.activeFormat.minExposureDuration,
                                                                                   end: d.activeFormat.maxExposureDuration))
            let iso = min(max(p.iso, d.activeFormat.minISO), d.activeFormat.maxISO)
            d.setExposureModeCustom(duration: clampedDuration, iso: iso)
        } else if d.isExposureModeSupported(.locked) {
            d.exposureMode = .locked
        }
        // La cámara doble («Estéreo») es un dispositivo virtual: no admite fijar el balance de blancos con ganancias
        // concretas y lanzaba una excepción que cerraba la app. Entonces se bloquea como esté (mismo color en todas las fotos).
        if d.isLockingWhiteBalanceWithCustomDeviceGainsSupported {
            let maxGain = d.maxWhiteBalanceGain
            func clamp(_ g: Float) -> Float { g.isFinite ? min(max(g, 1), maxGain) : 1 }
            d.setWhiteBalanceModeLocked(with: AVCaptureDevice.WhiteBalanceGains(
                redGain: clamp(p.whiteBalanceGains.red), greenGain: clamp(p.whiteBalanceGains.green), blueGain: clamp(p.whiteBalanceGains.blue)))
        } else if d.isWhiteBalanceModeSupported(.locked) {
            d.whiteBalanceMode = .locked
        }
    }

    // MARK: - Captura

    /// - Parameters:
    ///   - mode: HEIF 48 MP o Bayer RAW 12 MP.
    ///   - depthShot: pedir profundidad LiDAR. En modo `alternating` reconfigura temporalmente la salida.
    func capture(mode: CaptureMode, depthShot: Bool) async throws -> CapturedPhoto {
        let wantsDepth = depthShot && depthSupport != .none
        let switching = wantsDepth && depthSupport == .alternating
        if switching { try await switchTo(depth: true) }
        await ensureLock()
        do {
            // El Bayer RAW no lleva profundidad: una toma con LiDAR siempre es HEIF.
            let photo = try await captureOnce(mode: wantsDepth ? .heif48 : mode, depth: wantsDepth)
            if switching { try await switchTo(depth: false) }
            return photo
        } catch {
            if switching { try? await switchTo(depth: false) }
            throw error
        }
    }

    private func switchTo(depth: Bool) async throws {
        try await onQueue {
            guard let d = self.device, let plan = depth ? self.depthShot : self.highRes else { return }
            self.session.beginConfiguration()
            defer { self.session.commitConfiguration() }
            let formatChanged = d.activeFormat != plan.format
            try self.activate(plan, depth: depth, on: d)
            // Cambiar de formato restablece la exposición: se vuelve a aplicar el bloqueo.
            if formatChanged, let p = self.locked { try self.apply(p, to: d) }
        }
        try await Task.sleep(for: .milliseconds(350)) // deja estabilizar el pipeline antes de disparar
    }

    private func captureOnce(mode: CaptureMode, depth: Bool) async throws -> CapturedPhoto {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<CapturedPhoto, any Error>) in
            queue.async { [self] in
                guard session.isRunning, photoOutput.connection(with: .video) != nil else {
                    cont.resume(throwing: CameraError.captureFailed("la cámara no está en marcha"))
                    return
                }
                let settings = makeSettings(mode: mode, depth: depth)
                let processor = PhotoProcessor(continuation: cont) { [weak self] id in
                    guard let self else { return }
                    self.queue.async { self.processors[id] = nil }
                }
                processors[settings.uniqueID] = processor
                photoOutput.capturePhoto(with: settings, delegate: processor)
                // Si el servicio de cámara se reinicia o entra una llamada a mitad de disparo, puede no contestar nunca: sin tope, el
                // escaneo se quedaba esperando esa foto para siempre. La más lenta (48 MP) tarda unos 3 s.
                // Débil: si no, cada foto ya hecha (decenas de MB) seguiría en memoria hasta que venciera su tope.
                let id = settings.uniqueID
                queue.asyncAfter(deadline: .now() + 15) { [weak self, weak processor] in
                    if processor?.giveUp() == true { self?.processors[id] = nil }
                }
            }
        }
    }

    private func makeSettings(mode: CaptureMode, depth: Bool) -> AVCapturePhotoSettings {
        let settings: AVCapturePhotoSettings
        if mode == .bayerRaw12,
           let raw = photoOutput.availableRawPhotoPixelFormatTypes.first(where: { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }) {
            settings = AVCapturePhotoSettings(rawPixelFormatType: raw)
            // Regla de AVFoundation: con Bayer RAW la prioridad debe ser `.speed`; con otra, `capturePhoto` lanza una excepción.
            settings.photoQualityPrioritization = .speed
            // El Bayer RAW del 15 Plus es de 12 MP: se pide el mayor tamaño soportado que no pase de ~12 MP.
            let limit = Self.area(photoOutput.maxPhotoDimensions)
            let dims = device?.activeFormat.supportedMaxPhotoDimensions
                .filter { Self.area($0) <= min(12_500_000, limit) }
                .max { Self.area($0) < Self.area($1) }
            if let dims { settings.maxPhotoDimensions = dims }
        } else {
            settings = photoOutput.availablePhotoCodecTypes.contains(.hevc)
                ? AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
                : AVCapturePhotoSettings()
            settings.maxPhotoDimensions = photoOutput.maxPhotoDimensions
            settings.photoQualityPrioritization = .quality
        }
        // Flash apagado siempre: el modo .on puede forzar un reenfoque aunque el foco esté bloqueado.
        if photoOutput.supportedFlashModes.contains(.off) { settings.flashMode = .off }
        if depth, photoOutput.isDepthDataDeliveryEnabled {
            settings.isDepthDataDeliveryEnabled = true
            settings.isDepthDataFiltered = false // LiDAR sin rellenar huecos: el Mac descarta atípicos
            settings.embedsDepthDataInPhoto = true
        }
        if let previewType = settings.availablePreviewPhotoPixelFormatTypes.first(where: { $0 == kCVPixelFormatType_32BGRA })
            ?? settings.availablePreviewPhotoPixelFormatTypes.first {
            settings.previewPhotoFormat = [
                kCVPixelBufferPixelFormatTypeKey as String: previewType,
                kCVPixelBufferWidthKey as String: 1024,
                kCVPixelBufferHeightKey as String: 1024,
            ]
        }
        return settings
    }

    // MARK: - Vista previa para el enlace en vivo

    func setPreviewHandler(_ handler: (@Sendable (CGImage) -> Void)?) {
        previewLock.withLock { previewHandler = handler }
        queue.async { self.attachVideoOutputIfNeeded() }
    }

    /// La salida de vídeo solo existe mientras alguien escucha: sin enlace con el Mac, la cámara queda
    /// exactamente igual que si esta función no existiera.
    private func attachVideoOutputIfNeeded() {
        let wanted = previewLock.withLock { previewHandler != nil }
        let attached = session.outputs.contains(videoOutput)
        guard wanted != attached, !session.inputs.isEmpty else { return }
        session.beginConfiguration()
        defer {
            session.commitConfiguration()
            // Cambiar las salidas puede devolver la exposición a automático.
            reapplyLock()
        }
        if wanted {
            guard session.canAddOutput(videoOutput) else { return }
            session.addOutput(videoOutput)
            videoOutput.alwaysDiscardsLateVideoFrames = true
            // Búferes del tamaño de la pantalla, no los 12 MP del formato: sobran para una vista de 640 px.
            videoOutput.automaticallyConfiguresOutputBufferDimensions = false
            videoOutput.deliversPreviewSizedOutputBuffers = true
            videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
            if let c = videoOutput.connection(with: .video), c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }
            if let c = videoOutput.connection(with: .video), c.isVideoMirroringSupported {
                c.automaticallyAdjustsVideoMirroring = false
                c.isVideoMirrored = false
            }
        } else {
            videoOutput.setSampleBufferDelegate(nil, queue: nil)
            session.removeOutput(videoOutput)
        }
        // Añadir o quitar una salida reconstruye el pipeline: se reafirma el bloqueo óptico.
        if let d = device, let p = locked { try? apply(p, to: d) }
    }

    // MARK: - Utilidades

    private func onQueue<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            queue.async {
                do { cont.resume(returning: try body()) } catch { cont.resume(throwing: error) }
            }
        }
    }

    static func maxDims(_ f: AVCaptureDevice.Format) -> CMVideoDimensions {
        f.supportedMaxPhotoDimensions.max { area($0) < area($1) } ?? f.formatDescription.dimensions
    }

    static func area(_ d: CMVideoDimensions) -> Int { Int(d.width) * Int(d.height) }

    static func pixelSize(_ d: CMVideoDimensions) -> PixelSize { PixelSize(width: Int(d.width), height: Int(d.height)) }

    static func bestDepthFormat(_ f: AVCaptureDevice.Format) -> AVCaptureDevice.Format? {
        let float32 = f.supportedDepthDataFormats.filter {
            CMFormatDescriptionGetMediaSubType($0.formatDescription) == kCVPixelFormatType_DepthFloat32
        }
        return (float32.isEmpty ? f.supportedDepthDataFormats : float32)
            .max { area($0.formatDescription.dimensions) < area($1.formatDescription.dimensions) }
    }

    static func modelIdentifier() -> String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}

extension CameraController: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard CMTimeSubtract(time, lastPreviewTime) >= Self.previewInterval || time < lastPreviewTime,
              let handler = previewLock.withLock({ previewHandler }),
              let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastPreviewTime = time
        let image = CIImage(cvPixelBuffer: buffer)
        let scale = min(1, Self.previewLongSide / max(image.extent.width, image.extent.height))
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cg = ciContext.createCGImage(scaled, from: scaled.extent.integral) else { return }
        handler(cg)
    }
}

/// Delegado de una captura; se mantiene vivo hasta `didFinishCaptureFor`.
private final class PhotoProcessor: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    private var continuation: CheckedContinuation<CapturedPhoto, any Error>?
    private let lock = NSLock()
    private let onFinish: (Int64) -> Void
    private var result: CapturedPhoto?
    private var error: (any Error)?

    init(continuation: CheckedContinuation<CapturedPhoto, any Error>, onFinish: @escaping (Int64) -> Void) {
        self.continuation = continuation
        self.onFinish = onFinish
    }

    /// Contesta una sola vez: la cámara y el tope de tiempo pueden coincidir.
    private func answer(_ outcome: Result<CapturedPhoto, any Error>) -> Bool {
        let waiting = lock.withLock { defer { continuation = nil }; return continuation }
        waiting?.resume(with: outcome)
        return waiting != nil
    }

    func giveUp() -> Bool { answer(.failure(CameraError.captureFailed("la cámara no ha contestado; repite la foto"))) }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: (any Error)?) {
        if let error { self.error = error; return }
        guard let data = photo.fileDataRepresentation() else {
            self.error = CameraError.captureFailed("sin datos de imagen")
            return
        }
        let raw = (photo.metadata[kCGImagePropertyOrientation as String] as? NSNumber)?.uint32Value ?? 6
        let orientation = CGImagePropertyOrientation(rawValue: raw) ?? .right
        let dims = photo.isRawPhoto ? photo.resolvedSettings.rawPhotoDimensions : photo.resolvedSettings.photoDimensions
        let rotated = [.left, .right, .leftMirrored, .rightMirrored].contains(orientation)
        var depth: CapturedDepth?
        if let depthData = photo.depthData {
            let processed = DepthCapture.process(depthData, exifOrientation: orientation)
            depth = CapturedDepth(storage: .buffer(processed.depth), intrinsics: processed.intrinsics, accuracy: processed.accuracy)
        }
        result = CapturedPhoto(
            fileData: data,
            fileExtension: photo.isRawPhoto ? "dng" : "heic",
            preview: photo.previewPixelBuffer,
            depth: depth,
            uprightSize: rotated ? PixelSize(width: Int(dims.height), height: Int(dims.width))
                : PixelSize(width: Int(dims.width), height: Int(dims.height)),
            intrinsics: depth?.intrinsics,
            exposureSeconds: ((photo.metadata[kCGImagePropertyExifDictionary as String] as? [String: Any])?[
                kCGImagePropertyExifExposureTime as String] as? NSNumber)?.doubleValue
        )
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: (any Error)?) {
        _ = answer(result.map { .success($0) } ?? .failure(error ?? self.error ?? CameraError.captureFailed("sin resultado")))
        onFinish(resolvedSettings.uniqueID)
    }
}
