import Foundation
import ScanCore
import simd

/// Print material with its typical density (g/cm³) to estimate weight.
public enum PrintMaterial: String, CaseIterable, Codable, Sendable, Identifiable {
    case pla, petg, abs, asa, tpu, resin

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .pla: "PLA"
        case .petg: "PETG"
        case .abs: "ABS"
        case .asa: "ASA"
        case .tpu: "TPU"
        case .resin: "Resin"
        }
    }

    /// g/cm³ (typical manufacturer values; they vary ±3% by brand and additives).
    public var density: Double {
        switch self {
        case .pla: 1.24
        case .petg: 1.27
        case .abs: 1.04
        case .asa: 1.07
        case .tpu: 1.21
        case .resin: 1.10
        }
    }

    /// Resin (SLA/MSLA): the part comes out solid and built in exposure layers, with no walls or infill.
    public var isResin: Bool { self == .resin }
}

/// Quick estimate of weight, filament and time, without slicing. Indicative: the weight is usually close to the slicer's,
/// but the actual time depends heavily on the printer, accelerations and profile; it is for comparing and deciding, not for
/// quoting to the minute.
public enum PrintEstimate {
    public struct Settings: Sendable, Equatable, Codable {
        /// mm.
        public var layerHeight: Double
        /// Line width, mm.
        public var lineWidth: Double
        public var wallCount: Int
        public var topLayers: Int
        public var bottomLayers: Int
        /// Infill fraction, 0…1.
        public var infill: Double
        /// Average volumetric flow, mm³/s (includes slow perimeters; not the hotend maximum).
        public var volumetricFlow: Double
        /// Fixed seconds per layer: layer change, travel moves, retractions and accelerations.
        public var layerOverheadSeconds: Double
        /// Filament diameter, mm.
        public var filamentDiameter: Double
        /// Layer height for resin, mm.
        public var resinLayerHeight: Double
        /// Seconds per resin layer (exposure + lift), independent of the layer size.
        public var resinSecondsPerLayer: Double

        /// Default values: Bambu/Orca/Prusa "0.20 mm standard" profile with 2 perimeters and 15% infill.
        public init(layerHeight: Double = 0.2, lineWidth: Double = 0.45, wallCount: Int = 2, topLayers: Int = 5,
                    bottomLayers: Int = 3, infill: Double = 0.15, volumetricFlow: Double = 12,
                    layerOverheadSeconds: Double = 4, filamentDiameter: Double = 1.75,
                    resinLayerHeight: Double = 0.05, resinSecondsPerLayer: Double = 8) {
            self.layerHeight = layerHeight
            self.lineWidth = lineWidth
            self.wallCount = wallCount
            self.topLayers = topLayers
            self.bottomLayers = bottomLayers
            self.infill = infill
            self.volumetricFlow = volumetricFlow
            self.layerOverheadSeconds = layerOverheadSeconds
            self.filamentDiameter = filamentDiameter
            self.resinLayerHeight = resinLayerHeight
            self.resinSecondsPerLayer = resinSecondsPerLayer
        }

        /// Defaults, adjusted to the material: TPU (flexible) is printed at ~⅓ of the flow.
        public static func defaults(for material: PrintMaterial) -> Settings {
            var s = Settings()
            if material == .tpu { s.volumetricFlow = 4 }
            return s
        }
    }

    public struct Result: Sendable, Equatable {
        public var material: PrintMaterial
        public var settings: Settings
        /// Volume of the solid part, mm³.
        public var partVolumeMM3: Double
        /// Deposited volume: walls + top/bottom + infill (resin: the whole volume), mm³.
        public var printedVolumeMM3: Double
        public var wallVolumeMM3: Double
        public var topBottomVolumeMM3: Double
        public var infillVolumeMM3: Double
        public var grams: Double
        /// Meters of filament (nil for resin).
        public var filamentMeters: Double?
        public var seconds: TimeInterval
        public var layerCount: Int
        public var heightMM: Double
        /// Assumptions of the estimate, in short sentences to show next to "rough estimate".
        public var assumptions: [String]
    }

    /// Text to accompany the figures in the interface.
    public static let disclaimer = "Rough estimate: actual weight and time depend on the slicer, the printer and the profile."

