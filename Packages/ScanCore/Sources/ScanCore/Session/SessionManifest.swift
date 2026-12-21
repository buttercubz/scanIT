import Foundation

/// Perfil de imagen elegido en el iPhone para toda la sesión.
public enum CaptureMode: String, Codable, Sendable, CaseIterable {
    /// HEIF a 48 MP (8064 × 6048) desde la gran angular física.
    case heif48
    /// Bayer RAW lineal de 12 MP (.dng).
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

/// Fuente de profundidad por foto. En dispositivos sin LiDAR (p. ej. iPhone 15 Plus) es `.none`.
public enum DepthSource: String, Codable, Sendable, CaseIterable {
    case none
    /// `builtInLiDARDepthCamera`: profundidad métrica en metros (DepthFloat32).
    case lidar
    /// `builtInDualWideCamera` (iPhone sin LiDAR): profundidad por disparidad entre las dos cámaras traseras. Métrica solo
    /// si la cámara la da como absoluta; de momento solo sirve para comprobar la escala, no entra en la reconstrucción.
    case stereo
    /// `builtInTrueDepthCamera` (la cámara frontal de Face ID): luz estructurada infrarroja, métrica, de 20 a 50 cm.
    /// Cuenta como la del LiDAR (escala y reconstrucción).
    case truedepth

    public var displayName: String {
        switch self {
        case .none: "sin profundidad"
        case .lidar: "LiDAR"
        case .stereo: "estéreo"
        case .truedepth: "TrueDepth"
        }
    }

    /// Profundidad en metros de verdad (no solo forma).
    public var isMetric: Bool { self == .lidar || self == .truedepth }
}

/// Cómo obtuvo la app la profundidad LiDAR junto a las fotos de alta resolución.
public enum DepthStrategy: String, Codable, Sendable, CaseIterable {
    /// Cada foto trae su propio `AVDepthData` (el formato admite profundidad a la resolución elegida).
    case perPhoto
    /// El formato de 48 MP no admite profundidad: cada N tomas se hace una toma con profundidad a menor resolución.
    case alternating
}

/// Intrínsecos pinhole en píxeles, referidos a la imagen YA GIRADA a vertical (orientación EXIF aplicada).
public struct CameraIntrinsics: Codable, Sendable, Equatable {
    public var fx: Double
    public var fy: Double
    public var cx: Double
    public var cy: Double
    /// Dimensiones de la imagen a las que se refieren fx, fy, cx, cy.
    public var referenceSize: PixelSize

    public init(fx: Double, fy: Double, cx: Double, cy: Double, referenceSize: PixelSize) {
        self.fx = fx
        self.fy = fy
        self.cx = cx
        self.cy = cy
        self.referenceSize = referenceSize
    }

    /// Reescala a otra resolución con la misma relación de aspecto (p. ej. al mapa de profundidad).
    public func scaled(to size: PixelSize) -> CameraIntrinsics {
        let sx = Double(size.width) / Double(referenceSize.width)
        let sy = Double(size.height) / Double(referenceSize.height)
        return CameraIntrinsics(fx: fx * sx, fy: fy * sy, cx: cx * sx, cy: cy * sy, referenceSize: size)
    }

    /// Transforma intrínsecos del sensor (sin girar) a la imagen con la orientación EXIF aplicada.
    /// `exifOrientation` sigue la convención TIFF/EXIF 1…8 (`CGImagePropertyOrientation.rawValue`).
    public func applyingEXIFOrientation(_ exifOrientation: UInt32) -> CameraIntrinsics {
        let w = Double(referenceSize.width), h = Double(referenceSize.height)
        switch exifOrientation {
        case 2: // espejo horizontal
            return .init(fx: fx, fy: fy, cx: w - cx, cy: cy, referenceSize: referenceSize)
        case 3: // 180°
            return .init(fx: fx, fy: fy, cx: w - cx, cy: h - cy, referenceSize: referenceSize)
        case 4: // espejo vertical
            return .init(fx: fx, fy: fy, cx: cx, cy: h - cy, referenceSize: referenceSize)
        case 5: // transpuesta
            return .init(fx: fy, fy: fx, cx: cy, cy: cx, referenceSize: .init(width: Int(h), height: Int(w)))
        case 6: // girar 90° horario para mostrar (retrato típico del iPhone)
            return .init(fx: fy, fy: fx, cx: h - cy, cy: cx, referenceSize: .init(width: Int(h), height: Int(w)))
        case 7: // transversa
            return .init(fx: fy, fy: fx, cx: h - cy, cy: w - cx, referenceSize: .init(width: Int(h), height: Int(w)))
        case 8: // girar 90° antihorario para mostrar
            return .init(fx: fy, fy: fx, cx: cy, cy: w - cx, referenceSize: .init(width: Int(h), height: Int(w)))
        default:
            return self
        }
    }
}

/// Anillo de altura de la captura guiada.
public enum CaptureRing: String, Codable, Sendable, CaseIterable, Hashable {
    case low
    case mid
    case high
    /// Pasada adicional con la pieza volteada (cara inferior).
    case flipped
    /// Tomas de detalle libres.
    case detail

