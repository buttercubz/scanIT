import Foundation
import simd
import Testing
@testable import ReconEngine
@testable import ScanCore

/// Visual hull: fills smooth dents up to the silhouette, without touching what may be the shape of the part.
@Suite("Fit to the silhouettes")
struct SilhouetteFitTests {
    /// Closed cylinder of radius 20 and height 60 (mm, Z up); `radius(angle, z)` deforms it.
    static func cylinder(_ radius: (Double, Double) -> Double) -> TriangleMesh {
        let seg = 120, rows = 60
        var p: [SIMD3<Float>] = [], idx: [UInt32] = []
        for j in 0...rows { for i in 0..<seg {
            let a = Double(i) / Double(seg) * 2 * .pi, z = Double(j)
            let r = radius(a, z)
            p.append(SIMD3<Float>(Float(r * cos(a)), Float(r * sin(a)), Float(z)))
        } }
        for j in 0..<rows { for i in 0..<seg {
            let a = UInt32(j * seg + i), b = UInt32(j * seg + (i + 1) % seg), c = a + UInt32(seg), d = b + UInt32(seg)
            idx += [a, b, d, a, d, c]
        } }
        // Caps.
        let top = UInt32(p.count), bottom = top + 1
        p += [[0, 0, Float(rows)], [0, 0, 0]]
        for i in 0..<seg {
            let a = UInt32(rows * seg + i), b = UInt32(rows * seg + (i + 1) % seg)
            idx += [a, b, top]
            idx += [UInt32((i + 1) % seg), UInt32(i), bottom]
        }
        return TriangleMesh(positions: p, indices: idx)
    }

    /// Cameras in three rings looking at the center of the cylinder, and the silhouette of the sound cylinder in each one.
    static func silhouettes() -> [SilhouetteFit.Silhouette] {
        let truth = cylinder { _, _ in 20 }
        let points = truth.positions.map { SIMD3<Double>($0) }
        var out: [SilhouetteFit.Silhouette] = []
        for (ring, elevation) in [10.0, 30.0, 50.0].enumerated() {
            for k in 0..<24 {
                let az = (Double(k) + Double(ring) * 0.5) / 24 * 2 * .pi, el = elevation * .pi / 180
                let target = SIMD3<Double>(0, 0, 30)
                let center = target + SIMD3(cos(el) * cos(az), cos(el) * sin(az), sin(el)) * 220
                let f = simd_normalize(target - center)
                let right = simd_normalize(simd_cross(f, [0, 0, 1])), down = simd_cross(f, right)
                let camera = PartCamera(shotIndex: out.count, center: center, rotation: simd_double3x3(columns: (right, down, f)),
                                        fx: 550, fy: 550, cx: 320, cy: 240, width: 640, height: 480, convention: .openCV)
                guard let mask = PartFidelity.silhouette(of: points, indices: truth.indices, camera: camera, width: 640, height: 480),
                      let s = SilhouetteFit.make(camera: camera, raster: .init(width: 640, height: 480, values: mask.values)) else { continue }
                out.append(s)
            }
        }
        return out
    }

    @Test func fillsASmoothDentAndLeavesNotchesAndTheTopAlone() {
        // Smooth 1.5 mm dent on one side; narrow, deep notch (3 mm in 4 mm) on the opposite one.
        let dented = Self.cylinder { a, z in
            let da = atan2(sin(a), cos(a)), dz = z - 30
            let dent = abs(da) < 0.35 && abs(dz) < 8 ? 1.5 * pow(cos(da / 0.35 * .pi / 2), 2) * pow(cos(dz / 8 * .pi / 2), 2) : 0
            let ab = atan2(sin(a - .pi), cos(a - .pi))
            let notch = abs(ab) < 0.1 && abs(dz) < 2 ? 3.0 : 0
            return 20 - dent - notch
        }
        let silhouettes = Self.silhouettes()
        #expect(silhouettes.count >= 60)
        let (fixed, report) = SilhouetteFit.apply(dented, silhouettes: silhouettes, options: .init())
        func radius(_ p: SIMD3<Float>) -> Double { Double(simd_length(SIMD2(p.x, p.y))) }
        let dent = zip(dented.positions, fixed.positions).filter { (a, _) in a.x > 0 && abs(atan2(a.y, a.x)) < 0.15 && abs(a.z - 30) < 3 }
        #expect(!dent.isEmpty)
        #expect(dent.allSatisfy { radius($0.1) > 19.4 }, "filled up to the silhouette, to within half a pixel (0.2 mm; before \(dent.map { radius($0.0) }.min() ?? 0))")
        let notch = zip(dented.positions, fixed.positions).filter { (a, _) in a.x < 0 && abs(atan2(a.y, -a.x)) < 0.05 && abs(a.z - 30) < 1 }
        #expect(notch.allSatisfy { abs(radius($0.1) - radius($0.0)) < 0.2 }, "the notch stays")
        #expect(fixed.positions.map(\.z).max()! < 60.2, "the top cap does not rise")
        #expect(report.dentsFilled >= 1)
        // The sound part barely moves.
        let healthy = zip(dented.positions, fixed.positions).filter { (a, _) in a.z > 45 && a.z < 55 && radius(a) > 19.9 }
        #expect(healthy.allSatisfy { simd_distance($0.0, $0.1) < 0.3 })
    }
}
