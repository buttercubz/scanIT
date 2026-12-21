import Foundation
import simd
import ScanCore
import ReconEngine

/// Validation with synthetic scenes: signed distance from the reconstructed surface to the truth, in the sheet frame (mm).
/// The whole real path: RealityKit poses and mesh, scale and orientation from the markers.
enum TruthComparison {
    struct Region {
        var name: String
        var values: [(h: Double, w: Double)] = []
    }

    struct Report {
        var text: String
        var median: Double
    }

    /// Synthetic scene (meters, Y up, sheet at y = −0.2 mm) → sheet frame (mm, z out of the paper).
    static func sceneToSheet(_ p: SIMD3<Float>) -> SIMD3<Float> { SIMD3(p.x * 1000, -p.z * 1000, p.y * 1000 + 0.2) }

    static func compare(raw: TriangleMesh, estimate: MarkerScaleEstimate, truth: TriangleMesh, maxDistance: Float = 5) -> Report {
        let k = 1000 * estimate.factor
        let rotation = estimate.rotation
        let t = SIMD3(estimate.sheetTranslationMillimeters[0], estimate.sheetTranslationMillimeters[1], estimate.sheetTranslationMillimeters[2])
        func toSheet(_ p: SIMD3<Float>) -> SIMD3<Float> { SIMD3<Float>(rotation.act(k * SIMD3<Double>(p)) + t) }

        var truthMM = truth
        truthMM.positions = truth.positions.map(sceneToSheet)
        let rayMesh = RayMesh(mesh: truthMM)
        let tb = truthMM.bounds
        // Truth normals pointing outward (positive signed volume).
        var volume = 0.0
        for i in 0..<truthMM.triangleCount {
            let (a, b, c) = truthMM.triangle(i)
            volume += Double(simd_dot(a, simd_cross(b, c))) / 6
        }
        let outward: Float = volume >= 0 ? 1 : -1

        var everything = Region(name: "all"), top = Region(name: "top"), side = Region(name: "sides"), bottom = Region(name: "bottom")
        var samples: [(d: Double, n: SIMD3<Double>, w: Double)] = []
        var misses = 0, tested = 0
        for i in 0..<raw.triangleCount {
            let (a0, b0, c0) = raw.triangle(i)
            let a = toSheet(a0), b = toSheet(b0), c = toSheet(c0)
            let centroid = (a + b + c) / 3
            // Only the part (not the sheet) and close to the truth.
            guard centroid.z > 1.5, all(centroid .> tb.min - 3), all(centroid .< tb.max + 3) else { continue }
            let cross = simd_cross(b - a, c - a)
            let len = simd_length(cross)
            guard len > 0 else { continue }
            let n = cross / len
            tested += 1
            let hits = [rayMesh.intersect(origin: centroid, direction: n, maxDistance: maxDistance),
                        rayMesh.intersect(origin: centroid, direction: -n, maxDistance: maxDistance)].compactMap { $0 }
            guard let hit = hits.min(by: { $0.distance < $1.distance }) else { misses += 1; continue }
            let (ta, tb2, tc) = truthMM.triangle(hit.triangle)
            let tn = simd_normalize(simd_cross(tb2 - ta, tc - ta)) * outward
            let signed = Double(simd_dot(centroid - hit.point, tn))
            let w = Double(len) / 2
            everything.values.append((signed, w))
            samples.append((signed, SIMD3<Double>(tn), w))
            if tn.z > 0.5 { top.values.append((signed, w)) } else if tn.z < -0.5 { bottom.values.append((signed, w)) } else { side.values.append((signed, w)) }
        }
        func stats(_ r: Region) -> String {
            guard !r.values.isEmpty else { return "\(r.name): no data" }
            let area = r.values.reduce(0) { $0 + $1.w }
            let sorted = r.values.sorted { $0.h < $1.h }
            func q(_ f: Double) -> Double {
                var acc = 0.0
                for v in sorted { acc += v.w; if acc >= f * area { return v.h } }
                return sorted.last!.h
            }
            let mean = r.values.reduce(0) { $0 + $1.h * $1.w } / area
            return String(format: "%@: median %+.3f mm · mean %+.3f · P10 %+.3f · P90 %+.3f · %.0f cm²",
                          r.name, q(0.5), mean, q(0.1), q(0.9), area / 100)
        }
        let median = SurfaceBias.weightedMedian(everything.values)
        // Shape and measurements without the position: the best translation is removed (least squares along the normals). A
        // translation changes no dimension; a uniform swelling cannot be absorbed by it.
        var a = simd_double3x3(0), rhs = SIMD3<Double>.zero
        for s in samples where abs(s.d) < 3 {
            a += s.w * simd_double3x3(columns: (s.n * s.n.x, s.n * s.n.y, s.n * s.n.z))
            rhs += s.w * s.d * s.n
        }
        let shift = abs(a.determinant) > 1e-9 ? a.inverse * rhs : .zero
        var aTop = Region(name: "top"), aSide = Region(name: "sides"), aBottom = Region(name: "bottom"), aAll = Region(name: "all")
        for s in samples {
            let d = s.d - simd_dot(s.n, shift)
            aAll.values.append((d, s.w))
            if s.n.z > 0.5 { aTop.values.append((d, s.w)) } else if s.n.z < -0.5 { aBottom.values.append((d, s.w)) } else { aSide.values.append((d, s.w)) }
        }
        let lines = ["Reconstructed surface − truth (positive = swollen), sheet frame:",
                     stats(everything), stats(top), stats(side), stats(bottom),
                     String(format: "Without the position (translation %+.2f, %+.2f, %+.2f mm): what affects the dimensions", shift.x, shift.y, shift.z),
                     stats(aAll), stats(aTop), stats(aSide), stats(aBottom),
                     "Part triangles: \(tested), with no truth within < \(Int(maxDistance)) mm: \(misses)"]
        return Report(text: lines.joined(separator: "\n"), median: median)
    }

