import Foundation
import simd

/// Intersección rayo–malla con BVH. Se usa para elegir los 2 puntos de calibración en el visor
/// y para comparar miles de rayos de profundidad LiDAR con la malla reconstruida.
public final class RayMesh: Sendable {
    public struct Hit: Sendable, Equatable {
        /// Parámetro del rayo: `punto = origen + distancia × dirección` (en unidades de `direction`).
        public var distance: Float
        public var point: SIMD3<Float>
        public var triangle: Int
    }

    private struct Node: Sendable {
        var lo: SIMD3<Float>
        var hi: SIMD3<Float>
        /// Hoja: primer triángulo en `order`; interno: índice del hijo izquierdo (el derecho es `left + 1`).
        var start: Int32
        /// > 0 en hojas.
        var count: Int32
    }

    public let mesh: TriangleMesh
    private let nodes: [Node]
    private let order: [Int32]
    private static let leafSize = 4

    public init(mesh: TriangleMesh) {
        self.mesh = mesh
        let n = mesh.triangleCount
        var triLo = [SIMD3<Float>](repeating: .zero, count: n)
        var triHi = [SIMD3<Float>](repeating: .zero, count: n)
        var centroids = [SIMD3<Float>](repeating: .zero, count: n)
        for t in 0..<n {
            let (a, b, c) = mesh.triangle(t)
            triLo[t] = simd_min(a, simd_min(b, c))
            triHi[t] = simd_max(a, simd_max(b, c))
            centroids[t] = (a + b + c) / 3
        }
        var order = (0..<n).map { Int32($0) }
        var nodes: [Node] = []
        nodes.reserveCapacity(max(1, 2 * n / Self.leafSize + 1))

        if n == 0 {
            nodes.append(Node(lo: .zero, hi: .zero, start: 0, count: 0))
        } else {
            nodes.append(Node(lo: .zero, hi: .zero, start: 0, count: 0))
            // Construcción iterativa: (nodo, inicio, fin).
            var stack: [(Int, Int, Int)] = [(0, 0, n)]
            while let (nodeIndex, start, end) = stack.popLast() {
                var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
                var hi = -lo
                var cLo = lo, cHi = hi
                for k in start..<end {
                    let t = Int(order[k])
                    lo = simd_min(lo, triLo[t]); hi = simd_max(hi, triHi[t])
                    cLo = simd_min(cLo, centroids[t]); cHi = simd_max(cHi, centroids[t])
                }
                let extent = cHi - cLo
                let axis = extent.x > extent.y ? (extent.x > extent.z ? 0 : 2) : (extent.y > extent.z ? 1 : 2)
                if end - start <= Self.leafSize || extent[axis] <= 0 {
                    nodes[nodeIndex] = Node(lo: lo, hi: hi, start: Int32(start), count: Int32(end - start))
                    continue
                }
                // Partición por el punto medio espacial; si queda un lado vacío, por mediana.
                let split = (cLo[axis] + cHi[axis]) / 2
                var mid = start
                for k in start..<end where centroids[Int(order[k])][axis] < split {
                    order.swapAt(k, mid)
                    mid += 1
                }
                if mid == start || mid == end {
                    order[start..<end].sort { centroids[Int($0)][axis] < centroids[Int($1)][axis] }
                    mid = (start + end) / 2
                }
                let left = nodes.count
                nodes.append(Node(lo: .zero, hi: .zero, start: 0, count: 0))
                nodes.append(Node(lo: .zero, hi: .zero, start: 0, count: 0))
                nodes[nodeIndex] = Node(lo: lo, hi: hi, start: Int32(left), count: 0)
                stack.append((left, start, mid))
                stack.append((left + 1, mid, end))
            }
        }
        self.nodes = nodes
        self.order = order
    }

    /// Intersección más cercana con `distance` en `[minDistance, maxDistance]`. Doble cara.
    public func intersect(origin: SIMD3<Float>, direction: SIMD3<Float>,
                          minDistance: Float = 1e-6, maxDistance: Float = .greatestFiniteMagnitude) -> Hit? {
        guard mesh.triangleCount > 0 else { return nil }
        // Evita 0 × ∞ = NaN en el test de cajas cuando una componente de la dirección es 0.
        func safeInverse(_ x: Float) -> Float { 1 / (x == 0 ? Float.leastNormalMagnitude : x) }
        let invDir = SIMD3<Float>(safeInverse(direction.x), safeInverse(direction.y), safeInverse(direction.z))
        var best: Hit?
        var closest = maxDistance
        var stack: [Int32] = [0]
        stack.reserveCapacity(64)
        while let top = stack.popLast() {
            let node = nodes[Int(top)]
            guard Self.slab(node.lo, node.hi, origin, invDir, closest) else { continue }
            if node.count > 0 {
                for k in Int(node.start)..<Int(node.start + node.count) {
                    let t = Int(order[k])
                    let (a, b, c) = mesh.triangle(t)
                    if let d = Self.mollerTrumbore(origin, direction, a, b, c), d >= minDistance, d < closest {
                        closest = d
                        best = Hit(distance: d, point: origin + d * direction, triangle: t)
                    }
                }
            } else {
                stack.append(node.start)
                stack.append(node.start + 1)
            }
        }
        return best
    }

    @inline(__always)
    private static func slab(_ lo: SIMD3<Float>, _ hi: SIMD3<Float>, _ o: SIMD3<Float>, _ inv: SIMD3<Float>, _ tMax: Float) -> Bool {
        let t0 = (lo - o) * inv
        let t1 = (hi - o) * inv
        let tNear = simd_reduce_max(simd_min(t0, t1))
        let tFar = simd_reduce_min(simd_max(t0, t1))
        return tNear <= tFar && tFar >= 0 && tNear <= tMax
    }

    @inline(__always)
    private static func mollerTrumbore(_ o: SIMD3<Float>, _ d: SIMD3<Float>,
                                       _ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>) -> Float? {
        let e1 = b - a, e2 = c - a
        let p = simd_cross(d, e2)
        let det = simd_dot(e1, p)
        if abs(det) < 1e-12 { return nil }
        let inv = 1 / det
        let s = o - a
        let u = simd_dot(s, p) * inv
        if u < 0 || u > 1 { return nil }
        let q = simd_cross(s, e1)
        let v = simd_dot(d, q) * inv
        if v < 0 || u + v > 1 { return nil }
        let t = simd_dot(e2, q) * inv
        return t > 0 ? t : nil
    }
}
