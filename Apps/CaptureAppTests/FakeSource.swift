import ARKit
import CoreGraphics
import Foundation
import ImageIO
import ScanCore
import simd
import UniformTypeIdentifiers
@testable import CaptureApp

/// Guided capture without a camera or ARKit: a user who does what the app says, in a clock that runs much faster than the
/// real one. Each test decides what goes wrong.
@MainActor
final class FakeSource: GuidedSource {
    var arSession: ARSession? { nil }
    var onPreview: ((CGImage) -> Void)?
    var previewInterval: Double?
    var onFrame: ((GuidedFrame) -> Void)?
    var onInterruption: (() -> Void)?
    var onFailure: ((String) -> Void)?
    var photoSize: PixelSize? { PixelSize(width: 120, height: 160) }
    var photoFocalPixels: Double? { 130 }

    /// The part is in sight.
    var seesPart = true
    var seesSheet = false
    /// The next photos: blurry, or that fail.
    var blurryPhotos = 0, failedPhotos = 0
    private(set) var worlds = 1, isRunning = false, shots = 0
    private var loop: Task<Void, Never>?
    private var time = 100.0, hint: GuidedShutter.Hint?
    private var azimuth = 20.0, elevation = 14.0, distance = 0.3
    private var center: SIMD3<Double> { SIMD3(0.4, -0.3, -0.5) + SIMD3(0.7, 0.1, 0.3) * Double(worlds - 1) }
    private var position: SIMD3<Double> {
        let a = azimuth * .pi / 180, e = elevation * .pi / 180
        return center + SIMD3(sin(a) * cos(e), sin(e), cos(a) * cos(e)) * distance
    }

    func start() throws {
        isRunning = true
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(2))
                self?.tick()
            }
        }
    }

    func stop() { isRunning = false; loop?.cancel(); loop = nil }
    func resetWorld() { worlds += 1; azimuth += 70; elevation = 16 }
    func follow(_ hint: GuidedShutter.Hint?) { self.hint = hint }

    private func tick() {
        let dt = 1.0 / 30
        time += dt
        switch hint {
        case .move(let h, let v):
            azimuth += max(-35 * dt, min(35 * dt, h))
            elevation = min(75, max(4, elevation + max(-20 * dt, min(20 * dt, v))))
        case .moveCloser: distance -= 0.1 * dt
        case .moveFarther: distance += 0.1 * dt
        default: break
        }
        onFrame?(GuidedFrame(time: time, position: position, forward: simd_normalize(center - position), transform: matrix_identity_float4x4,
                             trackingNormal: true, trackingProblem: nil, project: { _, _ in nil }))
    }

    func detectObject(focus: CGPoint, expected: ObjectLocator.Estimate?, previous: CGRect?) async -> LiveObjectMask? {
        seesPart ? LiveObjectMask(width: 4, height: 4, values: (0..<16).map { [5, 6, 9, 10].contains($0) ? 255 : 0 }) : nil
    }
    func detectSheet() async -> Set<Int> { seesSheet ? Set(CalibrationSheet.markers.map(\.id)) : [] }
    var appearance: PartAppearance? { PartAppearance(features: 80, brightness: 0.5) }
    func locateSheet() async -> SheetPlacement? { nil }
    func locateObject(mask: LiveObjectMask) async -> ObjectLocator.Estimate? {
        .init(center: center, radius: 0.04, height: 0.06, tableHeight: center.y - 0.03)
    }
    func lockOptics(meteringAt point: SIMD3<Double>?) async -> LockedCameraParameters? {
        LockedCameraParameters(deviceModel: "Test", deviceType: "Test", lensPosition: 0.5, exposureDurationSeconds: 1.0 / 120, iso: 80,
                               whiteBalanceGains: .init(red: 2, green: 1, blue: 1.8), photoDimensions: photoSize!)
    }
    func unlockOptics() {}

    func capture() async throws -> GuidedShot {
        if failedPhotos > 0 { failedPhotos -= 1; throw CameraError.captureFailed("the camera is busy") }
        let blurry = blurryPhotos > 0
        if blurry { blurryPhotos -= 1 }
        shots += 1
        let image = Self.picture(blurry: blurry), data = NSMutableData()
        let file = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(file, image, nil)
        CGImageDestinationFinalize(file)
        return GuidedShot(photo: CapturedPhoto(fileData: data as Data, fileExtension: "jpg", preview: nil, previewImage: image, depth: nil, uprightSize: photoSize!),
                          position: position, forward: simd_normalize(center - position), transform: matrix_identity_float4x4, tracking: "normal")
    }

    /// Black and white squares, or a plain gray that has no detail.
    private static func picture(blurry: Bool) -> CGImage {
        let c = CGContext(data: nil, width: 120, height: 160, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        for y in 0..<16 { for x in 0..<12 {
            c.setFillColor(gray: blurry ? 0.5 : (x + y) % 2 == 0 ? 0 : 1, alpha: 1)
            c.fill(CGRect(x: x * 10, y: y * 10, width: 10, height: 10))
        } }
        return c.makeImage()!
    }
}
