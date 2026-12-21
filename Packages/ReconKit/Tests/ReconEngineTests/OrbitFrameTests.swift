import Foundation
import ScanCore
import simd
import Testing
@testable import ReconEngine

@Suite("Giro del visor")
struct OrbitFrameTests {
    /// Mango de 20 × 20 × 100 mm con una cabeza en voladizo de 100 mm a un lado, en un modelo tumbado 90° y a escala.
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
        // El eje es la vertical de la cama y pasa por el centro del mango, no por el de la caja (x = 40).
        #expect(simd_distance(SIMD3<Double>(orbit.up), rotation.inverse.act([0, 0, 1])) < 1e-5)
        let center = frame.apply(orbit.center)
        #expect(simd_distance(center, [0, 0, 65]) < 0.6, "\(center)")
        // Al girar, nada se sale del radio.
        #expect(model.allSatisfy { simd_distance($0, orbit.center) <= orbit.radius * 1.0001 })
        // Un retoque de décimas no mueve la cámara; otra vertical, sí.
        var touched = orbit
        touched.center.x += orbit.radius * 0.01
        #expect(orbit.isClose(to: touched))
        touched.up = [0, 1, 0]
        #expect(!orbit.isClose(to: touched))
    }
}
