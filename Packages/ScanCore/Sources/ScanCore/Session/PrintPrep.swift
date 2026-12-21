import Foundation

/// How a session's mesh is prepared for printing. It goes in `session.json` so that the STL, the 3MF, the estimate and the
/// assistant always use the same thing; the reconstructed model is not touched.
public struct PrintPrep: Codable, Sendable, Hashable {
    public enum Surface: Codable, Sendable, Hashable {
        /// No compensation.
        case off
        /// Whatever the caliper dimensions say, if there are any and they determine it; otherwise, nothing.
        case auto
        /// Offset the surface inward by these mm (positive = the mesh is swollen).
        case manual(Double)
    }

    /// Close small holes, remove loose pieces and orient the faces.
    public var repair = true
    public var surface: Surface = .auto
    /// Fit scale and surface to the dimensions measured with calipers (if any is resolved).
    public var fitToDimensions = true
    /// Flatten the flat faces and round the detected holes and bosses (mechanical parts).
    public var straighten = false
    /// Parts of revolution (cans, bottles, bushings): remove the dents that photogrammetry leaves in smooth areas, bringing
    /// each circular cross-section to its radius (`RevolutionFit`).
    public var revolution: Revolution = .auto
    /// Local touch-ups (flatten a dent, smooth a bump, cover large holes), in order, in the STL's coordinate system.
    public var meshEdits: [MeshEdit] = []
    /// Fit the mesh to the part's silhouettes in the photos (visual hull): fills smooth dents in shiny areas and pulls in
    /// whatever sticks out past the real silhouette. Needs poses and part masks.
    public var silhouette: Bool = true
    /// Print an exact version of the part (`exports/exact/<id>`) instead of the scanned mesh. `nil`: the scanned one.
    public var exactModel: String?

    public enum Revolution: String, Codable, Sendable, Hashable, CaseIterable {
        /// Only if the part is clearly a part of revolution (most of its height has circular cross-sections).
        case auto
        case off
        /// Corrects the circular cross-sections even if the rest of the part is not circular.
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
