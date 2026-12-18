@preconcurrency import AVFoundation
import CoreImage
import ImageIO
import ScanCore

/// Foto capturada lista para guardar.
struct CapturedPhoto: @unchecked Sendable {
    var fileData: Data
    var isRAW: Bool
    /// BGRA reducido (~1024 px) para la puntuación de nitidez en vivo.
    var preview: CVPixelBuffer?
    var depthData: AVDepthData?
    /// Dimensiones del sensor (sin girar).
    var sensorDimensions: PixelSize
    var orientation: CGImagePropertyOrientation

    var uprightSize: PixelSize {
        switch orientation {
        case .left, .right, .leftMirrored, .rightMirrored:
            PixelSize(width: sensorDimensions.height, height: sensorDimensions.width)
        default:
            sensorDimensions
        }
    }
}

enum CameraError: LocalizedError {
    case noCamera
    case notAuthorized
    case configuration(String)
    case captureFailed(String)

    var errorDescription: String? {
        switch self {
        case .noCamera: "No hay cámara trasera disponible"
        case .notAuthorized: "Sin permiso de cámara: actívalo en Ajustes"
        case .configuration(let m): "No se pudo configurar la cámara: \(m)"
        case .captureFailed(let m): "La captura falló: \(m)"
        }
    }
}

/// Cliente de captura determinista.
///
/// - Sin LiDAR (iPhone 15 Plus): solo `builtInWideAngleCamera` física (26 mm). Nunca un dispositivo virtual
///   multicámara: cambiaría de lente y bloquearía el control manual.
/// - Con LiDAR (modo combinado): `builtInLiDARDepthCamera`, que usa la misma gran angular más el sensor LiDAR.
///   Si el formato de 48 MP admite profundidad, cada foto la trae (`perPhoto`); si no, se alterna (`alternating`).
final class CameraController: NSObject, @unchecked Sendable {
    enum DepthSupport: Sendable, Equatable {
        case none
        case perPhoto
        case alternating
    }

    struct Configuration: Sendable {
        var depthSupport: DepthSupport
        var deviceType: String
        var highResDimensions: PixelSize
        var depthShotDimensions: PixelSize?
        var bayerRAWAvailable: Bool
        var manualFocus: Bool
        var manualExposure: Bool
    }

    let session = AVCaptureSession()
    private let photoOutput = AVCapturePhotoOutput()
    private let queue = DispatchQueue(label: "scanit.camera")
    private var device: AVCaptureDevice?
    private var highResFormat: AVCaptureDevice.Format?
    private var depthFormat: AVCaptureDevice.Format?
    private var locked: LockedCameraParameters?
    private var processors: [Int64: PhotoProcessor] = [:]
    private(set) var configuration: Configuration?

    static var hasLiDAR: Bool {
        AVCaptureDevice.default(.builtInLiDARDepthCamera, for: .video, position: .back) != nil
    }

