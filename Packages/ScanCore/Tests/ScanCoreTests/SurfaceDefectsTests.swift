import Foundation
import simd
import Testing
@testable import ScanCore

@Suite("Defectos locales y retoques")
struct SurfaceDefectsTests {
    /// Lámina de 60 × 40 mm en Z = 10 con rejilla de 1 mm y una altura dada por `z(x, y)`.
    static func sheet(_ z: (Double, Double) -> Double) -> TriangleMesh {
        let nx = 61, ny = 41
        var p: [SIMD3<Float>] = [], idx: [UInt32] = []
        for j in 0..<ny { for i in 0..<nx {
            let x = Double(i) - 30, y = Double(j) - 20
            p.append(SIMD3<Float>(Float(x), Float(y), Float(10 + z(x, y))))
        } }
        for j in 0..<(ny - 1) { for i in 0..<(nx - 1) {
            let a = UInt32(j * nx + i), b = a + 1, c = a + UInt32(nx), d = c + 1
            idx += [a, b, d, a, d, c]
        } }
        return TriangleMesh(positions: p, indices: idx)
    }

    static func gaussian(_ x: Double, _ y: Double, _ cx: Double, _ cy: Double, _ r: Double, _ h: Double) -> Double {
        h * exp(-((x - cx) * (x - cx) + (y - cy) * (y - cy)) / (r * r))
    }

    static let dented = sheet { x, y in gaussian(x, y, -12, 0, 3, -0.9) + gaussian(x, y, 12, 4, 2.5, 0.7) }

    @Test func findsThePitAndTheBumpWhereTheyAre() throws {
        let defects = SurfaceDefects.find(Self.dented).defects.filter { $0.kind != .hole }
        let pit = try #require(defects.first { $0.kind == .pit })
        let bump = try #require(defects.first { $0.kind == .bump })
        #expect(abs(pit.center[0] + 12) < 1.5 && abs(pit.center[1]) < 1.5)
        #expect(abs(bump.center[0] - 12) < 1.5 && abs(bump.center[1] - 4) < 1.5)
        #expect(pit.height < -0.4 && bump.height > 0.3)
        #expect(pit.onFlatFace)
        // Una lámina lisa no tiene defectos (solo su borde abierto, que es un hueco).
        #expect(SurfaceDefects.find(Self.sheet { _, _ in 0 }).defects.allSatisfy { $0.kind == .hole })
    }

    @Test func flattenAndSmoothFixThem() {
        func worst(_ m: TriangleMesh, near c: SIMD2<Float>, r: Float) -> Float {
            m.positions.filter { simd_distance(SIMD2($0.x, $0.y), c) < r }.map { abs($0.z - 10) }.max() ?? 0
        }
        let flat = MeshEdit(operation: .flatten, center: [-12, 0, 10], size: 7).apply(to: Self.dented)
        #expect(flat.changed > 0)
        #expect(worst(flat.mesh, near: [-12, 0], r: 3) < 0.05)
        #expect(worst(flat.mesh, near: [12, 4], r: 2) > 0.5, "el bulto de al lado no se toca")
        let smooth = MeshEdit(operation: .smooth, center: [12, 4, 10], size: 7).apply(to: Self.dented)
        #expect(worst(smooth.mesh, near: [12, 4], r: 2) < 0.35)
    }

