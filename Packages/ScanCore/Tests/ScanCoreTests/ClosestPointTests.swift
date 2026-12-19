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
}
