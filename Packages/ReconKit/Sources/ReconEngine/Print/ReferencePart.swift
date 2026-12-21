import Foundation
import simd
import ScanCore

/// scanIT reference part: it is printed, scanned, and the app compares its measurements with the design. It is the same
/// bracket as in the synthetic scenes (70 × 45 × 12 mm plate, Ø10 through hole and Ø16 × 14 boss), so a real scan can be
/// put side by side with the ground-truth validation. Works without calipers: the reference is the design.
public enum ReferencePart {
    public static let design = SyntheticBracket()

    /// Design mesh in mm, Z up, centered in XY and resting on z = 0 (the one that is printed).
    public static func mesh() -> TriangleMesh {
        let scene = design.surface(bottomY: 0).closedMesh // meters, Y up
        var mesh = scene
        mesh.positions = scene.positions.map { SIMD3($0.x * 1000, -$0.z * 1000, $0.y * 1000) }
        let b = mesh.bounds
        let shift = SIMD3((b.min.x + b.max.x) / 2, (b.min.y + b.max.y) / 2, b.min.z)
        mesh.positions = mesh.positions.map { $0 - shift }
        return mesh
    }

    @discardableResult
    public static func writeSTL(to url: URL) throws -> STLWriter.Summary {
        let options = STLWriter.Options(scale: 1, convertYUpToZUp: false, placeOnBed: false,
                                        header: "scanIT reference part 70x45x12 hole 10 boss 16x14 mm")
        return try STLWriter.writeBinary(mesh: mesh(), to: url, options: options)
    }

    public struct Measure: Codable, Sendable, Equatable, Identifiable {
        public var id: String { name }
        public var name: String
        public var nominal: Double
        public var measured: Double?
        public var note: String?
        public var deviation: Double? { measured.map { $0 - nominal } }
    }

    public struct Report: Codable, Sendable, Equatable {
        /// The hole or the boss was found: the scan looks like the reference part.
        public var recognized: Bool
        public var measures: [Measure]
        public var notes: [String]
        public var checkedAt: Date

        /// Mean absolute error of the measured dimensions (mm).
        public var meanAbsoluteError: Double? {
            let d = measures.compactMap(\.deviation)
            return d.isEmpty ? nil : d.map(abs).reduce(0, +) / Double(d.count)
        }
    }

