import Foundation
import simd

/// Escala métrica 1:1.
///
/// Convención única en todo scanIT: `mm reales = coordenada_modelo (m de RealityKit) × 1000 × factor`.
/// - Calibre: `factor = mm medidos / (distancia_modelo × 1000)`.
/// - LiDAR: `factor = mediana(profundidad LiDAR / profundidad del modelo)` (ver `DepthScaleEstimator`).
public enum Calibration {
    /// Distancias del modelo por debajo de esto (en metros de modelo) se consideran un clic repetido.
    public static let minimumModelDistance: Float = 1e-6

    public static func make(pointA: SIMD3<Float>, pointB: SIMD3<Float>, measuredMillimeters: Double) throws -> ScaleCalibration {
        guard measuredMillimeters.isFinite, measuredMillimeters > 0 else {
            throw ScanCoreError.invalidCalibration("la medida real debe ser mayor que 0 mm")
        }
        let d = simd_distance(pointA, pointB)
        guard d.isFinite, d > minimumModelDistance else {
            throw ScanCoreError.invalidCalibration("los dos puntos están demasiado cerca")
        }
        let factor = measuredMillimeters / (Double(d) * 1000)
        return ScaleCalibration(pointA: Vector3(pointA), pointB: Vector3(pointB), measuredMillimeters: measuredMillimeters, factor: factor)
    }

    /// Multiplicador para pasar coordenadas del modelo a milímetros.
    public static func outputScale(factor: Double) -> Float { Float(1000 * factor) }

    /// Distancia en mm entre dos puntos del modelo con un factor dado.
    public static func millimeters(between a: SIMD3<Float>, and b: SIMD3<Float>, factor: Double) -> Double {
        Double(simd_distance(a, b)) * 1000 * factor
    }
}
