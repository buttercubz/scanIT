import Foundation

/// Cómo se prepara la malla de una sesión para imprimir. Va en `session.json` para que el STL, el 3MF, la estimación
/// y el asistente usen siempre lo mismo; el modelo reconstruido no se toca.
public struct PrintPrep: Codable, Sendable, Hashable {
    public enum Surface: Codable, Sendable, Hashable {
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
    /// Piezas de revolución (latas, botellas, casquillos): quitar las abolladuras que deja la fotogrametría en las zonas
    /// lisas, llevando cada sección circular a su radio (`RevolutionFit`).
    public var revolution: Revolution = .auto
    /// Retoques locales (aplanar un hoyo, suavizar un bulto, tapar huecos grandes), en orden, en el sistema del STL.
    public var meshEdits: [MeshEdit] = []
    /// Ajustar la malla a las siluetas de la pieza en las fotos (envolvente visual): rellena abolladuras lisas de las zonas
    /// brillantes y mete lo que se sale de la silueta real. Necesita poses y máscaras de la pieza.
    public var silhouette: Bool = true
    /// Imprimir una versión exacta de la pieza (`exports/exact/<id>`) en lugar de la malla escaneada. `nil`: la escaneada.
    public var exactModel: String?

    public enum Revolution: String, Codable, Sendable, Hashable, CaseIterable {
        /// Solo si se ve claro que la pieza es de revolución (la mayor parte de su altura tiene secciones circulares).
        case auto
        case off
        /// Corrige las secciones circulares aunque el resto de la pieza no lo sea.
        case on
    }

    public init() {}

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        repair = try c.decodeIfPresent(Bool.self, forKey: .repair) ?? true
        surface = (try? c.decodeIfPresent(Surface.self, forKey: .surface)) ?? .auto
        fitToDimensions = try c.decodeIfPresent(Bool.self, forKey: .fitToDimensions) ?? true
        straighten = try c.decodeIfPresent(Bool.self, forKey: .straighten) ?? false
        revolution = (try? c.decodeIfPresent(Revolution.self, forKey: .revolution)) ?? .auto
        meshEdits = (try? c.decodeIfPresent([MeshEdit].self, forKey: .meshEdits)) ?? []
        silhouette = (try? c.decodeIfPresent(Bool.self, forKey: .silhouette)) ?? true
        exactModel = try? c.decodeIfPresent(String.self, forKey: .exactModel)
    }

    private enum CodingKeys: String, CodingKey { case repair, surface, fitToDimensions, straighten, revolution, meshEdits, silhouette, exactModel }
}
