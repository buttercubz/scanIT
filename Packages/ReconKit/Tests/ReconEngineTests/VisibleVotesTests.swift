import Foundation
import ScanCore
import simd
import Testing
@testable import ReconEngine

@Suite("Votes only where visible")
struct VisibleVotesTests {
    static func box(_ lo: SIMD3<Float>, _ hi: SIMD3<Float>, offset: UInt32) -> ([SIMD3<Float>], [UInt32]) {
        let p: [SIMD3<Float>] = (0..<8).map { [$0 & 1 == 0 ? lo.x : hi.x, $0 & 2 == 0 ? lo.y : hi.y, $0 & 4 == 0 ? lo.z : hi.z] }
        let q: [[UInt32]] = [[0, 1, 3, 2], [4, 6, 7, 5], [0, 4, 5, 1], [2, 3, 7, 6], [0, 2, 6, 4], [1, 5, 7, 3]]
        return (p, q.flatMap { [$0[0], $0[1], $0[2], $0[0], $0[2], $0[3]] }.map { $0 + offset })
    }

    /// Handle with an overhanging head and a genuinely wide, thin base; a piece of sheet under the head. High cameras
    /// around: the head covers the sheet in many, and there it falls "inside" the silhouette.
    @Test func paperHiddenByAnOverhangIsOutsideWhereItIsSeen() throws {
        var positions: [SIMD3<Float>] = [], indices: [UInt32] = []
        for (lo, hi) in [([-10, -10, 0], [10, 10, 60]), ([-15, -25, 60], [70, 25, 90]), ([-30, -12, 0], [-10, 12, 2])]
            as [(SIMD3<Float>, SIMD3<Float>)] {
            let (p, i) = Self.box(lo, hi, offset: UInt32(positions.count))
            positions += p; indices += i
        }
        let part = RayMesh(mesh: TriangleMesh(positions: positions, indices: indices))
        let paper = SIMD3<Double>(30, 0, 1.5), plate = SIMD3<Double>(-25, 5, 2)
        var silhouettes: [(camera: PartCamera, mask: SilhouetteCarve.Raster)] = []
        for k in 0..<24 {
            let a = Double(k) / 24 * 2 * .pi, el = [0.35, 0.8, 1.2][k % 3]
            let center = SIMD3(cos(el) * cos(a), cos(el) * sin(a), sin(el)) * 400 + SIMD3(20, 0, 40)
            let z = simd_normalize(center - SIMD3(20, 0, 40)), x = simd_normalize(simd_cross([0, 0, 1], z)), y = simd_cross(z, x)
            let camera = PartCamera(shotIndex: k, center: center, rotation: simd_double3x3(columns: (x, y, z)), fx: 300, fy: 300,
                                    cx: 100, cy: 100, width: 200, height: 200, convention: .openGL)
            var values = [UInt8](repeating: 0, count: 200 * 200)
            for v in 0..<200 { for u in 0..<200 {
                let d = simd_normalize(x * (Double(u) + 0.5 - 100) / 300 - y * (Double(v) + 0.5 - 100) / 300 - z)
                if part.intersect(origin: SIMD3<Float>(center), direction: SIMD3<Float>(d)) != nil { values[v * 200 + u] = 255 }
            } }
            silhouettes.append((camera, .init(width: 200, height: 200, values: values)))
        }
        let votes = SilhouetteCarve.visibleVotes(silhouettes: silhouettes, points: [paper, plate], mesh: part, candidates: [0, 1])
        let all = silhouettes.filter { s in s.camera.pixel(paper).map { !s.mask.inside(u: $0.x / 200, v: $0.y / 200) } ?? false }.count
        #expect(Double(all) < 0.6 * Double(silhouettes.count), "counting all the photos the sheet survived: \(all)")
        #expect(votes[0].seen >= 4 && Double(votes[0].outside) >= 0.9 * Double(votes[0].seen), "\(votes[0])")
        #expect(votes[1].seen >= 4 && Double(votes[1].outside) <= 0.25 * Double(votes[1].seen), "\(votes[1])")
    }
}
