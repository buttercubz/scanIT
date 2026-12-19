import Foundation
import simd
import Testing
@testable import ReconEngine
@testable import ScanCore

/// Fidelidad a las fotos y espesor de pared: lo que usa la IA para medir la pieza contra la real.
@Suite("Fidelidad a las fotos")
struct PartFidelityTests {
    /// Dos láminas de 20 × 20 mm paralelas (z = 0 mirando abajo, z = gap mirando arriba): una «pared» de `gap` mm.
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
                // Arriba: antihorario visto desde +z (normal +z); abajo, al revés.
                idx += sheet == 1 ? [a, b, d, a, d, c] : [a, d, b, a, c, d]
            } }
        }
        return TriangleMesh(positions: p, indices: idx)
    }

    @Test func wallThicknessIsTheDistanceToTheOtherFace() {
        let mesh = Self.sandwich(gap: 1.2)
        let t = PartFidelity.wallThickness(mesh)
        let interior = mesh.positions.indices.filter { abs(mesh.positions[$0].x) < 8 && abs(mesh.positions[$0].y) < 8 }
        #expect(interior.allSatisfy { abs(t[$0] - 1.2) < 0.03 }, "espesor de una pared de 1,2 mm")
    }

    @Test func meshSilhouetteHasNoHolesWhenFrontAndBackOverlap() throws {
        // Cámara a 100 mm mirando la lámina de frente (+z, convención OpenCV): las dos caras se ven con sentidos opuestos
        // y antes se anulaban al rellenar la silueta.
        let camera = PartCamera(shotIndex: 1, center: [0, 0, -100], rotation: matrix_identity_double3x3,
                                fx: 500, fy: 500, cx: 200, cy: 200, width: 400, height: 400, convention: .openCV)
        let mesh = Self.sandwich(gap: 2)
        let points = mesh.positions.map { SIMD3<Double>($0) }
        let bitmap = try #require(PartFidelity.silhouette(of: points, indices: mesh.indices, camera: camera, width: 400, height: 400))
        // La lámina de cerca mide 20 mm a 100 mm: 100 px de lado (la de lejos, algo menos), centrada.
        let filled = bitmap.values.filter { $0 > 127 }.count
        #expect(abs(filled - 100 * 100) < 600, "\(filled) píxeles")
        for y in stride(from: 160, to: 240, by: 4) { for x in stride(from: 160, to: 240, by: 4) {
            #expect(bitmap.at(x, y), "hueco en (\(x), \(y))")
        } }
        // Distancias al contorno: 0 dentro, crece hacia fuera (≈ 50 px de la esquina de la imagen al borde de la lámina).
        let d = PartFidelity.distance(to: bitmap)
        #expect(d[200 * 400 + 200] == 0)
        #expect(abs(d[200 * 400 + 100] - 50) < 2)
    }
}
