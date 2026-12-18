import Foundation
import simd
import Testing
@testable import ScanCore

@Suite("Diagnóstico de malla: huecos, piezas sueltas y rasgos")
struct MeshDiagnosticsTests {
    // MARK: - Mallas de prueba

    /// Caja subdividida en celdas de `cell` (mm), normales hacia fuera.
    static func gridBox(size: SIMD3<Double>, cell: Double = 2, noise: Double = 0, rng: inout SystemRandomNumberGenerator) -> TriangleMesh {
        var positions: [SIMD3<Float>] = []
        var indices: [UInt32] = []
        let h = size / 2
        // (normal, eje u, eje v) de cada cara; u × v = normal → triángulos con la normal hacia fuera.
        let faces: [(SIMD3<Double>, SIMD3<Double>, SIMD3<Double>)] = [
            ([1, 0, 0], [0, 1, 0], [0, 0, 1]), ([-1, 0, 0], [0, 0, 1], [0, 1, 0]),
            ([0, 1, 0], [0, 0, 1], [1, 0, 0]), ([0, -1, 0], [1, 0, 0], [0, 0, 1]),
            ([0, 0, 1], [1, 0, 0], [0, 1, 0]), ([0, 0, -1], [0, 1, 0], [1, 0, 0]),
        ]
        for (nrm, u, v) in faces {
            let du = simd_dot(simd_abs(u), size), dv = simd_dot(simd_abs(v), size)
            let nu = max(1, Int((du / cell).rounded())), nv = max(1, Int((dv / cell).rounded()))
            let origin = nrm * simd_dot(simd_abs(nrm), h) - u * simd_dot(simd_abs(u), h) - v * simd_dot(simd_abs(v), h)
            let base = UInt32(positions.count)
            for j in 0...nv {
                for i in 0...nu {
                    var q = origin + u * (du * Double(i) / Double(nu)) + v * (dv * Double(j) / Double(nv))
                    q += SIMD3(Double.random(in: -noise...max(noise, 0), using: &rng), Double.random(in: -noise...max(noise, 0), using: &rng),
                               Double.random(in: -noise...max(noise, 0), using: &rng))
                    positions.append(SIMD3<Float>(q))
                }
            }
            let stride = UInt32(nu + 1)
            for j in 0..<UInt32(nv) {
                for i in 0..<UInt32(nu) {
                    let a = base + j * stride + i, b = a + 1, c = a + stride, d = c + 1
                    indices += [a, b, d, a, d, c]
                }
            }
        }
        return TriangleMesh(positions: positions, indices: indices)
    }

    /// Superficie cilíndrica de eje z. `inward = true` → normales hacia el eje (pared de un agujero).
    static func cylinder(center: SIMD2<Double>, radius: Double, z0: Double, z1: Double, segments: Int = 48, rings: Int = 10,
                         inward: Bool, noise: Double = 0, rng: inout SystemRandomNumberGenerator) -> TriangleMesh {
        var positions: [SIMD3<Float>] = []
        var indices: [UInt32] = []
        for r in 0...rings {
            let z = z0 + (z1 - z0) * Double(r) / Double(rings)
            for s in 0..<segments {
                let a = 2 * Double.pi * Double(s) / Double(segments)
                let nz = Double.random(in: -noise...max(noise, 0), using: &rng)
                positions.append(SIMD3<Float>(SIMD3(center.x + (radius + nz) * cos(a), center.y + (radius + nz) * sin(a), z)))
            }
        }
        let seg = UInt32(segments)
        for r in 0..<UInt32(rings) {
            for s in 0..<seg {
                let a = r * seg + s, b = r * seg + (s + 1) % seg, c = a + seg, d = b + seg
                indices += inward ? [a, c, d, a, d, b] : [a, b, d, a, d, c]
            }
        }
        return TriangleMesh(positions: positions, indices: indices)
    }

    static func merge(_ meshes: [TriangleMesh]) -> TriangleMesh {
        var out = TriangleMesh(positions: [], indices: [])
        for m in meshes {
            let base = UInt32(out.positions.count)
            out.positions += m.positions
            out.indices += m.indices.map { $0 + base }
        }
        return out
    }

    // MARK: - Topología

    @Test func closedCubeIsWatertightWithExactVolume() {
        let a = MeshAnalyzer.analyze(TestSupport.cube(side: 10))
        #expect(a.isWatertight)
        #expect(a.holes.isEmpty)
        #expect(abs((a.volume ?? 0) - 1000) < 1e-3)
        #expect(abs(a.surfaceArea - 600) < 1e-3)
        #expect(a.components.count == 1)
    }

