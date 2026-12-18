import CoreMotion
import Foundation
import Network
import Observation
import ScanCore
import UIKit

/// Gravedad y guiñada del dispositivo, muestreadas en el instante del disparo.
final class MotionSampler: @unchecked Sendable {
    struct Snapshot: Sendable {
        var gravity: Vector3
        var yawDegrees: Double
        /// Elevación de la cámara trasera sobre el horizonte (negativo = picado).
        var elevationDegrees: Double
    }

    private let manager = CMMotionManager()
    private let queue = OperationQueue()
    private let lock = NSLock()
    private var latest: CMDeviceMotion?

    func start() {
        guard manager.isDeviceMotionAvailable else { return }
        manager.deviceMotionUpdateInterval = 1.0 / 60
        manager.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: queue) { [weak self] motion, _ in
            guard let self, let motion else { return }
            self.lock.withLock { self.latest = motion }
        }
    }

    func stop() { manager.stopDeviceMotionUpdates() }

    func snapshot() -> Snapshot? {
        guard let m = lock.withLock({ latest }) else { return nil }
        let g = m.gravity
        let n = max(1e-9, sqrt(g.x * g.x + g.y * g.y + g.z * g.z))
        var yaw = m.attitude.yaw * 180 / .pi
        if yaw < 0 { yaw += 360 }
        return Snapshot(gravity: Vector3(x: g.x, y: g.y, z: g.z), yawDegrees: yaw,
                        elevationDegrees: asin(max(-1, min(1, g.z / n))) * 180 / .pi)
    }
}

/// Estado de la app de captura.
@MainActor
@Observable
final class CaptureModel {
    // MARK: Cámara
    let camera = CameraController()
    let motion = MotionSampler()
    private let scorer = try? SharpnessScorer(analysisLongSide: 1024)
    var cameraConfig: CameraController.Configuration?
    var cameraError: String?
    var hasLiDAR = CameraController.hasLiDAR
    var useLiDAR = CameraController.hasLiDAR
    var captureMode: CaptureMode = .heif48
    var generateMasks = true
    var isLocked = false
    var isCapturing = false

    // MARK: Sesión en curso
    var folder: SessionFolder?
    var manifest: SessionManifest?
    var ring: CaptureRing = .low
    var message: String?
    var messageIsWarning = false
    /// Cada cuántas tomas se hace una con profundidad en modo alternado.
    var alternatingEvery = 3
    private var sharpnessHistory: [Double] = []
    private var yawReference: Double?
    var live: MotionSampler.Snapshot?

    static let sectorsPerRing = 24
    static let ringTargets: [CaptureRing: Int] = [.low: 40, .mid: 48, .high: 32, .flipped: 40]
    static let sessionTarget = 150...200

    // MARK: Envío
    var browserResults: [NWBrowser.Result] = []
    var pairingCode = UserDefaults.standard.string(forKey: "pairingCode") ?? "" {
        didSet { UserDefaults.standard.set(pairingCode, forKey: "pairingCode") }
    }
    var sendProgress: TransferProgress?
    var sendStatus: String?
    var isSending = false
    private var browser: NWBrowser?

