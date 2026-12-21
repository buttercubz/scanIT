import Foundation
import simd
import Testing
@testable import ScanCore

@Suite("Punto más cercano de una malla")
struct ClosestPointTests {
    @Test func matchesBruteForceOnASphere() throws {
        // Esfera de radio 10 (rejilla de latitud/longitud).
        var p: [SIMD3<Double>] = [], idx: [UInt32] = []
        let rings = 24, seg = 48
        for i in 0...rings { for j in 0..<seg {
            let th = Double(i) / Double(rings) * .pi, ph = Double(j) / Double(seg) * 2 * .pi
            p.append(SIMD3(sin(th) * cos(ph), cos(th), sin(th) * sin(ph)) * 10)
        } }
        for i in 0..<rings { for j in 0..<seg {
            let a = UInt32(i * seg + j), b = UInt32(i * seg + (j + 1) % seg), c = a + UInt32(seg), d = b + UInt32(seg)
            idx += [a, c, b, b, c, d]
        } }
        let grid = ClosestPointGrid(positions: p, indices: idx)
        var seed: UInt64 = 3
        func r() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double(seed >> 11) / Double(1 << 53) * 2 - 1 }
        for _ in 0..<200 {
            let q = SIMD3(r(), r(), r()) * 13
            var best = Double.infinity
            for t in 0..<(idx.count / 3) {
                let x = ClosestPointGrid.closestOnTriangle(q, p[Int(idx[3 * t])], p[Int(idx[3 * t + 1])], p[Int(idx[3 * t + 2])])
                best = min(best, simd_distance(q, x))
            }
            let hit = grid.closest(to: q, maxDistance: 30)
            #expect(abs((hit?.distance ?? .infinity) - best) < 1e-9)
        }
        // Más lejos del límite: nada.
        #expect(grid.closest(to: [0, 0, 30], maxDistance: 5) == nil)
    }

    /// La rejilla da lo mismo que mirar todos los triángulos, también desde lejos, desde dentro y con triángulos enormes o diminutos.
    @Test func sameAsLookingAtEveryTriangle() {
        var g = SystemRandomNumberGenerator()
        func r(_ s: Double) -> SIMD3<Double> { SIMD3(.random(in: -s...s, using: &g), .random(in: -s...s, using: &g), .random(in: -s...s, using: &g)) }
        for (count, size) in [(1, 5.0), (40, 60.0), (900, 1.5), (300, 12.0)] {
            var positions: [SIMD3<Double>] = []
            for _ in 0..<count { let c = r(20) * SIMD3(1, 0.3, 2); positions += [c + r(size), c + r(size), c + r(size)] }
            let indices = (0..<UInt32(positions.count)).map { $0 }, grid = ClosestPointGrid(positions: positions, indices: indices)
            for limit in [0.5, 6, 200.0] {
                for _ in 0..<60 {
                    let p = r(45)
                    let all = (0..<count).map { t in simd_distance(p, ClosestPointGrid.closestOnTriangle(p, positions[3 * t], positions[3 * t + 1], positions[3 * t + 2])) }
                    let truth = all.min()!, hit = grid.closest(to: p, maxDistance: limit)
                    // Más allá de 64 celdas no busca (como antes).
                    if truth > limit || truth > 62 * grid.cell { continue }
                    #expect(abs((hit?.distance ?? .infinity) - truth) < 1e-9, "\(count) triángulos, límite \(limit)")
                    if let hit { #expect(abs(all[hit.triangle] - truth) < 1e-9 && abs(simd_distance(p, hit.point) - truth) < 1e-9) }
                }
            }
        }
        #expect(ClosestPointGrid(positions: [], indices: []).closest(to: .zero, maxDistance: 9) == nil)
    }
}
