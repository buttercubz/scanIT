import Foundation
import ScanCore
import simd

/// Ata una cota conocida a los rasgos que mide: guarda sus referencias en coordenadas del modelo.
public enum DimensionMatcher {
    public static func apply(dimension: String, features ids: [String], context: Diagnostics.Context) throws {
        let f = context.report.features
        let frame = context.frame
        var anchors: [Vector3] = []
        for id in ids {
            if let c = f.cylinders.first(where: { $0.id == id }) {
                // Un punto sobre la superficie del cilindro (el comprobador busca el cilindro más cercano a él).
                let axis = c.axis.simd
                let helper: SIMD3<Double> = abs(axis.x) < 0.9 ? [1, 0, 0] : [0, 1, 0]
                let u = simd_normalize(simd_cross(axis, helper))
                anchors.append(vector(frame.inverse(c.center.simd + u * c.radius)))
            } else if let p = f.planes.first(where: { $0.id == id }) {
                anchors.append(vector(frame.inverse(p.centroid.simd)))
            }
        }
        try context.folder.updateManifest { m in
            guard let i = m.knownDimensions.firstIndex(where: { $0.id == dimension }) else { return }
            m.knownDimensions[i].anchors = anchors
        }
    }

    static func vector(_ v: SIMD3<Double>) -> Vector3 { Vector3(x: v.x, y: v.y, z: v.z) }
}
