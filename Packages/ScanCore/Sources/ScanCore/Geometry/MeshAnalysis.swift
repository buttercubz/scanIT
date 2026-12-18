import Foundation
import simd

/// Topología de una malla: huecos, piezas sueltas, bordes problemáticos y volumen.
/// Las medidas salen en las unidades de la malla (en el informe se usa la malla ya en mm, en el sistema del STL).
public struct MeshAnalysis: Codable, Sendable, Equatable {
    public struct Hole: Codable, Sendable, Equatable {
        public var id: String
        public var edgeCount: Int
        public var perimeter: Double
        /// Área aproximada del hueco (polígono del borde, método de Newell).
        public var area: Double
        public var centroid: Vector3
        /// Normal aproximada del borde (hacia fuera si la malla está bien orientada).
        public var normal: Vector3
    }

    public struct Component: Codable, Sendable, Equatable {
        public var id: String
        public var triangleCount: Int
        public var area: Double
        public var boundsMin: Vector3
        public var boundsMax: Vector3
        public var isMain: Bool
        /// Pieza suelta pequeña (< 2 % del área de la principal): típico ruido de reconstrucción.
        public var isFloater: Bool
    }

    public var vertexCount: Int
    public var triangleCount: Int
    public var weldedVertexCount: Int
    public var degenerateTriangles: Int
    public var boundaryEdges: Int
    public var nonManifoldEdges: Int
    public var holes: [Hole]
    public var components: [Component]
    public var surfaceArea: Double
    /// Solo si la malla es cerrada (sin bordes ni aristas no-manifold).
    public var volume: Double?
    public var isWatertight: Bool
    public var boundsMin: Vector3
    public var boundsMax: Vector3
}

public enum MeshAnalyzer {
    /// - Parameter weldTolerance: distancia por debajo de la cual dos vértices se consideran el mismo
    ///   (las costuras de UV duplican posiciones y se confundirían con huecos). Por defecto, 1e-5 de la diagonal.
    public static func analyze(_ input: TriangleMesh, weldTolerance: Double? = nil) -> MeshAnalysis {
        let b = input.bounds
        let diagonal = Double(simd_length(b.max - b.min))
        let mesh = welded(input, tolerance: weldTolerance ?? max(diagonal * 1e-5, 1e-9))
        let n = mesh.triangleCount
        let p = mesh.positions.map { SIMD3<Double>($0) }

        // Aristas: clave (min, max) → número de triángulos; aristas dirigidas para encadenar bordes.
        var edgeCount: [UInt64: Int] = [:]
        edgeCount.reserveCapacity(n * 3 / 2)
        var degenerate = 0
        var area = 0.0
        var volume = 0.0
        for t in 0..<n {
            let i0 = mesh.indices[3 * t], i1 = mesh.indices[3 * t + 1], i2 = mesh.indices[3 * t + 2]
            let a = p[Int(i0)], bb = p[Int(i1)], c = p[Int(i2)]
            // Sin topología solo quedan los triángulos con vértices repetidos. Una astilla de área nula con tres
            // vértices distintos sí une aristas: si no se contaran, una malla cerrada parecería tener huecos.
            if i0 == i1 || i1 == i2 || i0 == i2 { degenerate += 1; continue }
            let cr = simd_cross(bb - a, c - a)
            let triArea = simd_length(cr) / 2
            if triArea <= diagonal * diagonal * 1e-14 {
                degenerate += 1
            } else {
                area += triArea
                volume += simd_dot(a, simd_cross(bb, c)) / 6
            }
            for (u, v) in [(i0, i1), (i1, i2), (i2, i0)] { edgeCount[key(u, v), default: 0] += 1 }
        }
        let boundary = edgeCount.filter { $0.value == 1 }
        let nonManifold = edgeCount.values.filter { $0 > 2 }.count

        // Bordes dirigidos según el giro del triángulo, para recorrer cada hueco como un bucle.
        var next: [UInt32: [UInt32]] = [:]
        for t in 0..<n {
            let tri = [mesh.indices[3 * t], mesh.indices[3 * t + 1], mesh.indices[3 * t + 2]]
            if tri[0] == tri[1] || tri[1] == tri[2] || tri[0] == tri[2] { continue }
            for k in 0..<3 {
                let u = tri[k], v = tri[(k + 1) % 3]
                if boundary[key(u, v)] != nil { next[u, default: []].append(v) }
            }
        }
        var holes: [MeshAnalysis.Hole] = []
        var used = Set<UInt64>()
        for start in next.keys.sorted() {
            while let v0 = next[start]?.first(where: { !used.contains(directed(start, $0)) }) {
                var loop: [UInt32] = [start]
                used.insert(directed(start, v0))
                var current = v0
                var guardSteps = 0
                while current != start, guardSteps < boundary.count + 1 {
                    loop.append(current)
                    guard let nxt = next[current]?.first(where: { !used.contains(directed(current, $0)) }) else { break }
                    used.insert(directed(current, nxt))
                    current = nxt
                    guardSteps += 1
                }
                guard loop.count >= 3 else { continue }
                let pts = loop.map { p[Int($0)] }
                var perimeter = 0.0
                var newell = SIMD3<Double>(repeating: 0)
                for i in pts.indices {
                    let a = pts[i], c = pts[(i + 1) % pts.count]
                    perimeter += simd_distance(a, c)
                    newell += simd_cross(a, c)
                }
                let centroid = pts.reduce(.zero, +) / Double(pts.count)
                let nl = simd_length(newell)
                // El borde de un hueco gira al revés que la superficie: se invierte para que apunte hacia fuera.
                let normal = nl > 0 ? -newell / nl : SIMD3<Double>(0, 0, 0)
                holes.append(MeshAnalysis.Hole(id: "", edgeCount: loop.count, perimeter: perimeter, area: nl / 2,
                                               centroid: Vector3(x: centroid.x, y: centroid.y, z: centroid.z),
                                               normal: Vector3(x: normal.x, y: normal.y, z: normal.z)))
            }
        }
        holes.sort { $0.perimeter > $1.perimeter }
        for i in holes.indices { holes[i].id = "H\(i + 1)" }

        // Componentes conexas por vértices compartidos (unión-búsqueda).
        var parent = Array(0..<mesh.positions.count)
        func find(_ x: Int) -> Int {
            var r = x
            while parent[r] != r { r = parent[r] }
            var y = x
            while parent[y] != r { let nx = parent[y]; parent[y] = r; y = nx }
            return r
        }
        for t in 0..<n {
            let a = find(Int(mesh.indices[3 * t])), bb = find(Int(mesh.indices[3 * t + 1])), c = find(Int(mesh.indices[3 * t + 2]))
            parent[bb] = a
            parent[find(c)] = find(a)
        }
        struct Acc { var count = 0; var area = 0.0; var lo = SIMD3<Double>(repeating: .infinity); var hi = SIMD3<Double>(repeating: -.infinity) }
        var acc: [Int: Acc] = [:]
        for t in 0..<n {
            let r = find(Int(mesh.indices[3 * t]))
            var a = acc[r] ?? Acc()
            let v = (0..<3).map { p[Int(mesh.indices[3 * t + $0])] }
            a.count += 1
            a.area += simd_length(simd_cross(v[1] - v[0], v[2] - v[0])) / 2
            for x in v { a.lo = simd_min(a.lo, x); a.hi = simd_max(a.hi, x) }
            acc[r] = a
        }
        // Desempate fijo: con áreas iguales, el orden de un Dictionary cambiaría los ids K2/K3 entre ejecuciones.
        let sorted = acc.values.sorted {
            if $0.area != $1.area { return $0.area > $1.area }
            if $0.count != $1.count { return $0.count > $1.count }
            return ($0.lo.x, $0.lo.y, $0.lo.z) < ($1.lo.x, $1.lo.y, $1.lo.z)
        }
        let mainArea = sorted.first?.area ?? 0
        let components = sorted.enumerated().map { i, a in
            MeshAnalysis.Component(id: "K\(i + 1)", triangleCount: a.count, area: a.area,
                                   boundsMin: Vector3(x: a.lo.x, y: a.lo.y, z: a.lo.z), boundsMax: Vector3(x: a.hi.x, y: a.hi.y, z: a.hi.z),
                                   isMain: i == 0, isFloater: i > 0 && a.area < 0.02 * mainArea)
        }

        let watertight = boundary.isEmpty && nonManifold == 0 && n > 0
        return MeshAnalysis(
            vertexCount: input.positions.count,
            triangleCount: input.triangleCount,
            weldedVertexCount: mesh.positions.count,
            degenerateTriangles: degenerate,
            boundaryEdges: boundary.count,
            nonManifoldEdges: nonManifold,
            holes: holes,
            components: components,
            surfaceArea: area,
            volume: watertight ? abs(volume) : nil,
            isWatertight: watertight,
            boundsMin: Vector3(b.min),
            boundsMax: Vector3(b.max)
        )
    }

