@preconcurrency import AVFoundation
import CoreGraphics
import CoreVideo
import ScanCore

/// Profundidad LiDAR de una toma, lista para escribir en `depth/NNNN_depth.tif` (float32 en metros, vertical).
struct CapturedDepth: @unchecked Sendable {
    enum Storage {
        case buffer(CVPixelBuffer)
        case values([Float], width: Int, height: Int)
    }

    var storage: Storage
    /// Intrínsecos referidos a la imagen vertical.
    var intrinsics: CameraIntrinsics?
    /// `absolute` o `relative`, como la da la cámara.
    var accuracy: String? = nil

    func write(to url: URL) throws {
        switch storage {
        case .buffer(let buffer): try AuxiliaryImageIO.writeDepthTIFF(buffer, to: url)
        case .values(let values, let width, let height):
            try AuxiliaryImageIO.writeDepthTIFF(values: values, width: width, height: height, to: url)
        }
    }
}

/// Foto capturada lista para guardar.
struct CapturedPhoto: @unchecked Sendable {
    var fileData: Data
    /// `heic`, `dng` o `jpg`.
    var fileExtension: String
    /// BGRA reducido (~1024 px) para la puntuación de nitidez en vivo.
    var preview: CVPixelBuffer?
    /// Alternativa a `preview` cuando la foto ya existe como imagen (cámara simulada).
    var previewImage: CGImage? = nil
    var depth: CapturedDepth?
    /// Tamaño de la foto ya girada a vertical.
    var uprightSize: PixelSize
    /// Intrínsecos conocidos aunque no haya profundidad (cámara simulada).
    var intrinsics: CameraIntrinsics?
    /// Exposición real de la foto (s), de sus metadatos: para saber si el bloqueo se respetó.
    var exposureSeconds: Double? = nil
}

extension CapturedDepth {
    /// Distancia a la pieza (m) en una foto de la frontal. Según el iPhone el mapa viene en metros o en disparidad: a
    /// menos de 80 cm los metros son < 0,8 y la disparidad > 1,4.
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
        case .noCamera: "No hay cámara trasera disponible"
        case .notAuthorized: "Sin permiso de cámara: actívalo en Ajustes"
        case .configuration(let m): "No se pudo configurar la cámara: \(m)"
        case .captureFailed(let m): "La captura falló: \(m)"
        }
    }
}

enum DepthSupport: Sendable, Equatable {
    case none
    /// Cada foto de 48 MP trae su profundidad.
    case perPhoto
    /// La profundidad solo sale a menor resolución: se intercalan tomas con LiDAR.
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

/// Gravedad, rumbo y quietud del teléfono en un instante.
struct MotionSnapshot: Sendable, Equatable {
    var gravity: Vector3
    /// Rumbo de la cámara sobre el plano horizontal, [0, 360).
    var headingDegrees: Double
    /// Elevación de la cámara trasera sobre el horizonte (negativo = picado).
    var elevationDegrees: Double
    /// Módulo de la velocidad angular (rad/s).
    var rotationRate: Double
    /// Módulo de la aceleración del usuario (g).
    var acceleration: Double
}

/// Origen de las fotos: la cámara real (`CameraController`) o la simulada del simulador de iOS.
/// Lo que le pasa a la cámara por su cuenta (otra app la usa, el iPhone se calienta).
enum CameraStatus: Sendable, Equatable {
    case interrupted(String)
    case resumed
    case overheating
}

protocol CameraSource: AnyObject, Sendable {
    /// Sesión de AVFoundation para la capa de vista previa; `nil` si la vista previa llega como imágenes.
    var captureSession: AVCaptureSession? { get }
    var hasLiDAR: Bool { get }

    /// `useStereo`: sin LiDAR, la cámara doble (principal + gran angular) con profundidad por disparidad.
    /// `useTrueDepth`: la cámara frontal de Face ID con su profundidad infrarroja (gana a las otras dos).
    func configure(useLiDAR: Bool, useStereo: Bool, useTrueDepth: Bool) async throws -> CameraConfiguration
    /// La cámara frontal de Face ID (TrueDepth) existe.
    var hasTrueDepth: Bool { get }
    /// El iPhone tiene dos cámaras traseras que dan profundidad juntas (y no tiene LiDAR).
    var hasStereo: Bool { get }
    func start()
    func stop()
    func focus(at devicePoint: CGPoint)
    /// Mide exposición y foco en el centro de la imagen (la pieza) y espera a que se asienten, antes de bloquear.
    func meterCenter() async
    func lockOptics() async throws -> LockedCameraParameters
    func unlockOptics()
    func capture(mode: CaptureMode, depthShot: Bool) async throws -> CapturedPhoto

    /// Fotogramas pequeños (≤ 640 px, ya en vertical) para el enlace en vivo con el Mac.
    /// `nil` desactiva la entrega; la cámara real solo añade la salida de vídeo cuando hay alguien escuchando.
    func setPreviewHandler(_ handler: (@Sendable (CGImage) -> Void)?)

    /// Movimiento sintético (cámara simulada). La cámara real devuelve `nil` y se usa CoreMotion.
    func simulatedMotion() -> MotionSnapshot?
    /// Anillo elegido en la interfaz (la cámara simulada orbita a esa altura).
    func setRing(_ ring: CaptureRing)
    /// Avisos de interrupción y de calor.
    func setStatusHandler(_ handler: (@Sendable (CameraStatus) -> Void)?)
}

extension CameraSource {
    func simulatedMotion() -> MotionSnapshot? { nil }
    func setRing(_ ring: CaptureRing) {}
    func meterCenter() async {}
    func setStatusHandler(_ handler: (@Sendable (CameraStatus) -> Void)?) {}
}
