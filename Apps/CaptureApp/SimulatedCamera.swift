#if targetEnvironment(simulator)
@preconcurrency import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import ScanCore
import UniformTypeIdentifiers

/// Camera for the iOS simulator, where there is no real camera: it photographs the synthetic scene from `ScanCore` (a stone
/// of known size on the calibration sheet) while it orbits around it on its own.
///
/// It serves to test end to end, without an iPhone, everything that isn't optics: the ring guide, the automatic shutter,
/// LiDAR mode, writing the session and the live link with ReconStudio.
final class SimulatedCamera: CameraSource, @unchecked Sendable {
    static let photoSize = PixelSize(width: 1200, height: 1600)
    static let previewSize = PixelSize(width: 360, height: 480)
    static let depthSize = PixelSize(width: 192, height: 256)
    static let sectors = 24
    /// The orbit advances one sector, holds still and repeats: that gives the automatic shutter calm moments.
    static let holdSeconds = 1.5
    static let moveSeconds = 0.5

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "scanit.simcamera", qos: .userInitiated)
    private var scene: SyntheticScene?
    private var handler: (@Sendable (CGImage) -> Void)?
    private var timer: (any DispatchSourceTimer)?
    private var ring: CaptureRing = .low
    private var started = Date()
    private var useLiDAR = true

    var captureSession: AVCaptureSession? { nil }
    var hasLiDAR: Bool { true }

    var hasStereo: Bool { false }

    /// Acts as the front camera: same scene, with depth as disparity and the offset that the real one gives.
    var hasTrueDepth: Bool { true }
    private var front = false

    func configure(useLiDAR: Bool, useStereo: Bool, useTrueDepth: Bool) async throws -> CameraConfiguration {
        var options = SyntheticScene.Options()
        options.withSheet = true
        let scene = try SyntheticScene(options: options)
        lock.withLock {
            self.scene = scene
            self.useLiDAR = useLiDAR
            self.front = useTrueDepth
        }
        return CameraConfiguration(
            depthSupport: useLiDAR || useTrueDepth ? .perPhoto : .none, deviceType: "Simulated", highResDimensions: Self.photoSize,
            depthShotDimensions: nil, bayerRAWAvailable: false, manualFocus: true, manualExposure: true, isSimulated: true)
    }

    func start() {
        lock.lock()
        defer { lock.unlock() }
        guard timer == nil else { return }
        started = Date()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(160))
        t.setEventHandler { [weak self] in self?.renderPreview() }
        t.resume()
        timer = t
    }

    func stop() {
        lock.withLock {
            timer?.cancel()
            timer = nil
        }
    }

    func focus(at devicePoint: CGPoint) {}

    func lockOptics() async throws -> LockedCameraParameters {
        LockedCameraParameters(deviceModel: "Simulator", deviceType: "Simulated", lensPosition: 0.6,
                               exposureDurationSeconds: 1.0 / 120, iso: 80,
                               whiteBalanceGains: .init(red: 2, green: 1, blue: 1.8), photoDimensions: Self.photoSize)
    }

    func unlockOptics() {}

    func setPreviewHandler(_ handler: (@Sendable (CGImage) -> Void)?) {
        lock.withLock { self.handler = handler }
    }

    func setRing(_ ring: CaptureRing) {
        lock.withLock { self.ring = ring }
    }

    // MARK: - Orbit

    /// Camera elevation above the table for each ring (the sheet prevents going below horizontal).
    private static func elevation(for ring: CaptureRing) -> Float {
        switch ring {
        case .low: 16
        case .mid: 42
        case .high: 68
        case .flipped: 28
        case .detail: 52
        }
    }

    private struct OrbitState {
        var azimuth: Float
        var elevation: Float
        var moving: Bool
    }

    private func orbit(at date: Date = Date()) -> OrbitState {
        let (ring, started, front) = lock.withLock { (self.ring, self.started, self.front) }
        // Front pass: the simulated user moves more lightly.
        let hold = front ? 0.6 : Self.holdSeconds, move = front ? 0.3 : Self.moveSeconds
        let cycle = hold + move
        let t = max(0, date.timeIntervalSince(started))
        let step = floor(t / cycle), phase = t - step * cycle
        let moving = phase > hold
        let fraction = moving ? (phase - hold) / move : 0
        let sector = 2 * Double.pi / Double(Self.sectors)
        // Half a sector of offset: the stops fall at the center of each sector.
        return OrbitState(azimuth: Float((step + fraction + 0.5) * sector), elevation: Self.elevation(for: ring), moving: moving)
    }

    func simulatedMotion() -> MotionSnapshot? {
        let o = orbit()
        let e = Double(-o.elevation) * .pi / 180 // the camera looks down
        var heading = Double(o.azimuth) * 180 / .pi
        heading = heading.truncatingRemainder(dividingBy: 360)
        return MotionSnapshot(gravity: Vector3(x: 0, y: -cos(e), z: sin(e)), headingDegrees: heading,
                              elevationDegrees: Double(-o.elevation),
                              rotationRate: o.moving ? 2 * .pi / Double(Self.sectors) / Self.moveSeconds : 0, acceleration: 0)
    }

    private func renderPreview() {
        let (scene, handler) = lock.withLock { (self.scene, self.handler) }
        guard let scene, let handler else { return }
        let o = orbit()
        guard let image = try? scene.render(azimuth: o.azimuth, elevationDegrees: o.elevation, width: Self.previewSize.width,
                                            height: Self.previewSize.height, antialiased: false) else { return }
        handler(image)
    }

    // MARK: - Capture

    func capture(mode: CaptureMode, depthShot: Bool) async throws -> CapturedPhoto {
        let (scene, useLiDAR, front) = lock.withLock { (self.scene, self.useLiDAR, self.front) }
        guard let scene else { throw CameraError.noCamera }
        let o = orbit()
        return try await withCheckedThrowingContinuation { cont in
            queue.async {
                do {
                    let size = Self.photoSize
                    let image = try scene.render(azimuth: o.azimuth, elevationDegrees: o.elevation, width: size.width, height: size.height)
                    let data = try Self.jpeg(image, focal35: scene.focalLength35mm(width: size.width, height: size.height))
                    let intrinsics = scene.intrinsics(width: size.width, height: size.height)
                    var depth: CapturedDepth?
                    if depthShot, useLiDAR || front {
                        let pose = scene.pose(azimuth: o.azimuth, elevationDegrees: o.elevation)
                        let d = Self.depthSize
                        var values = scene.depth(pose: pose, width: d.width, height: d.height)
                        if front { values = values.map { $0 > 0 ? 1 / $0 + DepthEncoding.trueDepthOffset : .nan } }
                        depth = CapturedDepth(storage: .values(values, width: d.width, height: d.height), intrinsics: intrinsics,
                                              accuracy: "absolute")
                    }
                    cont.resume(returning: CapturedPhoto(fileData: data, fileExtension: "jpg", preview: nil, previewImage: image,
                                                         depth: depth, uprightSize: size, intrinsics: intrinsics))
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    private static func jpeg(_ image: CGImage, focal35: Int) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw CameraError.captureFailed("couldn't encode the simulated photo")
        }
        CGImageDestinationAddImage(dest, image, [
            kCGImageDestinationLossyCompressionQuality: 0.92,
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifFocalLenIn35mmFilm: focal35],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "scanIT", kCGImagePropertyTIFFModel: "Simulator"],
        ] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw CameraError.captureFailed("couldn't encode the simulated photo") }
        return data as Data
    }
}
#endif
