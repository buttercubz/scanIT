import Foundation
import simd

/// Material of an OBJ (only what the viewer needs: diffuse texture).
public struct OBJMaterial: Sendable, Equatable {
    public var name: String
    public var diffuseTexture: URL?
    /// Plain color (`Kd`), 0…1.
    public var diffuseColor: SIMD3<Float>?
}

/// Read OBJ: geometry welded by vertex (for STL and rays) and, optionally, UVs and materials (for the viewer).
public struct OBJModel: Sendable {
    public var mesh: TriangleMesh
    public var uvs: [SIMD2<Float>]
    /// Index into `uvs` per corner, parallel to `mesh.indices`; `UInt32.max` if the corner has no UV.
    public var cornerUVIndices: [UInt32]
    /// Material index per triangle.
    public var triangleMaterials: [UInt16]
    public var materials: [OBJMaterial]
    /// Color of each vertex (`v x y z r g b`), 0…1; empty if the file has none.
    public var vertexColors: [SIMD3<Float>] = []

    public init(mesh: TriangleMesh, uvs: [SIMD2<Float>], cornerUVIndices: [UInt32], triangleMaterials: [UInt16], materials: [OBJMaterial]) {
        (self.mesh, self.uvs, self.cornerUVIndices, self.triangleMaterials, self.materials) = (mesh, uvs, cornerUVIndices, triangleMaterials, materials)
    }
}

/// Byte-level OBJ reader (without `String.split`): RealityKit `.raw` meshes can have millions of faces. Supports `v`, `vt`,
/// `f` with negative indices and `v/vt/vn`, polygons (fan triangulation), `usemtl` and `mtllib`.
public enum OBJReader {
    public static func read(url: URL, includeTexturing: Bool = false) throws -> OBJModel {
        var data = try Data(contentsOf: url, options: .mappedIfSafe)
        data.append(0) // sentinel for strtof/strtol
        var model = try data.withUnsafeBytes { raw -> OBJModel in
            let base = raw.bindMemory(to: UInt8.self).baseAddress!
            return try parse(base, count: raw.count - 1, includeTexturing: includeTexturing)
        }
        if includeTexturing {
            model.materials = resolveMaterials(model.materials, objURL: url, mtlLibs: pendingMtlLibs(from: url))
        }
        try model.mesh.validate()
        return model
    }

    public static func read(string: String, includeTexturing: Bool = false) throws -> OBJModel {
        var bytes = Array(string.utf8)
        bytes.append(0)
        let model = try bytes.withUnsafeBufferPointer { try parse($0.baseAddress!, count: bytes.count - 1, includeTexturing: includeTexturing) }
        try model.mesh.validate()
        return model
    }

    // MARK: - Parser

    private static let space: UInt8 = 0x20, tab: UInt8 = 0x09, newline: UInt8 = 0x0A, cr: UInt8 = 0x0D
    private static let slash: UInt8 = 0x2F, hash: UInt8 = 0x23
    private static let chV: UInt8 = 0x76, chT: UInt8 = 0x74, chF: UInt8 = 0x66, chU: UInt8 = 0x75, chM: UInt8 = 0x6D

    @inline(__always) private static func isBlank(_ c: UInt8) -> Bool { c == space || c == tab }

