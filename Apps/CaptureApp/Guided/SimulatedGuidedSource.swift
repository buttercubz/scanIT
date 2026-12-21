#if targetEnvironment(simulator)
import ARKit
import CoreGraphics
import Foundation
import ImageIO
import ScanCore
import UIKit
import UniformTypeIdentifiers
import simd

/// Guided capture in the iOS simulator (without ARKit or a camera): the synthetic `ScanCore` scene seen by a "virtual user"
/// who follows the app's instructions, or who moves by dragging a finger on the screen.
///
/// It also imitates ARKit in what is worth testing on the Mac: each pass has its own world (different heading and origin)
/// and distances carry a 1.2% scale error, like real visual-inertial odometry.
@MainActor
final class SimulatedGuidedSource: GuidedSource {
    var arSession: ARSession? { nil }
    var onPreview: ((CGImage) -> Void)?
    var previewInterval: Double? = 0.12
    var onFrame: ((GuidedFrame) -> Void)?
    var onInterruption: (() -> Void)?
    var onFailure: ((String) -> Void)?
    private(set) var photoSize: PixelSize? = SimulatedGuidedSource.photo
    var photoFocalPixels: Double? { scene?.intrinsics(width: Self.photo.width, height: Self.photo.height).fx }

    /// The virtual user follows the instructions; otherwise, it moves by dragging (`drag`).
    var autopilot = true
    static let arkitScaleError = 1.012
    static let photo = PixelSize(width: 1200, height: 1600)
    static let preview = PixelSize(width: 360, height: 480)

    private var scene: SyntheticScene?
    private let queue = DispatchQueue(label: "scanit.simguided", qos: .userInitiated)
    private var loop: Task<Void, Never>?
    private var renderBusy = false
    private var lastPreview: TimeInterval = 0
    private var hint: GuidedShutter.Hint?
    // Virtual user (degrees, around the point the scene looks at).
    private var azimuth = 25.0
    private var elevation = 14.0
    private var distanceScale = 1.0
    // The pass's "ARKit" world: arbitrary heading and origin.
    private var worldYaw = 0.6
    private var worldOffset = SIMD3<Double>(0.35, 0.82, -0.4)

    private var backgroundObserver: (any NSObjectProtocol)?