    /// Elevación nominal de la cámara sobre el plano de la pieza, en grados.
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
        case .low: "Bajo"
        case .mid: "45°"
        case .high: "Superior"
        case .flipped: "Volteada"
        case .detail: "Detalle"
        }
    }
}

/// Vector 3D serializable (gravedad en unidades g, puntos del modelo en metros).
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

/// Parámetros ópticos bloqueados durante toda la sesión.
public struct LockedCameraParameters: Codable, Sendable, Equatable {
    public var deviceModel: String
    /// Tipo de AVCaptureDevice usado; debe ser la gran angular física.
    public var deviceType: String
    public var lensPosition: Float
    public var exposureDurationSeconds: Double
    public var iso: Float
    public var whiteBalanceGains: WhiteBalanceGains
    public var photoDimensions: PixelSize
    /// Distancia focal equivalente a 35 mm informada por el dispositivo, si se conoce.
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

/// Un disparo de la sesión. Las rutas son relativas a la carpeta de sesión.
public struct ShotRecord: Codable, Sendable, Equatable, Identifiable {
    /// Índice 1-based; también es el id de `PhotogrammetrySample`.
    public var index: Int
    public var frameFile: String
    public var sha256: String
    public var byteCount: Int64
    public var maskFile: String?
    public var maskSHA256: String?
    /// La máscara es de la pieza sola (`masks/NNNN_part.tif`), no de todo el primer plano (hoja incluida).
    public var hasPartMask: Bool { maskFile?.hasSuffix("_part.tif") == true }
    /// `depth/NNNN_depth.tif`: profundidad float32 en metros, ya girada a la orientación vertical (solo modo LiDAR).
    public var depthFile: String?
    public var depthSHA256: String?
    /// Lo que dijo la cámara de su profundidad: `absolute` (métrica) o `relative` (solo forma, escala desconocida).
    public var depthAccuracy: String?
    /// De dónde viene la profundidad de esta toma (en un escaneo combinado hay de varias); `nil` = la de la sesión.
    public var depthSource: DepthSource?
    /// Intrínsecos de la toma (vertical). Imprescindibles para fusionar la profundidad LiDAR con la malla.
    public var intrinsics: CameraIntrinsics?
    /// Resolución de la foto ya girada; en modo `alternating` las tomas con profundidad son más pequeñas.
    public var imageSize: PixelSize?
    public var metaFile: String?
    /// `CMDeviceMotion.gravity` en el marco del dispositivo (unidades g), capturado con la app en vertical.
    public var gravity: Vector3?
    public var ring: CaptureRing
    /// Guiñada relativa al primer disparo de la sesión, en grados [0, 360).
    public var yawDegrees: Double?
    /// Inclinación de la cámara respecto al horizonte, en grados (negativo = mirando hacia abajo).
    public var pitchDegrees: Double?
    public var capturedAt: Date
    /// Pose de ARKit (solo captura guiada): da la escala sin LiDAR ni hoja y el volumen de recorte.
    public var arkit: ARKitShotPose?
    /// Punto de la cúpula guiada que cubrió esta toma (`CaptureDome`).
    public var domeTarget: Int?
    /// Marcado en el Mac durante la curación; no se envía a reconstrucción.
    public var excluded: Bool
    public var exclusionReason: String?
    /// Escaneo del que se trajo esta foto al combinar dos (`SessionMerge`).
    public var mergedFrom: UUID?
    /// Es una de las fotos que faltaban (`PhotoRequest`): se hizo otro día, con la pieza en otro sitio y quizá tumbada.
    public var requested: Bool?