    static var sessionsRoot: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appending(path: "Sessions", directoryHint: .isDirectory)
    }

    // MARK: - Arranque

    func start() async {
        guard await CameraController.requestAccess() else {
            cameraError = CameraError.notAuthorized.localizedDescription
            return
        }
        await reconfigureCamera()
        motion.start()
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(150))
                guard let self else { return }
                self.live = self.motion.snapshot()
            }
        }
    }

    func reconfigureCamera() async {
        do {
            cameraConfig = try await camera.configure(useLiDAR: useLiDAR && hasLiDAR)
            camera.start()
            isLocked = false
            if captureMode == .bayerRaw12, cameraConfig?.bayerRAWAvailable == false { captureMode = .heif48 }
        } catch {
            cameraError = error.localizedDescription
        }
    }

    var depthStrategy: DepthStrategy? {
        guard useLiDAR, let support = cameraConfig?.depthSupport else { return nil }
        switch support {
        case .none: return nil
        // El Bayer RAW no lleva profundidad: con RAW siempre se alterna con tomas HEIF con LiDAR.
        case .perPhoto: return captureMode == .bayerRaw12 ? .alternating : .perPhoto
        case .alternating: return .alternating
        }
    }

    // MARK: - Sesión

    func newSession() throws {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm"
        let name = "Pieza \(formatter.string(from: Date()))"
        let manifest = SessionManifest(
            name: name, captureMode: captureMode,
            depthSource: depthStrategy == nil ? .none : .lidar, depthStrategy: depthStrategy,
            source: "CaptureApp \(UIDevice.current.model)"
        )
        let root = Self.sessionsRoot.appending(path: manifest.sessionID.uuidString, directoryHint: .isDirectory)
        folder = try SessionFolder.create(at: root, manifest: manifest)
        self.manifest = manifest
        sharpnessHistory = []
        yawReference = nil
        ring = .low
        say("Sesión nueva: \(name)")
    }

    func closeSession() {
        folder = nil
        manifest = nil
        camera.unlockOptics()
        isLocked = false
    }

    func lockOptics() async {
        do {
            var params = try await camera.lockOptics()
            params.photoDimensions = captureMode == .heif48 ? (cameraConfig?.highResDimensions ?? params.photoDimensions) : params.photoDimensions
            isLocked = true
            if folder != nil {
                try folder?.updateManifest { $0.camera = params }
                manifest?.camera = params
            }
            say("Óptica bloqueada: foco \(String(format: "%.2f", params.lensPosition)) · 1/\(Int(1 / max(params.exposureDurationSeconds, 0.0001))) s · ISO \(Int(params.iso))")
        } catch {
            say(error.localizedDescription, warning: true)
        }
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

    func capture() async {
        guard !isCapturing else { return }
        isCapturing = true
        defer { isCapturing = false }
        do {
            if folder == nil { try newSession() }
            if !isLocked { await lockOptics() }
            guard let folder else { return }
            let wantsDepth = nextShotNeedsDepth
            let motionAtShutter = motion.snapshot()

            let photo = try await camera.capture(mode: captureMode, depthShot: wantsDepth)

            // QA en vivo con MPS: si sale movida se descarta antes de escribir nada.
            if let preview = photo.preview, let scorer {
                // ~1024 px en GPU: unos milisegundos, no hace falta salir del hilo principal.
                let q = try scorer.score(pixelBuffer: preview)
                let sorted = sharpnessHistory.sorted()
                if sorted.count >= 5, q.laplacianVariance < 0.5 * sorted[sorted.count / 2] {
                    say(String(format: "Foto movida o desenfocada (%.0f %% de la mediana): repítela", q.laplacianVariance / sorted[sorted.count / 2] * 100), warning: true)
                    return
                }
                sharpnessHistory.append(q.laplacianVariance)
            }

            let index = self.manifest?.nextShotIndex ?? 1
            let ext = photo.isRAW ? "dng" : "heic"
            let framePath = "frames/\(SessionFolder.padded(index)).\(ext)"
            let frameURL = try folder.resolve(framePath)
            try photo.fileData.write(to: frameURL)

            var shot = ShotRecord(
                index: index, frameFile: framePath,
                sha256: FileHasher.sha256Hex(of: photo.fileData), byteCount: Int64(photo.fileData.count),
                imageSize: photo.uprightSize, ring: ring
            )
            if let m = motionAtShutter {
                if yawReference == nil { yawReference = m.yawDegrees }
                shot.gravity = m.gravity
                shot.yawDegrees = relativeYaw(m.yawDegrees)
                shot.pitchDegrees = m.elevationDegrees
            }
            if let depthData = photo.depthData {
                let processed = DepthCapture.process(depthData, exifOrientation: photo.orientation)
                let depthPath = SessionFolder.depthFileName(index: index)
                let depthURL = try folder.resolve(depthPath)
                try AuxiliaryImageIO.writeDepthTIFF(processed.depth, to: depthURL)
                shot.depthFile = depthPath
                shot.depthSHA256 = try FileHasher.sha256Hex(of: depthURL)
                shot.intrinsics = processed.intrinsics
            }
            // Se relee el manifest actual: una máscara puede haberse añadido mientras se esperaba la captura.
            guard var manifest = self.manifest else { return }
            manifest.shots.append(shot)
            try folder.writeManifest(manifest)
            self.manifest = manifest
            if wantsDepth, shot.depthFile == nil {
                say("#\(index) guardada, pero sin profundidad LiDAR", warning: true)
            } else {
                say("#\(index) \(ring.displayName)\(shot.depthFile != nil ? " + LiDAR" : "")")
            }

            if generateMasks { scheduleMask(index: index, frameURL: frameURL, folder: folder) }
        } catch {
            say(error.localizedDescription, warning: true)
        }
    }

    private func scheduleMask(index: Int, frameURL: URL, folder: SessionFolder) {
        Task.detached(priority: .utility) {
            do {
                guard let mask = try await ForegroundMasker.mask(forImageAt: frameURL) else { return }
                let path = SessionFolder.maskFileName(index: index)
                let url = try folder.resolve(path)
                try ForegroundMasker.writeMask(mask, to: url)
                let sha = try FileHasher.sha256Hex(of: url)
                await MainActor.run { self.attachMask(index: index, path: path, sha: sha) }
            } catch {
                await MainActor.run { self.say("Máscara #\(index): \(error.localizedDescription)", warning: true) }
            }
        }
    }

    private func attachMask(index: Int, path: String, sha: String) {
        guard let folder, var manifest, let i = manifest.shots.firstIndex(where: { $0.index == index }) else { return }
        manifest.shots[i].maskFile = path
        manifest.shots[i].maskSHA256 = sha
        try? folder.writeManifest(manifest)
        self.manifest = manifest
    }

    func undoLast() {
        guard let folder, var manifest, let last = manifest.shots.last else { return }
        for path in [last.frameFile, last.maskFile, last.depthFile].compactMap({ $0 }) {
            try? FileManager.default.removeItem(at: try folder.resolve(path))
        }
        manifest.shots.removeLast()
        try? folder.writeManifest(manifest)
        self.manifest = manifest
        say("Toma #\(last.index) eliminada")
    }

    // MARK: - Cobertura

    func relativeYaw(_ yaw: Double) -> Double {
        guard let ref = yawReference else { return 0 }
        var d = yaw - ref
        while d < 0 { d += 360 }
        return d.truncatingRemainder(dividingBy: 360)
    }

    func coveredSectors(_ ring: CaptureRing) -> Set<Int> {
        Set((manifest?.shots ?? []).filter { $0.ring == ring }.compactMap { shot in
            shot.yawDegrees.map { Int($0 / (360.0 / Double(Self.sectorsPerRing))) % Self.sectorsPerRing }
        })
    }

    func count(_ ring: CaptureRing) -> Int { (manifest?.shots ?? []).filter { $0.ring == ring }.count }

    /// Anillo sugerido por la inclinación actual del teléfono.
    var suggestedRing: CaptureRing? {
        guard let e = live?.elevationDegrees else { return nil }
        if ring == .flipped || ring == .detail { return nil }
        return e > -22 ? .low : e > -57 ? .mid : .high
    }

    var currentSector: Int? {
        guard let yaw = live?.yawDegrees, yawReference != nil else { return nil }
        return Int(relativeYaw(yaw) / (360.0 / Double(Self.sectorsPerRing))) % Self.sectorsPerRing
    }

    func say(_ text: String, warning: Bool = false) {
        message = text
        messageIsWarning = warning
    }

    // MARK: - Envío Wi‑Fi

    func startBrowsing() {
        guard browser == nil else { return }
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let b = NWBrowser(for: .bonjour(type: TransferProtocol.serviceType, domain: nil), using: params)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor in self?.browserResults = Array(results) }
        }
        b.start(queue: .main)
        browser = b
    }

    func stopBrowsing() {
        browser?.cancel()
        browser = nil
    }

    static func name(of result: NWBrowser.Result) -> String {
        if case .service(let name, _, _, _) = result.endpoint { return name }
        return "\(result.endpoint)"
    }

    func send(_ folder: SessionFolder, to result: NWBrowser.Result) async {
        isSending = true
        sendStatus = "Conectando con \(Self.name(of: result))…"
        sendProgress = nil
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            isSending = false
            UIApplication.shared.isIdleTimerDisabled = false
        }
        let report: @Sendable (TransferProgress) -> Void = { [weak self] p in
            Task { @MainActor in
                self?.sendProgress = p
                self?.sendStatus = "Enviando \(p.filesDone)/\(p.totalFiles) archivos"
            }
        }
        do {
            try await TransferClient.send(folder: folder, to: result.endpoint, pairingCode: pairingCode,
                                          deviceName: UIDevice.current.name, progress: report)
            sendStatus = "Enviado y verificado (SHA-256) ✓"
        } catch {
            sendStatus = error.localizedDescription
        }
    }

    // MARK: - Sesiones guardadas

    func savedSessions() -> [(SessionFolder, SessionManifest)] {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: Self.sessionsRoot, includingPropertiesForKeys: nil)) ?? []
        return dirs.compactMap { url in
            let f = SessionFolder(root: url)
            guard let m = try? f.readManifest() else { return nil }
            return (f, m)
        }
        .sorted { $0.1.createdAt > $1.1.createdAt }
    }

    func delete(_ folder: SessionFolder) {
        try? FileManager.default.removeItem(at: folder.root)
        if self.folder == folder { closeSession() }
    }
}
