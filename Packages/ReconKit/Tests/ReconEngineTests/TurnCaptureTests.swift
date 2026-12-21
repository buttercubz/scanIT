import Foundation
import simd
import Testing
@testable import ReconEngine
@testable import ScanCore

/// Capture without going around the part: it is photographed only from the front and the part is turned in place between
/// passes.
@Suite("Capture by turning the part in place")
struct TurnCaptureTests {
    static func yaw(_ degrees: Double) -> simd_double3x3 { simd_double3x3(simd_quatd(angle: degrees * .pi / 180, axis: [0, 1, 0])) }

    /// Three turns of 120°: in the ARKit world the cameras are always in front (±75°); in the model (attached to the part)
    /// each pass is turned. The scale and alignment of each pass have to come out just as well.
    @Test func arkitScaleWorksWithThreeFrontOnlyTurns() throws {
        let truth = 1.21
        let model = simd_double3x3(simd_quatd(angle: 0.4, axis: simd_normalize(SIMD3(0.2, 1, 0.1))))
        var manifest = SessionManifest(name: "desk", captureMode: .heif48)
        var entries: [PoseFile.Entry] = []
        var index = 0
        var seed: UInt64 = 11
        func noise() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double(seed >> 33) / Double(1 << 31) - 0.5 }
        for (pass, turn) in [(1, 0.0), (2, 120.0), (3, 240.0)] {
            for k in 0..<20 {
                index += 1
                let az = (-75 + 150 * Double(k) / 19) * .pi / 180, el = [0.3, 0.65, 1.05][k % 3]
                let world = SIMD3(cos(el) * sin(az), sin(el), cos(el) * cos(az)) * 0.3
                let arkit = world + SIMD3(noise(), noise(), noise()) * 0.003
                manifest.shots.append(ShotRecord(index: index, frameFile: "frames/\(index).jpg", sha256: "\(index)", byteCount: 1, ring: .low,
                                                 arkit: ARKitShotPose(pass: pass, position: Vector3(x: arkit.x, y: arkit.y, z: arkit.z),
                                                                      forward: Vector3(x: 0, y: 0, z: -1), transform: [])))
                // The part turned by `turn`: seen from it, the camera turned the opposite way.
                let m = model * (Self.yaw(-turn) * world) / truth + SIMD3(0.1, 0.2, -0.3)
                entries.append(.init(id: index, pose: CameraPose(translation: SIMD3<Float>(m), rotation: simd_quatf(ix: 0, iy: 0, iz: 0, r: 1))))
            }
            var info = GuidedCaptureInfo.Pass(id: pass, flipped: false, center: Vector3(x: 0, y: 0, z: 0), radius: 0.03, height: 0.1,
                                              tableHeight: -0.05, targetsTotal: 20, rotationDegrees: turn == 0 ? nil : turn)
            info.reach = "front"
            info.turn = pass - 1
            manifest.guided = (manifest.guided ?? GuidedCaptureInfo()).appending(info)
        }
        let result = try ARKitScale.estimate(manifest: manifest, poses: PoseFile(entries: entries))
        #expect(abs(result.estimate.factor / truth - 1) < 0.005, "factor \(result.estimate.factor)")
        #expect(result.alignments.count == 3)
        #expect(result.alignments.allSatisfy { $0.residualRMSMillimeters < 6 })
    }

    @Test func sheetOnlyCountsWhenItTurnedWithThePart() {
        var manifest = SessionManifest(name: "sheet", captureMode: .heif48)
        for (i, pass) in [1, 1, 2, 2, 3, 3].enumerated() {
            manifest.shots.append(ShotRecord(index: i + 1, frameFile: "f\(i)", sha256: "\(i)", byteCount: 1, ring: .low,
                                             arkit: ARKitShotPose(pass: pass, position: Vector3(x: 0, y: 0, z: 0),
                                                                  forward: Vector3(x: 0, y: 0, z: -1), transform: [])))
        }
        var p2 = GuidedCaptureInfo.Pass(id: 2, flipped: false, center: Vector3(x: 0, y: 0, z: 0), radius: 0.03, height: 0.1, tableHeight: nil,
                                        targetsTotal: 2, rotationDegrees: 120)
        p2.sheetTurned = false // the part turned on the still sheet
        var p3 = p2
        p3.id = 3
        p3.sheetTurned = true // the sheet turned with the part
        manifest.guided = GuidedCaptureInfo(passes: [
            GuidedCaptureInfo.Pass(id: 1, flipped: false, center: Vector3(x: 0, y: 0, z: 0), radius: 0.03, height: 0.1, tableHeight: nil, targetsTotal: 2),
            p2, p3,
        ])
        #expect(MarkerFusion.eligibleShots(manifest).map(\.index) == [1, 2, 5, 6])
    }
}

extension GuidedCaptureInfo {
    func appending(_ pass: Pass) -> GuidedCaptureInfo {
        var copy = self
        copy.passes.append(pass)
        return copy
    }
}