    public var id: Int { index }

    /// Motivo de las fotos que se repitieron en el iPhone por salir movidas: las descarta quien estaba delante de la pieza, y
    /// ni la mezcla ni la poda del Mac las recuperan.
    public static let repeatedReason = "Repetida en el iPhone"

    /// La foto es de la cámara frontal (TrueDepth), que mira por el lado de la pantalla.
    public var isFrontCamera: Bool { depthSource == .truedepth }

    /// Gravedad en los ejes de la cámara que hizo la foto (x a la derecha, y arriba, mira hacia −z), que es como la
    /// espera RealityKit. `gravity` va en los del teléfono: coinciden con la cámara trasera, pero la frontal está girada
    /// 180° sobre la vertical. Sin esto los escaneos TrueDepth salían tumbados 90°.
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
        exclusionReason = try c.decodeIfPresent(String.self, forKey: .exclusionReason)
        mergedFrom = (try? c.decodeIfPresent(UUID.self, forKey: .mergedFrom)) ?? nil
        requested = (try? c.decodeIfPresent(Bool.self, forKey: .requested)) ?? nil
    }
}

/// Calibración métrica por dos puntos medidos con calibre.
public struct ScaleCalibration: Codable, Sendable, Equatable {
    /// Puntos en coordenadas del modelo reconstruido (metros de RealityKit).
    public var pointA: Vector3
    public var pointB: Vector3
    /// Medida real entre A y B tomada con calibre, en milímetros.
    public var measuredMillimeters: Double
    /// Factor adimensional: mm reales = coordenada_modelo_m × 1000 × factor.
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
    /// Hoja de calibración con marcadores QR (funciona con cualquier iPhone).
    case markers
    case lidar
    case caliper
    /// Trayectoria de la cámara medida por ARKit (captura guiada, cualquier iPhone; ±1–2 %).
    case arkit
}

