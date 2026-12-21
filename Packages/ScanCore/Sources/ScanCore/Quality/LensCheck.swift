import CoreGraphics
import Foundation
import simd
import Vision

/// Huella o grasa en la lente: el detector de Apple (`DetectLensSmudgeRequest`, incluido en el sistema).
///
/// Un velo quita contraste a todas las fotos del escaneo y no se ve en la pantalla. En 29 fotos reales limpias dio
/// 0,00–0,03, y con un velo simulado del 20 % o más, casi siempre 1,00. También da 1,00 con una imagen movida o muy
/// desenfocada, así que una lectura suelta no dice nada: ver `LensCheck`.
public enum LensSmudge {
    /// Lado largo de la imagen: a 720 px se le escapaba casi la mitad de los velos.
    public static let imageLongSide = 1600

    /// 0 (limpia) … 1 (sucia); `nil` si Vision no está disponible (simulador).
    public static func confidence(in image: CGImage) async -> Float? {
        try? await DetectLensSmudgeRequest().perform(on: image, orientation: nil).confidence
    }
}

/// Decide si avisar. La suciedad está en todas las imágenes; el movimiento y el desenfoque, solo en algunas: hacen falta
/// varias lecturas altas seguidas, y una sola baja demuestra que la lente está limpia.
public struct LensCheck: Sendable, Equatable {
    public enum Change: Sendable, Equatable { case dirty, clean }

    public static let dirtyAbove: Float = 0.9
    public static let cleanBelow: Float = 0.5
    /// Lecturas altas seguidas para avisar.
    public static let needed = 4

    public private(set) var isDirty = false
    /// Lecturas limpias desde el principio (o desde el último aviso).
    public private(set) var cleanReads = 0
    private var streak = 0

    public init() {}

    @discardableResult
    public mutating func add(_ confidence: Float) -> Change? {
        if confidence >= Self.dirtyAbove {
            streak += 1
            guard streak >= Self.needed, !isDirty else { return nil }
            isDirty = true
            cleanReads = 0
            return .dirty
        }
        guard confidence < Self.cleanBelow else { return nil }
        streak = 0
        cleanReads += 1
        guard isDirty else { return nil }
        isDirty = false
        return .clean
    }

    /// Demostrado que está limpia, basta mirar de vez en cuando (alguien puede tocar la lente a mitad del escaneo).
    public func isDue(_ count: Int) -> Bool { isDirty || streak > 0 || cleanReads < 3 || count % 6 == 0 }

    /// Entre dos poses separadas `seconds`, el teléfono estaba bastante quieto para que la imagen no saliera movida
    /// (6°/s y 4 cm/s: unos 2–3 píxeles a 1/60 s).
    public static func isSteady(_ a: simd_float4x4, _ b: simd_float4x4, seconds: Double) -> Bool {
        guard seconds > 0 else { return false }
        let move = Double(simd_distance(a.columns.3, b.columns.3))
        let c = Double(simd_dot(simd_normalize(simd_make_float3(a.columns.2)), simd_normalize(simd_make_float3(b.columns.2))))
        return move / seconds < 0.04 && acos(min(1, max(-1, c))) * 180 / .pi / seconds < 6
    }
}
