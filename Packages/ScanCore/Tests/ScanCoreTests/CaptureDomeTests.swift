import Foundation
import simd
import Testing
@testable import ScanCore

@Suite("Guided dome")
struct CaptureDomeTests {
    @Test func layoutAndGeometry() {
        let dome = CaptureDome.standard()
        #expect(dome.targets.count == 60)
        #expect(dome.targets.map(\.id) == Array(0..<60))
        #expect(CaptureDome.standard(flipped: true).targets.count == 28)
        // Neighbors on the same ring are less than two capture radii apart: no gaps without a point.
        for band in dome.bands {
            let ring = dome.targets(in: band)
            for (a, b) in zip(ring, ring.dropFirst() + [ring[0]]) {
                let d = CaptureDome.angularDistance(a.azimuthDegrees, a.elevationDegrees, b.azimuthDegrees, b.elevationDegrees)
                #expect(d < 2 * GuidedShutter.Configuration().captureRadiusDegrees + 0.5, "\(band) \(a.id)→\(b.id): \(d)°")
            }
        }
        // Heading 0 = camera at +Z; 90 = at +X; moving to the right of whoever looks at the part increases the heading.
        let c = SIMD3<Double>(0, 0, 0)
        #expect(abs(CaptureDome.direction(camera: [0, 0, 1], center: c).azimuthDegrees) < 1e-9)
        #expect(abs(CaptureDome.direction(camera: [1, 0, 0], center: c).azimuthDegrees - 90) < 1e-9)
        #expect(CaptureDome.direction(camera: [0.1, 0, 1], center: c).azimuthDegrees > 0)
        #expect(abs(CaptureDome.direction(camera: [0, 1, 1], center: c).elevationDegrees - 45) < 1e-9)
        #expect(CaptureDome.signedAzimuthDelta(from: 350, to: 10) == 20)
        #expect(CaptureDome.signedAzimuthDelta(from: 10, to: 350) == -20)
    }

    /// Someone walking slowly around the part at all three heights, stopping for a moment every few degrees.
    @Test func walkingAroundCapturesEveryPointOnce() {
        let center = SIMD3<Double>(0.2, 0.8, -0.4)
        var shutter = GuidedShutter(dome: .standard(), center: center)
        var fired: [Int] = []
        var t = 0.0
        for band in [(el: 10.0, n: 24), (el: 35.0, n: 24), (el: 62.0, n: 12)] {
            var az = 0.0
            while az < 375 {
                // Step: moves 3° in 0.1 s (fast to shoot) and then stays still for 0.5 s.
                for still in [false, true, true, true, true, true] {
                    if !still { az += 3 }
                    t += 0.1
                    let frame = Self.frame(center: center, azimuth: az, elevation: band.el, distance: 0.35, time: t)
                    let d = shutter.update(frame)
                    if let target = d.fire {
                        #expect(still, "it shot while moving")
                        fired.append(target.id)
                        shutter.markCaptured(target.id, distance: d.view.distance)
                    }
                }
            }
        }
        #expect(Set(fired).count == fired.count, "a point was photographed twice")
        #expect(shutter.isComplete, "\(60 - shutter.captured.count) points missing")
        #expect(shutter.update(Self.frame(center: center, azimuth: 0, elevation: 18, distance: 0.35, time: t + 1)).hint == .complete)
    }

    @Test func hintsGuideTheUser() {
        let center = SIMD3<Double>(0, 0, 0)
        var shutter = GuidedShutter(dome: .standard(), center: center)
        // Limited tracking.
        var f = Self.frame(center: center, azimuth: 0, elevation: 18, distance: 0.3, time: 0)
        f.trackingNormal = false
        #expect(shutter.update(f).hint == .trackingLimited)
        // Looking somewhere else.
        f = Self.frame(center: center, azimuth: 0, elevation: 18, distance: 0.3, time: 0.1)
        f.cameraForward = SIMD3(1, 0, 0)
        #expect(shutter.update(f).hint == .aimAtObject)
        // On a point but moving fast.
        _ = shutter.update(Self.frame(center: center, azimuth: 0, elevation: 18, distance: 0.3, time: 0.2))
        #expect(shutter.update(Self.frame(center: center, azimuth: 6, elevation: 18, distance: 0.3, time: 0.25)).hint == .slowDown)
        // Still on the point: it asks to hold and then shoots.
        var fired: DomeTarget?
        for i in 0..<10 {
            let d = shutter.update(Self.frame(center: center, azimuth: 1, elevation: 18, distance: 0.3, time: 0.4 + Double(i) * 0.1))
            if fired == nil, let t = d.fire { fired = t; shutter.markCaptured(t.id, distance: d.view.distance) }
        }
        #expect(fired?.id == 0)
        // With point 0 done, the next one is 15° to one side and the hint says which way.
        _ = shutter.update(Self.frame(center: center, azimuth: 2, elevation: 18, distance: 0.3, time: 1.9))
        let d = shutter.update(Self.frame(center: center, azimuth: 2, elevation: 18, distance: 0.3, time: 2.2))
        guard case .move(let h, _) = d.hint else { Issue.record("expected a move: \(d.hint)"); return }
        #expect(abs(h) > 8 && abs(h) < 16)
        #expect(d.next?.band == .low)
        // Much farther away than in the first photo.
        #expect(shutter.update(Self.frame(center: center, azimuth: 15, elevation: 18, distance: 0.7, time: 3)).hint == .moveCloser)
        #expect(shutter.update(Self.frame(center: center, azimuth: 15, elevation: 18, distance: 0.12, time: 4)).hint == .moveFarther)
    }

