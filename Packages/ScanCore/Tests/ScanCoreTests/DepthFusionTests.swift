import CoreVideo
import Foundation
import simd
import Testing
@testable import ScanCore

@Suite("Fusión LiDAR: escala métrica automática")
struct DepthFusionTests {
    /// Escena sintética: el modelo reconstruido tiene escala arbitraria (`trueFactor` veces más pequeño que la realidad).
    /// La "profundidad LiDAR" se genera lanzando rayos contra la pieza real desde la cámara real.
    static func syntheticObservations(trueFactor: Float, convention: CameraAxisConvention,
                                      noiseMeters: Float = 0, outlierFraction: Float = 0) -> (RayMesh, [DepthObservation]) {
        let modelMesh = TestSupport.sphere(radius: 0.05, segments: 40, rings: 20) // 5 cm en unidades del modelo
        let realMesh = RayMesh(mesh: modelMesh.scaled(by: trueFactor))
        let width = 64, height = 48
        let k = CameraIntrinsics(fx: 60, fy: 60, cx: 32, cy: 24, referenceSize: .init(width: width, height: height))
        var observations: [DepthObservation] = []
        var rng = SystemRandomNumberGenerator()
        for i in 0..<8 {
            let angle = Float(i) * .pi / 4
            let eyeModel = SIMD3<Float>(cos(angle) * 0.2, 0.08 * Float(i % 3 - 1), sin(angle) * 0.2)
            let poseModel = TestSupport.lookAt(from: eyeModel, to: .zero, convention: convention)
            let eyeReal = eyeModel * trueFactor
            var depth = [Float](repeating: 0, count: width * height)
            for v in 0..<height {
                for u in 0..<width {
                    let dirCam = convention.ray(u: Float(u), v: Float(v), fx: 60, fy: 60, cx: 32, cy: 24)
                    if let hit = realMesh.intersect(origin: eyeReal, direction: poseModel.quaternion.act(dirCam)) {
                        var d = hit.distance + Float.random(in: -noiseMeters...noiseMeters, using: &rng)
                        if Float.random(in: 0..<1, using: &rng) < outlierFraction { d *= Float.random(in: 0.3...3, using: &rng) }
                        depth[v * width + u] = d
                    }
                }
            }
            observations.append(DepthObservation(shotIndex: i + 1, pose: poseModel, intrinsics: k,
                                                 depth: depth, width: width, height: height))
        }
        return (RayMesh(mesh: modelMesh), observations)
    }

    @Test(arguments: CameraAxisConvention.allCases)
    func recoversScaleAndDetectsConvention(_ convention: CameraAxisConvention) throws {
        let (mesh, obs) = Self.syntheticObservations(trueFactor: 2.5, convention: convention)
        let result = try DepthScaleEstimator.estimate(mesh: mesh, observations: obs)
        #expect(result.convention == convention)
        #expect(abs(result.estimate.factor - 2.5) < 0.005)
        #expect(result.estimate.residualRMSMillimeters < 1)
        #expect(result.estimate.shotsUsed == 8)
    }

    @Test func robustToLidarNoiseAndOutliers() throws {
        // ±3 mm de ruido y 10 % de lecturas absurdas (bordes, reflejos).
        let (mesh, obs) = Self.syntheticObservations(trueFactor: 1.8, convention: .openGL, noiseMeters: 0.003, outlierFraction: 0.1)
        let result = try DepthScaleEstimator.estimate(mesh: mesh, observations: obs)
        #expect(abs(result.estimate.factor - 1.8) / 1.8 < 0.01)
        #expect(result.estimate.residualRMSMillimeters < 4)
    }

    @Test func failsClearlyWithoutDepthHits() {
        let (mesh, obs) = Self.syntheticObservations(trueFactor: 1, convention: .openGL)
        let empty = obs.map { DepthObservation(shotIndex: $0.shotIndex, pose: $0.pose, intrinsics: $0.intrinsics,
                                               depth: .init(repeating: 0, count: $0.depth.count), width: $0.width, height: $0.height) }
        #expect(throws: DepthScaleEstimator.EstimationError.self) { try DepthScaleEstimator.estimate(mesh: mesh, observations: empty) }
    }

    @Test func depthTIFFRoundTripIsLossless() throws {
        let url = try TestSupport.temporaryDirectory().appending(path: "0001_depth.tif")
        let values: [Float] = (0..<(32 * 24)).map { Float($0) * 0.001 + 0.25 }
        try AuxiliaryImageIO.writeDepthTIFF(values: values, width: 32, height: 24, to: url)
        let (read, w, h) = try AuxiliaryImageIO.readDepthValues(from: url)
        #expect(w == 32 && h == 24)
        #expect(read == values)
        let buffer = try AuxiliaryImageIO.readDepthPixelBuffer(from: url)
        #expect(CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_DepthFloat32)
        #expect(CVPixelBufferGetWidth(buffer) == 32)
    }
}
