#if !targetEnvironment(simulator)
import ARKit
import AVFoundation
import CoreImage
import ImageIO
import ScanCore
import UIKit

/// Guided capture with ARKit: camera position in meters (any iPhone, also without LiDAR) and high-resolution photos taken
/// without stopping tracking.
@MainActor
final class ARGuidedSource: NSObject, GuidedSource, ARSessionDelegate {
    private let session = ARSession()
    var arSession: ARSession? { session }
    var onPreview: ((CGImage) -> Void)?
    var previewInterval: Double?
    var onFrame: ((GuidedFrame) -> Void)?
    var onInterruption: (() -> Void)?
    var onFailure: ((String) -> Void)?
    private(set) var photoSize: PixelSize?
    var video: String? {
        configuration.map { "\(Int($0.videoFormat.imageResolution.width))×\(Int($0.videoFormat.imageResolution.height)) at \($0.videoFormat.framesPerSecond)" }
    }
    private var lastIntrinsics: (fx: Double, videoLongSide: Double)?

    /// Focal length of the photos in pixels: the video's scaled to the long side of the photo (12 MP if there is none yet).
    var photoFocalPixels: Double? {
        guard let k = lastIntrinsics else { return nil }
        let photoLong = Double(photoSize.map { max($0.width, $0.height) } ?? 4032)
        return k.fx * photoLong / k.videoLongSide
    }

    private var configuration: ARWorldTrackingConfiguration?
    /// Locked exposure, for the EXIF of each photo (before, guided photos did not carry it and there was no way to tell,
    /// looking at a scan, whether it was done in low light).
    private var lockedExif: (iso: Float, exposure: Double, aperture: Float)?
    private var lastFrameTime: TimeInterval = 0
    private var lastPreviewTime: TimeInterval = 0
    private var previewBusy = false
    private nonisolated let context = CIContext(options: [.cacheIntermediates: false])

    static var isSupported: Bool { ARWorldTrackingConfiguration.isSupported }

    func start() throws {
        guard Self.isSupported else { throw CameraError.configuration("this iPhone doesn't support ARKit") }
        let config = ARWorldTrackingConfiguration()
        config.planeDetection = [.horizontal]
        // The format ARKit recommends for high-resolution photos (it does not bin sensor pixels).
        if let format = ARWorldTrackingConfiguration.recommendedVideoFormatForHighResolutionFrameCapturing {
            config.videoFormat = format
        }
        config.isAutoFocusEnabled = true
        configuration = config
        session.delegate = self
        session.run(config)
    }

    func stop() { session.pause() }

    func resetWorld() {
        guard let configuration else { return }
        configuration.planeDetection = [.horizontal]
        session.run(configuration, options: [.resetTracking, .removeExistingAnchors])
    }

    // MARK: Frames

    nonisolated func session(_ session: ARSession, didUpdate frame: ARFrame) {
        // ARKit delivers on the main queue (without `delegateQueue`).
        MainActor.assumeIsolated { handle(frame) }
    }

    nonisolated func sessionWasInterrupted(_ session: ARSession) {
        MainActor.assumeIsolated { onInterruption?() }
    }

    nonisolated func session(_ session: ARSession, didFailWithError error: any Error) {
        let reason = error.localizedDescription
        MainActor.assumeIsolated { onFailure?(reason) }
    }

    private func handle(_ frame: ARFrame) {
        // 30 per second are enough for the guide.
        guard frame.timestamp - lastFrameTime >= 1.0 / 30 else { return }
        lastFrameTime = frame.timestamp
        let camera = frame.camera
        let transform = camera.transform
        let view = camera.viewMatrix(for: .portrait)
        lastIntrinsics = (Double(camera.intrinsics[0][0]), Double(max(camera.imageResolution.width, camera.imageResolution.height)))
        var problem: String?
        var normal = false
        switch camera.trackingState {
        case .normal: normal = true
        case .notAvailable: problem = "Starting the camera…"
        case .limited(let reason):
            switch reason {
            case .initializing: problem = "Move the phone slowly to start"
            case .excessiveMotion: problem = "Slower"
            case .insufficientFeatures: problem = "More light or more texture around the part is needed"
            case .relocalizing: problem = "Recovering position…"
            @unknown default: problem = "Limited tracking"
            }
        }
        onFrame?(GuidedFrame(
            time: frame.timestamp, position: transform.position, forward: transform.forward, transform: transform,
            trackingNormal: normal, trackingProblem: problem,
            // The sensor ISO gives away low light better than ARKit's estimate: above ~1600 the photo comes out noisy (in a
            // real scan by the user, ISO 3024 versus 160 with good light).
            lowLight: (frame.lightEstimate?.ambientIntensity ?? 1000) < 250 || (captureDevice?.iso ?? 0) > Self.lowLightISO,
            iso: captureDevice?.iso,
            project: { p, size in
                let world = SIMD3<Float>(Float(p.x), Float(p.y), Float(p.z))
                guard (view * SIMD4(world, 1)).z < 0 else { return nil }
                return camera.projectPoint(world, orientation: .portrait, viewportSize: size)
            }))
        sendPreview(frame)
    }