/// Escala métrica estimada automáticamente comparando la profundidad LiDAR con la malla.
public struct DepthScaleEstimate: Codable, Sendable, Equatable {
    /// Mismo significado que `ScaleCalibration.factor`.
    public var factor: Double
    /// Desviación absoluta mediana de los cocientes, relativa (0.01 = 1 %).
    public var relativeMAD: Double
    public var samplesUsed: Int
    public var shotsUsed: Int
    /// Error residual LiDAR↔malla tras aplicar la escala, en milímetros.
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

/// `session.json`: contrato entre la app de captura y cualquier motor de reconstrucción.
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
    /// Calibración manual de 2 puntos (calibre). Con LiDAR sirve de verificación.
    public var calibration: ScaleCalibration?
    /// Escala automática por LiDAR, si la sesión tiene profundidad y ya se reconstruyó.
    public var depthScale: DepthScaleEstimate?
    /// La misma estimación con la profundidad estéreo de la cámara doble: comprobación de la escala en iPhones sin LiDAR
    /// (no se usa para escalar hasta saber cuánto acierta).
    public var stereoScale: DepthScaleEstimate?
    /// Escala automática por la hoja de calibración con marcadores.
    public var markerScale: MarkerScaleEstimate?
    /// Medidas de la hoja impresa usada en esta sesión (sobreviven a una nueva reconstrucción).
    public var calibrationSheet: CalibrationSheetInfo?
    /// Cotas conocidas de la pieza para comprobar la malla.
    public var knownDimensions: [KnownDimension] = []
    public var preferredScaleSource: ScaleSource?
    /// Orientar la pieza como estaba sobre la hoja de calibración (`nil` = sí, si hay escala por hoja).
    /// Se guarda aquí para que el STL exportado y el diagnóstico usen siempre el mismo sistema de coordenadas.
    public var alignToSheet: Bool?
    public var notes: String?
    /// Captura guiada con ARKit: pasadas, centro y volumen de la pieza.
    public var guided: GuidedCaptureInfo?
    /// El iPhone pulsó «Terminar»: la captura está completa y el Mac puede procesarla sola.
    public var captureFinishedAt: Date?
    /// Lo que gastó el iPhone durante el escaneo.
    public var usage: CaptureUsage?
    /// Escala automática por la trayectoria de ARKit (la calcula el Mac).
    public var arkitScale: ARKitScaleEstimate?
    /// Origen de la sesión: "CaptureApp", "import", etc.
    public var source: String?
    /// Preparación para imprimir (reparar, compensar, ajustar a cotas…); `nil` = la de por defecto.
    public var printPrep: PrintPrep?
    /// Son las fotos que faltaban de otro escaneo (`PhotoRequest`): al llegar, el Mac las suma a ese y no las procesa aparte.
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
        case guided, captureFinishedAt, arkitScale, printPrep, stereoScale, usage, complements, photoRequest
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
        // Lo que no es captura (cámara bloqueada, escalas, cotas) se lee con tolerancia: si otra versión de la app
        // cambió la forma de uno de estos bloques, se pierde ese bloque (recalculable), no la sesión entera.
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
    }

    public var activeShots: [ShotRecord] { shots.filter { !$0.excluded } }

    /// De dónde viene la profundidad de una toma (la suya o, si no la dice, la de la sesión).
    public func depthSource(of shot: ShotRecord) -> DepthSource {
        shot.depthFile == nil ? .none : (shot.depthSource ?? depthSource)
    }

    /// La toma trae profundidad en metros (LiDAR o TrueDepth, y la cámara no la dio como relativa): entra en la escala
    /// y en la reconstrucción.
    public func hasMetricDepth(_ shot: ShotRecord) -> Bool {
        depthSource(of: shot).isMetric && shot.depthAccuracy != "relative"
    }

    /// Hay profundidad métrica (LiDAR o TrueDepth) en alguna toma.
    public var hasDepth: Bool { shots.contains { hasMetricDepth($0) } }
    /// Alguna foto activa trae un mapa de profundidad, de la fuente que sea (para mostrarlo).
    public var hasAnyDepthFile: Bool { shots.contains { !$0.excluded && $0.depthFile != nil } }
    /// Profundidad estéreo de la cámara doble (solo para comprobar la escala).
    public var hasStereoDepth: Bool { shots.contains { depthSource(of: $0) == .stereo } }
    /// Fuentes de profundidad de las tomas (para decirlo en la interfaz).
    public var depthSourcesUsed: [DepthSource] {
        DepthSource.allCases.filter { s in s != .none && shots.contains { depthSource(of: $0) == s } }
    }

    /// Escalas disponibles, en orden de prioridad por defecto: hoja de marcadores (geometría conocida),
    /// LiDAR, calibre de 2 puntos y, por último, la trayectoria de ARKit (la menos precisa, pero siempre hay).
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

    /// Escala vigente para exportar: la preferida por el usuario si existe; si no, la de mayor prioridad.
    /// Las demás fuentes quedan como verificación cruzada.
    public var effectiveScale: (factor: Double, source: ScaleSource) {
        if let preferred = preferredScaleSource, let f = scaleFactor(preferred) { return (f, preferred) }
        if let first = availableScales.first { return (first.factor, first.source) }
        return (1, .none)
    }

    /// Diferencia relativa entre dos fuentes de escala (0.01 = 1 %), si existen ambas.
    public func scaleDifference(_ a: ScaleSource, _ b: ScaleSource) -> Double? {
        guard let fa = scaleFactor(a), let fb = scaleFactor(b), fb != 0 else { return nil }
        return abs(fa - fb) / fb
    }

    /// Verificación con calibre: diferencia entre la escala vigente y la del calibre
    /// (o, si la vigente es el calibre, con la siguiente fuente disponible).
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

    /// Combina el manifest que llega del iPhone (`remote`) con el que ya tenía el Mac (`self`).
    ///
    /// El iPhone manda en lo que es captura (lista de fotos, cámara, nombre). El Mac conserva lo que solo él
    /// sabe: escalas, medidas de la hoja, cotas conocidas, la fuente de escala preferida y, foto a foto, si la
    /// excluyó en la curación. Sin esto, volver a enviar una sesión (o sincronizarla mientras se captura)
    /// borraría la calibración hecha en el Mac.
    public func mergingCapture(from remote: SessionManifest) -> SessionManifest {
        var out = remote
        out.calibration = calibration ?? remote.calibration
        out.depthScale = depthScale ?? remote.depthScale
        out.markerScale = markerScale ?? remote.markerScale
        out.arkitScale = arkitScale ?? remote.arkitScale
        out.stereoScale = stereoScale ?? remote.stereoScale
        // El modelo exacto, los retoques y cómo se imprime solo los sabe el Mac: sin esto, tocar «Nuevo escaneo» en el iPhone
        // (que vuelve a mandar el anterior) devolvía la pieza a la malla escaneada.
        out.printPrep = printPrep ?? remote.printPrep
        out.calibrationSheet = calibrationSheet ?? remote.calibrationSheet
        if !knownDimensions.isEmpty { out.knownDimensions = knownDimensions }
        out.preferredScaleSource = preferredScaleSource ?? remote.preferredScaleSource
        out.alignToSheet = alignToSheet ?? remote.alignToSheet
        out.notes = notes ?? remote.notes
        let mine = Dictionary(shots.map { ($0.index, $0) }, uniquingKeysWith: { a, _ in a })
        for i in out.shots.indices {
            // Mismo índice y mismo contenido: es la misma foto (el índice se reutiliza al deshacer una toma).
            guard let local = mine[out.shots[i].index], local.sha256 == out.shots[i].sha256 else { continue }
            // Una foto que se repitió allí (salió movida) está descartada, opine lo que opine el Mac de su nitidez.
            if !(out.shots[i].excluded && out.shots[i].exclusionReason == ShotRecord.repeatedReason) {
                out.shots[i].excluded = local.excluded
                out.shots[i].exclusionReason = local.exclusionReason
            }
            out.shots[i].metaFile = local.metaFile ?? out.shots[i].metaFile
            // El Mac rehace las máscaras con la foto entera: son mejores que las que llegan.
            if local.maskSHA256 != nil, local.hasPartMask {
                out.shots[i].maskFile = local.maskFile
                out.shots[i].maskSHA256 = local.maskSHA256
            }
        }
        // Las fotos añadidas aquí desde otro escaneo no las conoce el iPhone.
        let theirs = Set(out.shots.map(\.index)), added = shots.filter { $0.mergedFrom != nil && !theirs.contains($0.index) }
        if !added.isEmpty {
            out.shots = (out.shots + added).sorted { $0.index < $1.index }
            if out.depthSource == .none { out.depthSource = depthSource }
        }
        return out
    }
}

