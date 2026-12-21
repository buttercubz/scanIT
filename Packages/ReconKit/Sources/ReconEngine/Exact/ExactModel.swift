import Foundation
import ScanCore
import simd

/// Una versión exacta de la pieza hecha para imprimir en lugar de la malla escaneada: un modelo de formas ajustado a las
/// fotos o una malla hecha fuera (OpenSCAD, Blender, Fusion…). Vive en `exports/exact/`, aparte de la reconstrucción: se
/// activa con `PrintPrep.exactModel` y se quita igual. Sigue en su sitio aunque se vuelva a procesar o cambie la escala.
public struct ExactModel: Codable, Sendable, Equatable {
    public static let draftID = "borrador"

    public var id: String
    public var date: Date
    /// `nil` si es una malla hecha fuera.
    public var model: ShapeModel?
    /// Archivo del que salió la malla importada.
    public var importedFrom: String?
    /// Sistema en el que está escrita: mm = R·(p_modelo · scale) + t.
    public var rotation: [Double]
    public var scale: Double
    public var translation: [Double]
    /// Centro de cada cámara en la reconstrucción con la que se hizo: si se vuelve a procesar, con ellos se encuentra su
    /// sitio en la nueva.
    public var anchors: [Int: [Double]]
    /// Incertidumbre de cada medida ajustada (mm o grados).
    public var sigmas: [String: Double]
    /// Error típico entre la pieza y su contorno en las fotos (mm), y el de la malla escaneada para comparar.
    public var medianError: Double?
    public var scanError: Double?
    public var fittedAt: Date?

    /// Dónde se guarda: las versiones de la pieza, o cómo quedó tras cada cambio (línea de tiempo).
    public enum Shelf: String, Sendable { case exact, history = "ai_history" }

    public static func directory(_ folder: SessionFolder, _ shelf: Shelf = .exact) -> URL {
        folder.exportsDirectory.appending(path: shelf.rawValue, directoryHint: .isDirectory)
    }
    public static func url(_ folder: SessionFolder, _ id: String, _ shelf: Shelf = .exact) -> URL { directory(folder, shelf).appending(path: "\(id).json") }
    static func meshURL(_ folder: SessionFolder, _ id: String, _ shelf: Shelf = .exact) -> URL { directory(folder, shelf).appending(path: "\(id).mesh") }

    static func remove(_ folder: SessionFolder, id: String, in shelf: Shelf) {
        for u in [url(folder, id, shelf), meshURL(folder, id, shelf)] { try? FileManager.default.removeItem(at: u) }
    }

    public static func load(_ folder: SessionFolder, id: String, in shelf: Shelf = .exact) -> ExactModel? {
        guard !id.contains("/"), let data = try? Data(contentsOf: url(folder, id, shelf)) else { return nil }
        return try? ScanJSON.decoder().decode(ExactModel.self, from: data)
    }