    private static func parse(_ p: UnsafePointer<UInt8>, count n: Int, includeTexturing: Bool) throws -> OBJModel {
        let cbase = UnsafeRawPointer(p).assumingMemoryBound(to: CChar.self)
        var positions: [SIMD3<Float>] = []
        var colors: [SIMD3<Float>] = []
        var uvs: [SIMD2<Float>] = []
        var indices: [UInt32] = []
        var cornerUV: [UInt32] = []
        var triMaterial: [UInt16] = []
        var materials: [OBJMaterial] = [OBJMaterial(name: "default", diffuseTexture: nil)]
        var currentMaterial: UInt16 = 0
        var faceV: [Int] = []
        var faceT: [Int] = []
        var end: UnsafeMutablePointer<CChar>?
        var i = 0

        func offset(_ ptr: UnsafeMutablePointer<CChar>?) -> Int { UnsafePointer(ptr!) - cbase }
        func restOfLine(from start: Int) -> String {
            var j = start
            while j < n, p[j] != newline, p[j] != cr { j += 1 }
            return String(decoding: UnsafeBufferPointer(start: p + start, count: j - start), as: UTF8.self)
                .trimmingCharacters(in: .whitespaces)
        }

        while i < n {
            while i < n, isBlank(p[i]) { i += 1 }
            guard i < n else { break }
            let c0 = p[i]
            let c1: UInt8 = i + 1 < n ? p[i + 1] : 0

            if c0 == chV, isBlank(c1) {
                let x = strtof(cbase + i + 1, &end); i = offset(end)
                let y = strtof(cbase + i, &end); i = offset(end)
                let z = strtof(cbase + i, &end); i = offset(end)
                positions.append(SIMD3(x, y, z))
                if includeTexturing {
                    var rest: [Float] = []
                    while rest.count < 4 {
                        while i < n, isBlank(p[i]) { i += 1 }
                        guard i < n, p[i] != newline, p[i] != cr, p[i] != hash else { break }
                        let value = strtof(cbase + i, &end)
                        guard offset(end) > i else { break }
                        i = offset(end)
                        rest.append(value)
                    }
                    if rest.count >= 3 { colors.append(SIMD3(rest[0], rest[1], rest[2])) }
                }
            } else if c0 == chV, c1 == chT, includeTexturing, i + 2 < n, isBlank(p[i + 2]) {
                let u = strtof(cbase + i + 2, &end); i = offset(end)
                let v = strtof(cbase + i, &end); i = offset(end)
                uvs.append(SIMD2(u, v))
            } else if c0 == chF, isBlank(c1) {
                faceV.removeAll(keepingCapacity: true)
                faceT.removeAll(keepingCapacity: true)
                var j = i + 1
                while true {
                    while j < n, isBlank(p[j]) { j += 1 }
                    if j >= n || p[j] == newline || p[j] == cr || p[j] == hash { break }
                    let vi = strtol(cbase + j, &end, 10)
                    let after = offset(end)
                    guard after > j else { throw ScanCoreError.malformedMesh("malformed face near byte \(j)") }
                    j = after
                    var ti = 0
                    if j < n, p[j] == slash {
                        j += 1
                        if j < n, p[j] != slash, !isBlank(p[j]), p[j] != newline {
                            ti = strtol(cbase + j, &end, 10)
                            j = max(j, offset(end))
                        }
                    }
                    // Skip /vn and any rest of the token.
                    while j < n, !isBlank(p[j]), p[j] != newline, p[j] != cr { j += 1 }
                    let resolvedV = vi > 0 ? vi - 1 : positions.count + vi
                    guard resolvedV >= 0, resolvedV < Int(UInt32.max) else {
                        throw ScanCoreError.malformedMesh("invalid vertex index \(vi)")
                    }
                    faceV.append(resolvedV)
                    if includeTexturing {
                        let resolvedT = ti > 0 ? ti - 1 : (ti < 0 ? uvs.count + ti : -1)
                        faceT.append(resolvedT)
                    }
                }
                if faceV.count >= 3 {
                    for k in 1..<(faceV.count - 1) {
                        indices.append(UInt32(faceV[0]))
                        indices.append(UInt32(faceV[k]))
                        indices.append(UInt32(faceV[k + 1]))
                        if includeTexturing {
                            for c in [0, k, k + 1] {
                                cornerUV.append(faceT[c] >= 0 ? UInt32(faceT[c]) : UInt32.max)
                            }
                            triMaterial.append(currentMaterial)
                        }
                    }
                }
                i = j
            } else if includeTexturing, c0 == chU, restOfLine(from: i).hasPrefix("usemtl") {
                let name = String(restOfLine(from: i).dropFirst("usemtl".count)).trimmingCharacters(in: .whitespaces)
                if let idx = materials.firstIndex(where: { $0.name == name }) {
                    currentMaterial = UInt16(idx)
                } else {
                    materials.append(OBJMaterial(name: name, diffuseTexture: nil))
                    currentMaterial = UInt16(materials.count - 1)
                }
            }
            // Next line.
            while i < n, p[i] != newline { i += 1 }
            i += 1
        }

        if includeTexturing, let bad = cornerUV.first(where: { $0 != .max && Int($0) >= uvs.count }) {
            throw ScanCoreError.malformedMesh("UV index \(bad) out of range")
        }
        var model = OBJModel(
            mesh: TriangleMesh(positions: positions, indices: indices),
            uvs: uvs,
            cornerUVIndices: cornerUV,
            triangleMaterials: triMaterial,
            materials: materials
        )
        if colors.count == positions.count, let top = colors.map({ $0.max() }).max() { model.vertexColors = top > 1 ? colors.map { $0 / 255 } : colors }
        return model
    }

    // MARK: - Materials (.mtl)

    private static func pendingMtlLibs(from objURL: URL) -> [String] {
        // The mtllib lines are at the beginning of the file: reading the first 64 KB is enough.
        guard let handle = try? FileHandle(forReadingFrom: objURL),
              let head = try? handle.read(upToCount: 65_536) else { return [] }
        try? handle.close()
        return String(decoding: head, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .compactMap { line -> String? in
                let t = line.trimmingCharacters(in: .whitespaces)
                guard t.hasPrefix("mtllib") else { return nil }
                return String(t.dropFirst("mtllib".count)).trimmingCharacters(in: .whitespaces)
            }
    }

    private static func resolveMaterials(_ materials: [OBJMaterial], objURL: URL, mtlLibs: [String]) -> [OBJMaterial] {
        let dir = objURL.deletingLastPathComponent()
        var textures: [String: URL] = [:], plain: [String: SIMD3<Float>] = [:]
        for lib in mtlLibs {
            guard let text = try? String(contentsOf: dir.appending(path: lib), encoding: .utf8) else { continue }
            var current: String?
            for raw in text.split(whereSeparator: \.isNewline) {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("newmtl") {
                    current = String(line.dropFirst("newmtl".count)).trimmingCharacters(in: .whitespaces)
                } else if line.hasPrefix("map_Kd"), let current {
                    // The file name is the last token (there may be options such as -s before it), unless it has spaces.
                    func place(_ file: String) -> URL { file.hasPrefix("/") ? URL(fileURLWithPath: file) : dir.appending(path: file) }
                    let whole = String(line.dropFirst("map_Kd".count)).trimmingCharacters(in: .whitespaces)
                    if FileManager.default.fileExists(atPath: place(whole).path) {
                        textures[current] = place(whole)
                    } else if let file = line.split(separator: " ").last {
                        textures[current] = place(String(file))
                    }
                } else if line.hasPrefix("Kd "), let current {
                    let v = line.split(separator: " ").dropFirst().compactMap { Float($0) }
                    if v.count >= 3 { plain[current] = SIMD3(v[0], v[1], v[2]) }
                }
            }
        }
        return materials.map { OBJMaterial(name: $0.name, diffuseTexture: textures[$0.name], diffuseColor: plain[$0.name]) }
    }
}
