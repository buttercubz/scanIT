import Foundation
import simd

/// Cota conocida de la pieza (plano, calibre o especificación), guardada en `session.json`.
public struct KnownDimension: Codable, Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        /// Distancia entre dos puntos elegidos en la malla.
        case distance
        /// Diámetro de un agujero o resalte (un punto sobre él).
        case diameter
        /// Espesor entre dos caras paralelas (un punto en cada cara).
        case thickness
        /// Longitud total de la pieza en un eje del sistema de impresión.
        case overall

        public var displayName: String {
            switch self {
            case .distance: "Distancia"
            case .diameter: "Diámetro"
            case .thickness: "Espesor"
            case .overall: "Longitud total"
            }
        }
    }

    public var id: String
    public var name: String
    public var kind: Kind
    public var nominalMillimeters: Double
    public var toleranceMillimeters: Double
    /// Referencias en coordenadas del MODELO reconstruido (como la calibración): siguen valiendo si cambia la escala,
    /// pero no tras volver a reconstruir (otra malla, otro sistema), y entonces se vacían.
    public var anchors: [Vector3]
    /// Para `overall`: "x", "y" o "z" del sistema de impresión (Z arriba).
    public var axis: String?

    public init(id: String, name: String, kind: Kind, nominalMillimeters: Double, toleranceMillimeters: Double = 0.2,
                anchors: [Vector3] = [], axis: String? = nil) {
        self.id = id
        self.name = name
        self.kind = kind
        self.nominalMillimeters = nominalMillimeters
        self.toleranceMillimeters = toleranceMillimeters
        self.anchors = anchors
        self.axis = axis
    }

    public var hasReferences: Bool {
        switch kind {
        case .overall: axis.map { ["x", "y", "z"].contains($0) } ?? false
        case .diameter: anchors.count >= 1
        case .distance, .thickness: anchors.count >= 2
        }
    }
}

public struct KnownDimensionResult: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable {
        case ok
        case outOfTolerance
        /// Sin referencias o sin rasgo que encaje.
        case unresolved
    }

    public var id: String
    public var name: String
    public var kind: KnownDimension.Kind
    public var nominalMillimeters: Double
    public var toleranceMillimeters: Double
    public var measuredMillimeters: Double?
    public var deviationMillimeters: Double?
    public var status: Status
    /// Rasgos usados para medir (p. ej. `["C2"]`, `["P1", "P4"]`).
    public var featureIDs: [String]
    public var note: String?
}

/// Comprobación determinista de las cotas conocidas contra la malla medida.
public enum KnownDimensionChecker {
    /// - Parameters:
    ///   - toPart: coordenadas del modelo → sistema de la pieza en mm (el del STL).
    ///   - mmPerModelUnit: escala vigente (1000 × factor).
    ///   - partBounds: caja de la pieza principal en el sistema de la pieza (mm).
    public static func evaluate(_ dimensions: [KnownDimension], features: MeshFeatures,
                                toPart: (SIMD3<Double>) -> SIMD3<Double>, mmPerModelUnit: Double,
                                partBounds: (min: SIMD3<Double>, max: SIMD3<Double>)) -> [KnownDimensionResult] {
        dimensions.map { d in
            var r = KnownDimensionResult(id: d.id, name: d.name, kind: d.kind, nominalMillimeters: d.nominalMillimeters,
                                         toleranceMillimeters: d.toleranceMillimeters, measuredMillimeters: nil,
                                         deviationMillimeters: nil, status: .unresolved, featureIDs: [], note: nil)
            guard d.hasReferences else {
                r.note = "Sin referencias en la malla actual: márcala en el visor o deja que el asistente proponga el rasgo."
                return r
            }
            switch d.kind {
            case .distance:
                r.measuredMillimeters = simd_distance(d.anchors[0].simd, d.anchors[1].simd) * mmPerModelUnit
            case .overall:
                let k = ["x", "y", "z"].firstIndex(of: d.axis!)!
                r.measuredMillimeters = partBounds.max[k] - partBounds.min[k]
            case .diameter:
                let q = toPart(d.anchors[0].simd)
                guard let (cyl, score) = features.cylinders.map({ ($0, cylinderDistance(q, $0)) }).min(by: { $0.1 < $1.1 }),
                      score <= max(3, cyl.radius) else {
                    r.note = "No hay ningún agujero o resalte detectado junto al punto marcado."
                    return r
                }
                r.measuredMillimeters = cyl.diameter
                r.featureIDs = [cyl.id]
            case .thickness:
                let qa = toPart(d.anchors[0].simd), qb = toPart(d.anchors[1].simd)
                guard let pa = nearestPlane(qa, features.planes), let pb = nearestPlane(qb, features.planes), pa.id != pb.id else {
                    r.note = "No se encontraron dos caras planas distintas junto a los puntos marcados."
                    return r
                }
                r.featureIDs = [pa.id, pb.id]
                guard let t = FeatureExtractor.distance(between: pa, and: pb) else {
                    r.note = "Las caras \(pa.id) y \(pb.id) no son paralelas."
                    return r
                }
                r.measuredMillimeters = t
            }
            if let m = r.measuredMillimeters {
                r.deviationMillimeters = m - d.nominalMillimeters
                r.status = abs(m - d.nominalMillimeters) <= d.toleranceMillimeters ? .ok : .outOfTolerance
            }
            return r
        }
    }

    /// Distancia de un punto a la superficie de un cilindro (fuera de su longitud se penaliza lo que sobra).
    static func cylinderDistance(_ q: SIMD3<Double>, _ c: MeshFeatures.Cylinder) -> Double {
        let axis = c.axis.simd, v = q - c.center.simd
        let along = simd_dot(v, axis)
        let radial = simd_length(v - along * axis)
        return abs(radial - c.radius) + max(0, abs(along) - c.length / 2)
    }

    static func nearestPlane(_ q: SIMD3<Double>, _ planes: [MeshFeatures.Plane]) -> MeshFeatures.Plane? {
        planes.min { a, b in planeScore(q, a) < planeScore(q, b) }.flatMap { planeScore(q, $0) <= 3 ? $0 : nil }
    }

    /// Distancia al plano más una pequeña penalización por alejarse del centro de la cara (desempata planos coplanares).
    static func planeScore(_ q: SIMD3<Double>, _ p: MeshFeatures.Plane) -> Double {
        abs(simd_dot(p.normal.simd, q) - p.offset) + 0.02 * simd_distance(q, p.centroid.simd)
    }
}