    /// Small frames for the live link with the Mac (7 per second at most, without blocking the interface).
    private func sendPreview(_ frame: ARFrame) {
        guard let previewInterval, onPreview != nil, !previewBusy, frame.timestamp - lastPreviewTime >= previewInterval else { return }
        lastPreviewTime = frame.timestamp
        previewBusy = true
        let buffer = PixelBufferBox(frame.capturedImage), context = context
        Task.detached(priority: .utility) {
            let image = Self.upright(buffer.buffer, maxSide: 480, context: context)
            await MainActor.run {
                self.previewBusy = false
                if let image { self.onPreview?(image) }
            }
        }
    }

    private nonisolated static func upright(_ buffer: CVPixelBuffer, maxSide: CGFloat, context: CIContext) -> CGImage? {
        let image = CIImage(cvPixelBuffer: buffer).oriented(.right)
        let scale = min(1, maxSide / max(image.extent.width, image.extent.height))
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return context.createCGImage(scaled, from: scaled.extent)
    }

    // MARK: Part

    func detectObject(focus: CGPoint, expected: ObjectLocator.Estimate?, previous: CGRect?) async -> LiveObjectMask? {
        guard let frame = session.currentFrame else { return nil }
        var hint = PartSegmenter.Hint(focus: focus)
        if let expected {
            // Part already fixed: its cylinder seen from where the camera is now.
            let camera = Self.uprightCamera(frame.camera)
            let bottom = min(expected.center.y - expected.height / 2, expected.tableHeight ?? .infinity)
            hint.region = camera.region(center: expected.center, radius: expected.radius, bottom: bottom,
                                        top: expected.center.y + expected.height / 2)
        } else {
            hint.region = previous
        }
        // The sheet codes seen recently: whatever contains them is the sheet, not the part.
        if let sheet = lastSheet, frame.timestamp - sheet.time < 1.5 { hint.background = Array(sheet.centers.values) }
        let buffer = PixelBufferBox(frame.capturedImage)
        let mask = try? await PartSegmenter.segment(buffer.buffer, orientation: .right, hint: hint, context: context)?.mask
        // Only before starting: that is when the advice about the part is given.
        if let mask, expected == nil { appearance = Self.appearance(of: mask, frame: frame, buffer: buffer) }
        return mask
    }

    private(set) var appearance: PartAppearance?

    /// ARKit points inside the silhouette and median brightness of the part (the frame's luma plane).
    private static func appearance(of mask: LiveObjectMask, frame: ARFrame, buffer: PixelBufferBox) -> PartAppearance? {
        let camera = frame.camera, view = camera.viewMatrix(for: .portrait)
        let viewport = CGSize(width: mask.width, height: mask.height)
        var features = 0
        for p in frame.rawFeaturePoints?.points ?? [] where (view * SIMD4(p, 1)).z < 0 {
            let s = camera.projectPoint(p, orientation: .portrait, viewportSize: viewport)
            if mask.contains(x: Int(s.x), y: Int(s.y)) { features += 1 }
        }
        let image = buffer.buffer
        guard CVPixelBufferGetPlaneCount(image) > 0 else { return nil }
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(image, 0) else { return nil }
        let w = CVPixelBufferGetWidthOfPlane(image, 0), h = CVPixelBufferGetHeightOfPlane(image, 0)
        let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(image, 0), luma = base.assumingMemoryBound(to: UInt8.self)
        var values: [UInt8] = []
        for my in stride(from: 0, to: mask.height, by: 2) {
            for mx in stride(from: 0, to: mask.width, by: 2) where mask.contains(x: mx, y: my) {
                // Portrait (u, v) → sensor image (x, y): x = v, y = 1 − u.
                let x = min(w - 1, my * w / mask.height), y = min(h - 1, (mask.width - 1 - mx) * h / mask.width)
                values.append(luma[y * rowBytes + x])
            }
        }
        guard values.count >= 30 else { return nil }
        values.sort()
        return PartAppearance(features: features, brightness: Double(values[values.count / 2]) / 255)
    }

