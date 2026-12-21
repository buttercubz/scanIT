import Foundation
import simd

/// Snaps the detected mechanical features to their ideal shape: flattens the flat faces and rounds the cylinders (to their
/// fitted radius or to a diameter measured with calipers). Removes photogrammetry noise exactly where the part has to fit.
///
/// Only the interior vertices of each feature are moved, those whose triangles are all labeled with it: those on the border
/// between features, or between a feature and unlabeled surface, stay where they are so as not to create creases. The only
/// exception (`moveCylinderRims`) is the rim of a cylinder on a flat face perpendicular to its axis, such as the mouth of a
/// through hole: it moves with the cylinder but within that face, so the face stays flat and no lip with the old diameter
/// is left. No vertex moves more than `maxDisplacement`, and if a move flips any triangle it is undone. The topology does
/// not change. Deterministic.
///
/// `labels` is the one from `FeatureExtractor.extractLabeled` on this mesh (or on another with the same triangles in the
/// same order, such as the output of `SurfaceOffset`; in that case pass the features through `MeshFeatures.offset(by:)`).
public enum FeatureSnap {
    public struct Options: Sendable {
        public var flattenPlanes = true
        public var roundCylinders = true
        /// Maximum displacement of a vertex (mm). Those that would need more stay put and are counted.
        public var maxDisplacement = 0.5
        /// A face with fewer triangles is not flattened: its fit is unreliable.
        public var minPlaneTriangles = 20
        /// Move the rim of a cylinder on a flat face perpendicular to its axis (within that face).
        public var moveCylinderRims = true
        /// Maximum angle between the cylinder axis and the face normal to treat their shared border as a rim.
        public var rimAxisToleranceDegrees = 5.0

        public init() {}
    }

    public struct FeatureChange: Codable, Sendable, Equatable {
        /// `P1`, `C2`…
        public var id: String
        /// `"plane"` o `"cylinder"`.
        public var kind: String
        public var movedVertices: Int
        public var meanDisplacement: Double
        public var maxDisplacement: Double
        /// Cylinders only: mean distance to the fitted axis of the feature's vertices (interior and rim), before and after.
        public var radiusBefore: Double?
        public var radiusAfter: Double?
        /// Feature vertices that did not move: they needed more than `displacementLimit` or flipped a triangle.
        public var skippedVertices: Int
        /// RMS distance of the feature's vertices to its ideal surface (fitted plane; cylinder of `targetRadius`).
        public var rmsBefore: Double
        public var rmsAfter: Double
        /// Cylinders only: radius they are taken to (the fitted one or half the requested diameter).
        public var targetRadius: Double?
        /// Maximum displacement allowed on this feature (larger than the general one if a distant diameter was requested).
        public var displacementLimit: Double
        public var note: String?
    }

    public struct Report: Codable, Sendable, Equatable {
        /// One change per feature with vertices to adjust: planes (`P1`…) first, then cylinders (`C1`…).
        public var changes: [FeatureChange]
        public var movedVertices: Int
        public var skippedVertices: Int
        public var maxDisplacement: Double
        /// Moves undone because they flipped some triangle (included in `skippedVertices`).
        public var revertedVertices: Int
        /// Warnings for the user (labels that do not match, diameters of cylinders that do not exist…).
        public var notes: [String]
    }

