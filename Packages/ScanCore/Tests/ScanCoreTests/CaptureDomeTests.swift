import Foundation
import simd
import Testing
@testable import ScanCore

@Suite("Cúpula guiada")
struct CaptureDomeTests {
    @Test func layoutAndGeometry() {
        let dome = CaptureDome.standard()
        #expect(dome.targets.count == 60)
        #expect(dome.targets.map(\.id) == Array(0..<60))
        #expect(CaptureDome.standard(flipped: true).targets.count == 28)
        // Vecinos de un mismo anillo a menos de dos radios de captura: no quedan huecos sin punto.
        for band in dome.bands {
            let ring = dome.targets(in: band)
            for (a, b) in zip(ring, ring.dropFirst() + [ring[0]]) {
                let d = CaptureDome.angularDistance(a.azimuthDegrees, a.elevationDegrees, b.azimuthDegrees, b.elevationDegrees)
                #expect(d < 2 * GuidedShutter.Configuration().captureRadiusDegrees + 0.5, "\(band) \(a.id)→\(b.id): \(d)°")
            }
        }
        // Rumbo 0 = cámara en +Z; 90 = en +X; moverse hacia la derecha de quien mira la pieza aumenta el rumbo.
        let c = SIMD3<Double>(0, 0, 0)
        #expect(abs(CaptureDome.direction(camera: [0, 0, 1], center: c).azimuthDegrees) < 1e-9)
        #expect(abs(CaptureDome.direction(camera: [1, 0, 0], center: c).azimuthDegrees - 90) < 1e-9)
        #expect(CaptureDome.direction(camera: [0.1, 0, 1], center: c).azimuthDegrees > 0)
        #expect(abs(CaptureDome.direction(camera: [0, 1, 1], center: c).elevationDegrees - 45) < 1e-9)
        #expect(CaptureDome.signedAzimuthDelta(from: 350, to: 10) == 20)
        #expect(CaptureDome.signedAzimuthDelta(from: 10, to: 350) == -20)
    }

    /// Alguien que rodea la pieza a paso lento por las tres alturas, parándose un momento cada pocos grados.
    @Test func walkingAroundCapturesEveryPointOnce() {
        let center = SIMD3<Double>(0.2, 0.8, -0.4)
        var shutter = GuidedShutter(dome: .standard(), center: center)
        var fired: [Int] = []
        var t = 0.0
        for band in [(el: 10.0, n: 24), (el: 35.0, n: 24), (el: 62.0, n: 12)] {
            var az = 0.0
            while az < 375 {
                // Paso: se mueve 3° en 0,1 s (rápido para disparar) y después se queda quieto 0,5 s.
                for still in [false, true, true, true, true, true] {
                    if !still { az += 3 }
                    t += 0.1
                    let frame = Self.frame(center: center, azimuth: az, elevation: band.el, distance: 0.35, time: t)
                    let d = shutter.update(frame)
                    if let target = d.fire {
                        #expect(still, "disparó moviéndose")
                        fired.append(target.id)
                        shutter.markCaptured(target.id, distance: d.view.distance)
                    }
                }
            }
        }
        #expect(Set(fired).count == fired.count, "un punto se fotografió dos veces")
        #expect(shutter.isComplete, "faltan \(60 - shutter.captured.count) puntos")
        #expect(shutter.update(Self.frame(center: center, azimuth: 0, elevation: 18, distance: 0.35, time: t + 1)).hint == .complete)
    }