    /// The ARKit camera as that of a guided photo (portrait), to project with `ShotCamera`.
    nonisolated static func uprightCamera(_ camera: ARCamera) -> ShotCamera {
        let k = camera.intrinsics, res = camera.imageResolution
        let w = Int(res.width), h = Int(res.height)
        let intrinsics = CameraIntrinsics(fx: Double(k[1][1]), fy: Double(k[0][0]), cx: Double(h) - Double(k[2][1]), cy: Double(k[2][0]),
                                          referenceSize: PixelSize(width: h, height: w))
        let t = camera.transform
        let m = simd_double4x4(columns: (SIMD4<Double>(t.columns.0), SIMD4<Double>(t.columns.1), SIMD4<Double>(t.columns.2),
                                         SIMD4<Double>(t.columns.3)))
        return ShotCamera(cameraToWorld: m, intrinsics: intrinsics, size: PixelSize(width: h, height: w))
    }

    static let lowLightISO: Float = 1600

    private var captureDevice: AVCaptureDevice? { ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera }

    /// Last markers seen (normalized centers in the portrait image) and their frame, to place the sheet.
    private var lastSheet: (time: TimeInterval, frame: ARFrame, centers: [Int: CGPoint], corners: [Int: [CGPoint]])?

    func detectSheet() async -> Set<Int> {
        guard let frame = session.currentFrame else { return [] }
        let box = PixelBufferBox(frame.capturedImage), context = context
        // At 1600 px a 22 mm marker at 35 cm has ~4 px per module: enough to read the QR.
        guard let image = await Task.detached(priority: .utility, operation: {
            Self.upright(box.buffer, maxSide: 1600, context: context)
        }).value else { return [] }
        let sightings = (try? await MarkerDetector.detect(in: image)) ?? []
        let w = Double(image.width), h = Double(image.height)
        var centers: [Int: CGPoint] = [:]
        var corners: [Int: [CGPoint]] = [:]
        for s in sightings {
            centers[s.id] = CGPoint(x: s.center[0] / w, y: s.center[1] / h)
            corners[s.id] = s.corners.map { CGPoint(x: $0[0] / w, y: $0[1] / h) }
        }
        lastSheet = (frame.timestamp, frame, centers, corners)
        return Set(sightings.map(\.id))
    }

    func lensSmudge() async -> Float? {
        guard let before = session.currentFrame.map({ (time: $0.timestamp, pose: $0.camera.transform) }) else { return nil }
        try? await Task.sleep(for: .milliseconds(90))
        // A blurry image also looks dirty.
        guard let frame = session.currentFrame,
              LensCheck.isSteady(before.pose, frame.camera.transform, seconds: frame.timestamp - before.time) else { return nil }
        let box = PixelBufferBox(frame.capturedImage), context = context
        return await Task.detached(priority: .utility) {
            guard let image = Self.upright(box.buffer, maxSide: CGFloat(LensSmudge.imageLongSide), context: context) else { return nil }
            return await LensSmudge.confidence(in: image)
        }.value
    }

    func locateSheet(size: CalibrationSheetInfo) async -> SheetPlacement? {
        let plane = CalibrationSheet.place(markers: await sheetMarkersInWorld())
        guard let sheet = lastSheet else { return plane }
        // The corners of the codes, with the known size of the sheet: it does not depend on ARKit having found the table.
        let camera = Self.uprightCamera(sheet.frame.camera), known = size.corners
        var directions: [SIMD3<Double>] = [], points: [SIMD2<Double>] = []
        for (id, seen) in sheet.corners {
            guard let real = known[id], real.count == seen.count else { continue }
            directions += seen.map { camera.direction(normalized: $0) }
            points += real
        }
        let y = Double(sheet.frame.camera.transform.columns.3.y)
        return CalibrationSheet.best(plane: plane, size: CalibrationSheet.place(from: sheet.frame.camera.transform.position, directions: directions, points: points),
                                     cameraHeight: y)
    }

