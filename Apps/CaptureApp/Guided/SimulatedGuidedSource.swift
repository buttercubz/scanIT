#if targetEnvironment(simulator)
import ARKit
import CoreGraphics
import Foundation
import ImageIO
import ScanCore
import UIKit
import UniformTypeIdentifiers
import simd

/// Captura guiada en el simulador de iOS (sin ARKit ni cámara): la escena sintética de `ScanCore` vista desde un
/// «usuario virtual» que sigue las indicaciones de la app, o que se mueve arrastrando el dedo por la pantalla.
///
/// Imita a ARKit también en lo que interesa probar en el Mac: cada pasada tiene su propio mundo (rumbo y origen
/// distintos) y las distancias llevan un error de escala del 1,2 %, como la odometría visual-inercial real.
@MainActor
final class SimulatedGuidedSource: GuidedSource {
    var arSession: ARSession? { nil }
    var onPreview: ((CGImage) -> Void)?
    var onFrame: ((GuidedFrame) -> Void)?
    var onInterruption: (() -> Void)?
    var onFailure: ((String) -> Void)?
    private(set) var photoSize: PixelSize? = SimulatedGuidedSource.photo
    var photoFocalPixels: Double? { scene?.intrinsics(width: Self.photo.width, height: Self.photo.height).fx }

    /// El usuario virtual sigue las indicaciones; si no, se mueve arrastrando (`drag`).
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
    // Usuario virtual (grados, alrededor del punto al que mira la escena).
    private var azimuth = 25.0
    private var elevation = 14.0
    private var distanceScale = 1.0
    // Mundo «ARKit» de la pasada: rumbo y origen arbitrarios.
    private var worldYaw = 0.6
    private var worldOffset = SIMD3<Double>(0.35, 0.82, -0.4)

    private var backgroundObserver: (any NSObjectProtocol)?