    /// Measures the scanned part (mm, Z up, resting) with the detected features: flat faces and cylinders.
    public static func compare(mesh: TriangleMesh) -> Report {
        let k = design
        let features = FeatureExtractor.extract(mesh)
        func near(_ d: Double, _ target: Double) -> Bool { abs(d - target) < 3 }
        let hole = features.cylinders.filter { $0.isHole && near($0.diameter, k.holeDiameter) }.max { $0.area < $1.area }
        let boss = features.cylinders.filter { !$0.isHole && near($0.diameter, k.bossDiameter) }.max { $0.area < $1.area }
        var measures: [Measure] = []
        var notes: [String] = []
        func add(_ name: String, _ nominal: Double, _ measured: Double?, _ note: String? = nil) {
            measures.append(Measure(name: name, nominal: nominal, measured: measured, note: note))
        }

        let horizontal = features.planes.filter { abs($0.normal.z) > 0.95 }
        let bottom = horizontal.filter { $0.normal.z < 0 }.max { $0.area < $1.area }
        let plateTop = horizontal.filter { $0.normal.z > 0 && near($0.centroid.z - (bottom?.centroid.z ?? 0), k.plateThickness) }
            .max { $0.area < $1.area }
        let bossTop = horizontal.filter { $0.normal.z > 0 && near($0.centroid.z - (bottom?.centroid.z ?? 0), k.totalHeight) }
            .max { $0.area < $1.area }

        // Length and width: opposite side faces of the plate (vertical, below the boss).
        let walls = features.planes.filter { abs($0.normal.z) < 0.1 && $0.centroid.z < k.plateThickness }
        var pairs: [(distance: Double, normal: SIMD3<Double>, area: Double)] = []
        for (i, a) in walls.enumerated() {
            for b in walls[(i + 1)...] where simd_dot(a.normal.simd, b.normal.simd) < -0.98 {
                if let d = FeatureExtractor.distance(between: a, and: b) { pairs.append((d, a.normal.simd, a.area + b.area)) }
            }
        }
        // The length goes in the hole → boss direction (if they are visible); otherwise, the pair farthest apart.
        var lengthAxis: SIMD3<Double>?
        if let hole, let boss {
            let v = boss.center.simd - hole.center.simd
            lengthAxis = simd_normalize(SIMD3(v.x, v.y, 0))
        }
        let byLength = pairs.filter { p in lengthAxis.map { abs(simd_dot(p.normal, $0)) > 0.9 } ?? near(p.distance, k.plateLength) }
        let byWidth = pairs.filter { p in lengthAxis.map { abs(simd_dot(p.normal, $0)) < 0.3 } ?? near(p.distance, k.plateWidth) }
        add("Plate length", k.plateLength, byLength.filter { near($0.distance, k.plateLength) }.max { $0.area < $1.area }?.distance)
        add("Plate width", k.plateWidth, byWidth.filter { near($0.distance, k.plateWidth) }.max { $0.area < $1.area }?.distance)
        add("Plate thickness", k.plateThickness, plateTop.flatMap { t in bottom.flatMap { FeatureExtractor.distance(between: t, and: $0) } })
        add("Total height", k.totalHeight, bossTop.flatMap { t in bottom.flatMap { FeatureExtractor.distance(between: t, and: $0) } })
        add("Ø hole", k.holeDiameter, hole?.diameter,
            hole.map { $0.length < k.plateThickness * 0.7 ? String(format: "seen %.1f of %.0f mm deep", $0.length, k.plateThickness) : nil } ?? nil)
        add("Ø boss", k.bossDiameter, boss?.diameter)
        if let hole, let boss {
            let d = simd_distance(SIMD2(hole.center.x, hole.center.y), SIMD2(boss.center.x, boss.center.y))
            add("Center distance", k.plateLength - k.holeOffset - k.bossOffset, d)
        } else {
            add("Center distance", k.plateLength - k.holeOffset - k.bossOffset, nil)
        }

        let recognized = hole != nil || boss != nil
        if !recognized {
            notes.append("Neither the Ø10 hole nor the Ø16 boss can be found: is it the reference part? Also check that it is isolated and to scale.")
        }
        if let hole, hole.length < k.plateThickness * 0.7 {
            notes.append("RealityKit closes the bottom of the hole (it is not visible from above): to see it whole, also do the pass with the part flipped.")
        }
        if let top = plateTop {
            notes.append(String(format: "Flatness of the top face: %.2f mm RMS.", top.flatnessRMS))
        }
        notes.append("Includes your printer's error (≈ 0.1–0.2 mm; holes usually come out somewhat smaller than in the design).")
        return Report(recognized: recognized, measures: measures, notes: notes, checkedAt: Date())
    }

    public static func url(for folder: SessionFolder) -> URL { folder.exportsDirectory.appending(path: "reference_check.json") }

    /// Compares the part as exported (the STL one) and saves it in `exports/reference_check.json`.
    @discardableResult
    public static func compare(folder: SessionFolder) throws -> Report {
        let part = try PrintPart.prepare(folder: folder).part
        let report = compare(mesh: part.mesh)
        try? ScanJSON.encoder().encode(report).write(to: url(for: folder), options: .atomic)
        return report
    }

    public static func load(_ folder: SessionFolder) -> Report? {
        guard let data = try? Data(contentsOf: url(for: folder)) else { return nil }
        return try? ScanJSON.decoder().decode(Report.self, from: data)
    }
}