    @Test func missingFaceIsReportedAsOutwardHole() {
        var cube = TestSupport.cube(side: 10)
        cube.indices.removeSubrange(6..<12) // cara z = +h
        let a = MeshAnalyzer.analyze(cube)
        #expect(!a.isWatertight && a.volume == nil)
        #expect(a.holes.count == 1)
        let h = a.holes[0]
        #expect(h.id == "H1" && h.edgeCount == 4)
        #expect(abs(h.perimeter - 40) < 1e-4)
        #expect(abs(h.area - 100) < 1e-3)
        #expect(simd_distance(h.normal.simd, [0, 0, 1]) < 1e-6)
        #expect(abs(h.centroid.z - 5) < 1e-4)
    }

    @Test func duplicatedSeamVerticesAreWelded() {
        let cube = TestSupport.cube(side: 10)
        var split = TriangleMesh(positions: [], indices: [])
        for t in 0..<cube.triangleCount { // cada triángulo con sus propios vértices, como un OBJ con costuras
            let (a, b, c) = cube.triangle(t)
            let base = UInt32(split.positions.count)
            split.positions += [a, b, c]
            split.indices += [base, base + 1, base + 2]
        }
        let a = MeshAnalyzer.analyze(split)
        #expect(a.isWatertight)
        #expect(a.weldedVertexCount == 8)
    }

    @Test func smallDetachedPieceIsAFloater() {
        var small = TestSupport.cube(side: 1)
        small.positions = small.positions.map { $0 + SIMD3(30, 0, 0) }
        let a = MeshAnalyzer.analyze(Self.merge([TestSupport.cube(side: 10), small]))
        #expect(a.components.count == 2)
        #expect(a.components[0].isMain && !a.components[0].isFloater)
        #expect(a.components[1].isFloater && a.components[1].id == "K2")
    }

    // MARK: - Rasgos

    @Test func detectsBoxFacesHoleAndBossWithNoise() {
        var rng = SystemRandomNumberGenerator()
        let box = Self.gridBox(size: [40, 30, 20], noise: 0.03, rng: &rng)
        let hole = Self.cylinder(center: [-8, 0], radius: 4, z0: -10, z1: 10, inward: true, noise: 0.03, rng: &rng)
        let boss = Self.cylinder(center: [10, 4], radius: 6, z0: 10, z1: 22, inward: false, noise: 0.03, rng: &rng)
        let f = FeatureExtractor.extract(Self.merge([box, hole, boss]))

        #expect(f.planes.count == 6)
        let expected: [(SIMD3<Double>, Double)] = [([0, 0, 1], 1200), ([0, 0, -1], 1200), ([1, 0, 0], 600), ([-1, 0, 0], 600),
                                                   ([0, 1, 0], 800), ([0, -1, 0], 800)]
        for (n, area) in expected {
            let match = f.planes.first { simd_dot($0.normal.simd, n) > 0.999 }
            #expect(match != nil, "falta la cara \(n)")
            if let match { #expect(abs(match.area / area - 1) < 0.05) ; #expect(match.flatnessRMS < 0.05) }
        }
        let top = f.planes.first { $0.normal.z > 0.99 }!, bottom = f.planes.first { $0.normal.z < -0.99 }!
        #expect(abs((FeatureExtractor.distance(between: top, and: bottom) ?? 0) - 20) < 0.05)

        #expect(f.cylinders.count == 2)
        let h = f.cylinders.first { $0.isHole }, b = f.cylinders.first { !$0.isHole }
        #expect(abs((h?.diameter ?? 0) - 8) < 0.05)
        #expect(abs((b?.diameter ?? 0) - 12) < 0.05)
        #expect(abs(abs(h?.axis.z ?? 0) - 1) < 1e-3)
        #expect(abs((h?.length ?? 0) - 20) < 0.1)
        #expect((h?.arcCoverage ?? 0) > 0.95)
    }

    @Test func idsAreStableAcrossRuns() {
        var rng = SystemRandomNumberGenerator()
        let mesh = Self.merge([Self.gridBox(size: [40, 30, 20], rng: &rng),
                               Self.cylinder(center: [0, 0], radius: 4, z0: -10, z1: 10, inward: true, rng: &rng)])
        let a = FeatureExtractor.extract(mesh), b = FeatureExtractor.extract(mesh)
        #expect(a == b)
    }
}