    /// In low light (long exposure) you have to be stiller; pose noise does not prevent shooting.
    @Test func steadinessFollowsTheExposureAndIgnoresJitter() {
        var c = GuidedShutter.Configuration()
        c.limitMotionBlur(exposureSeconds: 1.0 / 120, focalPixels: 2800)
        #expect(c.maxImageMotion > 9 && c.maxImageMotion < 10.5)
        c.limitMotionBlur(exposureSeconds: 1.0 / 30, focalPixels: 2800)
        #expect(c.maxImageMotion == 6)
        c.limitMotionBlur(exposureSeconds: 1.0 / 1000, focalPixels: 2800)
        #expect(c.maxImageMotion == 22)

        // Sliding 10 cm/s at 30 cm without turning is already ~19°/s of image motion: with a long exposure, "slower".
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

        // Pose jitter (±0.5 mm, ±0.05° per frame; ARKit usually stays below that) while still on a point: it shoots.
        var rng = LCG(seed: 11)
        var still = GuidedShutter(dome: .standard(), center: center, configuration: config)
        var fired = false
        for i in 0..<30 {
            var f = Self.frame(center: center, azimuth: 0.5, elevation: 18, distance: 0.3, time: Double(i) / 30)
            f.cameraPosition += SIMD3(rng.unit() - 0.5, rng.unit() - 0.5, rng.unit() - 0.5) * 0.001
            f.cameraForward = simd_normalize(f.cameraForward + SIMD3(rng.unit() - 0.5, rng.unit() - 0.5, 0) * 0.0017)
            if still.update(f).fire != nil { fired = true; break }
        }
        #expect(fired, "pose noise prevented shooting (speed \(still.imageMotion)°/s)")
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
        // Cylinder 3 cm in radius and 15 cm tall on a table at 0.7 m, plus 10% stray points.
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
            // Each photo aims with up to ±2° of error.
            let jitter = SIMD3((rng.unit() - 0.5), (rng.unit() - 0.5), (rng.unit() - 0.5)) * 0.07
            rays.append((f.cameraPosition, simd_normalize(f.cameraForward + jitter)))
        }
        let p = try #require(ObjectLocator.closestPoint(toRays: rays))
        #expect(simd_length(p - center) < 0.01)
        // With the initial center 4 cm off, refinement corrects it; with all photos from the same side it takes no chances.
        let refined = try #require(ObjectLocator.refinedCenter(initial: center + SIMD3(0.04, 0, 0), rays: rays))
        #expect(simd_length(refined - center) < 0.01)
        #expect(ObjectLocator.refinedCenter(initial: center, rays: Array(rays.prefix(2))) == nil)
    }

    @Test func rayAndMaskFallback() throws {
        // Camera 40 cm from the base, 30 cm above the table, looking at the part; silhouette of 8° × 12°.
        let origin = SIMD3<Double>(0, 1.0, 0.4)
        let base = SIMD3<Double>(0, 0.7, 0)
        let e = try #require(ObjectLocator.estimate(rayOrigin: origin, rayDirection: simd_normalize(base - origin), tableHeight: 0.7,
                                                    maskWidthRadians: 8 * .pi / 180, maskHeightRadians: 12 * .pi / 180))
        #expect(e.radius > 0.02 && e.radius < 0.05)
        #expect(e.center.y > 0.7)
        #expect(ObjectLocator.intersect(origin: origin, direction: [0, 1, 0], planeHeight: 0.7) == nil)
    }

    /// Camera at the point (heading, elevation, distance) looking at the center.
    /// Part against the wall: the back side is skipped, the dome does not ask for it and counts as finished with the rest;
    /// if you still pass by a skipped point, it is photographed.
    @Test func skippedSideIsNotRequired() {
        var shutter = GuidedShutter(dome: .standard(), center: .zero)
        let back = shutter.side(around: 180, halfWidth: 60)
        #expect(back.count > 10 && back.allSatisfy { abs(CaptureDome.signedAzimuthDelta(from: 180, to: shutter.dome.target($0)!.azimuthDegrees)) <= 60 })
        shutter.skip(back)
        #expect(shutter.pending.count == shutter.dome.targets.count - back.count)
        // The suggestion never sends you back.
        let next = shutter.update(Self.frame(center: .zero, azimuth: 150, elevation: 18, distance: 0.3, time: 0)).next
        #expect(next.map { !back.contains($0.id) } ?? false)
        // With everything else done, it is complete.
        for t in shutter.pending { shutter.markCaptured(t.id, distance: 0.3) }
        #expect(shutter.isComplete)
        // A skipped point that gets photographed is no longer skipped.
        let one = back.first!
        shutter.markCaptured(one, distance: 0.3)
        #expect(!shutter.skipped.contains(one) && shutter.captured.contains(one))
    }

    /// What was missing, turned half a turn: it is photographed from the same side after turning the part.
    @Test func rotatedDomeKeepsOnlyTheMissingPointsTurned() {
        let dome = CaptureDome.standard()
        let missing = dome.targets.filter { abs(CaptureDome.signedAzimuthDelta(from: 180, to: $0.azimuthDegrees)) <= 45 }.map(\.id)
        let turned = dome.rotated(keeping: missing, byDegrees: 180)
        #expect(turned.targets.count == missing.count)
        #expect(Set(turned.targets.map(\.id)) == Set(missing))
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

@Suite("Live silhouette")
struct LiveObjectMaskTests {
    @Test func geometryAndOverlay() throws {
        // Disk of radius 10 in a 40 × 60 image, centered at (20, 30).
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
