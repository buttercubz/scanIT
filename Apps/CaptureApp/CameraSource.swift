@preconcurrency import AVFoundation
import CoreGraphics
import CoreVideo
import ScanCore

/// LiDAR depth of one shot, ready to write to `depth/NNNN_depth.tif` (float32 in meters, portrait).
struct CapturedDepth: @unchecked Sendable {
    enum Storage {
        case buffer(CVPixelBuffer)
        case values([Float], width: Int, height: Int)
    }

    var storage: Storage
    /// Intrinsics referred to the portrait image.
    var intrinsics: CameraIntrinsics?
    /// `absolute` or `relative`, as the camera reports it.
    var accuracy: String? = nil

    func write(to url: URL) throws {
        switch storage {
        case .buffer(let buffer): try AuxiliaryImageIO.writeDepthTIFF(buffer, to: url)
        case .values(let values, let width, let height):
            try AuxiliaryImageIO.writeDepthTIFF(values: values, width: width, height: height, to: url)
        }
    }
}

/// Captured photo ready to save.
struct CapturedPhoto: @unchecked Sendable {
    var fileData: Data
    /// `heic`, `dng` o `jpg`.
    var fileExtension: String
    /// Downscaled BGRA (~1024 px) for the live sharpness score.
    var preview: CVPixelBuffer?
    /// Alternative to `preview` when the photo already exists as an image (simulated camera).
    var previewImage: CGImage? = nil
    var depth: CapturedDepth?
    /// Size of the photo already rotated to portrait.
    var uprightSize: PixelSize
    /// Known intrinsics even without depth (simulated camera).
    var intrinsics: CameraIntrinsics?
    /// Actual exposure of the photo (s), from its metadata: to know whether the lock was honored.
    var exposureSeconds: Double? = nil
}

extension CapturedDepth {
    /// Distance to the part (m) in a front-camera photo. Depending on the iPhone the map comes in meters or in disparity:
    /// closer than 80 cm, meters are < 0.8 and disparity > 1.4.
    func partDistance() -> Double? {
        let values: [Float], width: Int, height: Int
        switch storage {
        case .values(let v, let w, let h): (values, width, height) = (v, w, h)
        case .buffer(let buffer):
            guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_DepthFloat32 else { return nil }
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
            width = CVPixelBufferGetWidth(buffer); height = CVPixelBufferGetHeight(buffer)
            let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
            var v = [Float](repeating: 0, count: width * height)
            for y in 0..<height {
                let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: Float.self)
                for x in 0..<width { v[y * width + x] = row[x] }
            }
            values = v
        }
        let center = stride(from: height * 2 / 5, to: height * 3 / 5, by: 3).flatMap { y in
            stride(from: width * 2 / 5, to: width * 3 / 5, by: 3).map { values[y * width + $0] }
        }.filter { $0.isFinite && $0 > 0 }.sorted()
        guard !center.isEmpty else { return nil }
        let encoding: DepthEncoding = center[center.count / 2] > 1.1 ? .inverseMeters : .meters
        return encoding.partDistance(values: values, width: width, height: height)
    }
}

enum CameraError: LocalizedError {
    case noCamera
    case notAuthorized
    case configuration(String)
    case captureFailed(String)

    var errorDescription: String? {
        switch self {
        case .noCamera: "No rear camera available"
        case .notAuthorized: "No camera permission: turn it on in Settings"
        case .configuration(let m): "Couldn't configure the camera: \(m)"
        case .captureFailed(let m): "Capture failed: \(m)"
        }
    }
}

enum DepthSupport: Sendable, Equatable {
    case none
    /// Every 48 MP photo carries its depth.
    case perPhoto
    /// Depth only comes out at a lower resolution: LiDAR shots are interleaved.
    case alternating
}

struct CameraConfiguration: Sendable {
    var depthSupport: DepthSupport
    var deviceType: String
    var highResDimensions: PixelSize
    var depthShotDimensions: PixelSize?
    var bayerRAWAvailable: Bool
    var manualFocus: Bool
    var manualExposure: Bool
    var isSimulated = false
}

/// Gravity, heading and stillness of the phone at one instant.
struct MotionSnapshot: Sendable, Equatable {
    var gravity: Vector3
    /// Camera heading on the horizontal plane, [0, 360).
    var headingDegrees: Double
    /// Elevation of the rear camera above the horizon (negative = looking down).
    var elevationDegrees: Double
    /// Magnitude of the angular velocity (rad/s).
    var rotationRate: Double
    /// Magnitude of the user acceleration (g).
    var acceleration: Double
}

/// Source of the photos: the real camera (`CameraController`) or the simulated one of the iOS simulator. What happens to
/// the camera on its own (another app uses it, the iPhone heats up).
enum CameraStatus: Sendable, Equatable {
    case interrupted(String)
    case resumed
    case overheating
}

protocol CameraSource: AnyObject, Sendable {
    /// AVFoundation session for the preview layer; `nil` if the preview arrives as images.
    var captureSession: AVCaptureSession? { get }
    var hasLiDAR: Bool { get }

    /// `useStereo`: without LiDAR, the dual camera (main + wide-angle) with depth from disparity. `useTrueDepth`: the Face
    /// ID front camera with its infrared depth (takes precedence over the other two).
    func configure(useLiDAR: Bool, useStereo: Bool, useTrueDepth: Bool) async throws -> CameraConfiguration
    /// The Face ID front camera (TrueDepth) exists.
    var hasTrueDepth: Bool { get }
    /// The iPhone has two rear cameras that give depth together (and has no LiDAR).
    var hasStereo: Bool { get }
    func start()
    func stop()
    func focus(at devicePoint: CGPoint)
    /// Meters exposure and focus at the center of the image (the part) and waits for them to settle, before locking.
    func meterCenter() async
    func lockOptics() async throws -> LockedCameraParameters
    func unlockOptics()
    func capture(mode: CaptureMode, depthShot: Bool) async throws -> CapturedPhoto

    /// Small frames (≤ 640 px, already in portrait) for the live link with the Mac. `nil` turns delivery off; the real
    /// camera only adds the video output when someone is listening.
    func setPreviewHandler(_ handler: (@Sendable (CGImage) -> Void)?)

    /// Synthetic motion (simulated camera). The real camera returns `nil` and CoreMotion is used.
    func simulatedMotion() -> MotionSnapshot?
    /// Ring chosen in the interface (the simulated camera orbits at that height).
    func setRing(_ ring: CaptureRing)
    /// Interruption and heat notices.
    func setStatusHandler(_ handler: (@Sendable (CameraStatus) -> Void)?)
}

extension CameraSource {
    func simulatedMotion() -> MotionSnapshot? { nil }
    func setRing(_ ring: CaptureRing) {}
    func meterCenter() async {}
    func setStatusHandler(_ handler: (@Sendable (CameraStatus) -> Void)?) {}
}