    func start() throws {
        // On the iPhone, ARKit reports interruptions; here, sending the app to the background does the same.
        if backgroundObserver == nil {
            backgroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.onInterruption?() }
            }
        }
        if scene == nil {
            var options = SyntheticScene.Options()
            options.withSheet = true
            scene = try SyntheticScene(options: options)
        }
        loop?.cancel()
        loop = Task { [weak self] in
            var last = ProcessInfo.processInfo.systemUptime
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(33))
                let now = ProcessInfo.processInfo.systemUptime
                self?.tick(now: now, dt: now - last)
                last = now
            }
        }
    }

    func stop() { loop?.cancel(); loop = nil }

    func resetWorld() {
        worldYaw += 1.9
        worldOffset = SIMD3(-0.2, 0.78, 0.55)
        azimuth = 40
        elevation = 16
    }

    func follow(_ hint: GuidedShutter.Hint?) { self.hint = hint }

    /// On-screen drag (points): horizontal moves around the part, vertical moves up or down.
    func drag(dx: Double, dy: Double) {
        autopilot = false
        azimuth -= dx * 0.25
        elevation = min(75, max(4, elevation + dy * 0.15))
    }

    // MARK: World

    private func toWorld(_ p: SIMD3<Double>) -> SIMD3<Double> {
        let c = cos(worldYaw), s = sin(worldYaw)
        let r = SIMD3(p.x * c + p.z * s, p.y, -p.x * s + p.z * c)
        return r * Self.arkitScaleError + worldOffset
    }

    private func toScene(_ p: SIMD3<Double>) -> SIMD3<Double> {
        let q = (p - worldOffset) / Self.arkitScaleError
        let c = cos(-worldYaw), s = sin(-worldYaw)
        return SIMD3(q.x * c + q.z * s, q.y, -q.x * s + q.z * c)
    }

    private func rotate(_ v: SIMD3<Double>) -> SIMD3<Double> {
        let c = cos(worldYaw), s = sin(worldYaw)
        return SIMD3(v.x * c + v.z * s, v.y, -v.x * s + v.z * c)
    }

    /// Camera → world as ARKit gives it: in the axes of the sensor, which lies on its side when the phone is upright (its x points
    /// down in the photo and its y to the right).
    private static func transform(right: SIMD3<Double>, up: SIMD3<Double>, forward: SIMD3<Double>, position: SIMD3<Double>) -> simd_float4x4 {
        simd_float4x4(columns: (SIMD4(SIMD3<Float>(-up), 0), SIMD4(SIMD3<Float>(right), 0), SIMD4(SIMD3<Float>(-forward), 0), SIMD4(SIMD3<Float>(position), 1)))
    }

    private func currentPose(_ scene: SyntheticScene) -> CameraPose {
        scene.pose(azimuth: Float(azimuth * .pi / 180), elevationDegrees: Float(elevation),
                   distance: scene.orbitDistance * Float(distanceScale))
    }

    // MARK: Loop

    private func tick(now: TimeInterval, dt: Double) {
        guard let scene else { return }
        if autopilot { walk(dt: dt) }
        let pose = currentPose(scene)
        let q = pose.quaternion
        let position = toWorld(SIMD3<Double>(pose.translation))
        let forward = simd_normalize(rotate(SIMD3<Double>(q.act(SIMD3<Float>(0, 0, -1)))))
        let rx = rotate(SIMD3<Double>(q.act(SIMD3<Float>(1, 0, 0)))), ry = rotate(SIMD3<Double>(q.act(SIMD3<Float>(0, 1, 0))))
        let transform = Self.transform(right: rx, up: ry, forward: forward, position: position)
        let k = scene.intrinsics(width: Self.preview.width, height: Self.preview.height)
        let size = Self.preview
        let toScene = self.toScene
        onFrame?(GuidedFrame(
            time: now, position: position, forward: forward, transform: transform, trackingNormal: true, trackingProblem: nil,
            project: { p, viewport in
                // "ARKit" world → scene → camera (−Z forward) → preview pixel → view (aspect-fill crop).
                let local = q.inverse.act(SIMD3<Float>(toScene(p)) - pose.translation)
                guard local.z < -1e-4 else { return nil }
                let u = k.cx + k.fx * Double(local.x) / Double(-local.z)
                let v = k.cy - k.fy * Double(local.y) / Double(-local.z)
                let scale = max(viewport.width / CGFloat(size.width), viewport.height / CGFloat(size.height))
                return CGPoint(x: u * scale + (viewport.width - CGFloat(size.width) * scale) / 2,
                               y: v * scale + (viewport.height - CGFloat(size.height) * scale) / 2)
            }))
        renderPreview(scene: scene, now: now)
    }

    /// The virtual user: moves toward the next point and stops when the app asks for stillness.
    private func walk(dt: Double) {
        guard let hint else { return }
        switch hint {
        case .move(let h, let v):
            azimuth += max(-35 * dt, min(35 * dt, h))
            elevation = min(75, max(4, elevation + max(-20 * dt, min(20 * dt, v))))
        case .moveCloser: distanceScale = max(0.6, distanceScale - 0.3 * dt)
        case .moveFarther: distanceScale = min(1.6, distanceScale + 0.3 * dt)
        default: break
        }
    }

    private func renderPreview(scene: SyntheticScene, now: TimeInterval) {
        guard onPreview != nil, !renderBusy, now - lastPreview >= 0.12 else { return }
        lastPreview = now
        renderBusy = true
        let az = Float(azimuth * .pi / 180), el = Float(elevation), d = scene.orbitDistance * Float(distanceScale)
        let size = Self.preview
        queue.async {
            let image = try? scene.render(azimuth: az, elevationDegrees: el, distance: d, width: size.width, height: size.height,
                                          antialiased: false)
            Task { @MainActor in
                self.renderBusy = false
                if let image { self.onPreview?(image) }
            }
        }
    }

    // MARK: Part

    func detectObject(focus: CGPoint, expected: ObjectLocator.Estimate?, previous: CGRect?) async -> LiveObjectMask? {
        guard let scene else { return nil }
        let pose = currentPose(scene)
        let (w, h) = (90, 120)
        let depth = await withCheckedContinuation { cont in
            queue.async { cont.resume(returning: scene.depth(pose: pose, width: w, height: h)) }
        }
        let mask = LiveObjectMask(width: w, height: h, values: depth.map { $0 > 0 ? 255 : 0 })
        return mask.area > 0 ? mask : nil
    }

    func detectSheet() async -> Set<Int> {
        guard let scene else { return [] }
        // The simulator cannot create Vision's code reader: it computes which markers would be seen.
        let az = Float(azimuth * .pi / 180), el = Float(elevation), d = scene.orbitDistance * Float(distanceScale)
        return await withCheckedContinuation { cont in
            queue.async {
                let pose = scene.pose(azimuth: az, elevationDegrees: el, distance: d)
                cont.resume(returning: scene.visibleSheetMarkers(pose: pose, width: 1200, height: 1600))
            }
        }
    }

    /// In the simulator the part is always located using the scene's vertices: the sheet is not needed.
    func locateSheet(size: CalibrationSheetInfo) async -> SheetPlacement? { nil }

    /// `-simSheetScale 0.94`: like a shrunken printed sheet. `-simPlainPart YES`: dark, plain part.
    func sheetMarkersInWorld() async -> [Int: SIMD3<Double>] {
        let scale = UserDefaults.standard.object(forKey: "simSheetScale") == nil ? 1 : UserDefaults.standard.double(forKey: "simSheetScale")
        return Dictionary(uniqueKeysWithValues: CalibrationSheet.markers.map { m in
            (m.id, SIMD3(m.center.x / 1000 * scale, 0, -m.center.y / 1000 * scale))
        })
    }

    /// `-simDirtyLens YES`: like a lens with a fingerprint (the simulator cannot create Vision's detector).
    func lensSmudge() async -> Float? { UserDefaults.standard.bool(forKey: "simDirtyLens") ? 1 : 0 }

    var appearance: PartAppearance? {
        UserDefaults.standard.bool(forKey: "simPlainPart") ? PartAppearance(features: 4, brightness: 0.1) : PartAppearance(features: 80, brightness: 0.5)
    }

    /// In the scene the part is known: its vertices stand in for the points ARKit would see on it.
    func locateObject(mask: LiveObjectMask, sheet: SheetPlacement?) async -> ObjectLocator.Estimate? {
        guard let scene else { return nil }
        let step = max(1, scene.mesh.positions.count / 400)
        let points = stride(from: 0, to: scene.mesh.positions.count, by: step).map { toWorld(SIMD3<Double>(scene.mesh.positions[$0])) }
        return ObjectLocator.estimate(points: points, tableHeight: toWorld(.zero).y)
    }

    func lockOptics(meteringAt point: SIMD3<Double>?) async -> LockedCameraParameters? {
        LockedCameraParameters(deviceModel: "Simulator", deviceType: "Simulated", lensPosition: 0.6, exposureDurationSeconds: 1.0 / 120,
                               iso: 80, whiteBalanceGains: .init(red: 2, green: 1, blue: 1.8), photoDimensions: Self.photo)
    }

    func unlockOptics() {}

    func capture() async throws -> GuidedShot {
        guard let scene else { throw CameraError.noCamera }
        let pose = currentPose(scene)
        let az = Float(azimuth * .pi / 180), el = Float(elevation), d = scene.orbitDistance * Float(distanceScale)
        let q = pose.quaternion
        let position = toWorld(SIMD3<Double>(pose.translation))
        let forward = simd_normalize(rotate(SIMD3<Double>(q.act(SIMD3<Float>(0, 0, -1)))))
        let size = Self.photo
        let photo: CapturedPhoto = try await withCheckedThrowingContinuation { cont in
            queue.async {
                do {
                    let image = try scene.render(azimuth: az, elevationDegrees: el, distance: d, width: size.width, height: size.height)
                    let data = NSMutableData()
                    guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
                        throw CameraError.captureFailed("couldn't encode the simulated photo")
                    }
                    CGImageDestinationAddImage(dest, image, [
                        kCGImageDestinationLossyCompressionQuality: 0.92,
                        kCGImagePropertyExifDictionary: [kCGImagePropertyExifFocalLenIn35mmFilm: scene.focalLength35mm(width: size.width, height: size.height)],
                        kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "scanIT", kCGImagePropertyTIFFModel: "Simulator · ARKit"],
                    ] as CFDictionary)
                    guard CGImageDestinationFinalize(dest) else { throw CameraError.captureFailed("couldn't encode the simulated photo") }
                    cont.resume(returning: CapturedPhoto(fileData: data as Data, fileExtension: "jpg", preview: nil, previewImage: image,
                                                         depth: nil, uprightSize: size,
                                                         intrinsics: scene.intrinsics(width: size.width, height: size.height)))
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
        photoSize = size
        let rx = rotate(SIMD3<Double>(q.act(SIMD3<Float>(1, 0, 0)))), ry = rotate(SIMD3<Double>(q.act(SIMD3<Float>(0, 1, 0))))
        let transform = Self.transform(right: rx, up: ry, forward: forward, position: position)
        let (w, h) = (225, 300)
        let depth = await withCheckedContinuation { cont in queue.async { cont.resume(returning: scene.depth(pose: pose, width: w, height: h)) } }
        return GuidedShot(photo: photo, position: position, forward: forward, transform: transform, tracking: "normal",
                          mask: LiveObjectMask(width: w, height: h, values: depth.map { $0 > 0 ? 255 : 0 }))
    }
}
#endif
