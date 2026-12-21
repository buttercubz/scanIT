import ARKit
import CoreGraphics
import Foundation
import ScanCore
import simd

/// What guided capture needs to know about each frame (~30 per second).
struct GuidedFrame {
    var time: TimeInterval
    /// Optical center and optical axis in the pass's ARKit world (m).
    var position: SIMD3<Double>
    var forward: SIMD3<Double>
    /// Camera → world.
    var transform: simd_float4x4
    var trackingNormal: Bool
    /// Why tracking is limited, in English.
    var trackingProblem: String?
    /// Low light: ARKit estimates it as low or the sensor is at high ISO (photos would come out noisy or blurry).
    var lowLight = false
    /// Sensor ISO right now (if known).
    var iso: Float?
    /// Projects a world point to the view (portrait, full-screen image cropped like the camera). `nil` if it falls behind
    /// the camera.
    var project: (SIMD3<Double>, CGSize) -> CGPoint?
}

/// Guided capture photo with its pose.
struct GuidedShot {
    var photo: CapturedPhoto
    var position: SIMD3<Double>
    var forward: SIMD3<Double>
    var transform: simd_float4x4
    var tracking: String
    /// Silhouette of the part in the photo, if it is already known (simulator). On the iPhone it comes later, from `MaskWorker`.
    var mask: LiveObjectMask?
}

/// Source of guided capture: ARKit on the iPhone or the synthetic scene in the simulator.
@MainActor
protocol GuidedSource: AnyObject {
    /// ARKit session for the camera view; `nil` if the preview arrives as images (simulator).
    var arSession: ARSession? { get }
    /// Last small frame (simulator: it is the preview; iPhone: it goes to the live link with the Mac).
    var onPreview: ((CGImage) -> Void)? { get set }
    /// Seconds between two of those frames; `nil`, none (nobody is watching: rendering them only heats the iPhone).
    var previewInterval: Double? { get set }
    var onFrame: ((GuidedFrame) -> Void)? { get set }
    /// The camera was interrupted (a call, another app): on return, ARKit may start a new world.
    var onInterruption: (() -> Void)? { get set }
    /// The camera stopped with an error and does not come back on its own.
    var onFailure: ((String) -> Void)? { get set }
    /// Size and rate of the video it works with, for the record of what the scan used.
    var video: String? { get }
    /// Photo resolution (portrait), known after the first one.
    var photoSize: PixelSize? { get }
    /// Focal length of the photos in pixels (approx. before the first one), to compute how much they can move.
    var photoFocalPixels: Double? { get }

    func start() throws
    func stop()
    /// New pass (flipped part): ARKit starts a new world.
    func resetWorld()
    /// Part silhouette in the current frame; `focus` normalized in the portrait image. `expected` (the already fixed part)
    /// or `previous` (the box of the last silhouette) say where to look, so as not to take the sheet for the part.
    func detectObject(focus: CGPoint, expected: ObjectLocator.Estimate?, previous: CGRect?) async -> LiveObjectMask?
    /// Calibration sheet markers in sight (ids), to confirm the sheet before starting.
    func detectSheet() async -> Set<Int>
    /// Center and size of the part in the ARKit world from its silhouette. `sheet`: where the calibration sheet is, if it is in sight.
    func locateObject(mask: LiveObjectMask, sheet: SheetPlacement?) async -> ObjectLocator.Estimate?
    /// The calibration sheet in the ARKit world (center and table height) from the markers in sight. `size`: its measurements.
    func locateSheet(size: CalibrationSheetInfo) async -> SheetPlacement?
    /// Where the codes in sight are in the ARKit world (m), to check at what size the sheet was printed.
    func sheetMarkersInWorld() async -> [Int: SIMD3<Double>]
    /// Texture and light of the part in the last silhouette searched.
    var appearance: PartAppearance? { get }
    /// Lens dirtiness (0…1) in the current frame; `nil` if the phone is moving or it cannot be known.
    func lensSmudge() async -> Float?
    /// Locks exposure and white balance. The first time it meters exposure on `meteringAt` (the part), not on the whole
    /// scene: a white part on a dark table (or the other way round) came out blown out or muddy. If it was already locked
    /// (later passes) it is not metered again: same lighting and color in all photos.
    func lockOptics(meteringAt point: SIMD3<Double>?) async -> LockedCameraParameters?
    /// The closest the camera can focus (m), if known.
    var minimumFocusDistance: Double? { get }
    func unlockOptics()
    /// Focuses on a world point (the part). `wait`: wait for focusing to finish (before a photo).
    func focus(on point: SIMD3<Double>, wait: Bool) async
    func capture() async throws -> GuidedShot
    /// Simulator: the current hint, for the "virtual user" to follow.
    func follow(_ hint: GuidedShutter.Hint?)
}

extension GuidedSource {
    var video: String? { nil }
    var minimumFocusDistance: Double? { nil }
    var appearance: PartAppearance? { nil }
    func lensSmudge() async -> Float? { nil }
    func sheetMarkersInWorld() async -> [Int: SIMD3<Double>] { [:] }
    func follow(_ hint: GuidedShutter.Hint?) {}
    func focus(on point: SIMD3<Double>, wait: Bool) async {}
}

extension simd_float4x4 {
    var position: SIMD3<Double> { SIMD3(Double(columns.3.x), Double(columns.3.y), Double(columns.3.z)) }
    /// Optical axis: the camera's −Z (ARKit and OpenGL).
    var forward: SIMD3<Double> { simd_normalize(-SIMD3(Double(columns.2.x), Double(columns.2.y), Double(columns.2.z))) }
    var double: simd_double4x4 {
        simd_double4x4(columns: (SIMD4<Double>(columns.0), SIMD4<Double>(columns.1), SIMD4<Double>(columns.2), SIMD4<Double>(columns.3)))
    }
    var array: [Double] { (0..<4).flatMap { c in (0..<4).map { r in Double(self[c][r]) } } }
}

extension SIMD3 where Scalar == Double {
    var vector3: Vector3 { Vector3(x: x, y: y, z: z) }
}
