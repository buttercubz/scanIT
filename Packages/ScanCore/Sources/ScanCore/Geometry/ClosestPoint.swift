import Foundation
import simd

/// Punto más cercano de una malla a un punto cualquiera (rejilla de triángulos). Sirve para llevar una malla encima de
/// otra casi igual: la textura de las fotos sobre la pieza que se imprime, para que todas las vistas enseñen la misma
/// superficie.
public struct ClosestPointGrid: Sendable {
    public struct Hit: Sendable, Equatable {
        public var point: SIMD3<Double>
        public var distance: Double
        public var triangle: Int
    }

    let positions: [SIMD3<Double>]
    let indices: [UInt32]
    let cell: Double
    let origin: SIMD3<Double>
    /// Celdas por eje. Los triángulos de la celda `i` son `items[starts[i]..<starts[i + 1]]`: seguidos en memoria y sin diccionario
    /// (se consulta millones de veces al pintar una pieza).
    let size: SIMD3<Int32>
    let starts: [Int32]
    let items: [Int32]

    /// `cell`: lado de la rejilla; por defecto, el doble de la arista media.
    public init(positions: [SIMD3<Double>], indices: [UInt32], cell: Double? = nil) {
        self.positions = positions
        self.indices = indices
        var edge = 0.0, counted = 0
        let n = indices.count / 3
        for t in stride(from: 0, to: n, by: max(1, n / 2000)) {
            edge += simd_distance(positions[Int(indices[3 * t])], positions[Int(indices[3 * t + 1])])
            counted += 1
        }
        let mean = edge / Double(max(1, counted))
        let lo = positions.reduce(SIMD3<Double>(repeating: .infinity)) { simd_min($0, $1) }
        let hi = positions.reduce(SIMD3<Double>(repeating: -.infinity)) { simd_max($0, $1) }
        let extent = positions.isEmpty ? 1 : max(simd_reduce_max(hi - lo), 1e-9)
        var side = cell ?? max(2 * mean, extent / 400, 1e-9)
        let origin = positions.isEmpty ? SIMD3<Double>.zero : lo
        func count(_ side: Double) -> SIMD3<Int32> { positions.isEmpty ? SIMD3(repeating: 1) : Self.key(hi, origin: origin, cell: side) &+ 1 }
        // Tope de memoria (16 MB): una pieza enorme con triángulos diminutos usa celdas algo mayores.
        while Double(count(side).x) * Double(count(side).y) * Double(count(side).z) > 4_000_000 { side *= 1.25 }
        let size = count(side)
        (self.cell, self.origin, self.size) = (side, origin, size)

        func eachCell(_ t: Int, _ body: (Int) -> Void) {
            let a = positions[Int(indices[3 * t])], b = positions[Int(indices[3 * t + 1])], c = positions[Int(indices[3 * t + 2])]
            let k0 = Self.key(simd_min(a, simd_min(b, c)), origin: origin, cell: side), k1 = Self.key(simd_max(a, simd_max(b, c)), origin: origin, cell: side)
            for x in k0.x...k1.x { for y in k0.y...k1.y { for z in k0.z...k1.z { body((Int(x) * Int(size.y) + Int(y)) * Int(size.z) + Int(z)) } } }
        }
        var starts = [Int32](repeating: 0, count: Int(size.x) * Int(size.y) * Int(size.z) + 1)
        for t in 0..<n { eachCell(t) { starts[$0 + 1] += 1 } }
        for i in 1..<starts.count { starts[i] += starts[i - 1] }
        var items = [Int32](repeating: 0, count: Int(starts[starts.count - 1])), next = starts
        for t in 0..<n { eachCell(t) { items[Int(next[$0])] = Int32(t); next[$0] += 1 } }
        (self.starts, self.items) = (starts, items)
    }

    static func key(_ p: SIMD3<Double>, origin: SIMD3<Double>, cell: Double) -> SIMD3<Int32> {
        let q = simd_clamp((p - origin) / cell, SIMD3(repeating: -1e9), SIMD3(repeating: 1e9))
        return SIMD3(Int32(q.x.rounded(.down)), Int32(q.y.rounded(.down)), Int32(q.z.rounded(.down)))
    }

