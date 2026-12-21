import CoreMotion
import Foundation
import ImageIO
import Network
import Observation
import ScanCore
import UIKit
import UniformTypeIdentifiers

/// Device gravity, heading and stillness, sampled at the instant of the shot.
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

    /// `frontCamera`: photos are taken with the front camera (TrueDepth), which looks out from the screen side.
    func snapshot(frontCamera: Bool = false) -> MotionSnapshot? {
        guard let m = lock.withLock({ latest }) else { return nil }
        let r = m.attitude.rotationMatrix
        let g = SIMD3(m.gravity.x, m.gravity.y, m.gravity.z)
        // The heading does not come from `attitude.yaw`: with the phone upright that angle is undefined.
        guard let h = DeviceHeading.compute(rows: (SIMD3(r.m11, r.m12, r.m13), SIMD3(r.m21, r.m22, r.m23), SIMD3(r.m31, r.m32, r.m33)),
                                            gravity: g, frontCamera: frontCamera) else { return nil }
        let w = m.rotationRate, a = m.userAcceleration
        return MotionSnapshot(gravity: Vector3(x: g.x, y: g.y, z: g.z), headingDegrees: h.headingDegrees,
                              elevationDegrees: h.elevationDegrees,
                              rotationRate: (w.x * w.x + w.y * w.y + w.z * w.z).squareRoot(),
                              acceleration: (a.x * a.x + a.y * a.y + a.z * a.z).squareRoot())
    }
}

/// Part masks one at a time: two 48 MP photos decoding at once are enough for iOS to kill the app for memory on a 6 GB
/// iPhone.
final class MaskWorker: Sendable {
    struct Job: Sendable {
        var sessionID: UUID
        var folder: SessionFolder
        var index: Int
        var frameSHA: String
        var frameURL: URL
        var maskPath: String
        /// Where the part is expected in the photo (guided capture) and whether to look for the sheet.
        var hint = PartSegmenter.Hint()
        var findSheet = false
        /// Also check whether the lens is dirty (while at it: the photo is already decoded).
        var checkLens = false
        var front = false
    }

    private let continuation: AsyncStream<Job>.Continuation

    init(onLens: @escaping @Sendable (Job, Float) async -> Void, onMask: @escaping @Sendable (Job, CGImage, LiveObjectMask) async -> Void,
         onDone: @escaping @Sendable (Job, Result<String?, any Error>) async -> Void) {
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
                    await onMask(job, image, mask)
                } catch {
                    await onDone(job, .failure(error))
                }
            }
        }
    }

    func enqueue(_ job: Job) { continuation.yield(job) }
}

/// Takes the preview frames to the live link, off the main thread.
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

/// State of the capture app.
@MainActor
@Observable
final class CaptureModel {
    // MARK: Camera
    let camera: any CameraSource
    let motion = MotionSampler()
    private let scorer = try? SharpnessScorer(analysisLongSide: 1024)
    var cameraConfig: CameraConfiguration?
    var cameraError: String?
    let hasLiDAR: Bool
    var useLiDAR: Bool
    /// Without LiDAR: dual-camera depth in manual mode (to check the scale).
    let hasStereo: Bool
    var useStereo: Bool = UserDefaults.standard.bool(forKey: "useStereoDepth") {
        didSet { UserDefaults.standard.set(useStereo, forKey: "useStereoDepth") }
    }
    /// Face ID front camera with its infrared (metric) depth in manual mode.
    let hasTrueDepth: Bool
    var useTrueDepth: Bool = UserDefaults.standard.bool(forKey: "useTrueDepth") {
        didSet { UserDefaults.standard.set(useTrueDepth, forKey: "useTrueDepth") }
    }

