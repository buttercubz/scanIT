import Foundation

/// Image profile chosen on the iPhone for the whole session.
public enum CaptureMode: String, Codable, Sendable, CaseIterable {
    /// 48 MP HEIF (8064 × 6048) from the physical wide-angle camera.
    case heif48
    /// 12 MP linear Bayer RAW (.dng).
    case bayerRaw12

    public var fileExtension: String {
        switch self {
        case .heif48: "heic"
        case .bayerRaw12: "dng"
        }
    }

    public var displayName: String {
        switch self {
        case .heif48: "HEIF 48 MP"
        case .bayerRaw12: "Bayer RAW 12 MP"
        }
    }
}

/// Depth source per photo. On devices without LiDAR (e.g. iPhone 15 Plus) it is `.none`.
public enum DepthSource: String, Codable, Sendable, CaseIterable {
    case none
    /// `builtInLiDARDepthCamera`: metric depth in meters (DepthFloat32).
    case lidar
    /// `builtInDualWideCamera` (iPhone without LiDAR): depth from disparity between the two rear cameras. Metric only if
    /// the camera reports it as absolute; for now it is only used to check the scale and does not go into the
    /// reconstruction.
    case stereo
    /// `builtInTrueDepthCamera` (the Face ID front camera): infrared structured light, metric, from 20 to 50 cm. It counts
    /// like the LiDAR one (scale and reconstruction).
    case truedepth

    public var displayName: String {
        switch self {
        case .none: "no depth"
        case .lidar: "LiDAR"
        case .stereo: "stereo"
        case .truedepth: "TrueDepth"
        }
    }

    /// Depth in real meters (not just shape).
    public var isMetric: Bool { self == .lidar || self == .truedepth }
}

/// How the app obtained the LiDAR depth alongside the high-resolution photos.
public enum DepthStrategy: String, Codable, Sendable, CaseIterable {
    /// Each photo carries its own `AVDepthData` (the format supports depth at the chosen resolution).
    case perPhoto
    /// The 48 MP format does not support depth: every N shots a shot with depth is taken at a lower resolution.
    case alternating
}

/// Pinhole intrinsics in pixels, referred to the image ALREADY ROTATED upright (EXIF orientation applied).
public struct CameraIntrinsics: Codable, Sendable, Equatable {
    public var fx: Double
    public var fy: Double
    public var cx: Double
    public var cy: Double
    /// Image dimensions that fx, fy, cx, cy refer to.
    public var referenceSize: PixelSize

    public init(fx: Double, fy: Double, cx: Double, cy: Double, referenceSize: PixelSize) {
        self.fx = fx
        self.fy = fy
        self.cx = cx
        self.cy = cy
        self.referenceSize = referenceSize
    }

    /// Rescales to another resolution with the same aspect ratio (e.g. to the depth map).
    public func scaled(to size: PixelSize) -> CameraIntrinsics {
        let sx = Double(size.width) / Double(referenceSize.width)
        let sy = Double(size.height) / Double(referenceSize.height)
        return CameraIntrinsics(fx: fx * sx, fy: fy * sy, cx: cx * sx, cy: cy * sy, referenceSize: size)
    }

    /// Transforms sensor intrinsics (unrotated) to the image with the EXIF orientation applied. `exifOrientation` follows
    /// the TIFF/EXIF 1…8 convention (`CGImagePropertyOrientation.rawValue`).
    public func applyingEXIFOrientation(_ exifOrientation: UInt32) -> CameraIntrinsics {
        let w = Double(referenceSize.width), h = Double(referenceSize.height)
        switch exifOrientation {
        case 2: // horizontal mirror
            return .init(fx: fx, fy: fy, cx: w - cx, cy: cy, referenceSize: referenceSize)
        case 3: // 180°
            return .init(fx: fx, fy: fy, cx: w - cx, cy: h - cy, referenceSize: referenceSize)
        case 4: // vertical mirror
            return .init(fx: fx, fy: fy, cx: cx, cy: h - cy, referenceSize: referenceSize)
        case 5: // transposed
            return .init(fx: fy, fy: fx, cx: cy, cy: cx, referenceSize: .init(width: Int(h), height: Int(w)))
        case 6: // rotate 90° clockwise to display (typical iPhone portrait)
            return .init(fx: fy, fy: fx, cx: h - cy, cy: cx, referenceSize: .init(width: Int(h), height: Int(w)))
        case 7: // transverse
            return .init(fx: fy, fy: fx, cx: h - cy, cy: w - cx, referenceSize: .init(width: Int(h), height: Int(w)))
        case 8: // rotate 90° counterclockwise to display
            return .init(fx: fy, fy: fx, cx: cy, cy: w - cx, referenceSize: .init(width: Int(h), height: Int(w)))
        default:
            return self
        }
    }
}

