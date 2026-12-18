import Foundation

/// Cómo se prepara la malla de una sesión para imprimir. Va en `session.json` para que el STL, el 3MF, la estimación
/// y el asistente usen siempre lo mismo; el modelo reconstruido no se toca.
public struct PrintPrep: Codable, Sendable, Equatable {
    public enum Surface: Codable, Sendable, Equatable {
        /// Sin compensar.
        case off
        /// Lo que digan las cotas del calibre, si las hay y lo determinan; si no, nada.
        case auto
        /// Desplazar la superficie hacia dentro estos mm (positivo = la malla está inflada).
        case manual(Double)
    }

    /// Cerrar huecos pequeños, quitar piezas sueltas y orientar las caras.
    public var repair = true
    public var surface: Surface = .auto
    /// Ajustar escala y superficie a las cotas medidas con calibre (si hay alguna resuelta).
    public var fitToDimensions = true
    /// Aplanar las caras planas y redondear agujeros y resaltes detectados (piezas mecánicas).
    public var straighten = false

    public init() {}

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        repair = try c.decodeIfPresent(Bool.self, forKey: .repair) ?? true
        surface = (try? c.decodeIfPresent(Surface.self, forKey: .surface)) ?? .auto
        fitToDimensions = try c.decodeIfPresent(Bool.self, forKey: .fitToDimensions) ?? true
        straighten = try c.decodeIfPresent(Bool.self, forKey: .straighten) ?? false
    }

    private enum CodingKeys: String, CodingKey { case repair, surface, fitToDimensions, straighten }
}
