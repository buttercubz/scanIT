import Foundation
import ScanCore
import simd

/// Un momento de la pieza: el escaneo, un borrador del modelo exacto o un cambio de los que se imprimen.
public struct EvolutionStep: Codable, Sendable, Equatable, Identifiable {
    /// "E0" (el escaneo), "E3" (un cambio) o "D5" (un borrador).
    public var id: String
    public var date: Date
    public var title: String
    public var author: String?
    public var tool: String
    /// Error típico frente al contorno de la pieza en las fotos (mm).
    public var photoError: Double?
    public var sizeMillimeters: [Double]?

    public var isDraft: Bool { id.hasPrefix("D") }

    public init(id: String, date: Date, title: String, author: String?, tool: String, photoError: Double? = nil, sizeMillimeters: [Double]? = nil) {
        (self.id, self.date, self.title, self.author, self.tool, self.photoError, self.sizeMillimeters) = (id, date, title, author, tool, photoError, sizeMillimeters)
    }
}

/// Cómo ha ido cambiando la pieza: cada cambio (`AssistantEditLog`) y también cada borrador por el que pasó el modelo exacto. Sin
/// los borradores, una pieza rehecha en veinte pasos salía en la línea de tiempo como uno solo.
///
/// La forma de cada momento está en `exports/ai_history/`; los borradores, además, en `drafts.json`.
public enum Evolution {
    public static func draftsURL(_ folder: SessionFolder) -> URL { ExactModel.directory(folder, .history).appending(path: "drafts.json") }
    /// Borradores que se conservan (1–3 MB cada uno).
    static let keptDrafts = 40

    public static func drafts(_ folder: SessionFolder) -> [EvolutionStep] {
        guard let data = try? Data(contentsOf: draftsURL(folder)) else { return [] }
        return (try? ScanJSON.decoder().decode([EvolutionStep].self, from: data)) ?? []
    }

    /// Guarda el borrador tal como está ahora como un paso más.
    static func keepDraft(_ folder: SessionFolder, title: String, tool: String, author: String, scanError: Double? = nil) {
        guard var exact = ExactModel.load(folder, id: ExactModel.draftID), let mesh = exact.mesh(folder) else { return }
        AssistantEditLog.keepBefore(folder) // de dónde se partía
        var all = drafts(folder)
        exact.scanError = scanError
        exact.id = "D\((all.compactMap { Int($0.id.dropFirst()) }.max() ?? 0) + 1)"
        let size = mesh.bounds.max - mesh.bounds.min
        guard (try? exact.save(folder, mesh: mesh, in: .history)) != nil else { return }
        all.append(EvolutionStep(id: exact.id, date: Date(), title: title, author: author, tool: tool, photoError: exact.medianError,
                                 sizeMillimeters: [size.x, size.y, size.z].map(Double.init)))
        for old in all.dropLast(keptDrafts) { ExactModel.remove(folder, id: old.id, in: .history) }
        try? ScanJSON.encoder().encode(Array(all.suffix(keptDrafts))).write(to: draftsURL(folder), options: .atomic)
    }

    public static func hasShape(_ folder: SessionFolder, _ id: String) -> Bool {
        FileManager.default.fileExists(atPath: ExactModel.meshURL(folder, id, .history).path)
    }

    /// Los momentos que se pueden ver, del más antiguo al más nuevo. Lo que se deshizo no cuenta: no llevó a la pieza de ahora.
    public static func steps(_ folder: SessionFolder, edits: [AssistantEdit]) -> [EvolutionStep] {
        var out: [EvolutionStep] = []
        if hasShape(folder, "E0") {
            let first = edits.first
            out.append(EvolutionStep(id: "E0", date: .distantPast, title: "Escaneo original", author: nil, tool: "scan", photoError: scanError(folder),
                                     sizeMillimeters: first?.before?.sizeMillimeters))
        }
        let changes = edits.filter { !$0.undone && hasShape(folder, $0.id) }.map {
            EvolutionStep(id: $0.id, date: $0.date, title: $0.title, author: $0.author, tool: $0.tool, photoError: $0.photoError, sizeMillimeters: $0.after?.sizeMillimeters)
        }
        out += (changes + drafts(folder).filter { hasShape(folder, $0.id) }).sorted { $0.date < $1.date }
        return out
    }

    /// Error típico de la malla escaneada, si ya se midió.
    static func scanError(_ folder: SessionFolder) -> Double? {
        drafts(folder).last.flatMap { ExactModel.load(folder, id: $0.id, in: .history)?.scanError }
    }

    // MARK: - Qué cambió