/// Height ring of the guided capture.
public enum CaptureRing: String, Codable, Sendable, CaseIterable, Hashable {
    case low
    case mid
    case high
    /// Additional pass with the part flipped (bottom face).
    case flipped
    /// Free detail shots.
    case detail

    /// Nominal camera elevation above the part's plane, in degrees.
    public var nominalElevationDegrees: Double? {
        switch self {
        case .low: 10
        case .mid: 45
        case .high: 70
        case .flipped: 30
        case .detail: nil
        }
    }

    public var displayName: String {
        switch self {
        case .low: "Low"
        case .mid: "45°"
        case .high: "Top"
        case .flipped: "Flipped"
        case .detail: "Detail"
        }
    }
}

/// Serializable 3D vector (gravity in g units, model points in meters).
public struct Vector3: Codable, Sendable, Equatable, Hashable {
    public var x: Double
    public var y: Double
    public var z: Double

    public init(x: Double, y: Double, z: Double) {
        self.x = x
        self.y = y
        self.z = z
    }

    public init(_ v: SIMD3<Float>) {
        self.init(x: Double(v.x), y: Double(v.y), z: Double(v.z))
    }

    public var simd: SIMD3<Double> { SIMD3(x, y, z) }
    public var simdFloat: SIMD3<Float> { SIMD3(Float(x), Float(y), Float(z)) }
}

public struct PixelSize: Codable, Sendable, Equatable, Hashable {
    public var width: Int
    public var height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }
}

public struct WhiteBalanceGains: Codable, Sendable, Equatable {
    public var red: Float
    public var green: Float
    public var blue: Float

    public init(red: Float, green: Float, blue: Float) {
        self.red = red
        self.green = green
        self.blue = blue
    }
}

/// Optical parameters locked for the whole session.
public struct LockedCameraParameters: Codable, Sendable, Equatable {
    public var deviceModel: String
    /// Type of AVCaptureDevice used; it must be the physical wide-angle camera.
    public var deviceType: String
    public var lensPosition: Float
    public var exposureDurationSeconds: Double
    public var iso: Float
    public var whiteBalanceGains: WhiteBalanceGains
    public var photoDimensions: PixelSize
    /// 35 mm equivalent focal length reported by the device, if known.
    public var focalLength35mmEquivalent: Float?

    public init(
        deviceModel: String,
        deviceType: String,
        lensPosition: Float,
        exposureDurationSeconds: Double,
        iso: Float,
        whiteBalanceGains: WhiteBalanceGains,
        photoDimensions: PixelSize,
        focalLength35mmEquivalent: Float? = nil
    ) {
        self.deviceModel = deviceModel
        self.deviceType = deviceType
        self.lensPosition = lensPosition
        self.exposureDurationSeconds = exposureDurationSeconds
        self.iso = iso
        self.whiteBalanceGains = whiteBalanceGains
        self.photoDimensions = photoDimensions
        self.focalLength35mmEquivalent = focalLength35mmEquivalent
    }
}