/// Codificación JSON común del contrato (fechas ISO 8601, salida legible y estable).
/// Las fechas llevan milisegundos: la poda por ráfagas compara instantes de disparo separados por menos de 1 s.
/// Formato `2026-12-18T04:19:00.351Z`, codificado con milisegundos enteros para que la ida y vuelta sea exacta
/// (el formateador ISO 8601 de Foundation trunca: .350 → .349).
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
                throw DecodingError.dataCorruptedError(in: c, debugDescription: "Fecha ISO 8601 no válida: \(text)")
            }
            return date
        }
        return d
    }

    /// Redondea a milisegundos (la precisión que sobrevive a `session.json`).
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
        case .unsupportedSchemaVersion(let v): "Versión de esquema no soportada: \(v)"
        case .missingFile(let f): "Falta el archivo \(f)"
        case .invalidPath(let p): "Ruta no válida: \(p)"
        case .hashMismatch(let f, let e, let a): "SHA-256 no coincide en \(f) (esperado \(e.prefix(12))…, obtenido \(a.prefix(12))…)"
        case .metalUnavailable: "No hay GPU Metal disponible"
        case .imageDecodingFailed(let f): "No se pudo decodificar la imagen \(f)"
        case .malformedMesh(let m): "Malla no válida: \(m)"
        case .invalidCalibration(let m): "Calibración no válida: \(m)"
        case .protocolViolation(let m): "Error de protocolo: \(m)"
        }
    }
}
