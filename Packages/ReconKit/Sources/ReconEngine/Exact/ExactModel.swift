import Foundation
import ScanCore
import simd

/// An exact version of the part made to be printed instead of the scanned mesh: a shape model fitted to the photos or a
/// mesh made elsewhere (OpenSCAD, Blender, Fusion…). It lives in `exports/exact/`, apart from the reconstruction: it is
/// activated with `PrintPrep.exactModel` and removed the same way. It stays in place even if the scan is processed again or
/// the scale changes.
public struct ExactModel: Codable, Sendable, Equatable {
    public static let draftID = "draft"

    public var id: String
    public var date: Date
    /// `nil` if it is a mesh made elsewhere.
    public var model: ShapeModel?
    /// File the imported mesh came from.
    public var importedFrom: String?
    /// System it is written in: mm = R·(p_model · scale) + t.
    public var rotation: [Double]
    public var scale: Double
    public var translation: [Double]
    /// Center of each camera in the reconstruction it was made with: if the scan is processed again, they are used to find
    /// its place in the new one.
    public var anchors: [Int: [Double]]
    /// Uncertainty of each fitted dimension (mm or degrees).
    public var sigmas: [String: Double]
    /// Typical error between the part and its outline in the photos (mm), and that of the scanned mesh for comparison.
    public var medianError: Double?
    public var scanError: Double?
    public var fittedAt: Date?
    /// It is the part that existed before processing again, preserved.
    public var kept: Bool? = nil
    /// Folder (inside `exports/`) with the mesh it came from and its texture: the viewer takes the colors from there.
    public var colors: String? = nil

    /// Where it is stored: the versions of the part, or how it looked after each change (timeline).
    public enum Shelf: String, Sendable { case exact, history = "ai_history" }

    public static func directory(_ folder: SessionFolder, _ shelf: Shelf = .exact) -> URL {
        folder.exportsDirectory.appending(path: shelf.rawValue, directoryHint: .isDirectory)
    }
    public static func url(_ folder: SessionFolder, _ id: String, _ shelf: Shelf = .exact) -> URL { directory(folder, shelf).appending(path: "\(id).json") }
    static func meshURL(_ folder: SessionFolder, _ id: String, _ shelf: Shelf = .exact) -> URL { directory(folder, shelf).appending(path: "\(id).mesh") }

    static func remove(_ folder: SessionFolder, id: String, in shelf: Shelf) {
        for u in [url(folder, id, shelf), meshURL(folder, id, shelf), directory(folder, shelf).appending(path: "\(id).colors")] { try? FileManager.default.removeItem(at: u) }
    }

    public static func load(_ folder: SessionFolder, id: String, in shelf: Shelf = .exact) -> ExactModel? {
        guard !id.contains("/"), let data = try? Data(contentsOf: url(folder, id, shelf)) else { return nil }
        return try? ScanJSON.decoder().decode(ExactModel.self, from: data)
    }

    /// Saved versions, from oldest to newest (without the draft).
    public static func versions(_ folder: SessionFolder) -> [ExactModel] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory(folder), includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" && $0.deletingPathExtension().lastPathComponent != draftID }
            .compactMap { load(folder, id: $0.deletingPathExtension().lastPathComponent) }.sorted { $0.date < $1.date }
    }

    static func nextID(_ folder: SessionFolder) -> String {
        "M\((versions(folder).compactMap { Int($0.id.dropFirst()) }.max() ?? 0) + 1)"
    }

    /// Saves the definition and its mesh (mm, in its own system).
    public func save(_ folder: SessionFolder, mesh: TriangleMesh, in shelf: Shelf = .exact) throws {
        try FileManager.default.createDirectory(at: Self.directory(folder, shelf), withIntermediateDirectories: true)
        // The mesh first: whoever sees the new definition already finds it.
        try Self.write(mesh, to: Self.meshURL(folder, id, shelf))
        try ScanJSON.encoder().encode(self).write(to: Self.url(folder, id, shelf), options: .atomic)
    }

    // MARK: - Mesh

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

    /// The mesh in its own system (mm).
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

    // MARK: - Where it is

    /// System it is written in, like `PartFrame`.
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

    /// From one reconstruction to another: the similarity transform that takes the camera centers from then to those of
    /// now. `nil` if they are the same; error if there are not enough photos in common.
    func rebase(_ poses: PoseFile) throws -> (scale: Double, rotation: simd_quatd, translation: SIMD3<Double>)? {
        let now = Dictionary(poses.entries.map { ($0.id, SIMD3<Double>($0.pose.translation)) }, uniquingKeysWith: { a, _ in a })
        let pairs = anchors.compactMap { id, a in now[id].map { (SIMD3(a[0], a[1], a[2]), $0) } }
        guard pairs.count >= 4 else { throw ShapeError("the exact model was made with other photos: it has to be created again") }
        if pairs.allSatisfy({ simd_distance($0.0, $0.1) < 1e-6 }) { return nil }
        let a = pairs.map(\.0).reduce(.zero, +) / Double(pairs.count), b = pairs.map(\.1).reduce(.zero, +) / Double(pairs.count)
        // Ratios of distances to the center: the median tolerates the odd misplaced camera.
        let ratios = pairs.map { simd_distance($0.1, b) / max(1e-9, simd_distance($0.0, a)) }.sorted()
        let s = ratios[ratios.count / 2]
        let fit = ARKitScale.align(pairs.enumerated().map { .init(arkit: $1.0, model: $1.1, index: $0) }, scale: s)
        return (s, simd_quatd(fit.rotation), fit.translation)
    }

    /// The exact mesh in the `frame` system (the part's current one: another scale or another reconstruction).
    public func placed(_ folder: SessionFolder, in frame: PartFrame, from shelf: Shelf = .exact) throws -> TriangleMesh {
        guard let mesh = mesh(folder, in: shelf) else { throw ShapeError("the mesh of exact model \(id) is missing") }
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
    /// Mesh for printing: closed, with sharp edges and no surplus triangles.
    public func printMesh(finest: Double = 0.3) throws -> TriangleMesh {
        let solid = try ShapeSolid(self), cell = ShapeMesher.cell(for: solid.radius, finest: finest)
        // It is simplified only once, at the end: that is what takes longest.
        var mesh = try ShapeMesher.mesh(solid, options: .init(cell: cell, maxError: 0)).withoutCrumbs()
        // Where two walls end up closer than one cell (a very dense grid), the mesh touches itself: those points are welded
        // with a drop of material and it is meshed again.
        var welds: [SIMD3<Double>] = []
        for _ in 0..<3 {
            let touching = mesh.selfTouchingEdges()
            guard !touching.isEmpty, touching.count < 400 else { break }
            welds += touching
            let again = try ShapeMesher.mesh(WeldedField(base: solid, welds: welds, size: cell * 0.9), options: .init(cell: cell, maxError: 0)).withoutCrumbs()
            guard again.selfTouchingEdges().count < touching.count else { break }
            mesh = again
        }
        mesh = ShapeMesher.simplified(mesh)
        return mesh
    }
}