    @Test func exactShapesRemoveTheDeviation() throws {
        // Cara plana abollada → su plano exacto (z = 10).
        let flat = MeshEdit(operation: .flatten, center: [0, 0, 10], size: 40, plane: [0, 0, 1, 10])
        #expect(try #require(flat.conformance(in: Self.dented)).max > 0.6)
        #expect(try #require(flat.conformance(in: flat.apply(to: Self.dented).mesh)).max < 1e-4)
        // Otra cara paralela más arriba (la tapa de un resalte) no se aplana contra esta.
        let stepped = Self.sheet { x, y in (x > 10 && abs(y) < 5) ? 6 : (abs(x) < 3 && abs(y) < 3 ? -0.5 : 0) }
        let flat2 = MeshEdit(operation: .flatten, center: [0, 0, 10], size: 40, plane: [0, 0, 1, 10]).apply(to: stepped).mesh
        #expect(flat2.positions.filter { $0.x > 12 && abs($0.y) < 4 }.allSatisfy { abs($0.z - 16) < 1e-4 }, "la tapa de 6 mm sigue ahí")
        #expect(flat2.positions.filter { abs($0.x) < 2 && abs($0.y) < 2 }.allSatisfy { abs($0.z - 10) < 1e-4 }, "el hoyo se aplana")
        // Tubo de Ø40 ondulado → cilindro exacto de Ø40.
        let wavy = RevolutionFitTests.tube { a, z in 20 + 0.4 * sin(5 * a) * sin(z / 7) }
        let cyl = MeshEdit(operation: .cylinder, center: [0, 0, 30], size: 60, axis: [0, 0, 0, 0, 0, 1], radius: 20)
        #expect(try #require(cyl.conformance(in: wavy)).max > 0.3)
        #expect(try #require(cyl.conformance(in: cyl.apply(to: wavy).mesh)).max < 1e-4)
        // La medida de formas ve el tubo como resalte de Ø40 con su ondulación.
        let (shapes, _) = ShapeConformance.shapes(wavy)
        let tube = try #require(shapes.first { $0.kind == "resalte" })
        #expect(tube.maxOut > 0.2 && tube.maxIn < -0.2)
    }

    @Test func exactShapesFollowANewReconstruction() {
        // Volver a procesar deja la pieza 0,6 mm más arriba y 0,5 mm a un lado: la cara y el cilindro exactos se reajustan
        // a la malla nueva en vez de imponer la posición antigua.
        let moved = Self.sheet { x, y in 0.6 + Self.gaussian(x, y, 0, 0, 3, -0.8) }
        var face = MeshEdit(operation: .flatten, center: [0, 0, 10], size: 40, plane: [0, 0, 1, 10])
        face.refit = true
        let flat = face.apply(to: moved).mesh
        #expect(flat.positions.filter { abs($0.x) < 2 && abs($0.y) < 2 }.allSatisfy { abs($0.z - 10.6) < 0.02 }, "en el plano nuevo")
        let shifted = RevolutionFitTests.tube { a, z in 20 + 0.3 * sin(5 * a) }
            .positions.map { SIMD3<Float>($0.x + 0.5, $0.y, $0.z) }
        var tube = RevolutionFitTests.tube { _, _ in 20 }
        tube.positions = shifted
        var cyl = MeshEdit(operation: .cylinder, center: [0, 0, 30], size: 60, axis: [0, 0, 0, 0, 0, 1], radius: 19.8)
        cyl.refit = true
        cyl.fixedRadius = true
        let fixed = cyl.apply(to: tube).mesh
        let radii = fixed.positions.filter { $0.z > 5 && $0.z < 55 }.map { Double(simd_length(SIMD2($0.x - 0.5, $0.y))) }
        #expect(radii.allSatisfy { abs($0 - 19.8) < 0.05 }, "radio de la cota alrededor del eje nuevo")
    }

    @Test func roundRefillsADentOfARoundPart() {
        // Tubo de Ø40 con una abolladura de 4 mm (un cuarto de la vuelta).
        let tube = RevolutionFitTests.tube { a, z in 20 - (a < .pi / 2 && z > 20 && z < 40 ? 4 * sin(2 * a) * sin((z - 20) / 20 * .pi) : 0) }
        let fixed = MeshEdit(operation: .round, center: [14, 14, 30], size: 18).apply(to: tube)
        #expect(fixed.changed > 0)
        let worst = fixed.mesh.positions.filter { $0.z > 22 && $0.z < 38 }.map { abs(Double(simd_length(SIMD2($0.x, $0.y))) - 20) }.max()!
        #expect(worst < 1.0, "queda a \(worst) mm del círculo (antes 4)")
    }
}
