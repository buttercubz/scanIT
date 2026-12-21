import Foundation

/// How often the guided capture does the things that are only for looking at: drawing the dome, the map and the outline, and
/// sending the live view to the Mac. The photos, the pose and the decision to shoot do not depend on it.
///
/// In the only real scan with measurements (iPhone 15 Plus, 9 minutes) the guided part took 0.75–1.2 cores and the phone
/// was hot after 40 s; the front camera pass, 0.15.
public struct CapturePace: Sendable, Equatable {
    /// Seconds between two drawings of the dome.
    public var dome: Double
    /// Seconds between two drawings of the small map.
    public var map: Double
    /// Seconds between two searches for the outline of the part; `nil`, none.
    public var outline: Double?
    /// Seconds between two images of the live view for the Mac.
    public var preview: Double
    /// The points of the part, after each photo.
    public var points: Bool

    /// - Parameter aiming: the outline decides what is going to be scanned: it is never left out.
    public init(thermal: ProcessInfo.ThermalState, aiming: Bool) {
        points = thermal != .critical
        switch thermal {
        case .nominal, .fair: (dome, map, outline, preview) = (1.0 / 30, 0.12, aiming ? 0.3 : 0.5, 0.14)
        case .critical: (dome, map, outline, preview) = (1.0 / 12, 0.5, aiming ? 1.5 : nil, 1)
        // Serious, and whatever Apple may add.
        default: (dome, map, outline, preview) = (1.0 / 20, 0.25, aiming ? 0.9 : 1.5, 0.4)
        }
    }
}