/// A surface with drops of material at some points.
struct WeldedField: DistanceField {
    var base: ShapeSolid
    var welds: [SIMD3<Double>]
    var size: Double
    var center: SIMD3<Double> { base.center }
    var radius: Double { base.radius }
    func independent() -> WeldedField { WeldedField(base: base.independent(), welds: welds, size: size) }
    func value(_ p: SIMD3<Double>) -> Double {
        let d = base.value(p)
        guard d > -size else { return d }
        return welds.reduce(d) { min($0, simd_distance(p, $1) - size) }
    }
}

extension TriangleMesh {
    /// Edges shared by more than two triangles (their midpoint): places where the mesh touches itself.
    func selfTouchingEdges() -> [SIMD3<Double>] {
        var count: [UInt64: Int] = [:]
        count.reserveCapacity(indices.count / 2)
        let b = bounds, welded = MeshAnalyzer.welded(self, tolerance: max(Double(simd_length(b.max - b.min)) * 1e-5, 1e-9))
        for t in 0..<welded.triangleCount {
            let v = [welded.indices[3 * t], welded.indices[3 * t + 1], welded.indices[3 * t + 2]]
            guard v[0] != v[1], v[1] != v[2], v[0] != v[2] else { continue }
            for k in 0..<3 { let x = v[k], y = v[(k + 1) % 3]; count[UInt64(min(x, y)) << 32 | UInt64(max(x, y)), default: 0] += 1 }
        }
        return count.filter { $0.value > 2 }.keys.sorted().map {
            (SIMD3<Double>(welded.positions[Int($0 >> 32)]) + SIMD3<Double>(welded.positions[Int($0 & 0xFFFF_FFFF)])) / 2
        }
    }

    /// Without the crumbs: loose pieces under 1 mm³ (slivers between one cut and the next, sometimes long and thin like a
    /// needle). A larger piece stays: it is a badly joined part and that has to be reported.
    func withoutCrumbs() -> TriangleMesh {
        var parent = Array(0..<positions.count)
        func find(_ x: Int) -> Int { var x = x; while parent[x] != x { parent[x] = parent[parent[x]]; x = parent[x] }; return x }
        for t in 0..<triangleCount {
            let a = find(Int(indices[3 * t]))
            parent[find(Int(indices[3 * t + 1]))] = a
            parent[find(Int(indices[3 * t + 2]))] = a
        }
        let middle = SIMD3<Double>((bounds.min + bounds.max) / 2)
        var volume: [Int: Double] = [:]
        for t in 0..<triangleCount {
            let (a, b, c) = triangle(t), o = SIMD3<Double>(a) - middle
            volume[find(Int(indices[3 * t])), default: 0] += simd_dot(o, simd_cross(SIMD3<Double>(b) - middle, SIMD3<Double>(c) - middle)) / 6
        }
        let whole = Set(volume.keys.filter { abs(volume[$0]!) >= 1 })
        guard whole.count < volume.count, !whole.isEmpty else { return self }
        var remap = [UInt32](repeating: .max, count: positions.count), out = TriangleMesh(positions: [], indices: [])
        for t in 0..<triangleCount where whole.contains(find(Int(indices[3 * t]))) {
            for k in 0..<3 {
                let i = Int(indices[3 * t + k])
                if remap[i] == .max { remap[i] = UInt32(out.positions.count); out.positions.append(positions[i]) }
                out.indices.append(remap[i])
            }
        }
        return out
    }
}