    func sheetMarkersInWorld() async -> [Int: SIMD3<Double>] {
        if lastSheet.map({ (session.currentFrame?.timestamp ?? 0) - $0.time > 1.5 }) ?? true { _ = await detectSheet() }
        guard let sheet = lastSheet, sheet.centers.count >= 2 else { return [:] }
        // Ray from each marker against the table (the codes give ARKit more than enough texture to estimate the plane).
        var world: [Int: SIMD3<Double>] = [:]
        for (id, c) in sheet.centers {
            let query = sheet.frame.raycastQuery(from: CGPoint(x: c.y, y: 1 - c.x), allowing: .estimatedPlane, alignment: .horizontal)
            if let hit = session.raycast(query).first {
                let t = hit.worldTransform.columns.3
                world[id] = SIMD3(Double(t.x), Double(t.y), Double(t.z))
            }
        }
        return world
    }

    func locateObject(mask: LiveObjectMask, sheet: SheetPlacement?) async -> ObjectLocator.Estimate? {
        guard let frame = session.currentFrame, let box = mask.boundingBox else { return nil }
        let camera = Self.uprightCamera(frame.camera), origin = frame.camera.transform.position
        func ray(_ x: CGFloat, _ y: CGFloat) -> SIMD3<Double> { camera.direction(normalized: CGPoint(x: x, y: y)) }
        func bySilhouette(_ table: Double) -> ObjectLocator.Estimate? {
            ObjectLocator.estimate(rayOrigin: origin, bottom: ray(box.midX, box.maxY), top: ray(box.midX, box.minY),
                                   left: ray(box.minX, box.midY), right: ray(box.maxX, box.midY), tableHeight: table, near: sheet?.center)
        }
        // A silhouette with codes inside is the sheet, not the part: the middle of the sheet is a better answer.
        if sheet != nil, let codes = lastSheet?.centers.values, codes.count(where: { mask.contains(normalized: $0) }) >= 2 { return nil }
        // With the sheet the height of the table is known: the silhouette is enough.
        if let sheet, let estimate = bySilhouette(sheet.tableHeight) { return estimate }
        // ARKit points that fall inside the silhouette.
        let view = frame.camera.viewMatrix(for: .portrait), viewport = CGSize(width: mask.width, height: mask.height)
        var points: [SIMD3<Double>] = []
        for p in frame.rawFeaturePoints?.points ?? [] where (view * SIMD4(p, 1)).z < 0 {
            let s = frame.camera.projectPoint(p, orientation: .portrait, viewportSize: viewport)
            if mask.contains(x: Int(s.x), y: Int(s.y)) { points.append(SIMD3<Double>(p)) }
        }
        let table = tableHeight(frame: frame, base: CGPoint(x: box.midX, y: min(0.999, box.maxY + 0.01)), width: box.width)
        return ObjectLocator.estimate(points: points, tableHeight: table) ?? table.flatMap(bySilhouette)
    }

    /// Table height: ray from the base of the silhouette against the horizontal surface ARKit sees *there*. Any other surface it knows
    /// is no use: it used to take the highest one below the camera, and on a glossy black table that was where the phone had been
    /// lying before, 44 cm lower; the dome ended up behind the part and slid with the phone.
    private func tableHeight(frame: ARFrame, base: CGPoint, width: CGFloat) -> Double? {
        for target in [ARRaycastQuery.Target.existingPlaneGeometry, .estimatedPlane] {
            for u in [base.x, base.x - width / 4, base.x + width / 4] {
                let query = frame.raycastQuery(from: CGPoint(x: base.y, y: 1 - u), allowing: target, alignment: .horizontal)
                if let hit = session.raycast(query).first { return Double(hit.worldTransform.columns.3.y) }
            }
        }
        return nil
    }

    // MARK: Optics

    var minimumFocusDistance: Double? {
        guard let mm = captureDevice?.minimumFocusDistance, mm > 0 else { return nil }
        return Double(mm) / 1000
    }