    func start() throws {
        // En el iPhone, ARKit avisa de las interrupciones; aquí, mandar la app al fondo hace lo mismo.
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

    /// Arrastre en pantalla (puntos): horizontal rodea la pieza, vertical sube o baja.
    func drag(dx: Double, dy: Double) {
        autopilot = false
        azimuth -= dx * 0.25
        elevation = min(75, max(4, elevation + dy * 0.15))
    }

    // MARK: Mundo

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

    private func currentPose(_ scene: SyntheticScene) -> CameraPose {
        scene.pose(azimuth: Float(azimuth * .pi / 180), elevationDegrees: Float(elevation),
                   distance: scene.orbitDistance * Float(distanceScale))
    }

    // MARK: Bucle

    private func tick(now: TimeInterval, dt: Double) {
        guard let scene else { return }
        if autopilot { walk(dt: dt) }
        let pose = currentPose(scene)
        let q = pose.quaternion
        let position = toWorld(SIMD3<Double>(pose.translation))
        let forward = simd_normalize(rotate(SIMD3<Double>(q.act(SIMD3<Float>(0, 0, -1)))))
        let rx = rotate(SIMD3<Double>(q.act(SIMD3<Float>(1, 0, 0)))), ry = rotate(SIMD3<Double>(q.act(SIMD3<Float>(0, 1, 0))))
        let transform = simd_float4x4(columns: (
            SIMD4(Float(rx.x), Float(rx.y), Float(rx.z), 0), SIMD4(Float(ry.x), Float(ry.y), Float(ry.z), 0),
            SIMD4(Float(-forward.x), Float(-forward.y), Float(-forward.z), 0),
            SIMD4(Float(position.x), Float(position.y), Float(position.z), 1)))
        let k = scene.intrinsics(width: Self.preview.width, height: Self.preview.height)
        let size = Self.preview
        let toScene = self.toScene
        onFrame?(GuidedFrame(
            time: now, position: position, forward: forward, transform: transform, trackingNormal: true, trackingProblem: nil,
            project: { p, viewport in
                // Mundo «ARKit» → escena → cámara (−Z delante) → píxel de la vista previa → vista (recorte de relleno).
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

    /// El usuario virtual: rodea hacia el siguiente punto y se para cuando la app le pide quietud.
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

    // MARK: Pieza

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
        // El simulador no puede crear el lector de códigos de Vision: se calcula qué marcadores se verían.
        let az = Float(azimuth * .pi / 180), el = Float(elevation), d = scene.orbitDistance * Float(distanceScale)
        return await withCheckedContinuation { cont in
            queue.async {
                let pose = scene.pose(azimuth: az, elevationDegrees: el, distance: d)
                cont.resume(returning: scene.visibleSheetMarkers(pose: pose, width: 1200, height: 1600))
            }
        }
    }

    /// En el simulador la pieza se sitúa siempre con los vértices de la escena: no hace falta la hoja.
    func locateSheet() async -> SheetPlacement? { nil }

    /// `-simSheetScale 0.94`: como una hoja impresa encogida. `-simPlainPart YES`: pieza oscura y lisa.
    func sheetMarkersInWorld() async -> [Int: SIMD3<Double>] {
        let scale = UserDefaults.standard.object(forKey: "simSheetScale") == nil ? 1 : UserDefaults.standard.double(forKey: "simSheetScale")
        return Dictionary(uniqueKeysWithValues: CalibrationSheet.markers.map { m in
            (m.id, SIMD3(m.center.x / 1000 * scale, 0, -m.center.y / 1000 * scale))
        })
    }

    /// `-simDirtyLens YES`: como una lente con una huella (el simulador no puede crear el detector de Vision).
    func lensSmudge() async -> Float? { UserDefaults.standard.bool(forKey: "simDirtyLens") ? 1 : 0 }

    var appearance: PartAppearance? {
        UserDefaults.standard.bool(forKey: "simPlainPart") ? PartAppearance(features: 4, brightness: 0.1) : PartAppearance(features: 80, brightness: 0.5)
    }

    /// En la escena se conoce la pieza: sus vértices hacen de los puntos que ARKit vería sobre ella.
    func locateObject(mask: LiveObjectMask) async -> ObjectLocator.Estimate? {
        guard let scene else { return nil }
        let step = max(1, scene.mesh.positions.count / 400)
        let points = stride(from: 0, to: scene.mesh.positions.count, by: step).map { toWorld(SIMD3<Double>(scene.mesh.positions[$0])) }
        return ObjectLocator.estimate(points: points, tableHeight: toWorld(.zero).y)
    }

    func lockOptics(meteringAt point: SIMD3<Double>?) async -> LockedCameraParameters? {
        LockedCameraParameters(deviceModel: "Simulator", deviceType: "Simulada", lensPosition: 0.6, exposureDurationSeconds: 1.0 / 120,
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
                        throw CameraError.captureFailed("no se pudo codificar la foto simulada")
                    }
                    CGImageDestinationAddImage(dest, image, [
                        kCGImageDestinationLossyCompressionQuality: 0.92,
                        kCGImagePropertyExifDictionary: [kCGImagePropertyExifFocalLenIn35mmFilm: scene.focalLength35mm(width: size.width, height: size.height)],
                        kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "scanIT", kCGImagePropertyTIFFModel: "Simulador · ARKit"],
                    ] as CFDictionary)
                    guard CGImageDestinationFinalize(dest) else { throw CameraError.captureFailed("no se pudo codificar la foto simulada") }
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
        let transform = simd_float4x4(columns: (
            SIMD4(Float(rx.x), Float(rx.y), Float(rx.z), 0), SIMD4(Float(ry.x), Float(ry.y), Float(ry.z), 0),
            SIMD4(Float(-forward.x), Float(-forward.y), Float(-forward.z), 0),
            SIMD4(Float(position.x), Float(position.y), Float(position.z), 1)))
        return GuidedShot(photo: photo, position: position, forward: forward, transform: transform, tracking: "normal")
    }
}
#endif
