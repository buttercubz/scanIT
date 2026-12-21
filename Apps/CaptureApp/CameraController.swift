@preconcurrency import AVFoundation
import CoreImage
import ImageIO
import ScanCore

/// Deterministic capture client on top of AVFoundation.
///
/// - Without LiDAR (iPhone 15 Plus): only the physical `builtInWideAngleCamera` (26 mm). Never a virtual multi-camera
///   device: it would switch lenses and block manual control.
/// - With LiDAR (combined mode): `builtInLiDARDepthCamera`, which uses the same wide-angle camera plus the LiDAR sensor. If
///   the output supports depth at 48 MP, every photo carries it (`perPhoto`). If it only supports it at a smaller size (or
///   in another format), LiDAR shots are interleaved (`alternating`).
final class CameraController: NSObject, CameraSource, @unchecked Sendable {
    /// Format and photo size for one kind of shot.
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

    // Preview for the live link (only on `videoQueue`, except the handler, protected by `previewLock`).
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

    /// The active camera is the front one (TrueDepth).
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
        // After an interruption (a call, another app using the camera) or a restart of the media services, the optical lock
        // may be lost: it is applied again as soon as the session restarts.
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVCaptureSession.didStartRunningNotification, object: session, queue: nil) { [weak self] _ in
            self?.reapplyLock()
        })
        observers.append(center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] note in
            guard let self, let error = note.userInfo?[AVCaptureSessionErrorKey] as? AVError, error.code == .mediaServicesWereReset else { return }
            self.start()
        })
        // Without these notices, the preview froze with no explanation when another app took the camera.
        observers.append(center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil) { [weak self] note in
            let raw = (note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? NSNumber)?.intValue
            let text: String
            switch raw.flatMap(AVCaptureSession.InterruptionReason.init(rawValue:)) {
            case .videoDeviceInUseByAnotherClient?: text = "Another app is using the camera"
            case .videoDeviceNotAvailableWithMultipleForegroundApps?: text = "The camera isn't available with several apps on screen"
            case .videoDeviceNotAvailableDueToSystemPressure?: text = "The iPhone is too hot: the camera has paused"
            default: text = "The camera was interrupted"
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

    // MARK: - Configuration

    func configure(useLiDAR: Bool, useStereo: Bool, useTrueDepth: Bool) async throws -> CameraConfiguration {
        try await onQueue { try self.configureOnQueue(useLiDAR: useLiDAR, useStereo: useStereo, useTrueDepth: useTrueDepth) }
    }

    private func configureOnQueue(useLiDAR: Bool, useStereo: Bool, useTrueDepth: Bool) throws -> CameraConfiguration {
        // TrueDepth (the Face ID front camera): infrared structured light, depth in meters from 20 to 50 cm.
        let trueDepth = useTrueDepth ? AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front) : nil
        let lidar = trueDepth == nil && useLiDAR ? AVCaptureDevice.default(.builtInLiDARDepthCamera, for: .video, position: .back) : nil
        // Without LiDAR: the dual camera (main + wide-angle) computes depth from disparity, like Portrait mode.
        let stereo = trueDepth == nil && lidar == nil && useStereo
            ? AVCaptureDevice.default(.builtInDualWideCamera, for: .video, position: .back) : nil
        guard let device = trueDepth ?? lidar ?? stereo ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
            throw CameraError.noCamera
        }
        isFront = trueDepth != nil
        let depthDevice = trueDepth ?? lidar ?? stereo
        self.device = device
        locked = nil
        // Heat: the camera lowers quality or stops; warn before that happens.
        pressureObservation = device.observe(\.systemPressureState, options: [.new]) { [weak self] device, _ in
            let level = device.systemPressureState.level
            if level == .serious || level == .critical { self?.report(.overheating) }
        }

        let fullRange = device.formats.filter {
            CMFormatDescriptionGetMediaSubType($0.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        }
        let candidates = fullRange.isEmpty ? device.formats : fullRange
        guard let high = candidates.max(by: { Self.area(Self.maxDims($0)) < Self.area(Self.maxDims($1)) }) else {
            throw CameraError.configuration("no formats")
        }
        var highPlan = ShotPlan(format: high, dimensions: Self.maxDims(high))

        // 1. Inputs, outputs and maximum-resolution format.
        session.beginConfiguration()
        do {
            session.inputs.forEach { session.removeInput($0) }
            session.outputs.forEach { session.removeOutput($0) }
            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input), session.canAddOutput(photoOutput) else {
                throw CameraError.configuration("input or output not supported")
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

        // 2. At what photo size does the output support LiDAR depth? Try from largest to smallest, first in the 48 MP
        //    format and, failing that, in the largest format with depth.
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

        // TrueDepth: those photos are worth their depth (the detail comes from the normal scan with the rear camera), so
        // all of them carry it, at the largest size that supports it, instead of one in three.
        if trueDepth != nil, support == .alternating, let depthPlan {
            highPlan = depthPlan
            support = .perPhoto
        }

        // 3. Final state: maximum resolution; depth stays enabled only if every photo carries it.
        session.beginConfiguration()
        do {
            try activate(highPlan, depth: support == .perPhoto, on: device)
        } catch {
            session.commitConfiguration()
            throw error
        }
        if let c = photoOutput.connection(with: .video), c.isVideoRotationAngleSupported(90) {
            c.videoRotationAngle = 90 // the app works in portrait: photos carry EXIF 6
        }
        // The front camera delivers mirrored photos by default: a mirrored photo is a different part (its mirror image) and
        // would not merge with the rear camera's photos.
        if let c = photoOutput.connection(with: .video), c.isVideoMirroringSupported {
            c.automaticallyAdjustsVideoMirroring = false
            c.isVideoMirrored = false
        }
        // The dual camera starts on the wide-angle (0.5×): switch to the main one (1×), which is the one that gives detail;
        // the wide-angle still serves as the second camera for depth.
        if stereo != nil, let wide = device.virtualDeviceSwitchOverVideoZoomFactors.first, (try? device.lockForConfiguration()) != nil {
            device.videoZoomFactor = CGFloat(truncating: wide)
            device.unlockForConfiguration()
        }
        session.commitConfiguration()
        // `isDepthDataDeliverySupported` only reflects what has been committed: if inside the transaction it still said no,
        // try again with the format already active.
        if support == .perPhoto, !photoOutput.isDepthDataDeliveryEnabled, photoOutput.isDepthDataDeliverySupported {
            session.beginConfiguration()
            photoOutput.isDepthDataDeliveryEnabled = true
            session.commitConfiguration()
        }
        if support == .perPhoto, !photoOutput.isDepthDataDeliveryEnabled {
            // The output did not manage to enable depth at 48 MP: alternate with the size that did work.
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

    /// Applies format, maximum photo size and depth delivery. Call between `begin/commitConfiguration`.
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

    /// Largest photo size of the active format with which the output supports depth. `isDepthDataDeliverySupported`
    /// reflects the already committed configuration, so each attempt is a transaction.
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

    /// Automatic focus and exposure at the tapped point (before locking).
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

    /// Exposure and focus on the center (the part), not on the whole scene: a dark part on the white sheet came out almost
    /// black (blower: brightness 31 out of 255).
    func meterCenter() async {
        focus(at: CGPoint(x: 0.5, y: 0.5))
        try? await Task.sleep(for: .milliseconds(250))
        for _ in 0..<12 {
            let busy = (try? await onQueue { self.device.map { $0.isAdjustingExposure || $0.isAdjustingFocus } ?? false }) ?? false
            if !busy { return }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Before each photo: if the locked exposure was lost (the camera went back to automatic when the link's video output
    /// was added, after an interruption…), it is applied again. In a real TrueDepth scan all 100 photos came out at 1/24 s
    /// with the ISO changing and nothing warned about it.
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

    /// Full optical lock with the current values: focus (lensPosition), exposure (duration + ISO) and white balance. That
    /// way intrinsics and color do not change between shots.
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
                // Horizontal field of view of the format → equivalent focal length (36 mm wide), with the zoom: on the dual
                // camera the format is the wide-angle's and photos are taken with the main one (2×).
                focalLength35mmEquivalent: d.activeFormat.videoFieldOfView > 0
                    ? Float(18 / tan(Double(d.activeFormat.videoFieldOfView) * .pi / 360) * Double(d.videoZoomFactor)) : nil
            )
            var locked = params
            // Front camera (TrueDepth): it is held reversed and shakes more. Exposure of 1/100 s at most, raising the ISO
            // so the photo stays just as bright: sharp even if the hand is not perfectly still. Infrared depth does not
            // depend on this.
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
        // The dual camera ("Stereo") is a virtual device: it does not allow locking white balance with specific gains and
        // it threw an exception that closed the app. So it is locked as it is (same color in all photos).
        if d.isLockingWhiteBalanceWithCustomDeviceGainsSupported {
            let maxGain = d.maxWhiteBalanceGain
            func clamp(_ g: Float) -> Float { g.isFinite ? min(max(g, 1), maxGain) : 1 }
            d.setWhiteBalanceModeLocked(with: AVCaptureDevice.WhiteBalanceGains(
                redGain: clamp(p.whiteBalanceGains.red), greenGain: clamp(p.whiteBalanceGains.green), blueGain: clamp(p.whiteBalanceGains.blue)))
        } else if d.isWhiteBalanceModeSupported(.locked) {
            d.whiteBalanceMode = .locked
        }
    }

    // MARK: - Capture

    /// - Parameters:
    ///   - mode: HEIF 48 MP or Bayer RAW 12 MP.
    ///   - depthShot: request LiDAR depth. In `alternating` mode it temporarily reconfigures the output.
    func capture(mode: CaptureMode, depthShot: Bool) async throws -> CapturedPhoto {
        let wantsDepth = depthShot && depthSupport != .none
        let switching = wantsDepth && depthSupport == .alternating
        if switching { try await switchTo(depth: true) }
        await ensureLock()
        do {
            // Bayer RAW carries no depth: a LiDAR shot is always HEIF.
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
            // Changing the format resets the exposure: the lock is applied again.
            if formatChanged, let p = self.locked { try self.apply(p, to: d) }
        }
        try await Task.sleep(for: .milliseconds(350)) // let the pipeline settle before shooting
    }

    private func captureOnce(mode: CaptureMode, depth: Bool) async throws -> CapturedPhoto {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<CapturedPhoto, any Error>) in
            queue.async { [self] in
                guard session.isRunning, photoOutput.connection(with: .video) != nil else {
                    cont.resume(throwing: CameraError.captureFailed("the camera isn't running"))
                    return
                }
                let settings = makeSettings(mode: mode, depth: depth)
                let processor = PhotoProcessor(continuation: cont) { [weak self] id in
                    guard let self else { return }
                    self.queue.async { self.processors[id] = nil }
                }
                processors[settings.uniqueID] = processor
                photoOutput.capturePhoto(with: settings, delegate: processor)
                // If the camera service restarts or a call comes in mid-shot, it may never answer: without a limit, the
                // scan kept waiting for that photo forever. The slowest one (48 MP) takes about 3 s. Weak: otherwise, every
                // photo already taken (tens of MB) would stay in memory until its limit expired.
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
            // AVFoundation rule: with Bayer RAW the prioritization must be `.speed`; with any other, `capturePhoto` throws
            // an exception.
            settings.photoQualityPrioritization = .speed
            // Bayer RAW on the 15 Plus is 12 MP: request the largest supported size that does not exceed ~12 MP.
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
        // Flash always off: the .on mode can force a refocus even with focus locked.
        if photoOutput.supportedFlashModes.contains(.off) { settings.flashMode = .off }
        if depth, photoOutput.isDepthDataDeliveryEnabled {
            settings.isDepthDataDeliveryEnabled = true
            settings.isDepthDataFiltered = false // LiDAR without hole filling: the Mac discards outliers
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

    // MARK: - Preview for the live link

    func setPreviewHandler(_ handler: (@Sendable (CGImage) -> Void)?) {
        previewLock.withLock { previewHandler = handler }
        queue.async { self.attachVideoOutputIfNeeded() }
    }

    /// The video output only exists while someone is listening: without a link to the Mac, the camera is left exactly as if
    /// this feature did not exist.
    private func attachVideoOutputIfNeeded() {
        let wanted = previewLock.withLock { previewHandler != nil }
        let attached = session.outputs.contains(videoOutput)
        guard wanted != attached, !session.inputs.isEmpty else { return }
        session.beginConfiguration()
        defer {
            session.commitConfiguration()
            // Changing the outputs can set exposure back to automatic.
            reapplyLock()
        }
        if wanted {
            guard session.canAddOutput(videoOutput) else { return }
            session.addOutput(videoOutput)
            videoOutput.alwaysDiscardsLateVideoFrames = true
            // Screen-sized buffers, not the format's 12 MP: more than enough for a 640 px view.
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
        // Adding or removing an output rebuilds the pipeline: the optical lock is reasserted.
        if let d = device, let p = locked { try? apply(p, to: d) }
    }

    // MARK: - Utilities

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

/// Delegate of one capture; kept alive until `didFinishCaptureFor`.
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

    /// Answers only once: the camera and the timeout may coincide.
    private func answer(_ outcome: Result<CapturedPhoto, any Error>) -> Bool {
        let waiting = lock.withLock { defer { continuation = nil }; return continuation }
        waiting?.resume(with: outcome)
        return waiting != nil
    }

    func giveUp() -> Bool { answer(.failure(CameraError.captureFailed("the camera didn't respond; retake the photo"))) }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: (any Error)?) {
        if let error { self.error = error; return }
        guard let data = photo.fileDataRepresentation() else {
            self.error = CameraError.captureFailed("no image data")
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
        _ = answer(result.map { .success($0) } ?? .failure(error ?? self.error ?? CameraError.captureFailed("no result")))
        onFinish(resolvedSettings.uniqueID)
    }
}