    /// A world point in the sensor image (0…1), as the camera's points of interest expect it.
    private func sensorPoint(_ point: SIMD3<Double>) -> CGPoint? {
        guard let frame = session.currentFrame else { return nil }
        let camera = frame.camera
        let world = SIMD3<Float>(point)
        guard (camera.viewMatrix(for: .landscapeRight) * SIMD4(world, 1)).z < 0 else { return nil }
        let size = camera.imageResolution
        let p = camera.projectPoint(world, orientation: .landscapeRight, viewportSize: size)
        let poi = CGPoint(x: p.x / size.width, y: p.y / size.height)
        return (0...1).contains(poi.x) && (0...1).contains(poi.y) ? poi : nil
    }

    func lockOptics(meteringAt point: SIMD3<Double>?) async -> LockedCameraParameters? {
        guard let configuration, let device = ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera else { return nil }
        configuration.isAutoFocusEnabled = false
        // The table has already been found: ARKit keeps the planes it has and stops looking for more, which is work it does
        // on every frame of the scan. A new world looks for it again.
        configuration.planeDetection = []
        session.run(configuration)
        // First time: exposure metered on the part (like tapping it in the Camera app) and wait for it to settle.
        if device.exposureMode != .locked, let point, let poi = sensorPoint(point), device.isExposurePointOfInterestSupported,
           device.isExposureModeSupported(.continuousAutoExposure), (try? device.lockForConfiguration()) != nil {
            device.exposurePointOfInterest = poi
            device.exposureMode = .continuousAutoExposure
            device.unlockForConfiguration()
            let start = Date()
            try? await Task.sleep(for: .milliseconds(120))
            while device.isAdjustingExposure, Date().timeIntervalSince(start) < 1.2 {
                try? await Task.sleep(for: .milliseconds(30))
            }
        }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            // Exposure and white balance locked (same color in all photos). Not focus: when moving around the part the
            // distance changes and, with fixed focus, the part came out blurry. `focus(on:)` handles it.
            if device.isExposureModeSupported(.locked) { device.exposureMode = .locked }
            if device.isWhiteBalanceModeSupported(.locked) { device.whiteBalanceMode = .locked }
        } catch {
            return nil
        }
        let gains = device.deviceWhiteBalanceGains
        lockedExif = (iso: device.iso, exposure: device.exposureDuration.seconds, aperture: device.lensAperture)
        return LockedCameraParameters(deviceModel: UIDevice.current.model, deviceType: device.deviceType.rawValue,
                                      lensPosition: device.lensPosition,
                                      exposureDurationSeconds: device.exposureDuration.seconds, iso: device.iso,
                                      whiteBalanceGains: .init(red: gains.redGain, green: gains.greenGain, blue: gains.blueGain),
                                      photoDimensions: photoSize ?? PixelSize(width: 0, height: 0))
    }

    /// Focus point of interest at the center of the part projected onto the sensor image, plus one autofocus (ARKit has had
    /// its autofocus off since `lockOptics`: we control it ourselves).
    func focus(on point: SIMD3<Double>, wait: Bool) async {
        guard let device = captureDevice, let poi = sensorPoint(point), (try? device.lockForConfiguration()) != nil else { return }
        if device.isFocusPointOfInterestSupported { device.focusPointOfInterest = poi }
        if device.isFocusModeSupported(.autoFocus) { device.focusMode = .autoFocus }
        device.unlockForConfiguration()
        guard wait else { return }
        // Waits for focusing to start and finish (~0.7 s at most).
        let start = Date()
        try? await Task.sleep(for: .milliseconds(60))
        while device.isAdjustingFocus, Date().timeIntervalSince(start) < 0.7 {
            try? await Task.sleep(for: .milliseconds(25))
        }
    }

    func unlockOptics() {
        if let configuration {
            configuration.isAutoFocusEnabled = true
            configuration.planeDetection = [.horizontal]
            session.run(configuration)
        }
        guard let device = ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera,
              (try? device.lockForConfiguration()) != nil else { return }
        if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
        if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { device.whiteBalanceMode = .continuousAutoWhiteBalance }
        device.unlockForConfiguration()
    }

    // MARK: Photo

    func capture() async throws -> GuidedShot {
        let settings = configuration?.videoFormat.defaultPhotoSettings
        let raw: RawShot = try await withCheckedThrowingContinuation { cont in
            // If ARKit did not answer (an interruption right when shooting), the shutter stayed busy forever.
            let once = OnceFlag()
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
                if once.take() { cont.resume(throwing: CameraError.captureFailed("the camera didn't respond; trying again")) }
            }
            session.captureHighResolutionFrame(using: settings) { frame, error in
                guard once.take() else { return }
                guard let frame else {
                    cont.resume(throwing: CameraError.captureFailed(error?.localizedDescription ?? "ARKit didn't return the photo"))
                    return
                }
                var tracking = "normal"
                if case .limited(let r) = frame.camera.trackingState { tracking = "limited:\(r)" }
                cont.resume(returning: RawShot(buffer: PixelBufferBox(frame.capturedImage), transform: frame.camera.transform,
                                               intrinsics: frame.camera.intrinsics, tracking: tracking))
            }
        }
        let context = context, model = UIDevice.current.model
        let exif = lockedExif
        let encoded = try await Task.detached(priority: .userInitiated) { try Self.encode(raw, model: model, exif: exif, context: context) }.value
        photoSize = encoded.uprightSize
        return GuidedShot(photo: CapturedPhoto(fileData: encoded.data, fileExtension: "heic", preview: nil, previewImage: encoded.preview,
                                               depth: nil, uprightSize: encoded.uprightSize, intrinsics: encoded.intrinsics),
                          position: raw.transform.position, forward: raw.transform.forward, transform: raw.transform,
                          tracking: raw.tracking)
    }

    /// It can be taken only once, from any thread.
    private final class OnceFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var taken = false
        func take() -> Bool { lock.withLock { defer { taken = true }; return !taken } }
    }

    private struct RawShot: Sendable {
        var buffer: PixelBufferBox
        var transform: simd_float4x4
        var intrinsics: simd_float3x3
        var tracking: String
    }

    private struct Encoded: Sendable {
        var data: Data
        var preview: CGImage?
        var uprightSize: PixelSize
        var intrinsics: CameraIntrinsics
    }

    /// HEIC already in portrait, with the equivalent focal length in the EXIF (RealityKit uses it as a starting point).
    private nonisolated static func encode(_ raw: RawShot, model: String, exif lock: (iso: Float, exposure: Double, aperture: Float)?,
                                           context: CIContext) throws -> Encoded {
        let buffer = raw.buffer.buffer
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        let k = raw.intrinsics
        let fx = Double(k[0][0]), fy = Double(k[1][1]), cx = Double(k[2][0]), cy = Double(k[2][1])
        // Rotate 90° to the right: u = H − y, v = x.
        let uprightSize = PixelSize(width: h, height: w)
        let intrinsics = CameraIntrinsics(fx: fy, fy: fx, cx: Double(h) - cy, cy: cx, referenceSize: uprightSize)
        let focal35 = Int((fx * 43.27 / Double(w * w + h * h).squareRoot()).rounded())
        var exif: [CFString: Any] = [kCGImagePropertyExifFocalLenIn35mmFilm: focal35]
        if let lock {
            exif[kCGImagePropertyExifISOSpeedRatings] = [Int(lock.iso.rounded())]
            exif[kCGImagePropertyExifExposureTime] = lock.exposure
            exif[kCGImagePropertyExifFNumber] = Double(lock.aperture)
        }
        let image = CIImage(cvPixelBuffer: buffer).oriented(.right).settingProperties([
            kCGImagePropertyExifDictionary: exif,
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Apple", kCGImagePropertyTIFFModel: model + " · ARKit"],
        ])
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let data = context.heifRepresentation(of: image, format: .RGBA8, colorSpace: space,
                                                    options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.92])
        else { throw CameraError.captureFailed("couldn't encode the photo") }
        return Encoded(data: data, preview: upright(buffer, maxSide: 1024, context: context), uprightSize: uprightSize, intrinsics: intrinsics)
    }
}

/// `CVPixelBuffer` across tasks: ARKit does not write to it again once the frame has been delivered.
struct PixelBufferBox: @unchecked Sendable {
    let buffer: CVPixelBuffer
    init(_ buffer: CVPixelBuffer) { self.buffer = buffer }
}
#endif