    /// Versiones guardadas, de la más antigua a la más nueva (sin el borrador).
    public static func versions(_ folder: SessionFolder) -> [ExactModel] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory(folder), includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" && $0.deletingPathExtension().lastPathComponent != draftID }
            .compactMap { load(folder, id: $0.deletingPathExtension().lastPathComponent) }.sorted { $0.date < $1.date }
    }

    static func nextID(_ folder: SessionFolder) -> String {
        "M\((versions(folder).compactMap { Int($0.id.dropFirst()) }.max() ?? 0) + 1)"
    }

    /// Guarda la definición y su malla (mm, en su propio sistema).
    public func save(_ folder: SessionFolder, mesh: TriangleMesh, in shelf: Shelf = .exact) throws {
        try FileManager.default.createDirectory(at: Self.directory(folder, shelf), withIntermediateDirectories: true)
        // Primero la malla: quien vea la definición nueva ya la encuentra.
        try Self.write(mesh, to: Self.meshURL(folder, id, shelf))
        try ScanJSON.encoder().encode(self).write(to: Self.url(folder, id, shelf), options: .atomic)
    }

    // MARK: - Malla

    static func write(_ mesh: TriangleMesh, to url: URL) throws {
        var data = Data("SXM1".utf8)
        withUnsafeBytes(of: UInt32(mesh.positions.count)) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(mesh.indices.count)) { data.append(contentsOf: $0) }
        let flat = mesh.positions.flatMap { [$0.x, $0.y, $0.z] }
        flat.withUnsafeBytes { data.append(contentsOf: $0) }
        mesh.indices.withUnsafeBytes { data.append(contentsOf: $0) }
        try data.write(to: url, options: .atomic)
    }

    static func read(_ url: URL) -> TriangleMesh? {
        guard let data = try? Data(contentsOf: url), data.count >= 12, data.prefix(4) == Data("SXM1".utf8) else { return nil }
        return data.withUnsafeBytes { raw -> TriangleMesh? in
            let nv = Int(raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self)), ni = Int(raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self))
            guard data.count == 12 + nv * 12 + ni * 4 else { return nil }
            let mesh = TriangleMesh(positions: (0..<nv).map { i in
                SIMD3(raw.loadUnaligned(fromByteOffset: 12 + i * 12, as: Float.self), raw.loadUnaligned(fromByteOffset: 16 + i * 12, as: Float.self),
                      raw.loadUnaligned(fromByteOffset: 20 + i * 12, as: Float.self))
            }, indices: (0..<ni).map { raw.loadUnaligned(fromByteOffset: 12 + nv * 12 + $0 * 4, as: UInt32.self) })
            return (try? mesh.validate()) == nil ? nil : mesh
        }
    }

    nonisolated(unsafe) private static var cache: [String: TriangleMesh] = [:]
    private static let lock = NSLock()

    /// La malla en su propio sistema (mm).
    public func mesh(_ folder: SessionFolder, in shelf: Shelf = .exact) -> TriangleMesh? {
        let url = Self.meshURL(folder, id, shelf)
        let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate?.timeIntervalSince1970 ?? 0
        let key = "\(url.path)|\(date)"
        if let hit = Self.lock.withLock({ Self.cache[key] }) { return hit }
        guard let mesh = Self.read(url) else { return nil }
        Self.lock.withLock {
            if Self.cache.count > 6 { Self.cache.removeAll() }
            Self.cache[key] = mesh
        }
        return mesh
    }

    // MARK: - Dónde está

    /// Sistema en el que está escrita, como `PartFrame`.
    public func frame(like other: PartFrame) -> PartFrame {
        var f = other
        f.rotation = simd_quatd(ix: rotation[0], iy: rotation[1], iz: rotation[2], r: rotation[3])
        f.scale = scale
        f.translation = SIMD3(translation[0], translation[1], translation[2])
        return f
    }

    static func numbers(_ f: PartFrame) -> (rotation: [Double], translation: [Double]) {
        ([f.rotation.imag.x, f.rotation.imag.y, f.rotation.imag.z, f.rotation.real], [f.translation.x, f.translation.y, f.translation.z])
    }

    /// De una reconstrucción a otra: la semejanza que lleva los centros de las cámaras de entonces a los de ahora.
    /// `nil` si son las mismas; error si no hay bastantes fotos en común.
    func rebase(_ poses: PoseFile) throws -> (scale: Double, rotation: simd_quatd, translation: SIMD3<Double>)? {
        let now = Dictionary(poses.entries.map { ($0.id, SIMD3<Double>($0.pose.translation)) }, uniquingKeysWith: { a, _ in a })
        let pairs = anchors.compactMap { id, a in now[id].map { (SIMD3(a[0], a[1], a[2]), $0) } }
        guard pairs.count >= 4 else { throw ShapeError("el modelo exacto se hizo con otras fotos: hay que volver a crearlo") }
        if pairs.allSatisfy({ simd_distance($0.0, $0.1) < 1e-6 }) { return nil }
        let a = pairs.map(\.0).reduce(.zero, +) / Double(pairs.count), b = pairs.map(\.1).reduce(.zero, +) / Double(pairs.count)
        // Cocientes de distancias al centro: la mediana aguanta alguna cámara mal puesta.
        let ratios = pairs.map { simd_distance($0.1, b) / max(1e-9, simd_distance($0.0, a)) }.sorted()
        let s = ratios[ratios.count / 2]
        let fit = ARKitScale.align(pairs.enumerated().map { .init(arkit: $1.0, model: $1.1, index: $0) }, scale: s)
        return (s, simd_quatd(fit.rotation), fit.translation)
    }

    /// La malla exacta en el sistema `frame` (el de la pieza ahora: otra escala u otra reconstrucción).
    public func placed(_ folder: SessionFolder, in frame: PartFrame, from shelf: Shelf = .exact) throws -> TriangleMesh {
        guard let mesh = mesh(folder, in: shelf) else { throw ShapeError("falta la malla del modelo exacto \(id)") }
        guard let data = try? Data(contentsOf: folder.posesURL), let poses = try? ScanJSON.decoder().decode(PoseFile.self, from: data) else {
            throw ReconError.missingPoses
        }
        let own = self.frame(like: frame), move = try rebase(poses)
        return TriangleMesh(positions: mesh.positions.map { p in
            var q = own.inverse(SIMD3<Double>(p))
            if let move { q = move.scale * move.rotation.act(q) + move.translation }
            return SIMD3<Float>(frame.apply(q))
        }, indices: mesh.indices)
    }
}

extension ShapeModel {
    /// Malla para imprimir: cerrada, con las aristas vivas y sin triángulos de más.
    public func printMesh(finest: Double = 0.3) throws -> TriangleMesh {
        let solid = try ShapeSolid(self)
        var cell = ShapeMesher.cell(for: solid.radius, finest: finest)
        // Una rejilla con mala suerte puede dejar la superficie pegada a sí misma en un punto: con otra celda no pasa.
        for _ in 0..<3 {
            let mesh = try ShapeMesher.mesh(solid, options: .init(cell: cell))
            if MeshAnalyzer.analyze(mesh).isWatertight { return mesh }
            cell *= 0.93
        }
        return MeshRepair.repair(try ShapeMesher.mesh(solid, options: .init(cell: cell, maxError: 0))).mesh
    }
}
