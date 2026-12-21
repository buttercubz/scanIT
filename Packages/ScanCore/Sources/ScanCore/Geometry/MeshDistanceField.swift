import Foundation
import simd

/// Distancia con signo a una malla cerrada, muestreada en una rejilla: cuesta un instante calcularla y luego consultarla
/// en cualquier punto es inmediato (para ajustar cámaras a la pieza escaneada con millones de consultas).
public struct MeshDistanceField: DistanceField {
    public let center: SIMD3<Double>
    public let radius: Double
    let origin: SIMD3<Double>
    let cell: Double
    let n: SIMD3<Int>
    let values: [Float]

    public init?(_ mesh: TriangleMesh, resolution: Int = 200) {
        guard mesh.triangleCount > 0 else { return nil }
        let b = mesh.bounds, lo = SIMD3<Double>(b.min), hi = SIMD3<Double>(b.max), size = hi - lo
        let h = max(size.max() / Double(resolution), 1e-6), margin = 5
        let n = SIMD3(Int((size.x / h).rounded(.up)), Int((size.y / h).rounded(.up)), Int((size.z / h).rounded(.up))) &+ (2 * margin + 1)
        let origin = lo - h * Double(margin)
        cell = h
        self.n = n
        self.origin = origin
        center = (lo + hi) / 2
        radius = simd_length(size) / 2
        let p = mesh.positions.map { (SIMD3<Double>($0) - origin) / h } // en celdas
        let total = n.x * n.y * n.z, band = 2.5

        // Distancia exacta cerca de la superficie, por rebanadas en paralelo.
        let grid = UnsafeMutableBufferPointer<Float>.allocate(capacity: total)
        _ = grid.initialize(from: repeatElement(Float(1e6), count: total))
        defer { grid.deallocate() }
        nonisolated(unsafe) let g = grid
        let slab = 8, slabs = (n.z + slab - 1) / slab
        var bySlab = [[Int]](repeating: [], count: slabs)
        for t in 0..<mesh.triangleCount {
            let z = (0..<3).map { p[Int(mesh.indices[3 * t + $0])].z }
            let k0 = max(0, Int(z.min()! - band)), k1 = min(n.z - 1, Int(z.max()! + band) + 1)
            for s in (k0 / slab)...max(k0 / slab, k1 / slab) { bySlab[s].append(t) }
        }
        let lists = bySlab, indices = mesh.indices
        DispatchQueue.concurrentPerform(iterations: slabs) { s in
            for t in lists[s] {
                let a = p[Int(indices[3 * t])], b = p[Int(indices[3 * t + 1])], c = p[Int(indices[3 * t + 2])]
                let lo = simd_min(a, simd_min(b, c)) - band, hi = simd_max(a, simd_max(b, c)) + band
                for k in max(s * slab, Int(lo.z))...min(min(n.z - 1, (s + 1) * slab - 1), Int(hi.z) + 1) where k >= 0 {
                    for j in max(0, Int(lo.y))...min(n.y - 1, Int(hi.y) + 1) { for i in max(0, Int(lo.x))...min(n.x - 1, Int(hi.x) + 1) {
                        let d = Self.distance(SIMD3(Double(i), Double(j), Double(k)), a, b, c)
                        let at = (k * n.y + j) * n.x + i
                        if Float(d) < g[at] { g[at] = Float(d) }
                    } }
                }
            }
        }
        // Lejos basta con una aproximación: dos pasadas propagando desde la banda.
        let steps: [(Int, Int, Int, Float)] = (-1...0).flatMap { dk in (-1...1).flatMap { dj in (-1...1).compactMap { di -> (Int, Int, Int, Float)? in
            guard dk < 0 || dj < 0 || (dj == 0 && di < 0) else { return nil }
            return (di, dj, dk, Float(Double(di * di + dj * dj + dk * dk).squareRoot()))
        } } }
        for forward in [true, false] {
            for k0 in 0..<n.z { for j0 in 0..<n.y { for i0 in 0..<n.x {
                let i = forward ? i0 : n.x - 1 - i0, j = forward ? j0 : n.y - 1 - j0, k = forward ? k0 : n.z - 1 - k0
                let at = (k * n.y + j) * n.x + i
                if g[at] <= 2 { continue }
                var best = g[at]
                for (di, dj, dk, w) in steps {
                    let x = forward ? i + di : i - di, y = forward ? j + dj : j - dj, z = forward ? k + dk : k - dk
                    guard x >= 0, y >= 0, z >= 0, x < n.x, y < n.y, z < n.z else { continue }
                    best = min(best, g[(z * n.y + y) * n.x + x] + w)
                }
                g[at] = best
            } } }
        }
        // Dentro o fuera: cruces a lo largo de los tres ejes, por mayoría (un hueco pequeño no estropea una columna entera).
        let votes = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: total)
        _ = votes.initialize(from: repeatElement(0, count: total))
        defer { votes.deallocate() }
        nonisolated(unsafe) let vote = votes
        for axis in 0..<3 {
            let u = (axis + 1) % 3, v = (axis + 2) % 3
            var rows = [[Float]](repeating: [], count: n[u] * n[v])
            // Un pelo fuera de los nodos: un rayo justo por un vértice contaría dos veces.
            let du = 0.000371, dv = 0.000613
            for t in 0..<mesh.triangleCount {
                let a = p[Int(indices[3 * t])], b = p[Int(indices[3 * t + 1])], c = p[Int(indices[3 * t + 2])]
                let u0 = min(a[u], b[u], c[u]), u1 = max(a[u], b[u], c[u]), v0 = min(a[v], b[v], c[v]), v1 = max(a[v], b[v], c[v])
                let area = (b[u] - a[u]) * (c[v] - a[v]) - (b[v] - a[v]) * (c[u] - a[u])
                guard abs(area) > 1e-15 else { continue }
                let i0 = max(0, Int((u0 - du).rounded(.up))), i1 = min(n[u] - 1, Int((u1 - du).rounded(.down)))
                let j0 = max(0, Int((v0 - dv).rounded(.up))), j1 = min(n[v] - 1, Int((v1 - dv).rounded(.down)))
                guard i0 <= i1, j0 <= j1 else { continue }
                for i in i0...i1 { for j in j0...j1 {
                    let x = Double(i) + du, y = Double(j) + dv
                    let wb = ((x - a[u]) * (c[v] - a[v]) - (y - a[v]) * (c[u] - a[u])) / area
                    let wc = ((b[u] - a[u]) * (y - a[v]) - (b[v] - a[v]) * (x - a[u])) / area
                    guard wb >= 0, wc >= 0, wb + wc <= 1 else { continue }
                    rows[i * n[v] + j].append(Float(a[axis] + wb * (b[axis] - a[axis]) + wc * (c[axis] - a[axis])))
                } }
            }
            let crossings = rows
            DispatchQueue.concurrentPerform(iterations: n[u]) { i in
                for j in 0..<n[v] {
                    let row = crossings[i * n[v] + j].sorted()
                    guard row.count > 1 else { continue }
                    var k = 0
                    for w in 0..<n[axis] {
                        while k < row.count, row[k] <= Float(w) { k += 1 }
                        guard k % 2 == 1 else { continue }
                        var q = SIMD3<Int>.zero
                        q[axis] = w; q[u] = i; q[v] = j
                        // Cada eje recorre las columnas a su manera: dos hilos nunca tocan la misma celda.
                        vote[(q.z * n.y + q.y) * n.x + q.x] += 1
                    }
                }
            }
        }
        values = (0..<total).map { (vote[$0] >= 2 ? -g[$0] : g[$0]) * Float(h) }
    }

    public func value(_ p: SIMD3<Double>) -> Double {
        let q = (p - origin) / cell
        let top = SIMD3(Double(n.x - 1), Double(n.y - 1), Double(n.z - 1)) - 1e-6
        let c = simd_clamp(q, .zero, top)
        let i = Int(c.x), j = Int(c.y), k = Int(c.z)
        let f = c - SIMD3(Double(i), Double(j), Double(k))
        return values.withUnsafeBufferPointer { v in
            @inline(__always) func at(_ di: Int, _ dj: Int, _ dk: Int) -> Double { Double(v[((k + dk) * n.y + j + dj) * n.x + i + di]) }
            let x00 = at(0, 0, 0) * (1 - f.x) + at(1, 0, 0) * f.x, x10 = at(0, 1, 0) * (1 - f.x) + at(1, 1, 0) * f.x
            let x01 = at(0, 0, 1) * (1 - f.x) + at(1, 0, 1) * f.x, x11 = at(0, 1, 1) * (1 - f.x) + at(1, 1, 1) * f.x
            let d = (x00 * (1 - f.y) + x10 * f.y) * (1 - f.z) + (x01 * (1 - f.y) + x11 * f.y) * f.z
            // Fuera de la rejilla, lo que falta hasta ella.
            return d + simd_distance(q, c) * cell
        }
    }

    /// Distancia de un punto a un triángulo.
    static func distance(_ p: SIMD3<Double>, _ a: SIMD3<Double>, _ b: SIMD3<Double>, _ c: SIMD3<Double>) -> Double {
        let ab = b - a, ac = c - a, ap = p - a
        let d1 = simd_dot(ab, ap), d2 = simd_dot(ac, ap)
        if d1 <= 0, d2 <= 0 { return simd_length(ap) }
        let bp = p - b, d3 = simd_dot(ab, bp), d4 = simd_dot(ac, bp)
        if d3 >= 0, d4 <= d3 { return simd_length(bp) }
        let vc = d1 * d4 - d3 * d2
        if vc <= 0, d1 >= 0, d3 <= 0 { return simd_length(ap - ab * (d1 / max(d1 - d3, 1e-300))) }
        let cp = p - c, d5 = simd_dot(ab, cp), d6 = simd_dot(ac, cp)
        if d6 >= 0, d5 <= d6 { return simd_length(cp) }
        let vb = d5 * d2 - d1 * d6
        if vb <= 0, d2 >= 0, d6 <= 0 { return simd_length(ap - ac * (d2 / max(d2 - d6, 1e-300))) }
        let va = d3 * d6 - d5 * d4
        if va <= 0, d4 - d3 >= 0, d5 - d6 >= 0 { return simd_length(bp - (c - b) * ((d4 - d3) / max((d4 - d3) + (d5 - d6), 1e-300))) }
        let s = 1 / max(va + vb + vc, 1e-300)
        return simd_length(ap - ab * (vb * s) - ac * (vc * s))
    }
}