    @Test func hintsGuideTheUser() {
        let center = SIMD3<Double>(0, 0, 0)
        var shutter = GuidedShutter(dome: .standard(), center: center)
        // Seguimiento limitado.
        var f = Self.frame(center: center, azimuth: 0, elevation: 18, distance: 0.3, time: 0)
        f.trackingNormal = false
        #expect(shutter.update(f).hint == .trackingLimited)
        // Mirando a otro sitio.
        f = Self.frame(center: center, azimuth: 0, elevation: 18, distance: 0.3, time: 0.1)
        f.cameraForward = SIMD3(1, 0, 0)
        #expect(shutter.update(f).hint == .aimAtObject)
        // Sobre un punto pero moviéndose rápido.
        _ = shutter.update(Self.frame(center: center, azimuth: 0, elevation: 18, distance: 0.3, time: 0.2))
        #expect(shutter.update(Self.frame(center: center, azimuth: 6, elevation: 18, distance: 0.3, time: 0.25)).hint == .slowDown)
        // Quieto sobre el punto: pide aguantar y luego dispara.
        var fired: DomeTarget?
        for i in 0..<10 {
            let d = shutter.update(Self.frame(center: center, azimuth: 1, elevation: 18, distance: 0.3, time: 0.4 + Double(i) * 0.1))
            if fired == nil, let t = d.fire { fired = t; shutter.markCaptured(t.id, distance: d.view.distance) }
        }
        #expect(fired?.id == 0)
        // Hecho el punto 0, el siguiente está a 15° hacia un lado y el aviso dice hacia dónde.
        _ = shutter.update(Self.frame(center: center, azimuth: 2, elevation: 18, distance: 0.3, time: 1.9))
        let d = shutter.update(Self.frame(center: center, azimuth: 2, elevation: 18, distance: 0.3, time: 2.2))
        guard case .move(let h, _) = d.hint else { Issue.record("se esperaba mover: \(d.hint)"); return }
        #expect(abs(h) > 8 && abs(h) < 16)
        #expect(d.next?.band == .low)
        // Mucho más lejos que en la primera foto.
        #expect(shutter.update(Self.frame(center: center, azimuth: 15, elevation: 18, distance: 0.7, time: 3)).hint == .moveCloser)
        #expect(shutter.update(Self.frame(center: center, azimuth: 15, elevation: 18, distance: 0.12, time: 4)).hint == .moveFarther)
    }

    /// Con poca luz (exposición larga) hay que estar más quieto; el ruido de la pose no impide disparar.
    @Test func steadinessFollowsTheExposureAndIgnoresJitter() {
        var c = GuidedShutter.Configuration()
        c.limitMotionBlur(exposureSeconds: 1.0 / 120, focalPixels: 2800)
        #expect(c.maxImageMotion > 9 && c.maxImageMotion < 10.5)
        c.limitMotionBlur(exposureSeconds: 1.0 / 30, focalPixels: 2800)
        #expect(c.maxImageMotion == 6)
        c.limitMotionBlur(exposureSeconds: 1.0 / 1000, focalPixels: 2800)
        #expect(c.maxImageMotion == 22)

        // Deslizarse 10 cm/s a 30 cm sin girar ya es ~19 °/s de imagen: con exposición larga, «más despacio».
        let center = SIMD3<Double>(0, 0, 0)
        var config = GuidedShutter.Configuration()
        config.limitMotionBlur(exposureSeconds: 1.0 / 60, focalPixels: 2800)
        var slide = GuidedShutter(dome: .standard(), center: center, configuration: config)
        var hint: GuidedShutter.Hint?
        for i in 0..<10 {
            var f = Self.frame(center: center, azimuth: 0, elevation: 18, distance: 0.3, time: Double(i) / 30)
            f.cameraPosition += SIMD3(0, 0.1 * Double(i) / 30, 0)
            hint = slide.update(f).hint
        }
        #expect(hint == .slowDown)

        // Temblor de pose (±0,5 mm, ±0,05° por fotograma; ARKit suele quedar por debajo) quieto sobre un punto: dispara.
        var rng = LCG(seed: 11)
        var still = GuidedShutter(dome: .standard(), center: center, configuration: config)
        var fired = false
        for i in 0..<30 {
            var f = Self.frame(center: center, azimuth: 0.5, elevation: 18, distance: 0.3, time: Double(i) / 30)
            f.cameraPosition += SIMD3(rng.unit() - 0.5, rng.unit() - 0.5, rng.unit() - 0.5) * 0.001
            f.cameraForward = simd_normalize(f.cameraForward + SIMD3(rng.unit() - 0.5, rng.unit() - 0.5, 0) * 0.0017)
            if still.update(f).fire != nil { fired = true; break }
        }
        #expect(fired, "el ruido de la pose impidió disparar (velocidad \(still.imageMotion) °/s)")
    }

