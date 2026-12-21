import Foundation
import simd

/// 1:1 metric scale.
///
/// Single convention across all of scanIT: `real mm = model_coordinate (RealityKit m) × 1000 × factor`.
/// - Calipers: `factor = measured mm / (model_distance × 1000)`.
/// - LiDAR: `factor = median(LiDAR depth / model depth)` (see `DepthScaleEstimator`).
public enum Calibration {
    /// Model distances below this (in model meters) are considered a repeated click.
    public static let minimumModelDistance: Float = 1e-6

    public static func make(pointA: SIMD3<Float>, pointB: SIMD3<Float>, measuredMillimeters: Double) throws -> ScaleCalibration {
        guard measuredMillimeters.isFinite, measuredMillimeters > 0 else {
            throw ScanCoreError.invalidCalibration("the real measurement must be greater than 0 mm")
        }
        let d = simd_distance(pointA, pointB)
        guard d.isFinite, d > minimumModelDistance else {
            throw ScanCoreError.invalidCalibration("the two points are too close")
        }
        let factor = measuredMillimeters / (Double(d) * 1000)
        return ScaleCalibration(pointA: Vector3(pointA), pointB: Vector3(pointB), measuredMillimeters: measuredMillimeters, factor: factor)
    }

    /// Multiplier to convert model coordinates to millimeters.
    public static func outputScale(factor: Double) -> Float { Float(1000 * factor) }

    /// Distance in mm between two model points with a given factor.
    public static func millimeters(between a: SIMD3<Float>, and b: SIMD3<Float>, factor: Double) -> Double {
        Double(simd_distance(a, b)) * 1000 * factor
    }
}
