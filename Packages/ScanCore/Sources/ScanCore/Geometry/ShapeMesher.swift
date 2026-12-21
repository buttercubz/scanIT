import Foundation
import simd

/// De una distancia con signo a una malla cerrada con aristas vivas (dual contouring) y sin triángulos de más.
public enum ShapeMesher {
    public struct Options: Sendable {
        /// Lado de la celda (mm): lo más fino que se distingue.
        public var cell: Double
        /// Error máximo al simplificar (mm); 0 = sin simplificar.
        public var maxError: Double
        /// Cuánto se busca la superficie exacta en cada celda.
        public var refine: Int
        public init(cell: Double = 0.35, maxError: Double = 0.01, refine: Int = 4) {
            self.cell = cell; self.maxError = maxError; self.refine = refine
        }
    }

    private struct Chunk { var keys: [UInt64] = []; var points: [SIMD3<Double>] = []; var quads: [SIMD4<UInt64>] = [] }

    /// Número de la arista de una celda que sale de la esquina `start` a lo largo de `axis`.
    @inline(__always) static func edge(_ start: Int, _ axis: Int) -> Int {
        let low = start & (1 << axis - 1), high = (start >> (axis + 1)) << axis
        return axis * 4 + (low | high)
    }

    /// Para cada combinación de esquinas de dentro, a qué trozo de superficie pertenece cada arista cruzada de la celda:
    /// cada trozo lleva su vértice (con dos superficies en una celda y un solo vértice, la malla se pegaría a sí misma).
    /// El reparto se decide cara a cara, así dos celdas vecinas siempre coinciden en la que comparten y la malla cierra.
    static let patches: [[Int8]] = (0..<256).map { m in
        var parent = Array(0..<12)
        func find(_ x: Int) -> Int { var x = x; while parent[x] != x { x = parent[x] }; return x }
        func inside(_ c: Int) -> Bool { m >> c & 1 == 1 }
        for f in 0..<3 { for side in 0...1 {
            let p = (f + 1) % 3, q = (f + 2) % 3, base = side << f
            let corners = [base, base | 1 << p, base | 1 << p | 1 << q, base | 1 << q]
            // Aristas de la cara: esquina 0–1, 1–2, 2–3 y 3–0.
            let edges = [edge(corners[0], p), edge(corners[1], q), edge(corners[3], p), edge(corners[0], q)]
            let crossed = (0..<4).filter { inside(corners[$0]) != inside(corners[($0 + 1) % 4]) }
            if crossed.count == 2 {
                parent[find(edges[crossed[0]])] = find(edges[crossed[1]])
            } else if crossed.count == 4 {
                // Cara en ajedrez: las dos esquinas de dentro quedan separadas.
                for k in 0..<4 where inside(corners[k]) { parent[find(edges[k])] = find(edges[(k + 3) % 4]) }
            }
        } }
        var names: [Int: Int8] = [:]
        return (0..<12).map { e in
            let axis = e / 4, r = e % 4, low = r & (1 << axis - 1), start = low | (r >> axis) << (axis + 1)
            guard inside(start) != inside(start | 1 << axis) else { return 0 }
            let root = find(e)
            if names[root] == nil { names[root] = Int8(names.count) }
            return names[root]!
        }
    }

    /// Celda recomendada para una pieza y un nivel de detalle (la memoria crece con el cubo del tamaño).
    public static func cell(for radius: Double, finest: Double = 0.3) -> Double { max(finest, radius / 420) }