/// One shot of the session. Paths are relative to the session folder.
public struct ShotRecord: Codable, Sendable, Equatable, Identifiable {
    /// 1-based index; it is also the `PhotogrammetrySample` id.
    public var index: Int
    public var frameFile: String
    public var sha256: String
    public var byteCount: Int64
    public var maskFile: String?
    public var maskSHA256: String?
    /// The mask is of the part alone (`masks/NNNN_part.tif`), not of the whole foreground (sheet included).
    public var hasPartMask: Bool { maskFile?.hasSuffix("_part.tif") == true }
    /// `depth/NNNN_depth.tif`: float32 depth in meters, already rotated to portrait orientation (LiDAR mode only).
    public var depthFile: String?
    public var depthSHA256: String?
    /// What the camera said about its depth: `absolute` (metric) or `relative` (shape only, unknown scale).
    public var depthAccuracy: String?
    /// Where this shot's depth comes from (a combined scan has several kinds); `nil` = the session's.
    public var depthSource: DepthSource?
    /// Intrinsics of the shot (upright). Essential for fusing the LiDAR depth with the mesh.
    public var intrinsics: CameraIntrinsics?
    /// Resolution of the photo, already rotated; in `alternating` mode the shots with depth are smaller.
    public var imageSize: PixelSize?
    public var metaFile: String?
    /// `CMDeviceMotion.gravity` in the device frame (g units), captured with the app in portrait.
    public var gravity: Vector3?
    public var ring: CaptureRing
    /// Yaw relative to the session's first shot, in degrees [0, 360).
    public var yawDegrees: Double?
    /// Camera tilt relative to the horizon, in degrees (negative = looking down).
    public var pitchDegrees: Double?
    public var capturedAt: Date
    /// ARKit pose (guided capture only): gives the scale without LiDAR or sheet, and the crop volume.
    public var arkit: ARKitShotPose?
    /// Point of the guided dome that this shot covered (`CaptureDome`).
    public var domeTarget: Int?
    /// Marked on the Mac during curation; not sent to reconstruction.
    public var excluded: Bool
    public var exclusionReason: String?
    /// Scan this photo was brought from when combining two (`SessionMerge`).
    public var mergedFrom: UUID?
    /// It is one of the missing photos (`PhotoRequest`): it was taken another day, with the part in another place and
    /// perhaps lying down.
    public var requested: Bool?

    public var id: Int { index }

    /// Reason for photos that were retaken on the iPhone because they came out blurry: they are discarded by whoever was in
    /// front of the part, and neither the Mac's merging nor its pruning brings them back.
    public static let repeatedReason = "Retaken on the iPhone"
    /// Reason for photos the user removed by hand: only the user brings them back.
    public static let manualReason = "Excluded by hand"

    /// Sessions recorded before the apps were in English stored these reasons in Spanish. They are compared by value, so
    /// they are read as the current ones.
    static func currentReason(_ stored: String) -> String {
        switch stored {
        case "Repetida en el iPhone": repeatedReason
        case "Excluida a mano": manualReason
        default: stored.replacingOccurrences(of: "Desenfocada o movida (", with: "Out of focus or blurry (")
            .replacingOccurrences(of: " % de la mediana)", with: "% of the median)")
        }
    }

    /// The photo is from the front camera (TrueDepth), which looks out of the screen side.
    public var isFrontCamera: Bool { depthSource == .truedepth }

    /// Gravity in the axes of the camera that took the photo (x to the right, y up, looks toward −z), which is how
    /// RealityKit expects it. `gravity` is in the phone's axes: they match the rear camera, but the front one is rotated
    /// 180° about the vertical. Without this, TrueDepth scans came out tipped over by 90°.
    public var cameraGravity: Vector3? {
        gravity.map { isFrontCamera ? Vector3(x: -$0.x, y: $0.y, z: -$0.z) : $0 }
    }

    public init(
        index: Int,
        frameFile: String,
        sha256: String,
        byteCount: Int64,
        maskFile: String? = nil,
        maskSHA256: String? = nil,
        depthFile: String? = nil,
        depthSHA256: String? = nil,
        intrinsics: CameraIntrinsics? = nil,
        imageSize: PixelSize? = nil,
        metaFile: String? = nil,
        gravity: Vector3? = nil,
        ring: CaptureRing,
        yawDegrees: Double? = nil,
        pitchDegrees: Double? = nil,
        capturedAt: Date = Date(),
        arkit: ARKitShotPose? = nil,
        domeTarget: Int? = nil,
        excluded: Bool = false,
        exclusionReason: String? = nil
    ) {
        self.index = index
        self.frameFile = frameFile
        self.sha256 = sha256
        self.byteCount = byteCount
        self.maskFile = maskFile
        self.maskSHA256 = maskSHA256
        self.depthFile = depthFile
        self.depthSHA256 = depthSHA256
        self.intrinsics = intrinsics
        self.imageSize = imageSize
        self.metaFile = metaFile
        self.gravity = gravity
        self.ring = ring
        self.yawDegrees = yawDegrees
        self.pitchDegrees = pitchDegrees
        self.capturedAt = capturedAt
        self.arkit = arkit
        self.domeTarget = domeTarget
        self.excluded = excluded
        self.exclusionReason = exclusionReason
    }

