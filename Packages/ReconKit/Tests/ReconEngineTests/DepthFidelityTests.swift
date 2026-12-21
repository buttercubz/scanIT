import Foundation
import ScanCore
import simd
import Testing
@testable import ReconEngine

@Suite("Mesh against depth")
struct DepthFidelityTests {
    /// Plate of 120 × 120 mm (z = 0 facing +z), with height `height(x, y)`.
    static func plate(_ height: (Double, Double) -> Double) -> (points: [SIMD3<Double>], indices: [UInt32]) {
        let n = 60
        var p: [SIMD3<Double>] = [], idx: [UInt32] = []
        for j in 0...n { for i in 0...n {
            let x = Double(i) * 2 - 60, y = Double(j) * 2 - 60
            p.append([x, y, height(x, y)])
        } }
        for j in 0..<n { for i in 0..<n {
            let a = UInt32(j * (n + 1) + i), b = a + 1, c = a + UInt32(n + 1), d = c + 1
            idx += [a, b, d, a, d, c]
        } }
        return (p, idx)
    }

    /// Views from above with the depth of the REAL surface (ray tracing), with noise and a different scale.
    static func views(of real: (points: [SIMD3<Double>], indices: [UInt32]), scale: Double, noise: Double) -> [DepthFidelity.DepthView] {
        let mesh = RayMesh(mesh: TriangleMesh(positions: real.points.map { SIMD3<Float>($0) }, indices: real.indices))
        var g = SystemRandomNumberGenerator()
        return (0..<12).map { k in
            let a = Double(k) / 12 * 2 * .pi, center = SIMD3(cos(a) * 60, sin(a) * 60, 200)
            let z = simd_normalize(center), x = simd_normalize(simd_cross([0, 1, 0], z)), y = simd_cross(z, x)
            let camera = PartCamera(shotIndex: k, center: center, rotation: simd_double3x3(columns: (x, y, z)), fx: 200, fy: 200,
                                    cx: 90, cy: 120, width: 180, height: 240, convention: .openGL)
            var values = [Float](repeating: .nan, count: 180 * 240)
            for v in 0..<240 { for u in 0..<180 {
                let ray = x * (Double(u) + 0.5 - 90) / 200 - y * (Double(v) + 0.5 - 120) / 200 - z
                if let hit = mesh.intersect(origin: SIMD3<Float>(center), direction: SIMD3<Float>(simd_normalize(ray))) {
                    values[v * 180 + u] = Float((Double(hit.distance) / simd_length(ray) + .random(in: -noise...noise, using: &g)) / 1000 * scale)
                }
            } }
            return .init(camera: camera, values: values, width: 180, height: 240)
        }
    }

    @Test func aBumpTheSensorDoesNotSeeIsReported() throws {
        // The real part is flat; the mesh has a 4 mm bump at (25, 25). The sensor has a different scale (−5%) and ±2 mm of
        // noise.
        let real = Self.plate { _, _ in 0 }
        let mesh = Self.plate { x, y in 4 * exp(-(pow(x - 25, 2) + pow(y - 25, 2)) / 200) }
        let views = Self.views(of: real, scale: 0.95, noise: 2)
        let stl = mesh.points.map { $0 + SIMD3(0, 0, 50) } // far from the sheet
        let check = try #require(DepthFidelity.compare(points: mesh.points, indices: mesh.indices, stl: stl, views: views))
        let zone = try #require(check.zones.first)
        #expect(check.zones.count == 1 && zone.id == "R1" && zone.caution == nil)
        #expect(zone.deviation > 2 && zone.deviation < 4.5, "sticks out: \(zone.deviation)")
        #expect(simd_distance(SIMD2(zone.center.x, zone.center.y), [25, 25]) < 5, "\(zone.center)")
        #expect(check.withinOne > 0.8 && check.medianDifference < 0.6)
        // The per-vertex map points out the bump and not the rest.
        let peak = mesh.points.indices.min { simd_distance(mesh.points[$0], [25, 25, 4]) < simd_distance(mesh.points[$1], [25, 25, 4]) }!
        #expect(check.vertexDeviation[peak] > 2)
    }

    @Test func aFaithfulMeshIsConfirmed() throws {
        let real = Self.plate { x, y in 6 * exp(-(x * x + y * y) / 500) }
        let check = try #require(DepthFidelity.compare(points: real.points, indices: real.indices, stl: real.points.map { $0 + SIMD3(0, 0, 50) },
                                                       views: Self.views(of: real, scale: 1, noise: 2)))
        #expect(check.zones.isEmpty && check.withinTwo > 0.97)
    }

    @Test func zonesNextToTheSheetAreDoubtful() throws {
        let real = Self.plate { _, _ in 0 }
        let mesh = Self.plate { x, y in 4 * exp(-(pow(x - 25, 2) + pow(y - 25, 2)) / 200) }
        let check = try #require(DepthFidelity.compare(points: mesh.points, indices: mesh.indices, stl: mesh.points,
                                                       views: Self.views(of: real, scale: 1, noise: 1)))
        #expect(check.zones.allSatisfy { $0.caution != nil } && !check.zones.isEmpty)
    }

    @Test func bothAIsGetTheTool() {
        #expect(AssistantToolbox.fidelitySpecs.contains { $0.name == "compare_with_depth" })
    }
}