    /// - Parameter diameterTargets: diameter (mm) by cylinder ID, e.g. `["C1": 8]` for a hole measured with calipers. If it
    ///   is more than `maxDisplacement` from the fitted radius, that cylinder allows |target − fitted| + 0.1.
    public static func apply(_ mesh: TriangleMesh, features: MeshFeatures, labels: [Int32],
                             diameterTargets: [String: Double] = [:], options: Options = Options())
        -> (mesh: TriangleMesh, report: Report) {
        var report = Report(changes: [], movedVertices: 0, skippedVertices: 0, maxDisplacement: 0, revertedVertices: 0, notes: [])
        guard labels.count == mesh.triangleCount else {
            report.notes.append("The labels (\(labels.count)) do not match this mesh (\(mesh.triangleCount) triangles): "
                + "nothing is adjusted.")
            return (mesh, report)
        }
        let planeCount = features.planes.count
        let featureCount = planeCount + features.cylinders.count
        let baseLimit = options.maxDisplacement.isFinite ? max(options.maxDisplacement, 0) : 0.5

        // Ideal surface and limit of each feature.
        var enabled = [Bool](repeating: false, count: featureCount)
        var limit = [Double](repeating: baseLimit, count: featureCount)
        var radius = [Double](repeating: 0, count: featureCount)
        var notes = [String?](repeating: nil, count: featureCount)
        for (i, plane) in features.planes.enumerated() {
            enabled[i] = options.flattenPlanes && plane.triangleCount >= options.minPlaneTriangles
                && simd_length(plane.normal.simd) > 0.5
        }
        for (j, cylinder) in features.cylinders.enumerated() {
            let i = planeCount + j
            enabled[i] = options.roundCylinders && cylinder.radius > 0 && simd_length(cylinder.axis.simd) > 0.5
            radius[i] = cylinder.radius
            guard let diameter = diameterTargets[cylinder.id] else { continue }
            guard diameter.isFinite, diameter > 0 else {
                report.notes.append("\(cylinder.id): the requested diameter is not valid; the fitted one is used.")
                continue
            }
            radius[i] = diameter / 2
            let need = abs(diameter / 2 - cylinder.radius) + 0.1
            if need > baseLimit {
                limit[i] = need
                let mm = { (v: Double) in ScalePrecision.mm(v, decimals: 2) }
                notes[i] = "Requested Ø \(mm(diameter)) is \(mm(abs(diameter / 2 - cylinder.radius))) from the fitted radius "
                    + "(Ø \(mm(cylinder.diameter))): moves of up to \(mm(need)) are allowed on this cylinder."
            }
        }
        let known = Set(features.cylinders.map(\.id))
        for id in diameterTargets.keys.sorted() where !known.contains(id) {
            report.notes.append("There is no cylinder \(id): its diameter is ignored.")
        }

        let stars = VertexStars(mesh)
        let cosRim = cos(min(max(options.rimAxisToleranceDegrees, 0), 90) * .pi / 180)
        // Feature of each welded vertex (−1 = stays), whether it is a rim, and its proposed displacement.
        var owner = [Int32](repeating: -1, count: stars.count)
        var rim = [Bool](repeating: false, count: stars.count)
        var displacement = [SIMD3<Double>](repeating: .zero, count: stars.count)
        var deviationBefore = [Double](repeating: 0, count: stars.count)
        var tooFar = [Bool](repeating: false, count: stars.count)
        for v in 0..<stars.count {
            let corners = stars.cornerRange(v)
            guard !corners.isEmpty else { continue }
            // Up to two different labels; a third one (or a triangle without a feature) leaves the vertex still.
            var first: Int32 = -2, second: Int32 = -2, mixed = false
            for c in corners {
                let l = labels[Int(stars.corners[c]) / 3]
                let label = l >= 0 && Int(l) < featureCount ? l : -1
                if first == -2 || label == first {
                    first = label
                } else if second == -2 || label == second {
                    second = label
                } else {
                    mixed = true
                }
            }
            guard first >= 0, !mixed else { continue }
            let p = SIMD3<Double>(stars.positions[v])
            if second == -2 {
                let f = Int(first)
                guard enabled[f] else { continue }
                owner[v] = first
                if f < planeCount {
                    let plane = features.planes[f]
                    let n = simd_normalize(plane.normal.simd)
                    let distance = simd_dot(n, p) - plane.offset
                    deviationBefore[v] = distance
                    displacement[v] = -distance * n
                } else {
                    let (radial, r) = radialPart(p, features.cylinders[f - planeCount])
                    guard r > 1e-9 else { owner[v] = -1; continue }
                    deviationBefore[v] = r - radius[f]
                    displacement[v] = (radius[f] - r) / r * radial
                }
            } else {
                // Rim: a cylinder and a flat face perpendicular to its axis, nothing else.
                guard options.moveCylinderRims, second >= 0 else { continue }
                let (c, q) = Int(first) >= planeCount ? (Int(first), Int(second)) : (Int(second), Int(first))
                guard c >= planeCount, q < planeCount, enabled[c] else { continue }
                let cylinder = features.cylinders[c - planeCount]
                let n = simd_normalize(features.planes[q].normal.simd), axis = simd_normalize(cylinder.axis.simd)
                guard abs(simd_dot(n, axis)) >= cosRim else { continue }
                let (radial, r) = radialPart(p, cylinder)
                guard r > 1e-9 else { continue }
                let outward = radial / r
                // Radial, but within the face: the vertex does not leave it even if it is not perfectly perpendicular.
                var u = outward - simd_dot(outward, n) * n
                let ul = simd_length(u)
                guard ul > 1e-9 else { continue }
                u /= ul
                let along = simd_dot(u, outward)
                guard along > 0.5 else { continue }
                owner[v] = Int32(c)
                rim[v] = true
                deviationBefore[v] = r - radius[c]
                displacement[v] = (radius[c] - r) / along * u
            }
            if simd_length(displacement[v]) > limit[Int(owner[v])] {
                tooFar[v] = true
                displacement[v] = .zero
            }
        }

        // Nothing may flip a triangle: if that happens, the rims are undone first and, if that is not enough, the rest of
        // its vertices.
        var reverted = [Bool](repeating: false, count: stars.count)
        for _ in 0..<6 {
            var changed = false
            for t in stars.tris.indices where stars.usable[t] {
                let tri = stars.tris[t], x = Int(tri.x), y = Int(tri.y), z = Int(tri.z)
                guard displacement[x] != .zero || displacement[y] != .zero || displacement[z] != .zero else { continue }
                let a = SIMD3<Double>(stars.positions[x]), b = SIMD3<Double>(stars.positions[y])
                let c = SIMD3<Double>(stars.positions[z])
                let before = simd_cross(b - a, c - a)
                let lengthBefore = simd_length(before)
                guard lengthBefore > 0 else { continue }
                let a2 = a + displacement[x], b2 = b + displacement[y], c2 = c + displacement[z]
                let after = simd_cross(b2 - a2, c2 - a2)
                guard simd_dot(after, before) <= 0 || simd_length(after) < 0.05 * lengthBefore else { continue }
                let onlyRims = [x, y, z].contains { rim[$0] && displacement[$0] != .zero }
                for v in [x, y, z] where displacement[v] != .zero && (!onlyRims || rim[v]) {
                    displacement[v] = .zero
                    reverted[v] = true
                }
                changed = true
            }
            if !changed { break }
        }

        // Report per feature (each original vertex counts, as in `mesh.positions`) and final mesh.
        var multiplicity = [Int32](repeating: 0, count: stars.count)
        for w in stars.weld { multiplicity[Int(w)] += 1 }
        struct Stats {
            var candidates = 0, moved = 0, skipped = 0
            var sumDisplacement = 0.0, maxDisplacement = 0.0
            var sumRadiusBefore = 0.0, sumRadiusAfter = 0.0
            var sumSquaresBefore = 0.0, sumSquaresAfter = 0.0
        }
        var stats = [Stats](repeating: Stats(), count: featureCount)
        for v in 0..<stars.count where owner[v] >= 0 {
            let f = Int(owner[v]), m = Int(multiplicity[v]), dm = Double(m)
            let d = simd_length(displacement[v])
            stats[f].candidates += m
            if d > 0 {
                stats[f].moved += m
                stats[f].sumDisplacement += d * dm
                stats[f].maxDisplacement = max(stats[f].maxDisplacement, d)
            } else if tooFar[v] || reverted[v] {
                stats[f].skipped += m
            }
            let before = deviationBefore[v]
            stats[f].sumSquaresBefore += before * before * dm
            let p = SIMD3<Double>(stars.positions[v])
            if f >= planeCount {
                let cylinder = features.cylinders[f - planeCount]
                let rBefore = radialPart(p, cylinder).length, rAfter = radialPart(p + displacement[v], cylinder).length
                stats[f].sumRadiusBefore += rBefore * dm
                stats[f].sumRadiusAfter += rAfter * dm
                stats[f].sumSquaresAfter += pow(rAfter - radius[f], 2) * dm
            } else {
                let plane = features.planes[f]
                let after = simd_dot(simd_normalize(plane.normal.simd), p + displacement[v]) - plane.offset
                stats[f].sumSquaresAfter += after * after * dm
            }
        }
        for f in 0..<featureCount where stats[f].candidates > 0 {
            let s = stats[f], n = Double(s.candidates)
            let isPlane = f < planeCount
            report.changes.append(FeatureChange(
                id: isPlane ? features.planes[f].id : features.cylinders[f - planeCount].id,
                kind: isPlane ? "plane" : "cylinder",
                movedVertices: s.moved,
                meanDisplacement: s.moved > 0 ? s.sumDisplacement / Double(s.moved) : 0,
                maxDisplacement: s.maxDisplacement,
                radiusBefore: isPlane ? nil : s.sumRadiusBefore / n,
                radiusAfter: isPlane ? nil : s.sumRadiusAfter / n,
                skippedVertices: s.skipped,
                rmsBefore: (s.sumSquaresBefore / n).squareRoot(),
                rmsAfter: (s.sumSquaresAfter / n).squareRoot(),
                targetRadius: isPlane ? nil : radius[f],
                displacementLimit: limit[f],
                note: notes[f]))
            report.movedVertices += s.moved
            report.skippedVertices += s.skipped
            report.maxDisplacement = max(report.maxDisplacement, s.maxDisplacement)
        }
        for v in 0..<stars.count where reverted[v] && owner[v] >= 0 { report.revertedVertices += Int(multiplicity[v]) }
        if report.revertedVertices > 0 {
            report.notes.append("\(report.revertedVertices) vertices did not move because they flipped some triangle.")
        }

        var out = mesh.positions
        for v in mesh.positions.indices {
            let d = displacement[Int(stars.weld[v])]
            if d != .zero { out[v] = SIMD3<Float>(SIMD3<Double>(mesh.positions[v]) + d) }
        }
        return (TriangleMesh(positions: out, indices: mesh.indices), report)
    }

    /// Component of `p` perpendicular to the cylinder axis (from the axis) and its length.
    @inline(__always)
    static func radialPart(_ p: SIMD3<Double>, _ cylinder: MeshFeatures.Cylinder) -> (vector: SIMD3<Double>, length: Double) {
        let axis = simd_normalize(cylinder.axis.simd)
        let v = p - cylinder.center.simd
        let radial = v - simd_dot(v, axis) * axis
        return (radial, simd_length(radial))
    }
}
