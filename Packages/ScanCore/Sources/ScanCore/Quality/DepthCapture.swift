import AVFoundation
import CoreVideo
import Foundation
import ImageIO

/// Prepara la profundidad LiDAR de una foto para el contrato de sesión:
/// convierte a `DepthFloat32` (metros), la gira a la orientación vertical de la foto
/// y extrae los intrínsecos de `AVCameraCalibrationData` girados igual.
public enum DepthCapture {
    public struct Processed {
        /// DepthFloat32, en metros, orientación vertical.
        public var depth: CVPixelBuffer
        /// Intrínsecos referidos a la imagen vertical (se reescalan a cualquier resolución con la misma proporción).
        public var intrinsics: CameraIntrinsics?
        public var accuracy: String
    }

    /// - Parameter exifOrientation: orientación EXIF de la foto (6 = retrato con el iPhone en vertical).
    public static func process(_ depthData: AVDepthData, exifOrientation: CGImagePropertyOrientation) -> Processed {
        // Intrínsecos del sensor sin girar: se toman ANTES de girar el AVDepthData para no aplicar el giro dos veces.
        var intrinsics: CameraIntrinsics?
        if let calibration = depthData.cameraCalibrationData {
            let m = calibration.intrinsicMatrix // columnas: (fx,0,0) (0,fy,0) (cx,cy,1)
            let ref = calibration.intrinsicMatrixReferenceDimensions
            let sensor = CameraIntrinsics(
                fx: Double(m.columns.0.x), fy: Double(m.columns.1.y),
                cx: Double(m.columns.2.x), cy: Double(m.columns.2.y),
                referenceSize: PixelSize(width: Int(ref.width.rounded()), height: Int(ref.height.rounded()))
            )
            intrinsics = sensor.applyingEXIFOrientation(exifOrientation.rawValue)
        }
        var converted = depthData
        if converted.depthDataType != kCVPixelFormatType_DepthFloat32 {
            converted = converted.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
        }
        converted = converted.applyingExifOrientation(exifOrientation)
        let accuracy: String = switch converted.depthDataAccuracy {
        case .absolute: "absolute"
        case .relative: "relative"
        @unknown default: "unknown"
        }
        return Processed(depth: converted.depthDataMap, intrinsics: intrinsics, accuracy: accuracy)
    }
}