    /// Depth source of the current manual photos.
    var activeDepthSource: DepthSource {
        if frontPassActive { return .truedepth }
        // The choice of the front camera belongs to manual mode: dome photos come from the rear camera. The photos the Mac
        // asks for are taken with the usual camera, without depth: they only have to look good.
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
    /// Preview when there is no AVFoundation layer (simulated camera).
    var simulatedPreview: CGImage?

    // MARK: Current session
    var folder: SessionFolder?
    private(set) var manifest: SessionManifest?
    var ring: CaptureRing = .low {
        didSet { camera.setRing(ring) }
    }
    var message: String?
    var messageIsWarning = false
    /// How often a shot with depth is taken in alternating mode.
    var alternatingEvery = 3
    var live: MotionSnapshot?
    /// Shoots on its own when the phone is still in a direction without a photo.
    var autoShutterEnabled = false {
        didSet { if autoShutterEnabled, !oldValue { autoShutterArmedAt = ProcessInfo.processInfo.systemUptime } }
    }
    /// When AUTO was turned on. In free shooting the first photo waits a few seconds: when you turn it on the front camera
    /// is looking at you, and you need time to turn the screen toward the part.
    private var autoShutterArmedAt: TimeInterval = 0
    static let freeStartDelay: TimeInterval = 3
    /// Progress (0…1) of the automatic shot wait.
    var autoShutterProgress = 0.0
    private var autoShutter = AutoShutter()
    private var ringFollower = RingFollower()
    private let selectionHaptic = UISelectionFeedbackGenerator()
    private let warningHaptic = UINotificationFeedbackGenerator()
    private let shotHaptic = UIImpactFeedbackGenerator(style: .rigid)
    /// Soft tap on entering a view without a photo (free shooting): this is the moment to stop.
    private let newViewHaptic = UIImpactFeedbackGenerator(style: .soft)
    private var lastFreeCovered = true
    /// The configured camera is the front one (TrueDepth).
    private(set) var cameraIsFront = false
    /// Settings from the last time the optics were locked (for the session created afterwards).
    private var lockedParameters: LockedCameraParameters?
    /// Directions of the session's photos (relative heading + tilt) by ring group, for free shooting: the flipped pass sees
    /// another face of the part and the detail ring looks up close, so each is only compared with its own.
    private var viewDirections: [Int: [SIMD3<Double>]] = [:]
    /// The front camera's ones apart: its views are not compared with the dome's.
    private static func viewGroup(_ ring: CaptureRing, front: Bool) -> Int { (front ? 10 : 0) + (ring == .flipped ? 1 : ring == .detail ? 2 : 0) }
    private var currentViews: [SIMD3<Double>] { viewDirections[Self.viewGroup(ring, front: cameraIsFront), default: []] }

    /// Free shooting: with TrueDepth, the screen faces the part and cannot be seen. Instead of rings and sectors, AUTO
    /// shoots every time the phone stops on a view more than 20° away from all the photos taken (`FreeViews`); the ring
    /// follows the tilt only to label the photos.
    var freeCapture: Bool { frontPassActive || requestCapture == nil && captureStyle == .manual && (cameraIsFront || Self.forceFreeCapture) }
    /// TrueDepth pass within a guided scan: the photo camera (front) is open and ARKit is stopped.
    private(set) var frontPassActive = false
    /// First photo of the running TrueDepth batch: when the pass is resumed, the heading starts from zero and the previous
    /// batch's views cannot be compared with the new ones. Counting them, "Complete TrueDepth" never shot.
    @ObservationIgnored private var frontFirstIndex = 0
    /// Photos discarded at the start of the batch for not having the part in front.
    @ObservationIgnored private var frontMisses = 0
    /// Photos that came out with an exposure other than the locked one (in this pass).
    private(set) var exposureLostShots = 0
    /// Only for testing in the simulator (it has no TrueDepth): `-forceFreeCapture YES`.
    static let forceFreeCapture = UserDefaults.standard.bool(forKey: "forceFreeCapture")
    /// The ring follows the phone's tilt (low, 45°, top); flipped and detail are chosen by hand.
    var ringFollowsTilt = UserDefaults.standard.object(forKey: "ringFollowsTilt") as? Bool ?? true {
        didSet { UserDefaults.standard.set(ringFollowsTilt, forKey: "ringFollowsTilt") }
    }
    /// Another app has the camera (or it stopped due to heat): no shooting until it comes back.
    private(set) var cameraInterrupted = false

    // MARK: Calibration sheet
    /// The user's printed sheet, with A–B and C–D measured. Measured once, it travels with every scan.
    var sheetProfile: CalibrationSheetInfo? = CaptureModel.loadSheetProfile() {
        didSet {
            UserDefaults.standard.set(sheetProfile.flatMap { try? JSONEncoder().encode($0) }, forKey: "sheetProfile")
            // An open session also benefits from the new measurements.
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

    /// The part goes on risers: the Mac cuts at their height instead of on the paper.
    var usesRisers = UserDefaults.standard.bool(forKey: "usesRisers") {
        didSet { UserDefaults.standard.set(usesRisers, forKey: "usesRisers"); updateRisers() }
    }
    var riserHeight = UserDefaults.standard.object(forKey: "riserHeight") as? Double ?? Risers.suggestedHeight {
        didSet { UserDefaults.standard.set(riserHeight, forKey: "riserHeight"); updateRisers() }
    }
    private var raisedMillimeters: Double? { usesRisers && requestCapture == nil ? riserHeight : nil }

    /// Also for the scan that is open.
    private func updateRisers() {
        guard let folder, var manifest, manifest.raisedMillimeters != raisedMillimeters else { return }
        manifest.raisedMillimeters = raisedMillimeters
        try? folder.writeManifest(manifest)
        store(manifest)
        requestSync()
    }

    private static func loadSheetProfile() -> CalibrationSheetInfo? {
        UserDefaults.standard.data(forKey: "sheetProfile").flatMap { try? JSONDecoder().decode(CalibrationSheetInfo.self, from: $0) }
    }

    /// Size the camera gives the sheet when it does not match what is known about it (`SheetSizeCheck`).
    var calculatedSheet: CalibrationSheetInfo?
    /// Sheet measured and valid.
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

    // MARK: Capture mode
    enum CaptureStyle: String, CaseIterable, Identifiable {
        /// Guided recording with ARKit: the app shoots on its own at each point of the dome.
        case guided
        /// Photo by photo with the camera at 48 MP (or RAW) and rings chosen by hand.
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
    /// What is being used now: the photos the Mac asks for are taken with the camera, whichever mode is chosen.
    var activeStyle: CaptureStyle { requestCapture == nil ? captureStyle : .manual }

    // MARK: Photos requested by the Mac (see RequestedPhotos)
    /// Request waiting to be handled.
    var photoOffer: PhotoOffer?
    var requestCapture: RequestCapture?
    @ObservationIgnored var declinedRequest: UUID?
    /// Those already taken or declined: the Mac may send them again before finding out.
    @ObservationIgnored var answeredRequests: [UUID] = (UserDefaults.standard.stringArray(forKey: "answeredRequests") ?? []).compactMap(UUID.init) {
        didSet { UserDefaults.standard.set(answeredRequests.map(\.uuidString), forKey: "answeredRequests") }
    }
    /// "Finish" was tapped: the session stays open until it finishes uploading and another one is started.
    private(set) var scanFinished = false
    /// Last finished scan and what the Mac says about it (processing, STL ready), even if another part is already being
    /// scanned.
    var lastFinished: (id: UUID, name: String)?
    private(set) var processingNote: String?
    private(set) var processingDone = false

    static let sectorsPerRing = 24
    static let ringTargets: [CaptureRing: Int] = [.low: 40, .mid: 48, .high: 32, .flipped: 40]
    static let sessionTarget = 150...200
    /// Minimum free space to keep shooting (a 48 MP photo with depth and mask is around 15 MB).
    static let minimumFreeBytes: Int64 = 200 * 1024 * 1024

    // MARK: Mac (live link and upload)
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
            // Typing a code means wanting to pair with it, even if there was already a saved key.
            codeTypedFor = linkedMacName
            // A code different from the rejected one may be the right one: it is retried automatically.
            if rejectedPairing != nil || refusedBy != nil {
                rejectedPairing = nil
                refusedBy = nil
                autoConnect()
            }
        }
    }
    /// Mac and code that that Mac rejected. It does not reconnect on its own with them: each failed attempt counts toward
    /// the Mac's pause, so retrying in a loop would leave it locked out. Tapping the Mac in the list does try. It is per
    /// Mac: another Mac rejecting the code does not prevent connecting to the chosen one again (before, it did, and
    /// forever).
    private var rejectedPairing: (mac: String, code: String)?
    /// The chosen Mac rejected the code that is typed in right now.
    var pairingCodeRejected: Bool { isRejected(mac: linkedMacName) }

    private func isRejected(mac: String?) -> Bool {
        guard let rejectedPairing, let mac else { return false }
        return rejectedPairing.mac == mac && rejectedPairing.code == pairingCode
    }
    // Own key that each Mac hands out when pairing, in the Keychain (see `LinkKey`): the code is only needed the first
    // time. The name of the service must not change: the saved keys would be lost.
    private static let keyService = "dev.scanit.capture.enlace"
    /// The user has typed a code for this Mac: it takes precedence over the saved key.
    private var codeTypedFor: String?
    /// This Mac does not recognize the key (a new code was generated on it): the code has to be typed again. The saved code
    /// is not tried on its own: if it were another computer with the same name, we would be giving it the code to guess at.
    private(set) var refusedBy: String?
    var needsNewCode: Bool { refusedBy != nil && refusedBy == linkedMacName }

    private static func savedKey(_ mac: String) -> LinkKey? {
        LinkKeychain.load(service: keyService, account: mac).flatMap { try? JSONDecoder().decode(LinkKey.self, from: $0) }
    }

    /// What to connect to this Mac with: its key or, if there is none yet, the code.
    func linkKey(for mac: String) -> LinkKey? {
        if codeTypedFor != mac, let saved = Self.savedKey(mac) { return refusedBy == mac ? nil : saved }
        return pairingCode.count == 6 ? .code(pairingCode) : nil
    }

    func isPaired(with mac: String?) -> Bool { mac.map { codeTypedFor != $0 && refusedBy != $0 && Self.savedKey($0) != nil } ?? false }

    /// Bonjour name of the chosen Mac; with it the app reconnects on its own.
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
    /// Says that ReconStudio on the linked Mac is from another version than this app.
    private(set) var versionNotice: String?

    static func versionNotice(mac: AppVersion?, mine: AppVersion? = .current) -> String? {
        let which = mac.map { " (\($0.text))" } ?? ""
        return switch AppVersion.difference(of: mac, from: mine) {
        case .older: "ReconStudio on the Mac is older than this app\(which): update it too."
        case .newer: "ReconStudio on the Mac is newer than this app\(which): update scanIT on the iPhone too."
        case nil: nil
        }
    }
    var macFeedback: LiveFeedback?
    /// The part according to the Mac's preview, with its colors, and the map of what is left to photograph.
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
    /// Sessions waiting to be uploaded to the Mac: the open one and the finished ones that are not yet complete there.
    /// Remembered across launches: a finished scan reaches the Mac even if the app is closed before it finishes uploading
    /// it.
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
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appending(path: CaptureApp.isTesting ? "Test sessions" : "Sessions", directoryHint: .isDirectory)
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

    // MARK: - Startup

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
        // The gyroscope is only needed in manual mode: in guided mode ARKit provides the pose.
        if captureStyle == .manual { motion.start() }
        autoConnect()
        watchNetwork()
        UIDevice.current.isBatteryMonitoringEnabled = true
        Task { [weak self] in
            while !Task.isCancelled {
                // Rotation and tilt only matter in manual mode and in the TrueDepth pass; in the dome ARKit handles it.
                let fast = self?.activeStyle == .manual || self?.freeCapture == true || self?.autoShutterEnabled == true
                try? await Task.sleep(for: .milliseconds(fast ? 60 : 300))
                guard let self else { return }
                self.tick()
                self.noteUsage()
            }
        }
    }

    /// Switches between the photo camera (manual) and ARKit (guided): they cannot use the camera at the same time.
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
            say("Camera ready again")
        case .overheating:
            say("The iPhone is getting hot: if the camera stops, let it cool down for a moment", warning: true)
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
            // When switching cameras with AUTO already on, the first free photo also waits.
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
        // TrueDepth: all photos with depth (if the camera does not give it at that size, it changes format on each photo).
        if activeDepthSource == .truedepth, support != .none { return .perPhoto }
        switch support {
        case .none: return nil
        // Bayer RAW carries no depth: with RAW it always alternates with HEIF shots with LiDAR.
        case .perPhoto: return captureMode == .bayerRaw12 ? .alternating : .perPhoto
        case .alternating: return .alternating
        }
    }