    /// El punto de la malla más cercano a `p` a menos de `maxDistance`, o `nil`.
    public func closest(to p: SIMD3<Double>, maxDistance: Double) -> Hit? {
        guard !items.isEmpty else { return nil }
        let center = Self.key(p, origin: origin, cell: cell), last = size &- 1
        let rings = Int32(min(64, (maxDistance / cell).rounded(.up) + 1))
        let local = (p - origin) / cell
        var best = maxDistance, bestTriangle = -1, bestPoint = SIMD3<Double>.zero
        return positions.withUnsafeBufferPointer { positions in indices.withUnsafeBufferPointer { indices in
            starts.withUnsafeBufferPointer { starts in items.withUnsafeBufferPointer { items in
                func visit(_ x: Int32, _ y: Int32, _ z: Int32) {
                    let i = (Int(x) * Int(size.y) + Int(y)) * Int(size.z) + Int(z), from = Int(starts[i]), to = Int(starts[i + 1])
                    guard from < to else { return }
                    // Una celda más lejos que lo ya encontrado no puede mejorar nada.
                    let low = SIMD3<Double>(Double(x), Double(y), Double(z))
                    let gap = simd_max(simd_max(low - local, local - low - 1), .zero)
                    guard simd_length_squared(gap) * cell * cell <= best * best * (1 + 1e-9) + 1e-18 else { return }
                    for k in from..<to {
                        let t = Int(items[k])
                        let q = Self.closestOnTriangle(p, positions[Int(indices[3 * t])], positions[Int(indices[3 * t + 1])], positions[Int(indices[3 * t + 2])])
                        let d = simd_distance(p, q)
                        if d < best || (bestTriangle < 0 && d <= maxDistance) { (best, bestTriangle, bestPoint) = (d, t, q) }
                    }
                }
                for r in 0...rings {
                    // Con un punto ya encontrado más cerca que lo que queda por mirar, no hace falta seguir.
                    if bestTriangle >= 0, best < Double(r - 1) * cell { break }
                    let lo = center &- r, hi = center &+ r
                    let (x0, x1) = (max(lo.x, 0), min(hi.x, last.x)), (y0, y1) = (max(lo.y, 0), min(hi.y, last.y)), (z0, z1) = (max(lo.z, 0), min(hi.z, last.z))
                    if x0 <= x1, y0 <= y1, z0 <= z1 {
                        for x in x0...x1 { for y in y0...y1 {
                            if x == lo.x || x == hi.x || y == lo.y || y == hi.y {
                                for z in z0...z1 { visit(x, y, z) }
                            } else {
                                if lo.z >= 0, lo.z <= last.z { visit(x, y, lo.z) }
                                if hi.z >= 0, hi.z <= last.z { visit(x, y, hi.z) }
                            }
                        } }
                    }
                    // Ya se ha mirado toda la rejilla.
                    if lo.x <= 0, lo.y <= 0, lo.z <= 0, hi.x >= last.x, hi.y >= last.y, hi.z >= last.z { break }
                }
                return bestTriangle < 0 ? nil : Hit(point: bestPoint, distance: best, triangle: bestTriangle)
            } }
        } }
    }

    /// Punto más cercano de un triángulo (Ericson, «Real-Time Collision Detection», 5.1.5).
    public static func closestOnTriangle(_ p: SIMD3<Double>, _ a: SIMD3<Double>, _ b: SIMD3<Double>, _ c: SIMD3<Double>) -> SIMD3<Double> {
        let ab = b - a, ac = c - a, ap = p - a
        let d1 = simd_dot(ab, ap), d2 = simd_dot(ac, ap)
        if d1 <= 0 && d2 <= 0 { return a }
        let bp = p - b
        let d3 = simd_dot(ab, bp), d4 = simd_dot(ac, bp)
        if d3 >= 0 && d4 <= d3 { return b }
        let vc = d1 * d4 - d3 * d2
        if vc <= 0 && d1 >= 0 && d3 <= 0 { return a + ab * (d1 / (d1 - d3)) }
        let cp = p - c
        let d5 = simd_dot(ab, cp), d6 = simd_dot(ac, cp)
        if d6 >= 0 && d5 <= d6 { return c }
        let vb = d5 * d2 - d1 * d6
        if vb <= 0 && d2 >= 0 && d6 <= 0 { return a + ac * (d2 / (d2 - d6)) }
        let va = d3 * d6 - d5 * d4
        if va <= 0 && (d4 - d3) >= 0 && (d5 - d6) >= 0 { return b + (c - b) * ((d4 - d3) / ((d4 - d3) + (d5 - d6))) }
        let denom = 1 / (va + vb + vc)
        return a + ab * (vb * denom) + ac * (vc * denom)
    }
}