    @Test func nextTargetClimbsWhenARingIsDone() {
        let dome = CaptureDome.standard()
        let low = Set(dome.targets(in: .low).map(\.id))
        let view = ViewDirection(azimuthDegrees: 100, elevationDegrees: 12, distance: 0.3)
        #expect(dome.next(from: view, excluding: low)?.band == .mid)
        #expect(dome.progress(of: .low, captured: low) == (24, 24))
        #expect(abs(dome.progress(captured: low) - 0.4) < 1e-9)
    }

    @Test func locatesThePartFromNoisyPoints() throws {
        var rng = LCG(seed: 7)
        // Cilindro de 3 cm de radio y 15 cm de alto sobre una mesa a 0,7 m, más un 10 % de puntos sueltos.
        var points: [SIMD3<Double>] = []
        for _ in 0..<300 {
            let a = rng.unit() * 2 * .pi, h = rng.unit() * 0.15
            points.append(SIMD3(0.5 + 0.03 * cos(a), 0.7 + h, -0.2 + 0.03 * sin(a)))
        }
        for _ in 0..<30 { points.append(SIMD3(rng.unit() * 2 - 1, 0.7 + rng.unit(), rng.unit() * 2 - 1)) }
        let e = try #require(ObjectLocator.estimate(points: points, tableHeight: 0.7))
        #expect(abs(e.center.x - 0.5) < 0.01 && abs(e.center.z + 0.2) < 0.01)
        #expect(abs(e.center.y - 0.775) < 0.02)
        #expect(e.radius > 0.025 && e.radius < 0.06)
        #expect(abs(e.height - 0.15) < 0.03)
        #expect(ObjectLocator.estimate(points: Array(points.prefix(3)), tableHeight: nil) == nil)
    }

    @Test func opticalAxesMeetAtThePart() throws {
        var rng = LCG(seed: 3)
        let center = SIMD3<Double>(0.1, 0.9, 0.3)
        var rays: [(origin: SIMD3<Double>, direction: SIMD3<Double>)] = []
        for k in 0..<16 {
            let f = Self.frame(center: center, azimuth: Double(k) * 22, elevation: 10 + Double(k % 3) * 20, distance: 0.35, time: 0)
            // Cada foto apunta con hasta ±2° de error.
            let jitter = SIMD3((rng.unit() - 0.5), (rng.unit() - 0.5), (rng.unit() - 0.5)) * 0.07
            rays.append((f.cameraPosition, simd_normalize(f.cameraForward + jitter)))
        }
        let p = try #require(ObjectLocator.closestPoint(toRays: rays))
        #expect(simd_length(p - center) < 0.01)
        // Con el centro inicial 4 cm desviado, el afinado lo corrige; con todas las fotos del mismo lado no se arriesga.
        let refined = try #require(ObjectLocator.refinedCenter(initial: center + SIMD3(0.04, 0, 0), rays: rays))
        #expect(simd_length(refined - center) < 0.01)
        #expect(ObjectLocator.refinedCenter(initial: center, rays: Array(rays.prefix(2))) == nil)
    }

