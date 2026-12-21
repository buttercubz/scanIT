import Foundation
import simd
import Testing
@testable import ScanCore

/// Capture without walking around the part: turning it in place between passes, and distance according to its size.
@Suite("Capture by turning the part")
struct CaptureTurnTests {
    /// Rotates world points around the vertical through `center`, in the direction of the dome heading.
    static func turn(_ p: SIMD3<Double>, by degrees: Double, around center: SIMD3<Double>) -> SIMD3<Double> {
        let t = degrees * .pi / 180, d = p - center
        return center + SIMD3(d.x * cos(t) + d.z * sin(t), d.y, -d.x * sin(t) + d.z * cos(t))
    }

    @Test func turningTheReachIsTheSameAsTurningTheCameraAroundThePart() {
        // Turning the part +θ and looking from the same place is equivalent to going around it −θ: the heading in this
        // convention grows when turning.
        let center = SIMD3<Double>(0, 0, 0), camera = SIMD3<Double>(0, 0.1, 0.4)
        let before = CaptureDome.direction(camera: camera, center: center).azimuthDegrees
        let after = CaptureDome.direction(camera: Self.turn(camera, by: 40, around: center), center: center).azimuthDegrees
        #expect(abs(CaptureDome.signedAzimuthDelta(from: before, to: after) - 40) < 1e-9)
    }

    @Test func threeTurnsFromTheFrontCoverTheWholeDome() {
        let dome = CaptureDome.standard()
        let reach = CaptureDome.Reach.front
        var done: Set<Int> = []
        var perTurn: [Int] = []
        for k in 0..<3 {
            let pass = dome.reachable(userAzimuth: 30, partRotation: Double(k) * reach.stepDegrees, arcDegrees: reach.arcDegrees, excluding: done)
            // Everything in the pass falls within the reachable arc, with the ids of the full dome.
            #expect(pass.targets.allSatisfy { abs(CaptureDome.signedAzimuthDelta(from: 30, to: $0.azimuthDegrees)) <= reach.arcDegrees / 2 })
            #expect(pass.targets.allSatisfy { t in dome.target(t.id).map { $0.elevationDegrees == t.elevationDegrees } == true })
            perTurn.append(pass.targets.count)
            done.formUnion(pass.targets.map(\.id))
        }
        #expect(done.count == dome.targets.count, "three 120° turns cover everything")
        #expect(perTurn.allSatisfy { $0 > 0 } && perTurn[0] > perTurn[2])
        // With half a turn, two turns are enough.
        var half: Set<Int> = []
        for k in 0..<2 {
            half.formUnion(dome.reachable(userAzimuth: 200, partRotation: Double(k) * 180, arcDegrees: CaptureDome.Reach.half.arcDegrees,
                                          excluding: half).targets.map(\.id))
        }
        #expect(half.count == dome.targets.count)
    }

    @Test func rotatedDomeKeepsTheWholeDomeIDs() {
        let dome = CaptureDome.standard()
        let turned = dome.rotated(keeping: [3, 30, 50], byDegrees: 180)
        #expect(Set(turned.targets.map(\.id)) == [3, 30, 50])
        let t = try! #require(turned.target(30)), original = try! #require(dome.target(30))
        #expect(abs(CaptureDome.signedAzimuthDelta(from: original.azimuthDegrees, to: t.azimuthDegrees)) == 180)
        #expect(turned.target(4) == nil)
    }

    @Test func distanceFitsThePartAndTheClosestFocus() {
        let fov = 2 * atan(0.5 * 3024 / 2800.0) // short side of a 12 MP photo with a focal length of ~2800 px
        // Medium part (Ø 6 × 10 cm): fills 60% of the short side.
        let d = CaptureFraming.preferredDistance(radius: 0.03, height: 0.1, fieldOfView: fov)
        #expect(abs(CaptureFraming.fill(radius: 0.03, height: 0.1, distance: d, fieldOfView: fov) - 0.6) < 0.01)
        #expect(CaptureFraming.size(radius: 0.03, height: 0.1) == .medium)
        // Small part: what rules is the closest it can focus (15 cm), not filling the photo.
        let small = CaptureFraming.preferredDistance(radius: 0.01, height: 0.02, fieldOfView: fov, minimumFocus: 0.15)
        #expect(abs(small - 0.165) < 1e-9)
        #expect(CaptureFraming.size(radius: 0.01, height: 0.02) == .small)
        #expect(CaptureFraming.size(radius: 0.2, height: 0.5) == .large)
    }

    @Test func shutterAsksForTheGoodDistanceAndNeverTooCloseToFocus() {
        var config = GuidedShutter.Configuration()
        config.preferredDistance = 0.3
        config.minimumDistance = 0.12
        var shutter = GuidedShutter(dome: .standard(), center: .zero, configuration: config)
        func hint(at distance: Double, time: Double) -> GuidedShutter.Hint {
            let el = 18.0 * .pi / 180
            let camera = SIMD3(0, sin(el), cos(el)) * distance
            return shutter.update(.init(time: time, cameraPosition: camera, cameraForward: simd_normalize(-camera))).hint
        }
        #expect(hint(at: 0.1, time: 0) == .tooCloseToFocus)
        #expect(hint(at: 0.2, time: 1) == .moveFarther)
        #expect(hint(at: 0.5, time: 2) == .moveCloser)
        let ok = hint(at: 0.3, time: 3)
        #expect(ok != .moveCloser && ok != .moveFarther && ok != .tooCloseToFocus)
    }

    @Test func laterPassesKeepTheFirstDistance() {
        // The distance of the session's first photo (30 cm) rules from the first frame of a new pass: same distance, same
        // focus, same focal length.
        var shutter = GuidedShutter(dome: .standard(), center: .zero, referenceDistance: 0.3)
        func hint(at distance: Double, time: Double) -> GuidedShutter.Hint {
            let el = 18.0 * .pi / 180
            let camera = SIMD3(0, sin(el), cos(el)) * distance
            return shutter.update(.init(time: time, cameraPosition: camera, cameraForward: simd_normalize(-camera))).hint
        }
        #expect(hint(at: 0.22, time: 0) == .moveFarther)   // 0,73×
        #expect(hint(at: 0.40, time: 1) == .moveCloser)    // 1,33×
        let ok = hint(at: 0.33, time: 2)                   // 1,1×
        #expect(ok != .moveCloser && ok != .moveFarther)
        #expect(GuidedShutter.Configuration().distanceRange == 0.8...1.25)
    }

    @Test func sheetTurnIsMeasuredInTheDomeConvention() throws {
        // Markers of the sheet placed in the world; the sheet (with the part on it) turns 120° in the heading direction.
        var world: [Int: SIMD3<Double>] = [:]
        for m in CalibrationSheet.markers { world[m.id] = SIMD3(m.center.x / 1000, 0, -m.center.y / 1000) + SIMD3(0.2, -0.3, 0.1) }
        let center = SIMD3<Double>(0.2 + 0.1, -0.3, 0.1 + 0.15)
        let a = try #require(CalibrationSheet.place(markers: world))
        let b = try #require(CalibrationSheet.place(markers: world.mapValues { Self.turn($0, by: 120, around: center) }))
        #expect(abs(b.turnDegrees(since: a) - 120) < 0.5)
        let c = try #require(CalibrationSheet.place(markers: world.mapValues { Self.turn($0, by: -45, around: center) }))
        #expect(abs(c.turnDegrees(since: a) + 45) < 0.5)
    }
}