    private enum CodingKeys: String, CodingKey {
        case index, frameFile, sha256, byteCount, maskFile, maskSHA256, depthFile, depthSHA256, depthAccuracy, depthSource, intrinsics, imageSize, metaFile
        case gravity, ring, yawDegrees, pitchDegrees, capturedAt, arkit, domeTarget, excluded, exclusionReason, mergedFrom, requested
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        index = try c.decode(Int.self, forKey: .index)
        frameFile = try c.decode(String.self, forKey: .frameFile)
        sha256 = try c.decode(String.self, forKey: .sha256)
        byteCount = try c.decode(Int64.self, forKey: .byteCount)
        maskFile = try c.decodeIfPresent(String.self, forKey: .maskFile)
        maskSHA256 = try c.decodeIfPresent(String.self, forKey: .maskSHA256)
        depthFile = try c.decodeIfPresent(String.self, forKey: .depthFile)
        depthSHA256 = try c.decodeIfPresent(String.self, forKey: .depthSHA256)
        depthAccuracy = try? c.decodeIfPresent(String.self, forKey: .depthAccuracy)
        depthSource = (try? c.decodeIfPresent(DepthSource.self, forKey: .depthSource)) ?? nil
        intrinsics = try c.decodeIfPresent(CameraIntrinsics.self, forKey: .intrinsics)
        imageSize = try c.decodeIfPresent(PixelSize.self, forKey: .imageSize)
        metaFile = try c.decodeIfPresent(String.self, forKey: .metaFile)
        gravity = try c.decodeIfPresent(Vector3.self, forKey: .gravity)
        ring = try c.decodeIfPresent(CaptureRing.self, forKey: .ring) ?? .detail
        yawDegrees = try c.decodeIfPresent(Double.self, forKey: .yawDegrees)
        pitchDegrees = try c.decodeIfPresent(Double.self, forKey: .pitchDegrees)
        capturedAt = try c.decodeIfPresent(Date.self, forKey: .capturedAt) ?? Date(timeIntervalSince1970: 0)
        arkit = (try? c.decodeIfPresent(ARKitShotPose.self, forKey: .arkit)) ?? nil
        domeTarget = try c.decodeIfPresent(Int.self, forKey: .domeTarget)
        excluded = try c.decodeIfPresent(Bool.self, forKey: .excluded) ?? false
        exclusionReason = try c.decodeIfPresent(String.self, forKey: .exclusionReason).map(Self.currentReason)
        mergedFrom = (try? c.decodeIfPresent(UUID.self, forKey: .mergedFrom)) ?? nil
        requested = (try? c.decodeIfPresent(Bool.self, forKey: .requested)) ?? nil
    }
}

/// Metric calibration from two points measured with calipers.
public struct ScaleCalibration: Codable, Sendable, Equatable {
    /// Points in coordinates of the reconstructed model (RealityKit meters).
    public var pointA: Vector3
    public var pointB: Vector3
    /// Real measurement between A and B taken with calipers, in millimeters.
    public var measuredMillimeters: Double
    /// Dimensionless factor: real mm = model_coordinate_m × 1000 × factor.
    public var factor: Double
    public var calibratedAt: Date

    public init(pointA: Vector3, pointB: Vector3, measuredMillimeters: Double, factor: Double, calibratedAt: Date = Date()) {
        self.pointA = pointA
        self.pointB = pointB
        self.measuredMillimeters = measuredMillimeters
        self.factor = factor
        self.calibratedAt = calibratedAt
    }
}

public enum ScaleSource: String, Codable, Sendable, CaseIterable {
    case none
    /// Calibration sheet with QR markers (works with any iPhone).
    case markers
    case lidar
    case caliper
    /// Camera trajectory measured by ARKit (guided capture, any iPhone; ±1–2%).
    case arkit
}

/// Metric scale estimated automatically by comparing the LiDAR depth with the mesh.
public struct DepthScaleEstimate: Codable, Sendable, Equatable {
    /// Same meaning as `ScaleCalibration.factor`.
    public var factor: Double
    /// Median absolute deviation of the ratios, relative (0.01 = 1%).
    public var relativeMAD: Double
    public var samplesUsed: Int
    public var shotsUsed: Int
    /// Residual LiDAR↔mesh error after applying the scale, in millimeters.
    public var residualRMSMillimeters: Double
    public var residualP90Millimeters: Double
    public var estimatedAt: Date