    static func requestAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: true
        case .notDetermined: await AVCaptureDevice.requestAccess(for: .video)
        default: false
        }
    }

    // MARK: - Configuración

    func configure(useLiDAR: Bool) async throws -> Configuration {
        try await onQueue { try self.configureOnQueue(useLiDAR: useLiDAR) }
    }

    private func configureOnQueue(useLiDAR: Bool) throws -> Configuration {
        let lidar = useLiDAR ? AVCaptureDevice.default(.builtInLiDARDepthCamera, for: .video, position: .back) : nil
        guard let device = lidar ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
            throw CameraError.noCamera
        }
        self.device = device
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.inputs.forEach { session.removeInput($0) }
        session.outputs.forEach { session.removeOutput($0) }

        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input), session.canAddOutput(photoOutput) else {
            throw CameraError.configuration("entrada o salida no compatibles")
        }
        session.addInput(input)
        session.addOutput(photoOutput)

        let fullRange = device.formats.filter {
            CMFormatDescriptionGetMediaSubType($0.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        }
        let candidates = fullRange.isEmpty ? device.formats : fullRange
        guard let high = candidates.max(by: { Self.area(Self.maxDims($0)) < Self.area(Self.maxDims($1)) }) else {
            throw CameraError.configuration("sin formatos")
        }
        let withDepth = candidates
            .filter { !$0.supportedDepthDataFormats.isEmpty }
            .max(by: { Self.area(Self.maxDims($0)) < Self.area(Self.maxDims($1)) })

        var support: DepthSupport = .none
        var active = high
        if lidar != nil, let withDepth {
            if Self.area(Self.maxDims(withDepth)) >= Self.area(Self.maxDims(high)) {
                active = withDepth
                support = .perPhoto
            } else {
                support = .alternating
            }
            depthFormat = withDepth
        }
        highResFormat = active

        try device.lockForConfiguration()
        device.activeFormat = active
        if support == .perPhoto { device.activeDepthDataFormat = Self.bestDepthFormat(active) }
        device.unlockForConfiguration()

        photoOutput.maxPhotoQualityPrioritization = .quality
        photoOutput.maxPhotoDimensions = Self.maxDims(active)
        if support == .perPhoto {
            if photoOutput.isDepthDataDeliverySupported {
                photoOutput.isDepthDataDeliveryEnabled = true
            } else {
                support = depthFormat == nil ? .none : .alternating
            }
        }
        if let c = photoOutput.connection(with: .video), c.isVideoRotationAngleSupported(90) {
            c.videoRotationAngle = 90 // la app trabaja en vertical: las fotos llevan EXIF 6
        }

        let config = Configuration(
            depthSupport: support,
            deviceType: device.deviceType.rawValue,
            highResDimensions: Self.pixelSize(Self.maxDims(active)),
            depthShotDimensions: support == .alternating ? depthFormat.map { Self.pixelSize(Self.maxDims($0)) } : nil,
            bayerRAWAvailable: photoOutput.availableRawPhotoPixelFormatTypes.contains { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) },
            manualFocus: device.isLockingFocusWithCustomLensPositionSupported,
            manualExposure: device.isExposureModeSupported(.custom)
        )
        configuration = config
        return config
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
                photoDimensions: Self.pixelSize(self.photoOutput.maxPhotoDimensions),
                focalLength35mmEquivalent: nil
            )
            try self.apply(params, to: d)
            self.locked = params
            return params
        }
    }

    func unlockOptics() {
        queue.async {
            guard let d = self.device, (try? d.lockForConfiguration()) != nil else { return }
            if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
            if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
            if d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { d.whiteBalanceMode = .continuousAutoWhiteBalance }
            d.unlockForConfiguration()
            self.locked = nil
        }
    }

    private func apply(_ p: LockedCameraParameters, to d: AVCaptureDevice) throws {
        try d.lockForConfiguration()
        defer { d.unlockForConfiguration() }
        if d.isLockingFocusWithCustomLensPositionSupported {
            d.setFocusModeLocked(lensPosition: p.lensPosition)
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
        if d.isWhiteBalanceModeSupported(.locked) {
            let maxGain = d.maxWhiteBalanceGain
            func clamp(_ g: Float) -> Float { min(max(g, 1), maxGain) }
            d.setWhiteBalanceModeLocked(with: AVCaptureDevice.WhiteBalanceGains(
                redGain: clamp(p.whiteBalanceGains.red), greenGain: clamp(p.whiteBalanceGains.green), blueGain: clamp(p.whiteBalanceGains.blue)))
        }
    }

    // MARK: - Captura

    /// - Parameters:
    ///   - mode: HEIF 48 MP o Bayer RAW 12 MP.
    ///   - depthShot: pedir profundidad LiDAR. En modo `alternating` reconfigura temporalmente al formato con profundidad.
    func capture(mode: CaptureMode, depthShot: Bool) async throws -> CapturedPhoto {
        let support = configuration?.depthSupport ?? .none
        let switchFormat = depthShot && support == .alternating
        if switchFormat { try await switchTo(depth: true) }
        do {
            let photo = try await captureOnce(mode: depthShot ? .heif48 : mode, depth: depthShot && support != .none)
            if switchFormat { try await switchTo(depth: false) }
            return photo
        } catch {
            if switchFormat { try? await switchTo(depth: false) }
            throw error
        }
    }

    private func switchTo(depth: Bool) async throws {
        try await onQueue {
            guard let d = self.device, let target = depth ? self.depthFormat : self.highResFormat else { return }
            self.session.beginConfiguration()
            defer { self.session.commitConfiguration() }
            try d.lockForConfiguration()
            d.activeFormat = target
            d.activeDepthDataFormat = depth ? Self.bestDepthFormat(target) : nil
            d.unlockForConfiguration()
            self.photoOutput.maxPhotoDimensions = Self.maxDims(target)
            self.photoOutput.isDepthDataDeliveryEnabled = depth && self.photoOutput.isDepthDataDeliverySupported
            // Cambiar de formato restablece la exposición: se vuelve a aplicar el bloqueo.
            if let p = self.locked { try self.apply(p, to: d) }
        }
        try await Task.sleep(for: .milliseconds(350)) // deja estabilizar el pipeline antes de disparar
    }

    private func captureOnce(mode: CaptureMode, depth: Bool) async throws -> CapturedPhoto {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<CapturedPhoto, any Error>) in
            queue.async {
                let settings = self.makeSettings(mode: mode, depth: depth)
                let processor = PhotoProcessor(continuation: cont, isRAW: mode == .bayerRaw12 && settings.rawPhotoPixelFormatType != 0) { [weak self] id in
                    self?.queue.async { self?.processors[id] = nil }
                }
                self.processors[settings.uniqueID] = processor
                self.photoOutput.capturePhoto(with: settings, delegate: processor)
            }
        }
    }

    private func makeSettings(mode: CaptureMode, depth: Bool) -> AVCapturePhotoSettings {
        let settings: AVCapturePhotoSettings
        if mode == .bayerRaw12,
           let raw = photoOutput.availableRawPhotoPixelFormatTypes.first(where: { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }) {
            settings = AVCapturePhotoSettings(rawPixelFormatType: raw)
            // El Bayer RAW del 15 Plus es de 12 MP: se pide el mayor tamaño soportado que no pase de ~12 MP.
            let dims = device?.activeFormat.supportedMaxPhotoDimensions
                .filter { Int($0.width) * Int($0.height) <= 12_500_000 }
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

/// Delegado de una captura; se mantiene vivo hasta `didFinishCaptureFor`.
private final class PhotoProcessor: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    private var continuation: CheckedContinuation<CapturedPhoto, any Error>?
    private let isRAW: Bool
    private let onFinish: (Int64) -> Void
    private var result: CapturedPhoto?
    private var error: (any Error)?

    init(continuation: CheckedContinuation<CapturedPhoto, any Error>, isRAW: Bool, onFinish: @escaping (Int64) -> Void) {
        self.continuation = continuation
        self.isRAW = isRAW
        self.onFinish = onFinish
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: (any Error)?) {
        if let error { self.error = error; return }
        guard let data = photo.fileDataRepresentation() else {
            self.error = CameraError.captureFailed("sin datos de imagen")
            return
        }
        let raw = (photo.metadata[kCGImagePropertyOrientation as String] as? NSNumber)?.uint32Value ?? 6
        let dims = photo.isRawPhoto ? photo.resolvedSettings.rawPhotoDimensions : photo.resolvedSettings.photoDimensions
        result = CapturedPhoto(
            fileData: data,
            isRAW: photo.isRawPhoto,
            preview: photo.previewPixelBuffer,
            depthData: photo.depthData,
            sensorDimensions: PixelSize(width: Int(dims.width), height: Int(dims.height)),
            orientation: CGImagePropertyOrientation(rawValue: raw) ?? .right
        )
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: (any Error)?) {
        if let result {
            continuation?.resume(returning: result)
        } else {
            continuation?.resume(throwing: error ?? self.error ?? CameraError.captureFailed("sin resultado"))
        }
        continuation = nil
        onFinish(resolvedSettings.uniqueID)
    }
}
