import Foundation
import simd
import Testing
@testable import ScanCore

@Suite("Piezas de revolución: abolladuras")
struct RevolutionFitTests {
    /// Tubo (sin tapas) de eje Z: `radius(θ, z)` da el radio de cada vértice. 72 × 60 vértices.
    static func tube(height: Double = 60, segments: Int = 72, rings: Int = 60, radius: (Double, Double) -> Double) -> TriangleMesh {
        var p: [SIMD3<Float>] = [], idx: [UInt32] = []
        for j in 0..<rings {
            let z = height * Double(j) / Double(rings - 1)
            for i in 0..<segments {
                let a = 2 * Double.pi * Double(i) / Double(segments)
                let r = radius(a, z)
                p.append(SIMD3<Float>(Float(r * cos(a)), Float(r * sin(a)), Float(z)))
            }
        }
        for j in 0..<(rings - 1) { for i in 0..<segments {
            let a = UInt32(j * segments + i), b = UInt32(j * segments + (i + 1) % segments)
            let c = a + UInt32(segments), d = b + UInt32(segments)
            idx += [a, b, d, a, d, c]
        } }
        return TriangleMesh(positions: p, indices: idx)
    }

    @Test func dentedCanIsRoundAgain() throws {
        // Lata de Ø40 con una abolladura de 2,5 mm hacia dentro (un sexto de la vuelta, de z = 20 a 35).
        let dent: (Double, Double) -> Double = { a, z in
            let inDent = a < .pi / 3 && z > 20 && z < 35
            return 20 - (inDent ? 2.5 * sin(3 * a) * sin((z - 20) / 15 * .pi) : 0)
        }
        let mesh = Self.tube(radius: dent)
        let (fixed, report) = RevolutionFit.apply(mesh)
        let r = try #require(report)
        #expect(r.circularFraction > 0.9)
        #expect(abs(r.medianDiameter - 40) < 0.1)
        #expect(r.maxCorrection > 2 && r.maxCorrection < 2.6)
        let worst = fixed.positions.map { abs(Double(simd_length(SIMD2($0.x, $0.y))) - 20) }.max()!
        #expect(worst < 0.15, "queda a \(worst) mm del círculo")
    }

    @Test func profileIsKeptNotFlattened() throws {
        // Cono (Ø40 → Ø20) con un escalón: el perfil se respeta, solo se corrige la redondez.
        let mesh = Self.tube { a, z in (z < 30 ? 20 - z / 3 : 10) + (a < 0.5 && z > 5 && z < 25 ? -1 : 0) }
        let (fixed, report) = RevolutionFit.apply(mesh)
        #expect(report != nil)
        for q in fixed.positions where q.z > 32 { #expect(abs(Double(simd_length(SIMD2(q.x, q.y))) - 10) < 0.15) }
        let mid = fixed.positions.filter { abs($0.z - 15) < 0.6 }.map { Double(simd_length(SIMD2($0.x, $0.y))) }
        #expect(mid.allSatisfy { abs($0 - 15) < 0.4 })
    }

    @Test func polygonsAndBoxesAreNotRounded() {
        // Prisma hexagonal y caja: sus esquinas sobresalen del círculo; no son abolladuras.
        let hex = Self.tube { a, _ in
            let sector = (a.truncatingRemainder(dividingBy: .pi / 3)) - .pi / 6
            return 20 / cos(sector)
        }
        #expect(RevolutionFit.apply(hex).report == nil)
        #expect((RevolutionFit.detect(hex)?.circularFraction ?? 0) < 0.1)
        let box = Self.tube { a, _ in 20 / max(abs(cos(a)), abs(sin(a))) }
        #expect(RevolutionFit.apply(box).report == nil)
        #expect(RevolutionFit.apply(box, force: true).report == nil)
    }
}