    /// Une vértices a menos de `tolerance` (rejilla espacial) y reindexa los triángulos.
    public static func welded(_ mesh: TriangleMesh, tolerance: Double) -> TriangleMesh {
        var cells: [SIMD3<Int64>: [UInt32]] = [:]
        var positions: [SIMD3<Float>] = []
        var remap = [UInt32](repeating: 0, count: mesh.positions.count)
        let inv = 1 / tolerance
        for (i, v) in mesh.positions.enumerated() {
            let c = SIMD3<Int64>(Int64((Double(v.x) * inv).rounded(.down)), Int64((Double(v.y) * inv).rounded(.down)),
                                 Int64((Double(v.z) * inv).rounded(.down)))
            var found: UInt32?
            search: for dx in -1...1 { for dy in -1...1 { for dz in -1...1 {
                for j in cells[c &+ SIMD3(Int64(dx), Int64(dy), Int64(dz))] ?? []
                where Double(simd_distance(positions[Int(j)], v)) <= tolerance {
                    found = j
                    break search
                }
            } } }
            if let found {
                remap[i] = found
            } else {
                let id = UInt32(positions.count)
                positions.append(v)
                cells[c, default: []].append(id)
                remap[i] = id
            }
        }
        return TriangleMesh(positions: positions, indices: mesh.indices.map { remap[Int($0)] })
    }

    @inline(__always) static func key(_ a: UInt32, _ b: UInt32) -> UInt64 {
        a < b ? UInt64(a) << 32 | UInt64(b) : UInt64(b) << 32 | UInt64(a)
    }

    @inline(__always) static func directed(_ a: UInt32, _ b: UInt32) -> UInt64 { UInt64(a) << 32 | UInt64(b) }
}
