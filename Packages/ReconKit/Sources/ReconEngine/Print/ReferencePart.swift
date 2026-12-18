import Foundation
import simd
import ScanCore

/// Pieza de referencia de scanIT: se imprime, se escanea y la app compara sus medidas con el diseño. Es la misma escuadra
/// de las escenas sintéticas (placa 70 × 45 × 12 mm, agujero pasante Ø10 y resalte Ø16 × 14), así que un escaneo real se
/// puede poner al lado de la validación con verdad de terreno. Sirve sin calibre: la referencia es el diseño.
public enum ReferencePart {
    public static let design = SyntheticBracket()

    /// Malla del diseño en mm, Z arriba, centrada en XY y apoyada en z = 0 (la que se imprime).
    public static func mesh() -> TriangleMesh {
        let scene = design.surface(bottomY: 0).closedMesh // metros, Y arriba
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
                                        header: "scanIT pieza de referencia 70x45x12 agujero 10 resalte 16x14 mm")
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
        /// Se encontraron el agujero o el resalte: el escaneo parece la pieza de referencia.
        public var recognized: Bool
        public var measures: [Measure]
        public var notes: [String]
        public var checkedAt: Date

        /// Error medio absoluto de las cotas medidas (mm).
        public var meanAbsoluteError: Double? {
            let d = measures.compactMap(\.deviation)
            return d.isEmpty ? nil : d.map(abs).reduce(0, +) / Double(d.count)
        }
    }

    /// Mide la pieza escaneada (mm, Z arriba, apoyada) con los rasgos detectados: caras planas y cilindros.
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

        // Largo y ancho: caras laterales opuestas de la placa (verticales, por debajo del resalte).
        let walls = features.planes.filter { abs($0.normal.z) < 0.1 && $0.centroid.z < k.plateThickness }
        var pairs: [(distance: Double, normal: SIMD3<Double>, area: Double)] = []
        for (i, a) in walls.enumerated() {
            for b in walls[(i + 1)...] where simd_dot(a.normal.simd, b.normal.simd) < -0.98 {
                if let d = FeatureExtractor.distance(between: a, and: b) { pairs.append((d, a.normal.simd, a.area + b.area)) }
            }
        }
        // El largo va en la dirección agujero → resalte (si se ven); si no, el par más separado.
        var lengthAxis: SIMD3<Double>?
        if let hole, let boss {
            let v = boss.center.simd - hole.center.simd
            lengthAxis = simd_normalize(SIMD3(v.x, v.y, 0))
        }
        let byLength = pairs.filter { p in lengthAxis.map { abs(simd_dot(p.normal, $0)) > 0.9 } ?? near(p.distance, k.plateLength) }
        let byWidth = pairs.filter { p in lengthAxis.map { abs(simd_dot(p.normal, $0)) < 0.3 } ?? near(p.distance, k.plateWidth) }
        add("Largo de la placa", k.plateLength, byLength.filter { near($0.distance, k.plateLength) }.max { $0.area < $1.area }?.distance)
        add("Ancho de la placa", k.plateWidth, byWidth.filter { near($0.distance, k.plateWidth) }.max { $0.area < $1.area }?.distance)
        add("Grosor de la placa", k.plateThickness, plateTop.flatMap { t in bottom.flatMap { FeatureExtractor.distance(between: t, and: $0) } })
        add("Alto total", k.totalHeight, bossTop.flatMap { t in bottom.flatMap { FeatureExtractor.distance(between: t, and: $0) } })
        add("Ø agujero", k.holeDiameter, hole?.diameter,
            hole.map { $0.length < k.plateThickness * 0.7 ? String(format: "visto en %.1f de %.0f mm de fondo", $0.length, k.plateThickness) : nil } ?? nil)
        add("Ø resalte", k.bossDiameter, boss?.diameter)
        if let hole, let boss {
            let d = simd_distance(SIMD2(hole.center.x, hole.center.y), SIMD2(boss.center.x, boss.center.y))
            add("Entre ejes", k.plateLength - k.holeOffset - k.bossOffset, d)
        } else {
            add("Entre ejes", k.plateLength - k.holeOffset - k.bossOffset, nil)
        }

        let recognized = hole != nil || boss != nil
        if !recognized {
            notes.append("No se encuentran el agujero Ø10 ni el resalte Ø16: ¿es la pieza de referencia? Revisa también que esté aislada y a escala.")
        }
        if let hole, hole.length < k.plateThickness * 0.7 {
            notes.append("RealityKit cierra el fondo del agujero (desde arriba no se ve): para verlo entero, haz también la pasada con la pieza volteada.")
        }
        if let top = plateTop {
            notes.append(String(format: "Planitud de la cara de arriba: %.2f mm RMS.", top.flatnessRMS))
        }
        notes.append("Incluye el error de tu impresora (≈ 0,1–0,2 mm; los agujeros suelen salir algo más pequeños que en el diseño).")
        return Report(recognized: recognized, measures: measures, notes: notes, checkedAt: Date())
    }

    public static func url(for folder: SessionFolder) -> URL { folder.exportsDirectory.appending(path: "reference_check.json") }

    /// Compara la pieza tal como se exporta (la del STL) y lo guarda en `exports/reference_check.json`.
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
