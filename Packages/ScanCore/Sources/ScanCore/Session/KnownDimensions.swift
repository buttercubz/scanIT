import Foundation
import simd

/// Known dimension of the part (drawing, calipers or specification), saved in `session.json`.
public struct KnownDimension: Codable, Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        /// Distance between two points picked on the mesh.
        case distance
        /// Diameter of a hole or boss (one point on it).
        case diameter
        /// Thickness between two parallel faces (one point on each face).
        case thickness
        /// Total length of the part along an axis of the print coordinate system.
        case overall

        public var displayName: String {
            switch self {
            case .distance: "Distance"
            case .diameter: "Diameter"
            case .thickness: "Thickness"
            case .overall: "Total length"
            }
        }
    }

    public var id: String
    public var name: String
    public var kind: Kind
    public var nominalMillimeters: Double
    public var toleranceMillimeters: Double
    /// References in coordinates of the reconstructed MODEL (like the calibration): they remain valid if the scale changes,
    /// but not after reconstructing again (another mesh, another system), and then they are cleared.
    public var anchors: [Vector3]
    /// For `overall`: "x", "y" or "z" of the print coordinate system (Z up).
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
        /// No references or no matching feature.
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
    /// Features used to measure (e.g. `["C2"]`, `["P1", "P4"]`).
    public var featureIDs: [String]
    public var note: String?
}

/// Deterministic check of the known dimensions against the measured mesh.
public enum KnownDimensionChecker {
    /// - Parameters:
    ///   - toPart: model coordinates → part system in mm (that of the STL).
    ///   - mmPerModelUnit: current scale (1000 × factor).
    ///   - partBounds: bounding box of the main part in the part system (mm).
    public static func evaluate(_ dimensions: [KnownDimension], features: MeshFeatures,
                                toPart: (SIMD3<Double>) -> SIMD3<Double>, mmPerModelUnit: Double,
                                partBounds: (min: SIMD3<Double>, max: SIMD3<Double>)) -> [KnownDimensionResult] {
        dimensions.map { d in
            var r = KnownDimensionResult(id: d.id, name: d.name, kind: d.kind, nominalMillimeters: d.nominalMillimeters,
                                         toleranceMillimeters: d.toleranceMillimeters, measuredMillimeters: nil,
                                         deviationMillimeters: nil, status: .unresolved, featureIDs: [], note: nil)
            guard d.hasReferences else {
                r.note = "No references on the current mesh: mark it in the viewer or let the assistant suggest the feature."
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
                    r.note = "No hole or boss was detected next to the marked point."
                    return r
                }
                r.measuredMillimeters = cyl.diameter
                r.featureIDs = [cyl.id]
            case .thickness:
                let qa = toPart(d.anchors[0].simd), qb = toPart(d.anchors[1].simd)
                guard let pa = nearestPlane(qa, features.planes), let pb = nearestPlane(qb, features.planes), pa.id != pb.id else {
                    r.note = "Two distinct flat faces were not found next to the marked points."
                    return r
                }
                r.featureIDs = [pa.id, pb.id]
                guard let t = FeatureExtractor.distance(between: pa, and: pb) else {
                    r.note = "Faces \(pa.id) and \(pb.id) are not parallel."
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

    /// Distance from a point to the surface of a cylinder (beyond its length, the excess is penalized).
    static func cylinderDistance(_ q: SIMD3<Double>, _ c: MeshFeatures.Cylinder) -> Double {
        let axis = c.axis.simd, v = q - c.center.simd
        let along = simd_dot(v, axis)
        let radial = simd_length(v - along * axis)
        return abs(radial - c.radius) + max(0, abs(along) - c.length / 2)
    }

    static func nearestPlane(_ q: SIMD3<Double>, _ planes: [MeshFeatures.Plane]) -> MeshFeatures.Plane? {
        planes.min { a, b in planeScore(q, a) < planeScore(q, b) }.flatMap { planeScore(q, $0) <= 3 ? $0 : nil }
    }

    /// Distance to the plane plus a small penalty for straying from the center of the face (breaks ties between coplanar
    /// planes).
    static func planeScore(_ q: SIMD3<Double>, _ p: MeshFeatures.Plane) -> Double {
        abs(simd_dot(p.normal.simd, q) - p.offset) + 0.02 * simd_distance(q, p.centroid.simd)
    }
}