    public init(factor: Double, relativeMAD: Double, samplesUsed: Int, shotsUsed: Int,
                residualRMSMillimeters: Double, residualP90Millimeters: Double, estimatedAt: Date = Date()) {
        self.factor = factor
        self.relativeMAD = relativeMAD
        self.samplesUsed = samplesUsed
        self.shotsUsed = shotsUsed
        self.residualRMSMillimeters = residualRMSMillimeters
        self.residualP90Millimeters = residualP90Millimeters
        self.estimatedAt = estimatedAt
    }
}

/// `session.json`: contract between the capture app and any reconstruction engine.
public struct SessionManifest: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1
    public static let fileName = "session.json"

    public var schemaVersion: Int
    public var sessionID: UUID
    public var name: String
    public var createdAt: Date
    public var captureMode: CaptureMode
    public var depthSource: DepthSource
    public var depthStrategy: DepthStrategy?
    public var camera: LockedCameraParameters?
    public var shots: [ShotRecord]
    /// Manual 2-point calibration (calipers). With LiDAR it serves as verification.
    public var calibration: ScaleCalibration?
    /// Automatic LiDAR scale, if the session has depth and has already been reconstructed.
    public var depthScale: DepthScaleEstimate?
    /// The same estimate with the stereo depth of the dual camera: a scale check on iPhones without LiDAR (not used for
    /// scaling until it is known how accurate it is).
    public var stereoScale: DepthScaleEstimate?
    /// Automatic scale from the calibration sheet with markers.
    public var markerScale: MarkerScaleEstimate?
    /// Measurements of the printed sheet used in this session (they survive a new reconstruction).
    public var calibrationSheet: CalibrationSheetInfo?
    /// Known dimensions of the part to check the mesh.
    public var knownDimensions: [KnownDimension] = []
    public var preferredScaleSource: ScaleSource?
    /// Orient the part as it stood on the calibration sheet (`nil` = yes, if there is a sheet scale). It is saved here so
    /// that the exported STL and the diagnosis always use the same coordinate system.
    public var alignToSheet: Bool?
    /// The part was lifted off the sheet (or the table) on `Risers` of this height, in millimeters: its base is there and
    /// not on the paper.
    public var raisedMillimeters: Double?
    public var notes: String?
    /// Guided capture with ARKit: passes, center and volume of the part.
    public var guided: GuidedCaptureInfo?
    /// The iPhone pressed "Finish": the capture is complete and the Mac can process it on its own.
    public var captureFinishedAt: Date?
    /// What the iPhone used during the scan.
    public var usage: CaptureUsage?
    /// Automatic scale from the ARKit trajectory (computed by the Mac).
    public var arkitScale: ARKitScaleEstimate?
    /// Origin of the session: "CaptureApp", "import", etc.
    public var source: String?
    /// Print preparation (repair, compensate, fit to dimensions…); `nil` = the default.
    public var printPrep: PrintPrep?
    /// These are the missing photos of another scan (`PhotoRequest`): when they arrive, the Mac adds them to that one and
    /// does not process them separately.
    public var complements: UUID?
    public var photoRequest: UUID?

    public init(
        sessionID: UUID = UUID(),
        name: String,
        createdAt: Date = Date(),
        captureMode: CaptureMode,
        depthSource: DepthSource = .none,
        depthStrategy: DepthStrategy? = nil,
        camera: LockedCameraParameters? = nil,
        shots: [ShotRecord] = [],
        calibration: ScaleCalibration? = nil,
        depthScale: DepthScaleEstimate? = nil,
        notes: String? = nil,
        source: String? = nil
    ) {
        self.schemaVersion = Self.currentSchemaVersion
        self.sessionID = sessionID
        self.name = name
        self.createdAt = createdAt
        self.captureMode = captureMode
        self.depthSource = depthSource
        self.depthStrategy = depthStrategy
        self.camera = camera
        self.shots = shots
        self.calibration = calibration
        self.depthScale = depthScale
        self.notes = notes
        self.source = source
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, sessionID, name, createdAt, captureMode, depthSource, depthStrategy, camera, shots, calibration, depthScale, markerScale, calibrationSheet, knownDimensions, preferredScaleSource, alignToSheet, notes, source
        case guided, captureFinishedAt, arkitScale, printPrep, stereoScale, usage, complements, photoRequest, raisedMillimeters
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decode(Int.self, forKey: .schemaVersion)
        guard schemaVersion <= Self.currentSchemaVersion else {
            throw ScanCoreError.unsupportedSchemaVersion(schemaVersion)
        }
        sessionID = try c.decode(UUID.self, forKey: .sessionID)
        name = try c.decode(String.self, forKey: .name)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        captureMode = try c.decode(CaptureMode.self, forKey: .captureMode)
        depthSource = (try? c.decodeIfPresent(DepthSource.self, forKey: .depthSource)) ?? .none
        depthStrategy = try c.decodeIfPresent(DepthStrategy.self, forKey: .depthStrategy)
        // Whatever is not capture data (locked camera, scales, dimensions) is read tolerantly: if another version of the
        // app changed the shape of one of these blocks, that block is lost (it can be recomputed), not the whole session.
        camera = (try? c.decodeIfPresent(LockedCameraParameters.self, forKey: .camera)) ?? nil
        shots = try c.decodeIfPresent([ShotRecord].self, forKey: .shots) ?? []
        calibration = (try? c.decodeIfPresent(ScaleCalibration.self, forKey: .calibration)) ?? nil
        depthScale = (try? c.decodeIfPresent(DepthScaleEstimate.self, forKey: .depthScale)) ?? nil
        markerScale = (try? c.decodeIfPresent(MarkerScaleEstimate.self, forKey: .markerScale)) ?? nil
        calibrationSheet = (try? c.decodeIfPresent(CalibrationSheetInfo.self, forKey: .calibrationSheet)) ?? nil
        knownDimensions = ((try? c.decodeIfPresent([KnownDimension].self, forKey: .knownDimensions)) ?? nil) ?? []
        preferredScaleSource = (try? c.decodeIfPresent(ScaleSource.self, forKey: .preferredScaleSource)) ?? nil
        alignToSheet = (try? c.decodeIfPresent(Bool.self, forKey: .alignToSheet)) ?? nil
        notes = try c.decodeIfPresent(String.self, forKey: .notes)
        source = try c.decodeIfPresent(String.self, forKey: .source)
        guided = (try? c.decodeIfPresent(GuidedCaptureInfo.self, forKey: .guided)) ?? nil
        captureFinishedAt = (try? c.decodeIfPresent(Date.self, forKey: .captureFinishedAt)) ?? nil
        arkitScale = (try? c.decodeIfPresent(ARKitScaleEstimate.self, forKey: .arkitScale)) ?? nil
        printPrep = (try? c.decodeIfPresent(PrintPrep.self, forKey: .printPrep)) ?? nil
        stereoScale = (try? c.decodeIfPresent(DepthScaleEstimate.self, forKey: .stereoScale)) ?? nil
        usage = (try? c.decodeIfPresent(CaptureUsage.self, forKey: .usage)) ?? nil
        complements = (try? c.decodeIfPresent(UUID.self, forKey: .complements)) ?? nil
        photoRequest = (try? c.decodeIfPresent(UUID.self, forKey: .photoRequest)) ?? nil
        raisedMillimeters = ((try? c.decodeIfPresent(Double.self, forKey: .raisedMillimeters)) ?? nil).flatMap { Risers.allowedHeights.contains($0) ? $0 : nil }
    }

    public var activeShots: [ShotRecord] { shots.filter { !$0.excluded } }

    /// Where a shot's depth comes from (its own or, if it does not say, the session's).
    public func depthSource(of shot: ShotRecord) -> DepthSource {
        shot.depthFile == nil ? .none : (shot.depthSource ?? depthSource)
    }

    /// The shot carries depth in meters (LiDAR or TrueDepth, and the camera did not report it as relative): it goes into
    /// the scale and the reconstruction.
    public func hasMetricDepth(_ shot: ShotRecord) -> Bool {
        depthSource(of: shot).isMetric && shot.depthAccuracy != "relative"
    }

    /// There is metric depth (LiDAR or TrueDepth) in some shot.
    public var hasDepth: Bool { shots.contains { hasMetricDepth($0) } }
    /// Some active photo carries a depth map, from whatever source (to display it).
    public var hasAnyDepthFile: Bool { shots.contains { !$0.excluded && $0.depthFile != nil } }
    /// Stereo depth from the dual camera (only to check the scale).
    public var hasStereoDepth: Bool { shots.contains { depthSource(of: $0) == .stereo } }
    /// Depth sources of the shots (to state it in the interface).
    public var depthSourcesUsed: [DepthSource] {
        DepthSource.allCases.filter { s in s != .none && shots.contains { depthSource(of: $0) == s } }
    }

    /// Available scales, in default priority order: marker sheet (known geometry), LiDAR, 2-point calipers and, last, the
    /// ARKit trajectory (the least precise, but always there).
    public var availableScales: [(source: ScaleSource, factor: Double)] {
        var out: [(ScaleSource, Double)] = []
        if let markerScale { out.append((.markers, markerScale.factor)) }
        if let depthScale { out.append((.lidar, depthScale.factor)) }
        if let calibration { out.append((.caliper, calibration.factor)) }
        if let arkitScale { out.append((.arkit, arkitScale.factor)) }
        return out
    }

    public func scaleFactor(_ source: ScaleSource) -> Double? {
        availableScales.first { $0.source == source }?.factor
    }

    /// Current scale for export: the user's preferred one if it exists; otherwise, the highest priority one. The other
    /// sources remain as a cross-check.
    public var effectiveScale: (factor: Double, source: ScaleSource) {
        if let preferred = preferredScaleSource, let f = scaleFactor(preferred) { return (f, preferred) }
        if let first = availableScales.first { return (first.factor, first.source) }
        return (1, .none)
    }

    /// Relative difference between two scale sources (0.01 = 1%), if both exist.
    public func scaleDifference(_ a: ScaleSource, _ b: ScaleSource) -> Double? {
        guard let fa = scaleFactor(a), let fb = scaleFactor(b), fb != 0 else { return nil }
        return abs(fa - fb) / fb
    }

    /// Caliper check: difference between the current scale and the caliper one (or, if the current one is the calipers,
    /// with the next available source).
    public var scaleDiscrepancy: Double? {
        let current = effectiveScale.source
        if current != .caliper { return scaleDifference(current, .caliper) }
        guard let other = availableScales.first(where: { $0.source != .caliper }) else { return nil }
        return scaleDifference(other.source, .caliper)
    }

    public var nextShotIndex: Int { (shots.map(\.index).max() ?? 0) + 1 }

    public var nextDimensionID: String {
        "D\((knownDimensions.compactMap { Int($0.id.dropFirst()) }.max() ?? 0) + 1)"
    }

    public func shot(index: Int) -> ShotRecord? { shots.first { $0.index == index } }

    /// Merges the manifest arriving from the iPhone (`remote`) with the one the Mac already had (`self`).
    ///
    /// The iPhone rules on whatever is capture data (photo list, camera, name). The Mac keeps what only it knows: scales,
    /// sheet measurements, known dimensions, the preferred scale source and, photo by photo, whether it was excluded during
    /// curation. Without this, sending a session again (or syncing it while capturing) would erase the calibration done on
    /// the Mac.
    public func mergingCapture(from remote: SessionManifest) -> SessionManifest {
        var out = remote
        out.calibration = calibration ?? remote.calibration
        out.depthScale = depthScale ?? remote.depthScale
        out.markerScale = markerScale ?? remote.markerScale
        out.arkitScale = arkitScale ?? remote.arkitScale
        out.stereoScale = stereoScale ?? remote.stereoScale
        // Only the Mac knows the exact model, the touch-ups and how it is printed: without this, tapping "New scan" on the
        // iPhone (which resends the previous one) took the part back to the scanned mesh.
        out.printPrep = printPrep ?? remote.printPrep
        out.calibrationSheet = calibrationSheet ?? remote.calibrationSheet
        if !knownDimensions.isEmpty { out.knownDimensions = knownDimensions }
        out.preferredScaleSource = preferredScaleSource ?? remote.preferredScaleSource
        out.alignToSheet = alignToSheet ?? remote.alignToSheet
        // Risers: while scanning, what the iPhone says; once finished, what the Mac checked or the user corrected there (also
        // "there were none").
        if captureFinishedAt != nil { out.raisedMillimeters = raisedMillimeters }
        out.notes = notes ?? remote.notes
        let mine = Dictionary(shots.map { ($0.index, $0) }, uniquingKeysWith: { a, _ in a })
        for i in out.shots.indices {
            // Same index and same content: it is the same photo (the index is reused when a shot is undone).
            guard let local = mine[out.shots[i].index], local.sha256 == out.shots[i].sha256 else { continue }
            // A photo that was retaken there (it came out blurry) is discarded, whatever the Mac thinks of its sharpness.
            if !(out.shots[i].excluded && out.shots[i].exclusionReason == ShotRecord.repeatedReason) {
                out.shots[i].excluded = local.excluded
                out.shots[i].exclusionReason = local.exclusionReason
            }
            out.shots[i].metaFile = local.metaFile ?? out.shots[i].metaFile
            // The Mac redoes the masks with the whole photo: they are better than the ones that arrive.
            if local.maskSHA256 != nil, local.hasPartMask {
                out.shots[i].maskFile = local.maskFile
                out.shots[i].maskSHA256 = local.maskSHA256
            }
        }
        // The iPhone does not know about photos added here from another scan.
        let theirs = Set(out.shots.map(\.index)), added = shots.filter { $0.mergedFrom != nil && !theirs.contains($0.index) }
        if !added.isEmpty {
            out.shots = (out.shots + added).sorted { $0.index < $1.index }
            if out.depthSource == .none { out.depthSource = depthSource }
        }
        return out
    }
}

