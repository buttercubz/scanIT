import AVFoundation
import CoreVideo
import Foundation
import ImageIO

/// Prepares a photo's LiDAR depth for the session contract: converts to `DepthFloat32` (meters), rotates it to the photo's
/// portrait orientation and extracts the intrinsics from `AVCameraCalibrationData`, rotated the same way.
public enum DepthCapture {
    public struct Processed {
        /// DepthFloat32, in meters, portrait orientation.
        public var depth: CVPixelBuffer
        /// Intrinsics referred to the portrait image (they rescale to any resolution with the same aspect ratio).
        public var intrinsics: CameraIntrinsics?
        public var accuracy: String
    }

    /// - Parameter exifOrientation: EXIF orientation of the photo (6 = portrait with the iPhone upright).
    public static func process(_ depthData: AVDepthData, exifOrientation: CGImagePropertyOrientation) -> Processed {
        // Sensor intrinsics without rotation: they are taken BEFORE rotating the AVDepthData so as not to apply the
        // rotation twice.
        var intrinsics: CameraIntrinsics?
        if let calibration = depthData.cameraCalibrationData {
            let m = calibration.intrinsicMatrix // columns: (fx,0,0) (0,fy,0) (cx,cy,1)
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
