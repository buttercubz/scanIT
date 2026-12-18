import Foundation
import ScanCore
import simd

/// Material de impresión con su densidad típica (g/cm³) para estimar el peso.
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
        case .resin: "Resina"
        }
    }

    /// g/cm³ (valores típicos de fabricante; varían ±3 % según marca y aditivos).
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

    /// Resina (SLA/MSLA): la pieza sale maciza y por capas de exposición, sin paredes ni relleno.
    public var isResin: Bool { self == .resin }
}

/// Estimación rápida de peso, filamento y tiempo, sin laminar. Orientativa: el peso suele acercarse al del slicer,
/// pero el tiempo real depende mucho de la impresora, las aceleraciones y el perfil; sirve para comparar y decidir,
/// no para presupuestar al minuto.
public enum PrintEstimate {
    public struct Settings: Sendable, Equatable, Codable {
        /// mm.
        public var layerHeight: Double
        /// Ancho de línea, mm.
        public var lineWidth: Double
        public var wallCount: Int
        public var topLayers: Int
        public var bottomLayers: Int
        /// Fracción de relleno, 0…1.
        public var infill: Double
        /// Caudal volumétrico medio, mm³/s (incluye perímetros lentos; no el máximo del hotend).
        public var volumetricFlow: Double
        /// Segundos fijos por capa: cambio de capa, desplazamientos, retracciones y aceleraciones.
        public var layerOverheadSeconds: Double
        /// Diámetro del filamento, mm.
        public var filamentDiameter: Double
        /// Altura de capa para resina, mm.
        public var resinLayerHeight: Double
        /// Segundos por capa en resina (exposición + elevación), independientes del tamaño de la capa.
        public var resinSecondsPerLayer: Double

        /// Valores por defecto: perfil "0,20 mm estándar" de Bambu/Orca/Prusa con 2 perímetros y 15 % de relleno.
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

        /// Por defecto, ajustados al material: el TPU (flexible) se imprime a ~⅓ de caudal.
        public static func defaults(for material: PrintMaterial) -> Settings {
            var s = Settings()
            if material == .tpu { s.volumetricFlow = 4 }
            return s
        }
    }

    public struct Result: Sendable, Equatable {
        public var material: PrintMaterial
        public var settings: Settings
        /// Volumen de la pieza maciza, mm³.
        public var partVolumeMM3: Double
        /// Volumen depositado: paredes + techos/suelos + relleno (resina: todo el volumen), mm³.
        public var printedVolumeMM3: Double
        public var wallVolumeMM3: Double
        public var topBottomVolumeMM3: Double
        public var infillVolumeMM3: Double
        public var grams: Double
        /// Metros de filamento (nil en resina).
        public var filamentMeters: Double?
        public var seconds: TimeInterval
        public var layerCount: Int
        public var heightMM: Double
        /// Supuestos de la estimación, en frases cortas para mostrarlas junto a "estimación aproximada".
        public var assumptions: [String]
    }

    /// Texto para acompañar las cifras en la interfaz.
    public static let disclaimer = "Estimación aproximada: el peso y el tiempo reales dependen del slicer, la impresora y el perfil."

    /// - Parameters:
    ///   - mesh: pieza en mm, Z arriba (la del STL/3MF): da la altura, las paredes y las superficies horizontales.
    ///   - volumeMM3: volumen de la pieza (`MeshAnalysis.volume`, solo con malla cerrada). Sin él no hay
    ///     estimación: con una malla abierta el volumen no está definido y el resultado sería engañoso.
    /// - Returns: nil si falta el volumen o la malla está vacía.
    ///
    /// Modelo FDM: paredes ≈ Σ área·|n_xy| × perímetros × ancho de línea (el contorno de cada capa integrado en
    /// altura); techos y suelos ≈ área proyectada de las caras hacia arriba/abajo × capas × altura de capa;
    /// relleno = (volumen − paredes − techos/suelos) × fracción. Cada parte se limita con el volumen que queda,
    /// así una pieza fina sale maciza. Tiempo = volumen depositado / caudal + capas × tiempo fijo por capa.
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
                              "Pieza maciza, sin vaciar",
                              "Capas de \(mm(s.resinLayerHeight)) mm a \(number(s.resinSecondsPerLayer)) s por capa",
                              "Sin soportes",
                          ])
        }

        // Superficies por orientación (en una pasada): vertical integrada en altura, y proyecciones arriba/abajo.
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
                          "Capas de \(mm(s.layerHeight)) mm",
                          "\(s.wallCount) perímetros de \(mm(s.lineWidth)) mm",
                          "\(s.topLayers) capas de techo y \(s.bottomLayers) de suelo",
                          "Relleno del \(number(s.infill * 100)) %",
                          "Caudal medio de \(number(s.volumetricFlow)) mm³/s y \(number(s.layerOverheadSeconds)) s extra por capa",
                          "Filamento de \(mm(s.filamentDiameter)) mm",
                          "Sin soportes, borde (brim) ni purga; sin calentar ni nivelar",
                      ])
    }

    /// Atajo con el análisis de la malla: nil si no es cerrada (sin volumen).
    public static func estimate(mesh: TriangleMesh, analysis: MeshAnalysis, material: PrintMaterial,
                                settings: Settings? = nil) -> Result? {
        estimate(mesh: mesh, volumeMM3: analysis.volume, material: material, settings: settings)
    }

    private static let spanish = Locale(identifier: "es_ES")

    private static func mm(_ v: Double) -> String {
        v.formatted(.number.precision(.fractionLength(0...2)).locale(spanish))
    }

    private static func number(_ v: Double) -> String {
        v.formatted(.number.precision(.fractionLength(0...1)).locale(spanish))
    }
}