    @Test func rayAndMaskFallback() throws {
        // Cámara a 40 cm de la base, a 30 cm por encima de la mesa, mirando a la pieza; silueta de 8° × 12°.
        let origin = SIMD3<Double>(0, 1.0, 0.4)
        let base = SIMD3<Double>(0, 0.7, 0)
        let e = try #require(ObjectLocator.estimate(rayOrigin: origin, rayDirection: simd_normalize(base - origin), tableHeight: 0.7,
                                                    maskWidthRadians: 8 * .pi / 180, maskHeightRadians: 12 * .pi / 180))
        #expect(e.radius > 0.02 && e.radius < 0.05)
        #expect(e.center.y > 0.7)
        #expect(ObjectLocator.intersect(origin: origin, direction: [0, 1, 0], planeHeight: 0.7) == nil)
    }

    /// Cámara en el punto (rumbo, elevación, distancia) mirando al centro.
    /// Pieza contra la pared: se salta el lado de atrás, la cúpula no lo pide y se da por terminada con el resto; si aun
    /// así se pasa por un punto saltado, se fotografía.
    @Test func skippedSideIsNotRequired() {
        var shutter = GuidedShutter(dome: .standard(), center: .zero)
        let back = shutter.side(around: 180, halfWidth: 60)
        #expect(back.count > 10 && back.allSatisfy { abs(CaptureDome.signedAzimuthDelta(from: 180, to: shutter.dome.target($0)!.azimuthDegrees)) <= 60 })
        shutter.skip(back)
        #expect(shutter.pending.count == shutter.dome.targets.count - back.count)
        // La sugerencia nunca manda atrás.
        let next = shutter.update(Self.frame(center: .zero, azimuth: 150, elevation: 18, distance: 0.3, time: 0)).next
        #expect(next.map { !back.contains($0.id) } ?? false)
        // Con todo lo demás hecho, está completa.
        for t in shutter.pending { shutter.markCaptured(t.id, distance: 0.3) }
        #expect(shutter.isComplete)
        // Un punto saltado que se fotografía deja de estar saltado.
        let one = back.first!
        shutter.markCaptured(one, distance: 0.3)
        #expect(!shutter.skipped.contains(one) && shutter.captured.contains(one))
    }

    /// Lo que faltó, girado media vuelta: se fotografía desde el mismo lado tras girar la pieza.
    @Test func rotatedDomeKeepsOnlyTheMissingPointsTurned() {
        let dome = CaptureDome.standard()
        let missing = dome.targets.filter { abs(CaptureDome.signedAzimuthDelta(from: 180, to: $0.azimuthDegrees)) <= 45 }.map(\.id)
        let turned = dome.rotated(keeping: missing, byDegrees: 180)
        #expect(turned.targets.count == missing.count)
        #expect(turned.targets.map(\.id) == Array(0..<missing.count))
        #expect(turned.targets.allSatisfy { abs(CaptureDome.signedAzimuthDelta(from: 0, to: $0.azimuthDegrees)) <= 45 + 1e-9 })
        #expect(Set(turned.targets.map(\.band)) == Set(missing.compactMap { dome.target($0)?.band }))
    }

    static func frame(center: SIMD3<Double>, azimuth: Double, elevation: Double, distance: Double, time: TimeInterval) -> GuidedShutter.Frame {
        let a = azimuth * .pi / 180, e = elevation * .pi / 180
        let offset = SIMD3(sin(a) * cos(e), sin(e), cos(a) * cos(e)) * distance
        let position = center + offset
        return GuidedShutter.Frame(time: time, cameraPosition: position, cameraForward: simd_normalize(center - position))
    }
}

@Suite("Silueta en vivo")
struct LiveObjectMaskTests {
    @Test func geometryAndOverlay() throws {
        // Disco de radio 10 en una imagen de 40 × 60, centrado en (20, 30).
        var values = [UInt8](repeating: 0, count: 40 * 60)
        for y in 0..<60 { for x in 0..<40 where hypot(Double(x) + 0.5 - 20, Double(y) + 0.5 - 30) <= 10 { values[y * 40 + x] = 255 } }
        let mask = LiveObjectMask(width: 40, height: 60, values: values)
        let box = try #require(mask.boundingBox)
        #expect(abs(box.midX - 0.5) < 0.03 && abs(box.midY - 0.5) < 0.03)
        #expect(abs(box.width - 0.5) < 0.05)
        let c = try #require(mask.centroid)
        #expect(abs(c.x - 0.5) < 0.01 && abs(c.y - 0.5) < 0.01)
        #expect(mask.contains(normalized: CGPoint(x: 0.5, y: 0.5)) && !mask.contains(normalized: CGPoint(x: 0.05, y: 0.05)))
        #expect(abs(mask.area - Double.pi * 100 / 2400) < 0.01)
        let image = try #require(mask.overlayImage(red: 0, green: 0.5, blue: 1))
        #expect(image.width == 40 && image.height == 60)
        #expect(LiveObjectMask(width: 2, height: 2, values: [0, 0, 0, 0]).boundingBox == nil)
    }
}
