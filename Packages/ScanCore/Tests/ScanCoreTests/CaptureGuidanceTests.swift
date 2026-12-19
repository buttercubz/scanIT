import Foundation
import simd
import Testing
@testable import ScanCore

@Suite("Guía de captura")
struct CaptureGuidanceTests {
    /// Actitud de un iPhone en vertical mirando con rumbo `heading` y elevación `elevation` (grados),
    /// como filas de la matriz referencia → dispositivo, más la gravedad en el marco del dispositivo.
    static func attitude(heading: Double, elevation: Double) -> (rows: (SIMD3<Double>, SIMD3<Double>, SIMD3<Double>), gravity: SIMD3<Double>) {
        let h = heading * .pi / 180, e = elevation * .pi / 180
        let forward = SIMD3(cos(h), sin(h), 0), up = SIMD3<Double>(0, 0, 1)
        let camera = cos(e) * forward + sin(e) * up      // eje óptico = −Z del dispositivo
        let top = -sin(e) * forward + cos(e) * up        // borde superior = +Y
        let screen = -camera                             // +Z
        let right = simd_cross(top, screen)              // +X
        let gravity = SIMD3(-right.z, -top.z, -screen.z) // R · (0, 0, −1)
        return ((right, top, screen), gravity)
    }

    @Test func headingIsStableWithThePhoneUpright() throws {
        // Justo la postura del anillo bajo, donde `CMAttitude.yaw` no está definido.
        for heading in stride(from: 0.0, to: 360, by: 15) {
            for elevation in [-90.0, -75, -45, -10, 0, 10, 45, 80] {
                let a = Self.attitude(heading: heading, elevation: elevation)
                let r = try #require(DeviceHeading.compute(rows: a.rows, gravity: a.gravity))
                #expect(abs(DeviceHeading.relative(r.headingDegrees, to: heading) - 0) < 1e-6
                        || abs(DeviceHeading.relative(r.headingDegrees, to: heading) - 360) < 1e-6,
                        "rumbo \(heading)°, elevación \(elevation)° → \(r.headingDegrees)°")
                #expect(abs(r.elevationDegrees - elevation) < 1e-6)
            }
        }
    }

    @Test func frontCameraTiltIsNotInverted() throws {
        // Con la pantalla hacia la pieza (TrueDepth), el eje óptico es +Z: la misma actitud que da −45° para la cámara
        // trasera da +45° para la frontal. Aquí se construye la postura de la frontal mirando en picado.
        for heading in [0.0, 70, 200] {
            for elevation in [-80.0, -45, -10, 0, 20] {
                let back = Self.attitude(heading: heading + 180, elevation: -elevation)
                let r = try #require(DeviceHeading.compute(rows: back.rows, gravity: back.gravity, frontCamera: true))
                #expect(abs(r.elevationDegrees - elevation) < 1e-6, "frontal a \(elevation)° → \(r.elevationDegrees)°")
                let d = DeviceHeading.relative(r.headingDegrees, to: heading)
                #expect(min(d, 360 - d) < 1e-6, "rumbo de la frontal \(heading)° → \(r.headingDegrees)°")
                // Sin decir que es la frontal, sale al revés: lo que pasaba antes.
                let wrong = try #require(DeviceHeading.compute(rows: back.rows, gravity: back.gravity))
                #expect(abs(wrong.elevationDegrees + elevation) < 1e-6)
            }
        }
        #expect(RingFollower.ring(forElevation: -45) == .mid)
    }

    @Test func freeViewsFireOnlyForNewDirections() {
        let first = FreeViews.direction(yawDegrees: 0, elevationDegrees: -30)
        var views = [first]
        #expect(!FreeViews.isNew(FreeViews.direction(yawDegrees: 12, elevationDegrees: -30), among: views))
        #expect(FreeViews.isNew(FreeViews.direction(yawDegrees: 25, elevationDegrees: -30), among: views))
        // Más arriba, el mismo giro de rumbo separa menos las vistas (los meridianos se juntan).
        #expect(!FreeViews.isNew(FreeViews.direction(yawDegrees: 25, elevationDegrees: -70), among: [FreeViews.direction(yawDegrees: 0, elevationDegrees: -70)]))
        #expect(FreeViews.isNew(FreeViews.direction(yawDegrees: 0, elevationDegrees: -55), among: views))
        #expect(FreeViews.isNew(first, among: []))
        // Recorrer la media esfera de arriba disparando en cada vista nueva da un número de fotos razonable.
        views = []
        for e in stride(from: -5.0, through: -85, by: -2) {
            for y in stride(from: 0.0, to: 360, by: 2) {
                let d = FreeViews.direction(yawDegrees: y, elevationDegrees: e)
                if FreeViews.isNew(d, among: views) { views.append(d) }
            }
        }
        #expect((40...90).contains(views.count), "\(views.count) vistas")
    }

    @Test func freeShutterOnlyAsksForASharpPhoto() {
        // El caso real: frontal a 1/24 s, focal de 2688 px. El límite normal pedía ~0,07 rad/s durante 0,35 s.
        var normal = AutoShutter.Configuration()
        normal.limitMotionBlur(exposureSeconds: 0.0415, focalPixels: 2688)
        let slow = AutoShutter.Configuration.free(exposureSeconds: 0.0415, focalPixels: 2688)
        #expect(abs(slow.maxRotationRate - normal.maxRotationRate) < 1e-9) // a 1/24 s la nitidez no deja más
        // A 1/100 s (la frontal se bloquea con exposición corta) admite más del triple de giro y un pulso más breve.
        let fast = AutoShutter.Configuration.free(exposureSeconds: 0.01, focalPixels: 2688)
        #expect(fast.maxRotationRate > 3 * normal.maxRotationRate && fast.maxRotationRate <= 0.25)
        #expect(fast.steadySeconds < normal.steadySeconds && fast.maxAcceleration > normal.maxAcceleration)
        #expect(fast.maxRotationRate * 0.01 * 2688 <= 8.0001) // trepidación ≤ 8 px
        #expect(AutoShutter.Configuration.free().maxRotationRate == 0.15)
    }

    @Test func headingDoesNotDependOnMatrixConvention() throws {
        let a = Self.attitude(heading: 130, elevation: -35)
        // La misma actitud entregada como dispositivo → referencia (matriz traspuesta).
        let transposed = (SIMD3(a.rows.0.x, a.rows.1.x, a.rows.2.x), SIMD3(a.rows.0.y, a.rows.1.y, a.rows.2.y),
                          SIMD3(a.rows.0.z, a.rows.1.z, a.rows.2.z))
        let direct = try #require(DeviceHeading.compute(rows: a.rows, gravity: a.gravity))
        let other = try #require(DeviceHeading.compute(rows: transposed, gravity: a.gravity))
        #expect(abs(direct.headingDegrees - 130) < 1e-6)
        #expect(abs(other.headingDegrees - 130) < 1e-6)
        #expect(abs(other.elevationDegrees + 35) < 1e-6)
    }

    @Test func sectorsWrapAround() {
        #expect(DeviceHeading.sector(of: 0, count: 24) == 0)
        #expect(DeviceHeading.sector(of: 14.9, count: 24) == 0)
        #expect(DeviceHeading.sector(of: 15, count: 24) == 1)
        #expect(DeviceHeading.sector(of: 359.9, count: 24) == 23)
        #expect(DeviceHeading.sector(of: -1, count: 24) == 23)
        #expect(DeviceHeading.relative(10, to: 350) == 20)
    }

    @Test func autoShutterFiresOnceWhenSteadyOnAnUncoveredSector() {
        var shutter = AutoShutter()
        func input(_ t: Double, rate: Double = 0.01, sector: Int? = 3, covered: Bool = false, busy: Bool = false) -> AutoShutter.Input {
            .init(time: t, rotationRate: rate, acceleration: 0.01, sector: sector, sectorCovered: covered, busy: busy)
        }
        func step(_ i: AutoShutter.Input) -> Bool { shutter.update(i) }
        #expect(!step(input(0)))            // acaba de quedarse quieto
        #expect(!step(input(0.2)))
        #expect(step(input(0.4)))           // 0,35 s quieto → dispara
        #expect(!step(input(0.5)))          // mismo sector: no repite aunque aún no figure cubierto
        #expect(!step(input(2.0)))
        // Se mueve al sector siguiente: mientras gira no dispara.
        #expect(!step(input(2.1, rate: 0.8, sector: 4)))
        #expect(!step(input(2.2, sector: 4)))
        #expect(step(input(2.6, sector: 4)))
        // Sector ya cubierto u ocupado: nada.
        #expect(!step(input(5, sector: 5, covered: true)))
        #expect(!step(input(6, sector: 5, covered: true)))
        #expect(!step(input(7, sector: 6, busy: true)))
        // Foto descartada por movida: se permite repetir el mismo sector.
        #expect(!step(input(8, sector: 7)))
        #expect(step(input(8.5, sector: 7)))
        shutter.allowRetry()
        #expect(!step(input(8.6, sector: 7)))
        #expect(step(input(9.6, sector: 7)))
    }

    @Test func autoShutterRespectsMinimumInterval() {
        var shutter = AutoShutter()
        var fired: [Double] = []
        var t = 0.0
        var sector = 0
        while t < 6 {
            if shutter.update(.init(time: t, rotationRate: 0, acceleration: 0, sector: sector, sectorCovered: false, busy: false)) {
                fired.append(t)
                sector += 1 // el usuario pasa al siguiente sector al instante
            }
            t += 0.05
        }
        #expect(fired.count >= 4)
        for (a, b) in zip(fired, fired.dropFirst()) { #expect(b - a >= 1.0 - 1e-9) }
    }

    #if canImport(SceneKit)
    @Test func syntheticSceneRendersAndMeasuresDepth() throws {
        var o = SyntheticScene.Options()
        o.withSheet = true
        let scene = try SyntheticScene(options: o)
        let image = try scene.render(azimuth: 0.3, elevationDegrees: 40, width: 320, height: 240)
        #expect(image.width == 320 && image.height == 240)
        let pose = scene.pose(azimuth: 0.3, elevationDegrees: 40)
        let depth = scene.depth(pose: pose, width: 64, height: 48)
        let center = depth[24 * 64 + 32]
        // La cámara está a 33 cm del objetivo; la superficie de la piedra queda algo más cerca.
        #expect(center > 0.2 && center < 0.33)
        #expect(depth.filter { $0 > 0 }.count > 100)
    }
    #endif

    @Test func ringFollowsTiltWithHysteresis() {
        var f = RingFollower()
        // Cruzar el límite por poco no cambia; con margen y sostenido 0,8 s, sí.
        #expect(f.update(elevation: -24, time: 0, current: .low) == nil)
        #expect(f.update(elevation: -24, time: 2, current: .low) == nil)
        #expect(f.update(elevation: -35, time: 3, current: .low) == nil)
        #expect(f.update(elevation: -35, time: 3.5, current: .low) == nil)
        #expect(f.update(elevation: -35, time: 3.9, current: .low) == .mid)
        // Un vistazo breve hacia abajo no cambia el anillo.
        #expect(f.update(elevation: -70, time: 4, current: .mid) == nil)
        #expect(f.update(elevation: -40, time: 4.3, current: .mid) == nil)
        #expect(f.update(elevation: -40, time: 6, current: .mid) == nil)
        // Volteada y detalle no se tocan.
        #expect(f.update(elevation: -80, time: 7, current: .flipped) == nil)
        #expect(f.update(elevation: -80, time: 9, current: .flipped) == nil)
        // Saltar de alto a bajo directamente.
        var g = RingFollower()
        _ = g.update(elevation: -5, time: 0, current: .high)
        #expect(g.update(elevation: -5, time: 1, current: .high) == .low)
        #expect(RingFollower.ring(forElevation: -40) == .mid)
    }

    @Test func manualAutoShutterFollowsTheExposure() {
        var c = AutoShutter.Configuration()
        // 48 MP (focal ~5900 px): a 1/120 s cabe el límite por defecto; a 1/60 s hay que estar más quieto.
        c.limitMotionBlur(exposureSeconds: 1.0 / 120, focalPixels: 5900)
        #expect(c.maxRotationRate == 0.10)
        c.limitMotionBlur(exposureSeconds: 1.0 / 60, focalPixels: 5900)
        #expect(c.maxRotationRate > 0.07 && c.maxRotationRate < 0.09)
        c.limitMotionBlur(exposureSeconds: 1.0 / 15, focalPixels: 5900)
        #expect(c.maxRotationRate == 0.04)
    }
}