/// Common JSON encoding of the contract (ISO 8601 dates, readable and stable output). Dates carry milliseconds: burst
/// pruning compares shot instants less than 1 s apart. Format `2026-12-18T04:19:00.351Z`, encoded with integer milliseconds
/// so the round trip is exact (Foundation's ISO 8601 formatter truncates: .350 → .349).
public enum ScanJSON {
    public static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .custom { date, encoder in
            var c = encoder.singleValueContainer()
            try c.encode(iso8601Milliseconds(date))
        }
        return e
    }

    public static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let c = try decoder.singleValueContainer()
            let text = try c.decode(String.self)
            guard let date = parseISO8601(text) else {
                throw DecodingError.dataCorruptedError(in: c, debugDescription: "Invalid ISO 8601 date: \(text)")
            }
            return date
        }
        return d
    }

    /// Rounds to milliseconds (the precision that survives in `session.json`).
    public static func roundedToMilliseconds(_ date: Date) -> Date {
        Date(timeIntervalSince1970: Double(milliseconds(date)) / 1000)
    }

    static func milliseconds(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }

    static func iso8601Milliseconds(_ date: Date) -> String {
        let ms = milliseconds(date)
        let seconds = ms >= 0 ? ms / 1000 : (ms - 999) / 1000
        let fraction = ms - seconds * 1000
        let base = Date(timeIntervalSince1970: Double(seconds)).formatted(.iso8601) // "…T04:19:00Z"
        return String(base.dropLast()) + String(format: ".%03lldZ", fraction)
    }

    static func parseISO8601(_ text: String) -> Date? {
        guard text.hasSuffix("Z") else { return try? Date(text, strategy: .iso8601) }
        let body = text.dropLast()
        guard let dot = body.lastIndex(of: ".") else { return try? Date(text, strategy: .iso8601) }
        guard let base = try? Date(String(body[..<dot]) + "Z", strategy: .iso8601) else { return nil }
        let digits = body[body.index(after: dot)...].prefix(3)
        guard !digits.isEmpty, let value = Int64(digits.padding(toLength: 3, withPad: "0", startingAt: 0)) else { return nil }
        let ms = Int64(base.timeIntervalSince1970.rounded()) * 1000 + value
        return Date(timeIntervalSince1970: Double(ms) / 1000)
    }
}

public enum ScanCoreError: Error, LocalizedError, Equatable {
    case unsupportedSchemaVersion(Int)
    case missingFile(String)
    case invalidPath(String)
    case hashMismatch(file: String, expected: String, actual: String)
    case metalUnavailable
    case imageDecodingFailed(String)
    case malformedMesh(String)
    case invalidCalibration(String)
    case protocolViolation(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedSchemaVersion(let v): "Unsupported schema version: \(v)"
        case .missingFile(let f): "Missing file \(f)"
        case .invalidPath(let p): "Invalid path: \(p)"
        case .hashMismatch(let f, let e, let a): "SHA-256 does not match in \(f) (expected \(e.prefix(12))…, got \(a.prefix(12))…)"
        case .metalUnavailable: "No Metal GPU available"
        case .imageDecodingFailed(let f): "Could not decode image \(f)"
        case .malformedMesh(let m): "Invalid mesh: \(m)"
        case .invalidCalibration(let m): "Invalid calibration: \(m)"
        case .protocolViolation(let m): "Protocol error: \(m)"
        }
    }
}