    /// - Parameters:
    ///   - mesh: part in mm, Z up (the STL/3MF one): gives the height, the walls and the horizontal surfaces.
    ///   - volumeMM3: part volume (`MeshAnalysis.volume`, only with a closed mesh). Without it there is no estimate: with
    ///     an open mesh the volume is not defined and the result would be misleading.
    /// - Returns: nil if the volume is missing or the mesh is empty.
    ///
    /// FDM model: walls ≈ Σ area·|n_xy| × perimeters × line width (the outline of each layer integrated over height); tops
    /// and bottoms ≈ projected area of the up/down facing faces × layers × layer height; infill = (volume − walls −
    /// tops/bottoms) × fraction. Each part is capped by the remaining volume, so a thin part comes out solid. Time =
    /// deposited volume / flow + layers × fixed time per layer.
    public static func estimate(mesh: TriangleMesh, volumeMM3: Double?, material: PrintMaterial,
                                settings: Settings? = nil) -> Result? {
        guard let volume = volumeMM3, volume.isFinite, volume > 0, mesh.triangleCount > 0 else { return nil }
        let s = settings ?? .defaults(for: material)
        let b = mesh.bounds
        let height = Double(b.max.z - b.min.z)

        if material.isResin {
            let layers = max(1, Int((height / max(s.resinLayerHeight, 0.001)).rounded(.up)))
            return Result(material: material, settings: s, partVolumeMM3: volume, printedVolumeMM3: volume,
                          wallVolumeMM3: 0, topBottomVolumeMM3: 0, infillVolumeMM3: volume,
                          grams: volume / 1000 * material.density, filamentMeters: nil,
                          seconds: Double(layers) * s.resinSecondsPerLayer, layerCount: layers, heightMM: height,
                          assumptions: [
                              "Solid part, not hollowed",
                              "\(mm(s.resinLayerHeight)) mm layers at \(number(s.resinSecondsPerLayer)) s per layer",
                              "No supports",
                          ])
        }

        // Surfaces by orientation (in one pass): vertical integrated over height, and up/down projections.
        var wallArea = 0.0, upArea = 0.0, downArea = 0.0
        for t in 0..<mesh.triangleCount {
            let (p0, p1, p2) = mesh.triangle(t)
            let cr = SIMD3<Double>(simd_cross(p1 - p0, p2 - p0))
            wallArea += (cr.x * cr.x + cr.y * cr.y).squareRoot() / 2
            if cr.z > 0 { upArea += cr.z / 2 } else { downArea -= cr.z / 2 }
        }

        let layers = max(1, Int((height / max(s.layerHeight, 0.01)).rounded(.up)))
        let walls = min(wallArea * Double(max(s.wallCount, 0)) * s.lineWidth, volume)
        let topBottom = min((upArea * Double(max(s.topLayers, 0)) + downArea * Double(max(s.bottomLayers, 0))) * s.layerHeight,
                            volume - walls)
        let infill = (volume - walls - topBottom) * min(max(s.infill, 0), 1)
        let printed = walls + topBottom + infill
        let filamentSection = Double.pi * s.filamentDiameter * s.filamentDiameter / 4
        let seconds = printed / max(s.volumetricFlow, 0.1) + Double(layers) * s.layerOverheadSeconds

        return Result(material: material, settings: s, partVolumeMM3: volume, printedVolumeMM3: printed,
                      wallVolumeMM3: walls, topBottomVolumeMM3: topBottom, infillVolumeMM3: infill,
                      grams: printed / 1000 * material.density, filamentMeters: printed / filamentSection / 1000,
                      seconds: seconds, layerCount: layers, heightMM: height,
                      assumptions: [
                          "\(mm(s.layerHeight)) mm layers",
                          "\(s.wallCount) perimeters of \(mm(s.lineWidth)) mm",
                          "\(s.topLayers) top layers and \(s.bottomLayers) bottom layers",
                          "\(number(s.infill * 100))% infill",
                          "Average flow of \(number(s.volumetricFlow)) mm³/s and \(number(s.layerOverheadSeconds)) s extra per layer",
                          "\(mm(s.filamentDiameter)) mm filament",
                          "No supports, brim or purge; heating and leveling not included",
                      ])
    }

    /// Shortcut with the mesh analysis: nil if it is not closed (no volume).
    public static func estimate(mesh: TriangleMesh, analysis: MeshAnalysis, material: PrintMaterial,
                                settings: Settings? = nil) -> Result? {
        estimate(mesh: mesh, volumeMM3: analysis.volume, material: material, settings: settings)
    }

    private static let english = Locale(identifier: "en_US")

    private static func mm(_ v: Double) -> String {
        v.formatted(.number.precision(.fractionLength(0...2)).locale(english))
    }

    private static func number(_ v: Double) -> String {
        v.formatted(.number.precision(.fractionLength(0...1)).locale(english))
    }
}
