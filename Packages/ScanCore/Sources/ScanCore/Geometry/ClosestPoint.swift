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
    let cells: [SIMD3<Int32>: [Int32]]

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
        let size = cell ?? max(2 * mean, extent / 400, 1e-9)
        self.cell = size
        self.origin = positions.isEmpty ? .zero : lo
        var grid: [SIMD3<Int32>: [Int32]] = [:]
        for t in 0..<n {
            let a = positions[Int(indices[3 * t])], b = positions[Int(indices[3 * t + 1])], c = positions[Int(indices[3 * t + 2])]
            let k0 = Self.key(simd_min(a, simd_min(b, c)), origin: lo, cell: size)
            let k1 = Self.key(simd_max(a, simd_max(b, c)), origin: lo, cell: size)
            for x in k0.x...k1.x { for y in k0.y...k1.y { for z in k0.z...k1.z {
                grid[SIMD3(x, y, z), default: []].append(Int32(t))
            } } }
        }
        self.cells = grid
    }

    static func key(_ p: SIMD3<Double>, origin: SIMD3<Double>, cell: Double) -> SIMD3<Int32> {
        let q = (p - origin) / cell
        return SIMD3(Int32(q.x.rounded(.down)), Int32(q.y.rounded(.down)), Int32(q.z.rounded(.down)))
    }

    /// El punto de la malla más cercano a `p` a menos de `maxDistance`, o `nil`.
    public func closest(to p: SIMD3<Double>, maxDistance: Double) -> Hit? {
        let center = Self.key(p, origin: origin, cell: cell)
        let rings = Int32(min(64, (maxDistance / cell).rounded(.up) + 1))
        var best: Hit?
        var seen = Set<Int32>()
        for r in 0...rings {
            // Con un punto ya encontrado más cerca que lo que queda por mirar, no hace falta seguir.
            if let best, best.distance < Double(r - 1) * cell { break }
            for x in -r...r { for y in -r...r { for z in -r...r where max(abs(x), abs(y), abs(z)) == r {
                guard let list = cells[center &+ SIMD3(x, y, z)] else { continue }
                for t in list where seen.insert(t).inserted {
                    let i = Int(t) * 3
                    let q = Self.closestOnTriangle(p, positions[Int(indices[i])], positions[Int(indices[i + 1])], positions[Int(indices[i + 2])])
                    let d = simd_distance(p, q)
                    if d <= maxDistance, d < (best?.distance ?? .infinity) { best = Hit(point: q, distance: d, triangle: Int(t)) }
                }
            } } }
        }
        return best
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
