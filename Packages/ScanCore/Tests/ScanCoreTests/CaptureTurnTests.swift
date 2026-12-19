import Foundation
import simd
import Testing
@testable import ScanCore

/// Captura sin rodear la pieza: girarla en el sitio entre pasadas, y distancia según su tamaño.
@Suite("Captura girando la pieza")
struct CaptureTurnTests {
    /// Gira puntos del mundo alrededor de la vertical que pasa por `center`, en el sentido del rumbo de la cúpula.
    static func turn(_ p: SIMD3<Double>, by degrees: Double, around center: SIMD3<Double>) -> SIMD3<Double> {
        let t = degrees * .pi / 180, d = p - center
        return center + SIMD3(d.x * cos(t) + d.z * sin(t), d.y, -d.x * sin(t) + d.z * cos(t))
    }

    @Test func turningTheReachIsTheSameAsTurningTheCameraAroundThePart() {
        // Girar la pieza +θ y mirar desde el mismo sitio equivale a rodearla −θ: el rumbo del convenio crece al girar.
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
            // Todo lo de la pasada cae en el arco alcanzable, con los ids de la cúpula entera.
            #expect(pass.targets.allSatisfy { abs(CaptureDome.signedAzimuthDelta(from: 30, to: $0.azimuthDegrees)) <= reach.arcDegrees / 2 })
            #expect(pass.targets.allSatisfy { t in dome.target(t.id).map { $0.elevationDegrees == t.elevationDegrees } == true })
            perTurn.append(pass.targets.count)
            done.formUnion(pass.targets.map(\.id))
        }
        #expect(done.count == dome.targets.count, "tres giros de 120° lo cubren todo")
        #expect(perTurn.allSatisfy { $0 > 0 } && perTurn[0] > perTurn[2])
        // Con media vuelta bastan dos giros.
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
        let fov = 2 * atan(0.5 * 3024 / 2800.0) // lado corto de una foto de 12 MP con focal de ~2800 px
        // Pieza mediana (Ø 6 × 10 cm): llena el 60 % del lado corto.
        let d = CaptureFraming.preferredDistance(radius: 0.03, height: 0.1, fieldOfView: fov)
        #expect(abs(CaptureFraming.fill(radius: 0.03, height: 0.1, distance: d, fieldOfView: fov) - 0.6) < 0.01)
        #expect(CaptureFraming.size(radius: 0.03, height: 0.1) == .medium)
        // Pieza pequeña: lo que manda es lo más cerca que enfoca (15 cm), no llenar la foto.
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
        // La distancia de la primera foto de la sesión (30 cm) manda desde el primer fotograma de una pasada nueva:
        // misma distancia, mismo enfoque, misma focal.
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
        // Marcadores de la hoja colocada en el mundo; la hoja (con la pieza encima) gira 120° en el sentido del rumbo.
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