    public static func mesh<F: DistanceField>(_ field: F, options: Options = Options()) throws -> TriangleMesh {
        let h = options.cell, block = 8
        let span = 2 * field.radius + 4 * h + 2
        let nb = Int((span / (h * Double(block))).rounded(.up)) + 1
        guard h > 0, nb < 400 else { throw ShapeError("la pieza es demasiado grande para mallarla a \(h) mm") }
        // Un pequeño desfase: las caras en coordenadas redondas no caen justo en los nodos de la rejilla.
        let origin = field.center - span / 2 - h * SIMD3(0.137, 0.211, 0.173)
        let half = Double(block) * h * 3.0.squareRoot() / 2

        // Bloques que pueden tener superficie: su centro está a menos de su media diagonal (con margen por si la
        // distancia exagera un poco).
        let side = nb
        let active = UnsafeMutableBufferPointer<Bool>.allocate(capacity: side * side * side)
        _ = active.initialize(from: repeatElement(false, count: side * side * side))
        defer { active.deallocate() }
        nonisolated(unsafe) let flags = active
        field.parallel(side) { field, k in
            for j in 0..<side { for i in 0..<side {
                let c = origin + (SIMD3(Double(i), Double(j), Double(k)) + 0.5) * Double(block) * h
                flags[(k * side + j) * side + i] = abs(field.value(c)) < half * 1.5 + h
            } }
        }
        let blocks = active.indices.filter { active[$0] }
        guard !blocks.isEmpty else { throw ShapeError("el modelo no tiene superficie") }

        // Por bloque: vértices de sus celdas y triángulos que los unen con los de alrededor (por clave de celda).
        let chunks = UnsafeMutableBufferPointer<Chunk>.allocate(capacity: blocks.count)
        _ = chunks.initialize(from: repeatElement(Chunk(), count: blocks.count))
        defer { chunks.deinitialize(); chunks.deallocate() }
        nonisolated(unsafe) let out = chunks
        let refine = options.refine
        field.parallel(blocks.count, batch: 16) { field, b in
            let id = blocks[b], base = SIMD3(id % side, id / side % side, id / (side * side)) &* block
            let n = block + 2 // celdas −1…8: las aristas del bloque necesitan las celdas de alrededor
            var values = [Double](repeating: 0, count: (n + 1) * (n + 1) * (n + 1))
            func at(_ i: Int, _ j: Int, _ k: Int) -> Int { ((k + 1) * (n + 1) + j + 1) * (n + 1) + i + 1 }
            func node(_ i: Int, _ j: Int, _ k: Int) -> SIMD3<Double> {
                origin + SIMD3(Double(base.x + i), Double(base.y + j), Double(base.z + k)) * h
            }
            var negative = false, positive = false
            // De tres en tres nodos: si el del centro está lejos de la superficie, los de alrededor quedan del mismo lado.
            let reach = 2 * h * 3.0.squareRoot() * 1.5
            for k0 in stride(from: -1, to: block + 1, by: 3) { for j0 in stride(from: -1, to: block + 1, by: 3) { for i0 in stride(from: -1, to: block + 1, by: 3) {
                let middle = field.value(node(i0 + 1, j0 + 1, k0 + 1)), far = abs(middle) > reach
                for k in k0..<min(k0 + 3, block + 1) { for j in j0..<min(j0 + 3, block + 1) { for i in i0..<min(i0 + 3, block + 1) {
                    let v = far || (i == i0 + 1 && j == j0 + 1 && k == k0 + 1) ? middle : field.value(node(i, j, k))
                    values[at(i, j, k)] = v
                    if v < 0 { negative = true } else { positive = true }
                } } }
            } } }
            guard negative, positive else { return }
            var chunk = Chunk()
            func key(_ i: Int, _ j: Int, _ k: Int, _ g: Int) -> UInt64 {
                UInt64(base.x + i + 1) << 44 | UInt64(base.y + j + 1) << 24 | UInt64(base.z + k + 1) << 4 | UInt64(g)
            }
            func mask(_ i: Int, _ j: Int, _ k: Int) -> Int {
                var m = 0
                for c in 0..<8 where values[at(i + (c & 1), j + (c >> 1 & 1), k + (c >> 2))] < 0 { m |= 1 << c }
                return m
            }
            // Vértice de cada superficie de cada celda propia del bloque.
            for k in 0..<block { for j in 0..<block { for i in 0..<block {
                let m = mask(i, j, k)
                if m == 0 || m == 255 { continue }
                let patch = Self.patches[m]
                var crossings: [(point: SIMD3<Double>, normal: SIMD3<Double>, group: Int)] = []
                for a in 0..<8 { for bit in [1, 2, 4] where a & bit == 0 {
                    let c = a | bit
                    guard (m >> a & 1) != (m >> c & 1) else { continue }
                    let ia = at(i + (a & 1), j + (a >> 1 & 1), k + (a >> 2)), ic = at(i + (c & 1), j + (c >> 1 & 1), k + (c >> 2))
                    var x0 = node(i + (a & 1), j + (a >> 1 & 1), k + (a >> 2)), x1 = node(i + (c & 1), j + (c >> 1 & 1), k + (c >> 2))
                    var v0 = values[ia], v1 = values[ic]
                    var x = x0 + (x1 - x0) * (v0 / (v0 - v1))
                    for step in 0..<refine {
                        let v = field.value(x)
                        if abs(v) < 1e-5 { break }
                        if (v < 0) == (v0 < 0) { x0 = x; v0 = v } else { x1 = x; v1 = v }
                        x = step % 2 == 0 ? (x0 + x1) / 2 : x0 + (x1 - x0) * (v0 / (v0 - v1))
                    }
                    let g = field.gradient(x, step: min(0.01, h / 20)), l = simd_length(g)
                    crossings.append((x, l > 1e-9 ? g / l : .zero, Int(patch[Self.edge(a, bit.trailingZeroBitCount)])))
                } }
                for g in 0...(crossings.map(\.group).max() ?? 0) {
                    let mine = crossings.filter { $0.group == g }
                    guard !mine.isEmpty else { continue }
                    let mean = mine.map(\.point).reduce(.zero, +) / Double(mine.count)
                    // Punto que mejor cumple todos los planos (la arista o la esquina, si las hay).
                    var ata = simd_double3x3(diagonal: SIMD3(repeating: 0.02)), atb = SIMD3<Double>.zero
                    for c in mine {
                        ata += simd_double3x3(columns: (c.normal * c.normal.x, c.normal * c.normal.y, c.normal * c.normal.z))
                        atb += c.normal * simd_dot(c.normal, c.point - mean)
                    }
                    let lo = node(i, j, k)
                    let p = simd_clamp(mean + ata.inverse * atb, lo, lo + SIMD3(repeating: h))
                    chunk.keys.append(key(i, j, k, g))
                    chunk.points.append(p)
                }
            } } }
            // Cuatro celdas alrededor de cada arista cruzada que sale de los nodos propios del bloque.
            for k in 0..<block { for j in 0..<block { for i in 0..<block {
                let v0 = values[at(i, j, k)]
                for axis in 0..<3 {
                    let e = SIMD3(axis == 0 ? 1 : 0, axis == 1 ? 1 : 0, axis == 2 ? 1 : 0)
                    let v1 = values[at(i + e.x, j + e.y, k + e.z)]
                    guard (v0 < 0) != (v1 < 0) else { continue }
                    let u = SIMD3(axis == 2 ? 1 : 0, axis == 0 ? 1 : 0, axis == 1 ? 1 : 0) // los otros dos ejes, a derechas
                    let w = SIMD3(axis == 1 ? 1 : 0, axis == 2 ? 1 : 0, axis == 0 ? 1 : 0)
                    func corner(_ du: Int, _ dw: Int) -> UInt64 {
                        let c = SIMD3(i, j, k) &- u &* du &- w &* dw
                        let m = mask(c.x, c.y, c.z)
                        // Esquina de esa celda donde empieza la arista.
                        let start = (u.x * du + w.x * dw) | (u.y * du + w.y * dw) << 1 | (u.z * du + w.z * dw) << 2
                        return key(c.x, c.y, c.z, Int(Self.patches[m][Self.edge(start, axis)]))
                    }
                    // u × w = eje: en ese orden la cara mira hacia +eje.
                    let q = SIMD4(corner(1, 1), corner(0, 1), corner(0, 0), corner(1, 0))
                    chunk.quads.append(v0 < 0 ? q : SIMD4(q.x, q.w, q.z, q.y))
                }
            } } }
            out[b] = chunk
        }

        var index: [UInt64: UInt32] = [:]
        var points: [SIMD3<Double>] = []
        let total = chunks.reduce(0) { $0 + $1.keys.count }
        index.reserveCapacity(total)
        points.reserveCapacity(total)
        for c in chunks { for (k, p) in zip(c.keys, c.points) { index[k] = UInt32(points.count); points.append(p) } }
        var triangles: [SIMD3<UInt32>] = []
        triangles.reserveCapacity(total * 2)
        for c in chunks { for q in c.quads {
            guard let a = index[q.x], let b = index[q.y], let d = index[q.z], let e = index[q.w] else {
                throw ShapeError("no se pudo cerrar la malla del modelo") // superficie que se salta un bloque: distancia mal calculada
            }
            // Diagonal que menos dobla el cuadrilátero.
            func bend(_ a: UInt32, _ b: UInt32, _ c: UInt32, _ d: UInt32) -> Double {
                let p = points[Int(a)], n1 = simd_cross(points[Int(b)] - p, points[Int(c)] - p), n2 = simd_cross(points[Int(c)] - p, points[Int(d)] - p)
                let l = simd_length(n1) * simd_length(n2)
                return l < 1e-18 ? -1 : simd_dot(n1, n2) / l
            }
            if bend(a, b, d, e) >= bend(b, d, e, a) {
                triangles.append([a, b, d]); triangles.append([a, d, e])
            } else {
                triangles.append([b, d, e]); triangles.append([b, e, a])
            }
        } }
        triangles.removeAll { $0.x == $0.y || $0.y == $0.z || $0.x == $0.z }
        if options.maxError > 0 { (points, triangles) = simplify(points, triangles, maxError: options.maxError) }
        return TriangleMesh(positions: points.map { SIMD3<Float>($0) }, indices: triangles.flatMap { [$0.x, $0.y, $0.z] })
    }