    /// Current motion: CoreMotion's or, in the simulator, the simulated camera's.
    private func currentMotion() -> MotionSnapshot? { camera.simulatedMotion() ?? motion.snapshot(frontCamera: cameraIsFront) }

    /// ~16 Hz loop: on-screen guide, automatic shooting and status to the Mac. Every 10 s of scanning, what the app is
    /// using. It is saved with the next photo and on finishing.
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
        usage.video = guidedVideo ?? usage.video
        usage.add(CaptureUsage.Sample(time: time, megabytes: read.megabytes, cpu: cpu, thermal: ProcessInfo.processInfo.thermalState.rawValue,
                                      battery: battery, shots: manifest.shots.count))
    }
    @ObservationIgnored private var usage = CaptureUsage()
    @ObservationIgnored var guidedVideo: String?
    @ObservationIgnored private var usageMeter = UsageMeter()
    @ObservationIgnored private var usageSession: UUID?
    @ObservationIgnored private var usageStart = 0.0
    @ObservationIgnored private var usageNext = 0.0
    private func usage(of id: UUID) -> CaptureUsage? { usageSession == id && !usage.samples.isEmpty ? usage : nil }

    private func tick() {
        let snapshot = currentMotion()
        // Published only if something visible changes: every assignment redraws the HUD.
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
        // Ring according to the tilt (manual mode): what is highlighted matches what is being photographed.
        if activeStyle == .manual && ringFollowsTilt || freeCapture, let s = snapshot,
           let next = ringFollower.update(elevation: s.elevationDegrees, time: ProcessInfo.processInfo.systemUptime, current: ring) {
            ring = next
            selectionHaptic.selectionChanged()
        }
        if autoShutterEnabled, let s = snapshot {
            let now = ProcessInfo.processInfo.systemUptime
            let sector: Int?, covered: Bool
            if frontPassActive, s.elevationDegrees > FrontPassGuide.highestLook {
                // Looking upward there is no part: it is your face while turning the phone to see the screen.
                sector = nil
                covered = false
            } else if freeCapture {
                // The "sector" is the number of photos: it changes with every saved photo, so the same view is not repeated
                // while the last one is still being saved. The first one does not need to be taken by hand (nor the session
                // created beforehand).
                let first = frontPassActive ? currentViews.isEmpty : shotCount == 0
                sector = first && now - autoShutterArmedAt < Self.freeStartDelay ? nil : shotCount
                // Without a reference heading only the first one is shot (a resumed session waits for a photo taken by
                // hand).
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

    // MARK: - Session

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

    /// The screen does not turn off while capturing or uploading; once the scan is finished and on the Mac, it does.
    private func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = isSending || manifest != nil && !(scanFinished && pendingUploads == 0)
    }

    func newSession(guided: Bool = false) throws {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm"
        let name = requestCapture.map { "Photos for “\($0.request.sessionName)”" } ?? "Part \(formatter.string(from: Date()))"
        let depth = guided ? nil : depthStrategy
        var manifest = SessionManifest(
            name: name, captureMode: captureMode,
            depthSource: depth == nil ? .none : activeDepthSource, depthStrategy: depth,
            source: "CaptureApp \(UIDevice.current.model)\(guided ? " · guided" : "")"
        )
        if guided { manifest.guided = GuidedCaptureInfo() }
        if let request = requestCapture?.request { (manifest.complements, manifest.photoRequest) = (request.sessionID, request.id) }
        // Optics locked before the first photo (still no session): its settings also go into the scan. Without this the Mac
        // did not know the focal length or focus of those photos (the 18:36 TrueDepth scan).
        if !guided, isLocked, let lockedParameters { manifest.camera = lockedParameters }
        // With the sheet measured, the Mac uses these measurements for the scale (±0.2%) without having to type them there.
        if let sheetProfile, sheetReady { manifest.calibrationSheet = sheetProfile }
        manifest.raisedMillimeters = raisedMillimeters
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
        say("New session: \(name)")
    }

    func closeSession() {
        let closing = folder
        folder = nil
        if let closing, syncQueue.contains(closing) {
            // It is no longer the open one: it is checked once more with the Mac and leaves the queue when the Mac has all
            // of it.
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
            // Automatic shooting: with a long exposure you have to be stiller so the photo does not come out blurry.
            let focalPixels = params.focalLength35mmEquivalent.map {
                Double($0) / 36 * Double(max(params.photoDimensions.width, params.photoDimensions.height))
            } ?? 0
            if freeCapture {
                autoShutter.configuration = .free(exposureSeconds: params.exposureDurationSeconds, focalPixels: focalPixels)
            } else {
                autoShutter.configuration = AutoShutter.Configuration()
                autoShutter.configuration.limitMotionBlur(exposureSeconds: params.exposureDurationSeconds, focalPixels: focalPixels)
            }
            // The scan's settings are the rear camera's: the front pass settings do not overwrite them.
            if let folder, var manifest, !frontPassActive {
                manifest.camera = params
                try folder.writeManifest(manifest)
                store(manifest)
            }
            if !frontPassActive { say("Optics locked: focus \(String(format: "%.2f", params.lensPosition)) · 1/\(Int(1 / max(params.exposureDurationSeconds, 0.0001))) s · ISO \(Int(params.iso))") }
        } catch {
            say(error.localizedDescription, warning: true)
        }
    }

    func unlockOptics() {
        camera.unlockOptics()
        isLocked = false
    }

    // MARK: - Shutter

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

    /// Shot with a physical button (volume up or down, or Camera Control): pressing it moves the phone, so it waits for the
    /// phone to settle (the same thing AUTO requires), 0.8 s at most, before taking the photo.
    func captureFromHardwareButton() async {
        guard !isCapturing, cameraConfig != nil, !scanFinished else { return }
        let limits = autoShutter.configuration
        let deadline = ProcessInfo.processInfo.systemUptime + 0.8
        try? await Task.sleep(for: .milliseconds(120)) // the click itself
        while ProcessInfo.processInfo.systemUptime < deadline {
            if let m = currentMotion(), m.rotationRate <= limits.maxRotationRate, m.acceleration <= limits.maxAcceleration { break }
            try? await Task.sleep(for: .milliseconds(40))
        }
        await capture()
    }

    func capture() async {
        guard !isCapturing, cameraConfig != nil else { return }
        guard !cameraInterrupted else { say("The camera is paused: return to scanIT or close the other app", warning: true); return }
        isCapturing = true
        let shotsBefore = shotCount
        defer {
            isCapturing = false
            // Free shooting: if the photo never got saved, the same view can be tried again.
            if freeCapture, shotCount == shotsBefore { autoShutter.allowRetry() }
        }
        do {
            if let free = Self.freeBytes(), free < Self.minimumFreeBytes {
                autoShutterEnabled = false
                say("Little space left on the iPhone (\(ByteCountFormatter.string(fromByteCount: free, countStyle: .file))): send or delete sessions", warning: true)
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
            // With the screen facing the part the viewfinder cannot be seen: as soon as the photo is taken you feel it in
            // your hand and can move on to the next view (saving it takes a bit longer).
            if freeCapture { shotHaptic.impactOccurred() }
            // The session may have been closed while the camera was processing the photo.
            guard manifest?.sessionID == sessionID else { return }
            // "Finish TrueDepth" with a photo half done: it is usually your face, and there is no longer a front camera to
            // describe it.
            guard frontPassActive == passAtShutter else { return }
            if frontPassActive, !seesPart(photo) { return }

            // Live QA with MPS (~1024 px on the GPU, a few milliseconds): if it comes out blurry, ask to retake it.
            var softWarning: String?
            if isLocked, let expected = lockedParameters?.exposureDurationSeconds, let actual = photo.exposureSeconds,
               !ExposureLock.holds(lockedSeconds: expected, photoSeconds: actual) {
                exposureLostShots += 1
                softWarning = "came out at 1/\(Int((1 / actual).rounded())) s instead of 1/\(Int((1 / expected).rounded())): locking the exposure again"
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
                say("#\(shot.index) saved, but without \(activeDepthSource.displayName) depth", warning: true)
            } else if let softWarning {
                say("#\(shot.index) saved: \(softWarning)", warning: true)
            } else {
                say("#\(shot.index) \(ringAtShutter.displayName)\(shot.depthFile != nil ? " + " + activeDepthSource.displayName : "")")
            }
            if UIAccessibility.isVoiceOverRunning {
                AccessibilityNotification.Announcement("Photo \(shot.index), \(ringAtShutter.displayName) ring").post()
            }
        } catch {
            say(error.localizedDescription, warning: true)
        }
    }

    /// Is there something at the part's distance in front of the front camera? The first photo fixes focus and exposure for
    /// the whole batch: if it was taken before aiming, all of them came out focused on the room.
    private func seesPart(_ photo: CapturedPhoto) -> Bool {
        let distance = photo.depth?.partDistance()
        if let distance, distance <= FrontPassGuide.farthest { frontMisses = 0; return true }
        let first = currentViews.isEmpty
        // Without a measurement (a black part that does not return the infrared) do not insist: the third one is accepted.
        if distance == nil, !first || frontMisses >= 2 { return true }
        frontMisses += 1
        if first { unlockOptics() }
        autoShutter.allowRetry()
        say(distance == nil ? "I can't see the part: put it in front of the screen, a hand's width away" : "Move closer: the part is far away", warning: true)
        return false
    }

    enum SharpnessVerdict: Equatable {
        case ok
        /// Blurry: retake it (the first time).
        case retry(String)
        /// Two in a row not very sharp: maybe that view really has little texture. It is saved and the Mac decides.
        case soft(String)
    }

    func sharpnessVerdict(_ photo: CapturedPhoto) -> SharpnessVerdict {
        guard let variance = sharpness(of: photo) else { return .ok }
        let sorted = sharpnessHistory.sorted()
        if sorted.count >= 5, variance < 0.5 * sorted[sorted.count / 2] {
            let percent = variance / sorted[sorted.count / 2] * 100
            if blurryInARow == 0 {
                blurryInARow = 1
                return .retry(String(format: "Blurry or out-of-focus photo (%.0f%% of normal): retake it", percent))
            }
            blurryInARow = 0
            return .soft(String(format: "looks a bit soft (%.0f%%); the Mac will review it", percent))
        }
        sharpnessHistory.append(variance)
        if sharpnessHistory.count > 40 { sharpnessHistory.removeFirst() }
        blurryInARow = 0
        return .ok
    }

    /// Saves a photo in the open session (writing and SHA-256 off the main thread), adds it to the manifest, orders its
    /// mask and uploads it to the Mac. `nil` if the session was closed in the meantime.
    /// - Parameter front: the front camera took it (the current state may have changed while it was being saved).
    private func storeShot(_ photo: CapturedPhoto, ring: CaptureRing, front: Bool, sessionID: UUID, folder: SessionFolder,
                           configure: (inout ShotRecord) -> Void,
                           update: ((inout SessionManifest) -> Void)? = nil) async throws -> ShotRecord? {
        // Index that is not reused even if a shot is undone: no late mask can end up on another photo.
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

        // The current manifest is reread: a mask may have been added in the meantime.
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
        // Even without a map: it says the photo is from the front camera (gravity and views).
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

    // MARK: - Guided capture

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

    /// Part size adjusted by hand (dome): the Mac uses it to isolate the part.
    func updateGuidedSize(pass: Int, radius: Double, height: Double) {
        guard let folder, var manifest, let i = manifest.guided?.passes.firstIndex(where: { $0.id == pass }) else { return }
        manifest.guided?.passes[i].radius = radius
        manifest.guided?.passes[i].height = height
        try? folder.writeManifest(manifest)
        store(manifest)
        requestSync()
    }

    /// Points skipped in the pass (could not be reached), for the Mac and the diagnosis.
    // MARK: TrueDepth pass

    /// Opens the front camera in the open scan (ARKit is already stopped) and starts shooting on its own.
    func enterFrontPass() async throws {
        guard folder != nil, hasTrueDepth else { throw CameraError.configuration("this iPhone has no TrueDepth camera") }
        frontPassActive = true
        do {
            cameraConfig = try await camera.configure(useLiDAR: false, useStereo: false, useTrueDepth: true)
        } catch {
            exitFrontPass()
            throw error
        }
        // "Skip" while the camera was opening: it is not left on.
        guard frontPassActive else {
            cameraConfig = nil
            camera.stop()
            throw CancellationError()
        }
        cameraIsFront = true
        isLocked = false
        exposureLostShots = 0
        // Another camera and another height: neither the dome's sharpness nor its heading serve as a reference.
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

    /// It starts shooting on its own: the first photo waits for you to turn the phone around.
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

    /// Retake dome points: their (blurry) photos stop counting.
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
        guard let folder, let sessionID = manifest?.sessionID else { throw CameraError.captureFailed("no scan is open") }
        if let free = Self.freeBytes(), free < Self.minimumFreeBytes {
            throw CameraError.captureFailed("little space left on the iPhone: send or delete sessions")
        }
        let stored = try await storeShot(shot.photo, ring: ring, front: false, sessionID: sessionID, folder: folder, configure: { s in
            s.arkit = ARKitShotPose(pass: pass, position: shot.position.vector3, forward: shot.forward.vector3,
                                    transform: shot.transform.array, tracking: shot.tracking)
            s.domeTarget = target
            // Heading around the part and downward angle of the camera, as in manual capture.
            s.yawDegrees = view.azimuthDegrees
            s.pitchDegrees = -view.elevationDegrees
        }, update: { m in
            if m.guided == nil { m.guided = GuidedCaptureInfo() }
            if let photoSize { m.guided?.photoSize = photoSize }
            if let i = m.guided?.passes.firstIndex(where: { $0.id == pass }), m.guided?.passes[i].capturedTargets.contains(target) == false {
                m.guided?.passes[i].capturedTargets.append(target)
            }
        })
        guard stored != nil else { throw CameraError.captureFailed("the scan was closed") }
    }

    /// Optical axes of the photos of one pass (to refine where the part is).
    func guidedRays(pass: Int) -> [(origin: SIMD3<Double>, direction: SIMD3<Double>)] {
        (manifest?.shots ?? []).compactMap { s in
            guard let a = s.arkit, a.pass == pass else { return nil }
            return (SIMD3(a.position.x, a.position.y, a.position.z), SIMD3(a.forward.x, a.forward.y, a.forward.z))
        }
    }

    /// Guided capture frames to the Mac (JPEG encoding happens off the main thread).
    /// A Mac is connected to see the live view.
    var wantsPreview: Bool { link != nil }

    func relayPreview(_ image: CGImage) {
        guard link != nil else { return }
        let relay = previewRelay
        Task.detached(priority: .utility) { relay.submit(image) }
    }

    // MARK: - Finish or discard

    /// "Finish": marks the capture as complete (the Mac processes it on its own) and uploads it.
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
            say("Scan finished: the Mac will process it and notify you with the STL")
        } else if liveLinkEnabled, let mac = linkedMacName {
            say("Scan finished: it will upload to “\(mac)” as soon as it's in sight, and the Mac will process it on its own")
        } else {
            say("Scan finished. Send it to the Mac from Sessions when you have it at hand")
        }
        pushState(force: true)
        requestSync()
    }

    /// A scan left half done because the app was closed: it is marked as finished (the Mac does not process unfinished
    /// ones) and uploaded.
    func finishOrphan(_ orphan: SessionFolder) -> Bool {
        guard orphan != folder, (try? orphan.updateManifest { $0.captureFinishedAt = $0.shots.map(\.capturedAt).max() ?? Date() }) != nil else { return false }
        syncQueue.request(orphan)
        runSyncQueue()
        return true
    }

    /// "New scan" after finishing: releases the session.
    func startNewScan() {
        closeSession()
        // Between one scan and the next the phone gets handled: check again.
        rearLens = LensCheck()
        frontLens = LensCheck()
        guided.reset()
        say("Ready for another part")
    }

    /// "Cancel scan": deletes the photos from the iPhone and asks the Mac to move its copy to the Trash.
    func cancelScan() {
        guard let folder, let manifest else { closeSession(); return }
        let name = manifest.name
        syncQueue.remove(folder)
        if let link, case .connected = linkStatus {
            var state = captureState
            state.cancelled = true
            // The upload is cut first: a late file would recreate on the Mac the folder that is going to the Trash.
            Task {
                await link.dropFileLane()
                try? await link.send(state: state)
            }
        }
        if lastFinished?.id == manifest.sessionID { lastFinished = nil; processingNote = nil }
        closeSession()
        try? FileManager.default.removeItem(at: folder.root)
        say("Scan “\(name)” discarded")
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
            }, onMask: { [weak self] job, image, mask in
                await self?.showInPoints(job, image: image, mask: mask)
            }, onDone: { [weak self] job, result in
                await self?.maskFinished(job, result)
            })
        }
        // In guided capture the location of the part is known (the cylinder measured at the start, seen from this photo's
        // ARKit pose): Vision only looks around it and the sheet stays as background.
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

    // MARK: Dirty lens

    private(set) var rearLens = LensCheck()
    private(set) var frontLens = LensCheck()

    /// Notice shown while the lens of the camera in use is still dirty.
    var lensWarning: String? {
        if cameraIsFront { return frontLens.isDirty ? "The front camera looks dirty: wipe it with a soft cloth" : nil }
        return rearLens.isDirty ? "The lens looks dirty: wipe it with a soft cloth" : nil
    }

    /// One reading from the detector, from a photo (`sessionID`) or from the viewfinder while aiming.
    func lensRead(_ confidence: Float, front: Bool, sessionID: UUID? = nil) {
        if let sessionID, sessionID != manifest?.sessionID { return }
        let change = front ? frontLens.add(confidence) : rearLens.add(confidence)
        guard change == .dirty, let text = lensWarning else { return }
        warningHaptic.notificationOccurred(.warning)
        // With the screen facing the part it cannot be read: it is spoken.
        if frontPassActive { guided.speak(text) }
        if UIAccessibility.isVoiceOverRunning { AccessibilityNotification.Announcement(text).post() }
    }

    /// The silhouette of a dome photo also goes to the points of the part.
    private func showInPoints(_ job: MaskWorker.Job, image: CGImage, mask: LiveObjectMask) {
        guard job.sessionID == manifest?.sessionID, let shot = manifest?.shots.first(where: { $0.index == job.index && $0.sha256 == job.frameSHA }),
              let pass = shot.arkit?.pass, let target = shot.domeTarget, let camera = ShotCamera(shot: shot) else { return }
        guided.addToCloud(target: target, pass: pass, camera: camera, image: image, mask: mask)
    }

    private func maskFinished(_ job: MaskWorker.Job, _ result: Result<String?, any Error>) {
        switch result {
        case .failure(let error):
            // Vision is not always available (e.g. in the simulator): after two failures in a row, masks are turned off
            // instead of warning on every photo. They are not essential: the Mac crops on its own.
            maskFailuresInARow += 1
            if maskFailuresInARow == 2, generateMasks {
                generateMasks = false
                say("Masks turned off: Vision isn't available here (\(error.localizedDescription))", warning: true)
            }
        case .success(nil):
            maskFailuresInARow = 0
        case .success(let sha?):
            maskFailuresInARow = 0
            // The mask belongs to this photo only if index and content match (the shot may have been undone).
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
                // The session is no longer the open one: nobody else writes its manifest.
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
        say("Shot #\(last.index) removed")
        pushState(force: true)
        requestSync()
    }

    // MARK: - Coverage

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

    /// Ring suggested by the current tilt of the phone.
    var suggestedRing: CaptureRing? {
        guard let e = live?.elevationDegrees else { return nil }
        if ring == .flipped || ring == .detail { return nil }
        return e > -22 ? .low : e > -57 ? .mid : .high
    }

    var currentSector: Int? { live.flatMap(sector(for:)) }

    func say(_ text: String, warning: Bool = false) {
        message = text
        messageIsWarning = warning
        // With the screen facing the part, nobody sees a written notice.
        if warning, frontPassActive { guided.speak(text) }
    }

    func clearMessage() { message = nil; messageIsWarning = false }

    // MARK: - Live link with the Mac

    /// The real camera only delivers frames while a Mac is linked; the simulated one, always (it is the preview).
    private func updatePreviewHandler() {
        // In guided capture ARKit sends the frames (`relayPreview`).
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
        // With a Mac chosen, keep searching to reconnect automatically; otherwise, only while the sheet is open.
        guard !browsingForSheet, !(liveLinkEnabled && linkedMacName != nil) else { return }
        browser?.cancel()
        browser = nil
        browserResults = []
    }

    static func name(of result: NWBrowser.Result) -> String {
        if case .service(let name, _, _, _) = result.endpoint { return name }
        return "\(result.endpoint)"
    }

    /// Connects to the remembered Mac as soon as it appears on the network.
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
            self.versionNotice = Self.versionNotice(mac: await link.macVersion)
            Task { [weak self] in for await (request, images) in link.photoRequests { self?.received(request, images: images) } }
            self.linkStatus = .connected(name)
            self.previewRelay.setLink(link)
            self.updatePreviewHandler()
            self.pushState(force: true)
            // After reconnecting, everything pending is gone over: the Mac may have lost something and there are scans that
            // were waiting.
            self.syncQueue.requestAll()
            self.requestSync()
            for await feedback in link.feedback { self.apply(feedback) }
            self.linkEnded(link, reason: "Lost the link to the Mac", retry: true)
        }
    }

    /// Consecutive attempts to recover the link, and since when the current one has held.
    @ObservationIgnored private var reconnects = 0
    @ObservationIgnored private var connectedAt: Date?
    @ObservationIgnored private var pathMonitor: NWPathMonitor?

    private func linkEnded(_ ended: LiveLink, reason: String, retry: Bool) {
        guard link === ended else { return }
        link = nil
        previewRelay.setLink(nil)
        updatePreviewHandler()
        stopSyncQueue()
        // If it had been fine for a while, it is an isolated drop: it comes back almost immediately. Otherwise, each time
        // it waits a bit longer.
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

    /// The app comes back to the foreground or the network returns: do not wait for the next attempt.
    func linkMayBeBack() {
        guard started, liveLinkEnabled, linkedMacName != nil, link == nil else { return }
        // After being suspended for a while, the list of Macs in sight may be stale: search again.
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
        // What the Mac says about the last finished scan keeps arriving while it processes it.
        if let id = feedback.info.sessionID, let finished = lastFinished, id == finished.id, let status = feedback.info.status {
            processingNote = "“\(finished.name)”: \(status)"
            processingDone = status.hasPrefix("STL ready")
            if id != manifest?.sessionID { return }
        }
        // Of the rest, only what it says about the open session matters.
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

    /// Sends the status to the Mac if it has changed (at most ~3 times per second).
    func pushState(force: Bool = false) {
        guard let link, case .connected = linkStatus else { return }
        let state = captureState
        guard state != lastStateSent, force || Date().timeIntervalSince(lastStateTime) > 0.3 else { return }
        lastStateSent = state
        lastStateTime = Date()
        Task { try? await link.send(state: state) }
    }

    /// Notes that the open session has something new for the Mac and starts the upload if it is not running.
    ///
    /// It never cuts an upload in progress (before, every new photo cancelled the previous one mid-file): the upload task
    /// picks up what was noted when it finishes. It uploads one session at a time, in order, and the one that fails goes to
    /// the back.
    func requestSync() {
        if let folder { syncQueue.request(folder) }
        runSyncQueue()
    }

    private func runSyncQueue() {
        guard syncWorker == nil, let link, case .connected = linkStatus, syncQueue.hasWork else { return }
        let id = UUID()
        syncWorkerID = id
        // Locking the iPhone right after finishing cut the upload: ask iOS for the time it grants to finish it.
        let background = UIApplication.shared.beginBackgroundTask(withName: "Upload to the Mac")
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

    // MARK: - Manual upload of a saved session

    func send(_ folder: SessionFolder, to result: NWBrowser.Result) {
        guard !isSending else { return }
        if syncQueue.contains(folder), case .connected = linkStatus {
            // The live link is already uploading it: a second upload at the same time would write the same files.
            sendStatus = folder == self.folder && pendingUploads > 0
                ? "This session is syncing live: \(pendingUploads) files left"
                : "The live link is already uploading it to the Mac"
            return
        }
        isSending = true
        sendingFolder = folder
        sendStatus = "Connecting to \(Self.name(of: result))…"
        sendProgress = nil
        UIApplication.shared.isIdleTimerDisabled = true
        guard let key = linkKey(for: Self.name(of: result)) else { isSending = false; return }
        let device = UIDevice.current.name
        let report: @Sendable (TransferProgress) -> Void = { [weak self] p in
            Task { @MainActor in
                guard let self, self.isSending else { return }
                self.sendProgress = p
                self.sendStatus = "Sending \(p.filesDone)/\(p.totalFiles) files"
            }
        }
        sendTask = Task { [weak self] in
            let status: String
            do {
                try await TransferClient.send(folder: folder, to: result.endpoint, key: key, deviceName: device, progress: report)
                status = "Sent and verified (SHA-256) ✓"
            } catch is CancellationError {
                status = "Upload cancelled; it will resume where it left off"
            } catch {
                status = Task.isCancelled ? "Upload cancelled; it will resume where it left off" : error.localizedDescription
            }
            guard let self else { return }
            self.isSending = false
            self.sendStatus = status
            UIApplication.shared.isIdleTimerDisabled = self.manifest != nil
        }
    }

    func cancelSend() { sendTask?.cancel() }

    // MARK: - Saved sessions

    func savedSessions() -> [(SessionFolder, SessionManifest)] { Self.loadSessions(root: Self.sessionsRoot) }

    /// Reads all the `session.json` files (with photos, hundreds of KB each): better off the main thread.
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

    /// Deletes the scan from the iPhone (the photos, for good). The Mac's copy is not touched. If it is the open one, it is
    /// closed as with "New scan", also mid-capture.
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

    /// It is not yet complete on the Mac (the live link has it queued): deleting it now would lose what is missing.
    func isPendingUpload(_ folder: SessionFolder) -> Bool { syncQueue.contains(folder) }
}