    /// Cómo se reparte el cambio entre dos momentos, por triángulo.
    public struct Difference: Sendable {
        /// La pieza en el segundo momento, en el sistema del modelo.
        public var mesh: TriangleMesh
        /// Cuánto queda cada triángulo hacia fuera (+, añadido) o hacia dentro (−, quitado) respecto al primero, en mm.
        public var distances: [Float]
        /// Parte de la superficie que se movió más de 0,15 mm, y el mayor cambio.
        public var changedFraction: Double
        public var largest: Double
    }

    public static func difference(_ folder: SessionFolder, from: String, to: String) -> Difference? {
        guard let frame = try? PrintPart.load(folder: folder).frame,
              let a = try? ExactModel.load(folder, id: from, in: .history)?.placed(folder, in: frame, from: .history),
              let b = try? ExactModel.load(folder, id: to, in: .history)?.placed(folder, in: frame, from: .history) else { return nil }
        var d = difference(from: a, to: b)
        d.mesh.positions = d.mesh.positions.map { SIMD3<Float>(frame.inverse(SIMD3<Double>($0))) }
        return d
    }

    static func difference(from a: TriangleMesh, to b: TriangleMesh, step: Double = 1.5, reach: Double = 12) -> Difference {
        let mesh = b.subdivided(longestEdge: step), count = mesh.triangleCount
        let positions = a.positions.map { SIMD3<Double>($0) }, grid = ClosestPointGrid(positions: positions, indices: a.indices)
        let out = UnsafeMutableBufferPointer<Float>.allocate(capacity: count)
        out.initialize(repeating: 0)
        defer { out.deallocate() }
        nonisolated(unsafe) let distances = out
        let chunk = 512
        DispatchQueue.concurrentPerform(iterations: (count + chunk - 1) / chunk) { c in
            for t in (c * chunk)..<min(count, (c + 1) * chunk) {
                let (p, q, r) = mesh.triangle(t), m = SIMD3<Double>(p + q + r) / 3
                // Más lejos que esto no estaba ahí: es una parte nueva.
                guard let hit = grid.closest(to: m, maxDistance: reach) else { distances[t] = Float(reach); continue }
                let i = 3 * hit.triangle, x = positions[Int(a.indices[i])], y = positions[Int(a.indices[i + 1])], z = positions[Int(a.indices[i + 2])]
                distances[t] = Float(simd_dot(m - hit.point, simd_cross(y - x, z - x)) < 0 ? -hit.distance : hit.distance)
            }
        }
        var area = 0.0, changed = 0.0, largest = 0.0
        for t in 0..<count {
            let (p, q, r) = mesh.triangle(t), s = Double(simd_length(simd_cross(q - p, r - p))) / 2, d = Double(abs(out[t]))
            area += s
            if d > 0.15 { changed += s }
            largest = max(largest, d)
        }
        return Difference(mesh: mesh.sharingVertices(), distances: Array(out), changedFraction: area > 0 ? changed / area : 0, largest: largest)
    }
}

extension TriangleMesh {
    /// Los mismos triángulos, en el mismo orden, con los vértices iguales una sola vez (para suavizar las curvas al dibujarla).
    func sharingVertices() -> TriangleMesh {
        var ids: [SIMD3<Float>: UInt32] = [:], out = TriangleMesh(positions: [], indices: [])
        ids.reserveCapacity(positions.count / 4)
        out.indices.reserveCapacity(indices.count)
        for i in indices {
            let p = positions[Int(i)]
            if let id = ids[p] { out.indices.append(id); continue }
            let id = UInt32(out.positions.count)
            ids[p] = id
            out.positions.append(p)
            out.indices.append(id)
        }
        return out
    }

    /// La misma superficie con triángulos de lado `longestEdge` como mucho, sin compartir vértices (para pintarla por zonas).
    func subdivided(longestEdge step: Double) -> TriangleMesh {
        var points: [SIMD3<Float>] = []
        points.reserveCapacity(indices.count * 2)
        let limit = Float(step)
        func split(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>, _ depth: Int) {
            let ab = simd_distance(a, b), bc = simd_distance(b, c), ca = simd_distance(c, a), longest = max(ab, bc, ca)
            if longest <= limit || depth == 0 { points.append(a); points.append(b); points.append(c); return }
            if ab == longest { let m = (a + b) / 2; split(a, m, c, depth - 1); split(m, b, c, depth - 1) }
            else if bc == longest { let m = (b + c) / 2; split(b, m, a, depth - 1); split(m, c, a, depth - 1) }
            else { let m = (c + a) / 2; split(c, m, b, depth - 1); split(m, a, b, depth - 1) }
        }
        for t in 0..<triangleCount { let (a, b, c) = triangle(t); split(a, b, c, 24) }
        return TriangleMesh(positions: points, indices: Array(0..<UInt32(points.count)))
    }
}