    // MARK: - Simplificar

    /// Quita triángulos de sobra sin mover la superficie más de `maxError` mm.
    public static func simplified(_ mesh: TriangleMesh, maxError: Double = Options().maxError) -> TriangleMesh {
        let t = (0..<mesh.triangleCount).map { SIMD3(mesh.indices[3 * $0], mesh.indices[3 * $0 + 1], mesh.indices[3 * $0 + 2]) }
        let (p, q) = simplify(mesh.positions.map { SIMD3<Double>($0) }, t, maxError: maxError)
        return TriangleMesh(positions: p.map { SIMD3<Float>($0) }, indices: q.flatMap { [$0.x, $0.y, $0.z] })
    }

    /// Une aristas mientras la superficie no se mueva más de `maxError` (cuádricas), sin girar triángulos ni romper la malla.
    static func simplify(_ input: [SIMD3<Double>], _ triangles: [SIMD3<UInt32>], maxError: Double) -> ([SIMD3<Double>], [SIMD3<UInt32>]) {
        // Millones de vueltas: con memoria propia y sin listas nuevas en cada una tarda varias veces menos.
        let n = input.count
        let v = UnsafeMutableBufferPointer<SIMD3<Double>>.allocate(capacity: n)
        _ = v.initialize(from: input)
        defer { v.deallocate() }
        var t = triangles
        typealias Quadric = (SIMD4<Double>, SIMD4<Double>, SIMD2<Double>)
        let quadrics = UnsafeMutableBufferPointer<Quadric>.allocate(capacity: n)
        quadrics.initialize(repeating: (.zero, .zero, .zero))
        defer { quadrics.deallocate() }
        let dirty = UnsafeMutableBufferPointer<Bool>.allocate(capacity: n), dead = UnsafeMutableBufferPointer<Bool>.allocate(capacity: t.count)
        defer { dirty.deallocate(); dead.deallocate() }
        var ri: [UInt32] = [], rj: [UInt32] = []
        ri.reserveCapacity(64)
        rj.reserveCapacity(64)
        for f in t {
            let a = v[Int(f.x)], b = v[Int(f.y)], c = v[Int(f.z)]
            var m = simd_cross(b - a, c - a)
            let l = simd_length(m)
            guard l > 1e-14 else { continue }
            m /= l
            let d = -simd_dot(m, a)
            let q: Quadric = (SIMD4(m.x * m.x, m.x * m.y, m.x * m.z, m.x * d), SIMD4(m.y * m.y, m.y * m.z, m.y * d, m.z * m.z), SIMD2(m.z * d, d * d))
            for i in [Int(f.x), Int(f.y), Int(f.z)] { quadrics[i].0 += q.0; quadrics[i].1 += q.1; quadrics[i].2 += q.2 }
        }
        func error(_ i: Int, _ j: Int, _ p: SIMD3<Double>) -> Double {
            let a = quadrics[i].0 + quadrics[j].0, b = quadrics[i].1 + quadrics[j].1, c = quadrics[i].2 + quadrics[j].2
            return max(0, a.x * p.x * p.x + 2 * a.y * p.x * p.y + 2 * a.z * p.x * p.z + 2 * a.w * p.x + b.x * p.y * p.y
                       + 2 * b.y * p.y * p.z + 2 * b.z * p.y + b.w * p.z * p.z + 2 * c.x * p.z + c.y)
        }
        let limit = maxError * maxError
        for pass in 0..<40 {
            let threshold = min(limit, limit * pow(Double(pass + 1) / 12, 4))
            // Triángulos de cada vértice.
            var start = [Int32](repeating: 0, count: n + 1)
            for f in t { start[Int(f.x) + 1] += 1; start[Int(f.y) + 1] += 1; start[Int(f.z) + 1] += 1 }
            for i in 0..<n { start[i + 1] += start[i] }
            var fill = start, around = [Int32](repeating: 0, count: 3 * t.count)
            for (k, f) in t.enumerated() { for i in [Int(f.x), Int(f.y), Int(f.z)] { around[Int(fill[i])] = Int32(k); fill[i] += 1 } }
            dirty.initialize(repeating: false)
            dead.initialize(repeating: false)
            var collapsed = 0
            t.withUnsafeMutableBufferPointer { t in start.withUnsafeBufferPointer { start in around.withUnsafeBufferPointer { around in
            func ring(_ i: Int, _ out: inout [UInt32]) {
                out.removeAll(keepingCapacity: true)
                for r in Int(start[i])..<Int(start[i + 1]) {
                    let f = t[Int(around[r])]
                    if Int(f.x) != i, !out.contains(f.x) { out.append(f.x) }
                    if Int(f.y) != i, !out.contains(f.y) { out.append(f.y) }
                    if Int(f.z) != i, !out.contains(f.z) { out.append(f.z) }
                }
            }
            for k in t.indices where !dead[k] {
                let f = t[k]
                for side in 0..<3 {
                    let i = Int(f[side]), j = Int(f[side == 2 ? 0 : side + 1])
                    if dirty[i] || dirty[j] { continue }
                    var best = (Double.greatestFiniteMagnitude, SIMD3<Double>.zero)
                    for option in 0..<3 {
                        let p = option == 0 ? v[i] : option == 1 ? v[j] : (v[i] + v[j]) / 2, e = error(i, j, p)
                        if e < best.0 - 1e-14 { best = (e, p) }
                    }
                    guard best.0 <= threshold else { continue }
                    ring(i, &ri)
                    if ri.contains(where: { dirty[Int($0)] }) { continue }
                    ring(j, &rj)
                    // Solo si la arista tiene justo dos vecinos comunes: si no, la malla dejaría de ser una superficie.
                    guard ri.reduce(0, { $0 + (rj.contains($1) ? 1 : 0) }) == 2, !rj.contains(where: { dirty[Int($0)] }) else { continue }
                    let p = best.1
                    var fine = true
                    for turn in 0..<2 where fine {
                        let own = turn == 0 ? i : j, other = turn == 0 ? j : i
                        for r in start[own]..<start[own + 1] {
                            let g = t[Int(around[Int(r)])]
                            if Int(g.x) == other || Int(g.y) == other || Int(g.z) == other { continue }
                            let a = v[Int(g.x)], b = v[Int(g.y)], c = v[Int(g.z)]
                            let a1 = Int(g.x) == own ? p : a, b1 = Int(g.y) == own ? p : b, c1 = Int(g.z) == own ? p : c
                            let n0 = simd_cross(b - a, c - a), n1 = simd_cross(b1 - a1, c1 - a1)
                            let l0 = simd_length(n0), l1 = simd_length(n1)
                            let edge = max(simd_length_squared(b1 - a1), simd_length_squared(c1 - b1), simd_length_squared(a1 - c1))
                            // Ni girado, ni hecho una aguja.
                            if l1 < 1e-10 || (l0 > 1e-10 && simd_dot(n0, n1) < 0.8 * l0 * l1) || (l1 / edge < 0.02 && l1 / edge < l0 / max(edge, 1e-12)) {
                                fine = false
                                break
                            }
                        }
                    }
                    guard fine else { continue }
                    v[i] = p
                    quadrics[i].0 += quadrics[j].0; quadrics[i].1 += quadrics[j].1; quadrics[i].2 += quadrics[j].2
                    for r in start[j]..<start[j + 1] {
                        let q = Int(around[Int(r)])
                        var g = t[q]
                        if Int(g.x) == i || Int(g.y) == i || Int(g.z) == i { dead[q] = true; continue }
                        for c in 0..<3 where Int(g[c]) == j { g[c] = UInt32(i) }
                        t[q] = g
                    }
                    dirty[i] = true
                    dirty[j] = true
                    for q in ri { dirty[Int(q)] = true }
                    for q in rj { dirty[Int(q)] = true }
                    collapsed += 1
                    break
                }
            }
            } } }
            if collapsed > 0 {
                var kept: [SIMD3<UInt32>] = []
                kept.reserveCapacity(t.count)
                for k in t.indices where !dead[k] { kept.append(t[k]) }
                t = kept
            }
            if threshold >= limit, Double(collapsed) < 0.003 * Double(t.count) { break }
        }
        var remap = [UInt32](repeating: .max, count: n), points: [SIMD3<Double>] = []
        for k in t.indices { for c in 0..<3 {
            let i = Int(t[k][c])
            if remap[i] == .max { remap[i] = UInt32(points.count); points.append(v[i]) }
            t[k][c] = remap[i]
        } }
        return (points, t)
    }
}
