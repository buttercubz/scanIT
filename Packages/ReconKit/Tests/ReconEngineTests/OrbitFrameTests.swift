import Foundation
import ScanCore
import simd
import Testing
@testable import ReconEngine

@Suite("Viewer turntable")
struct OrbitFrameTests {
    /// Handle of 20 × 20 × 100 mm with a head overhanging 100 mm to one side, in a model laid over 90° and scaled.
    @Test func turnsAroundTheVerticalThroughTheBase() {
        func box(_ lo: SIMD3<Double>, _ hi: SIMD3<Double>) -> [SIMD3<Double>] {
            var out: [SIMD3<Double>] = []
            for i in 0...10 { for j in 0...10 { for k in 0...20 {
                out.append(lo + (hi - lo) * SIMD3(Double(i) / 10, Double(j) / 10, Double(k) / 20))
            } } }
            return out
        }
        let bed = box([-10, -10, 0], [10, 10, 100]) + box([-10, -10, 100], [90, 10, 130])
        let rotation = simd_quatd(angle: .pi / 2, axis: [0, 0, 1]) * simd_quatd(angle: 0.3, axis: [1, 0, 0])
        let frame = PartFrame(rotation: rotation, scale: 1000, translation: [5, -7, 3], factor: 1, source: .markers, alignedToSheet: true)
        let model = bed.map { SIMD3<Float>(rotation.inverse.act($0 - frame.translation) / 1000) }
        let orbit = OrbitFrame(frame: frame, mesh: TriangleMesh(positions: model, indices: []))
        // The axis is the bed's vertical and goes through the center of the handle, not that of the box (x = 40).
        #expect(simd_distance(SIMD3<Double>(orbit.up), rotation.inverse.act([0, 0, 1])) < 1e-5)
        let center = frame.apply(orbit.center)
        #expect(simd_distance(center, [0, 0, 65]) < 0.6, "\(center)")
        // While turning, nothing goes outside the radius.
        #expect(model.allSatisfy { simd_distance($0, orbit.center) <= orbit.radius * 1.0001 })
        // A touch-up of tenths does not move the camera; a different vertical does.
        var touched = orbit
        touched.center.x += orbit.radius * 0.01
        #expect(orbit.isClose(to: touched))
        touched.up = [0, 1, 0]
        #expect(!orbit.isClose(to: touched))
    }
}
