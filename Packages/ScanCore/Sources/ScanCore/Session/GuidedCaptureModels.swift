import Foundation

/// ARKit pose of a guided capture shot.
///
/// ARKit world frame of its pass: meters, Y axis up (aligned with gravity), arbitrary origin and heading per pass. Each
/// pass (normal, flipped) has its own world: only poses from the same pass are compared.
public struct ARKitShotPose: Codable, Sendable, Equatable {
    /// 1 = first pass (part in its position), 2 = part flipped, …
    public var pass: Int
    /// Optical center of the camera in the pass's world (m).
    public var position: Vector3
    /// Optical axis (unit vector, toward where the camera looks).
    public var forward: Vector3
    /// Full `ARCamera.transform` (camera → world, 16 values in column order). ARKit axes in the sensor's native orientation
    /// (landscape): +X right, +Y up, −Z forward.
    public var transform: [Double]
    /// `normal` or the reason tracking was limited at the shot.
    public var tracking: String

    public init(pass: Int, position: Vector3, forward: Vector3, transform: [Double], tracking: String = "normal") {
        self.pass = pass
        self.position = position
        self.forward = forward
        self.transform = transform
        self.tracking = tracking
    }
}

/// What the iPhone knows about the part during guided capture (one entry per pass).
public struct GuidedCaptureInfo: Codable, Sendable, Equatable {
    public struct Pass: Codable, Sendable, Equatable {
        public var id: Int
        public var flipped: Bool
        /// Center of the part in the pass's ARKit world (m). Refined with the intersection of the optical axes.
        public var center: Vector3
        /// Approximate horizontal radius of the part (m), measured with the Vision mask and ARKit points.
        public var radius: Double
        /// Approximate height of the part above the table (m).
        public var height: Double
        /// Height (Y) of the table plane in the pass's world, if ARKit detected it (m).
        public var tableHeight: Double?
        /// Dome points of this pass and those already photographed (`CaptureDome` ids).
        public var targetsTotal: Int
        public var capturedTargets: [Int]
        /// The part was turned by hand on the table (degrees, around the vertical) before this pass, to photograph from the
        /// same spot the side that was out of reach. `nil` = it was not moved.
        public var rotationDegrees: Double?
        /// Points that were skipped (out of reach).
        public var skippedTargets: [Int]?
        /// Capture by turning the part in place: chosen reach (`CaptureDome.Reach`), turn number (0 = not turned), heading
        /// it is photographed from (ARKit world) and which points of the whole dome were due in this pass.
        public var reach: String?
        public var turn: Int?
        public var userAzimuth: Double?
        public var targetIDs: [Int]?
        /// The turn was measured with the calibration sheet (which turned with the part) and is not the nominal one.
        public var rotationMeasured: Bool?
        /// The sheet turned with the part: it stays fixed relative to it and is valid for scale. If the part turned on a
        /// stationary sheet, the sheet appears in two places in the model and those photos do not count for the sheet
        /// scale.
        public var sheetTurned: Bool?

        /// The part moved relative to the surroundings (flipped or turned): the Mac needs to isolate it in each photo to
        /// join the passes.
        public var movedPart: Bool { flipped || rotationDegrees != nil }

        public init(id: Int, flipped: Bool, center: Vector3, radius: Double, height: Double, tableHeight: Double?,
                    targetsTotal: Int, capturedTargets: [Int] = [], rotationDegrees: Double? = nil) {
            self.rotationDegrees = rotationDegrees
            self.id = id
            self.flipped = flipped
            self.center = center
            self.radius = radius
            self.height = height
            self.tableHeight = tableHeight
            self.targetsTotal = targetsTotal
            self.capturedTargets = capturedTargets
        }
    }

    public var passes: [Pass]
    /// Size of the ARKit photos (portrait) and whether they reached the sensor's full resolution.
    public var photoSize: PixelSize?

    public init(passes: [Pass] = [], photoSize: PixelSize? = nil) {
        self.passes = passes
        self.photoSize = photoSize
    }
}

/// Metric scale from comparing the camera positions measured by ARKit (real meters, from the IMU) with those reconstructed
/// by photogrammetry (model units). Works on any iPhone.
public struct ARKitScaleEstimate: Codable, Sendable, Equatable {
    /// Same meaning as `ScaleCalibration.factor`.
    public var factor: Double
    /// Median absolute deviation of the distance ratios, relative (0.01 = 1%).
    public var relativeMAD: Double
    /// Camera pairs used and shots with a pose on both sides.
    public var pairsUsed: Int
    public var shotsUsed: Int
    /// Residual error after aligning the trajectories (similarity), in real millimeters.
    public var residualRMSMillimeters: Double
    public var estimatedAt: Date

    public init(factor: Double, relativeMAD: Double, pairsUsed: Int, shotsUsed: Int, residualRMSMillimeters: Double,
                estimatedAt: Date = Date()) {
        self.factor = factor
        self.relativeMAD = relativeMAD
        self.pairsUsed = pairsUsed
        self.shotsUsed = shotsUsed
        self.residualRMSMillimeters = residualRMSMillimeters
        self.estimatedAt = estimatedAt
    }
}
