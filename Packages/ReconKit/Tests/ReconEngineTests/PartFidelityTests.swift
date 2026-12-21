import Foundation
import simd
import Testing
@testable import ReconEngine
@testable import ScanCore

/// Fidelity to the photos and wall thickness: what the AI uses to measure the part against the real one.
@Suite("Fidelity to the photos")
struct PartFidelityTests {
    /// Two parallel sheets of 20 × 20 mm (z = 0 facing down, z = gap facing up): a "wall" of `gap` mm.
    static func sandwich(gap: Float, steps: Int = 10) -> TriangleMesh {
        var p: [SIMD3<Float>] = [], idx: [UInt32] = []
        for (sheet, z) in [(0, Float(0)), (1, gap)] {
            let base = UInt32(p.count)
            for j in 0...steps { for i in 0...steps {
                p.append([Float(i) * 20 / Float(steps) - 10, Float(j) * 20 / Float(steps) - 10, z])
            } }
            let row = UInt32(steps + 1)
            for j in 0..<UInt32(steps) { for i in 0..<UInt32(steps) {
                let a = base + j * row + i, b = a + 1, c = a + row, d = c + 1
                // Top: counterclockwise seen from +z (normal +z); bottom, the reverse.
                idx += sheet == 1 ? [a, b, d, a, d, c] : [a, d, b, a, c, d]
            } }
        }
        return TriangleMesh(positions: p, indices: idx)
    }

    @Test func wallThicknessIsTheDistanceToTheOtherFace() {
        let mesh = Self.sandwich(gap: 1.2)
        let t = PartFidelity.wallThickness(mesh)
        let interior = mesh.positions.indices.filter { abs(mesh.positions[$0].x) < 8 && abs(mesh.positions[$0].y) < 8 }
        #expect(interior.allSatisfy { abs(t[$0] - 1.2) < 0.03 }, "thickness of a 1.2 mm wall")
    }

    @Test func meshSilhouetteHasNoHolesWhenFrontAndBackOverlap() throws {
        // Camera at 100 mm looking at the sheet head-on (+z, OpenCV convention): the two faces are seen with opposite
        // orientations, and before they canceled out when filling the silhouette.
        let camera = PartCamera(shotIndex: 1, center: [0, 0, -100], rotation: matrix_identity_double3x3,
                                fx: 500, fy: 500, cx: 200, cy: 200, width: 400, height: 400, convention: .openCV)
        let mesh = Self.sandwich(gap: 2)
        let points = mesh.positions.map { SIMD3<Double>($0) }
        let bitmap = try #require(PartFidelity.silhouette(of: points, indices: mesh.indices, camera: camera, width: 400, height: 400))
        // The near sheet measures 20 mm at 100 mm: 100 px per side (the far one, a bit less), centered.
        let filled = bitmap.values.filter { $0 > 127 }.count
        #expect(abs(filled - 100 * 100) < 600, "\(filled) pixels")
        for y in stride(from: 160, to: 240, by: 4) { for x in stride(from: 160, to: 240, by: 4) {
            #expect(bitmap.at(x, y), "hole at (\(x), \(y))")
        } }
        // Distances to the outline: 0 inside, grows outward (≈ 50 px from the image corner to the edge of the sheet).
        let d = PartFidelity.distance(to: bitmap)
        #expect(d[200 * 400 + 200] == 0)
        #expect(abs(d[200 * 400 + 100] - 50) < 2)
    }
}