    /// Bracket dimensions in the STL: plate (part box without the boss), hole and boss (detected cylinders).
    static func bracketDimensions(folder: SessionFolder, truth: Synth.BracketTruth) -> String {
        guard let part = try? PrintPart.load(folder: folder) else { return "Dimensions: the part could not be loaded." }
        let mesh = MeshRepair.repair(part.mesh).mesh
        let features = FeatureExtractor.extract(mesh)
        let b = mesh.bounds
        var lines = ["Dimensions in the STL (measured − nominal):"]
        func line(_ name: String, _ measured: Double?, _ nominal: Double) {
            guard let measured else { lines.append("  \(name): not detected (nominal \(nominal) mm)"); return }
            lines.append(String(format: "  %@: %.2f mm (nominal %.2f, %+.2f)", name, measured, nominal, measured - nominal))
        }
        let size = b.max - b.min
        let sorted = [Double(size.x), Double(size.y)].sorted(by: >)
        line("Plate length", sorted[0], truth.plateSizeMillimeters[0])
        line("Plate width", sorted[1], truth.plateSizeMillimeters[1])
        line("Total height (plate + boss)", Double(size.z), truth.plateSizeMillimeters[2] + truth.bossHeightMillimeters)
        let hole = features.cylinders.filter { $0.isHole && abs($0.diameter - truth.holeDiameterMillimeters) < 3 }.max { $0.area < $1.area }
        let boss = features.cylinders.filter { !$0.isHole && abs($0.diameter - truth.bossDiameterMillimeters) < 3 }.max { $0.area < $1.area }
        line("Hole Ø", hole?.diameter, truth.holeDiameterMillimeters)
        line("Boss Ø", boss?.diameter, truth.bossDiameterMillimeters)
        if let hole, let boss {
            let d = simd_distance(SIMD2(hole.center.x, hole.center.y), SIMD2(boss.center.x, boss.center.y))
            line("Center distance", d, truth.holeToBossAxisDistanceMillimeters)
        }
        // Plate thickness: between the two largest horizontal flat faces.
        let horizontal = features.planes.filter { abs($0.normal.z) > 0.95 }.sorted { $0.area > $1.area }
        if let top = horizontal.first(where: { $0.normal.z > 0 && $0.centroid.z < Double(b.min.z) + 20 }),
           let bottom = horizontal.first(where: { $0.normal.z < 0 }) {
            line("Plate thickness", FeatureExtractor.distance(between: top, and: bottom), truth.plateSizeMillimeters[2])
        }
        lines.append("Detected cylinders: " + features.cylinders.map { String(format: "%@ Ø%.2f%@", $0.id, $0.diameter, $0.isHole ? " (hole)" : "") }.joined(separator: ", "))
        return lines.joined(separator: "\n")
    }
}
