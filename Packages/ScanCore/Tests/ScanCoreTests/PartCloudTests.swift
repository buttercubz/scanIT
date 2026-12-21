import CoreGraphics
import Foundation
import Testing
import simd
@testable import ScanCore

/// The part in points from silhouettes, with a box whose faces have each a different color and are known exactly.
@Suite("Part in points")
struct PartCloudTests {
    /// Box of 60 × 40 × 100 mm; +x red, −x green, +z blue, −z yellow, top white, bottom magenta.
    static let half = SIMD3<Double>(0.03, 0.02, 0.05)
    static let size = PixelSize(width: 240, height: 320)
    static let lens = CameraIntrinsics(fx: 260, fy: 260, cx: 120, cy: 160, referenceSize: size)

    static func camera(heading: Double, elevation: Double, distance: Double = 0.35, center: SIMD3<Double> = .zero) -> ShotCamera {
        let a = heading * .pi / 180, e = elevation * .pi / 180
        let out = SIMD3(sin(a) * cos(e), sin(e), cos(a) * cos(e)), right = simd_normalize(simd_cross(SIMD3(0, 1, 0), out)), up = simd_cross(out, right)
        // As ARKit: the sensor lies on its side.
        return ShotCamera(cameraToWorld: simd_double4x4(columns: (SIMD4(-up, 0), SIMD4(right, 0), SIMD4(out, 0), SIMD4(center + out * distance, 1))),
                          intrinsics: lens, size: size)
    }

    /// What that camera sees of the box, in the axes of the box.
    static func photo(_ camera: ShotCamera) -> (image: CGImage, mask: LiveObjectMask) {
        let w = size.width, h = size.height, m = camera.cameraToWorld
        let origin = SIMD3(m.columns.3.x, m.columns.3.y, m.columns.3.z)
        var pixels = [UInt8](repeating: 128, count: w * h * 4), mask = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let a = (Double(x) + 0.5 - lens.cx) / lens.fx, b = (Double(y) + 0.5 - lens.cy) / lens.fy
                let r = m * SIMD4(b, a, -1, 0), d = SIMD3(r.x, r.y, r.z)
                let t0 = (-half - origin) / d, t1 = (half - origin) / d
                let near = simd_min(t0, t1), enter = near.max(), leave = simd_max(t0, t1).min()
                guard enter < leave, enter > 0 else { continue }
                let axis = near.x == enter ? 0 : near.y == enter ? 1 : 2, positive = d[axis] < 0
                let color: SIMD3<UInt8> = switch (axis, positive) {
                case (0, true): SIMD3(220, 20, 20)
                case (0, false): SIMD3(20, 200, 20)
                case (2, true): SIMD3(20, 20, 220)
                case (2, false): SIMD3(220, 220, 20)
                case (_, true): SIMD3(230, 230, 230)
                default: SIMD3(220, 20, 220)
                }
                let i = y * w + x
                mask[i] = 255
                (pixels[4 * i], pixels[4 * i + 1], pixels[4 * i + 2]) = (color.x, color.y, color.z)
            }
        }
        let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: CGDataProvider(data: Data(pixels) as CFData)!,
                            decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
        return (image, LiveObjectMask(width: w, height: h, values: mask))
    }

    static func view(_ id: Int, heading: Double, elevation: Double) throws -> PartCloud.View {
        let c = camera(heading: heading, elevation: elevation), p = photo(c)
        return try #require(PartCloud.View(id: id, camera: c, image: p.image, mask: p.mask))
    }

    static func dome(_ headings: some Sequence<Int>) throws -> [PartCloud.View] {
        try headings.flatMap { h in try [15.0, 40, 68].enumerated().map { i, e in try view(h * 10 + i, heading: Double(h), elevation: e) } }
    }

    /// Distance from the surface of the box, and which color the closest face has.
    static func error(_ p: SIMD3<Float>) -> Double {
        let q = simd_abs(SIMD3<Double>(p)) - half
        return abs(simd_length(simd_max(q, .zero)) + min(q.max(), 0))
    }

    static let guess = (center: SIMD3<Float>(0.01, -0.02, 0.01), radius: Float(0.05))

    @Test("A turn around the part gives its surface and the color of each side") func surfaceAndColors() throws {
        var cloud = PartCloud()
        let points = cloud.add(try Self.dome(stride(from: 0, to: 360, by: 30)), guess: Self.guess)
        #expect(points.positions.count > 1500)
        let errors = points.positions.map(Self.error).sorted()
        // Up to 6 mm are left on top: from 15° up, no photo shows that it is flat.
        #expect(errors[errors.count / 2] < 0.002 && errors[errors.count * 95 / 100] < 0.006, "median \(errors[errors.count / 2]), 95% \(errors[errors.count * 95 / 100])")
        // Points well inside each face, away from the edges.
        var right = 0, count = 0
        for (p, c) in zip(points.positions, points.colors) {
            let q = SIMD3<Double>(p) / Self.half
            let red = c.x > 130, green = c.y > 130, blue = c.z > 130
            if q.x > 0.9, abs(q.y) < 0.7, abs(q.z) < 0.8 { count += 1; right += red && !green && !blue ? 1 : 0 }
            if q.x < -0.9, abs(q.y) < 0.7, abs(q.z) < 0.8 { count += 1; right += !red && green && !blue ? 1 : 0 }
            if q.y > 0.9, abs(q.x) < 0.7, abs(q.z) < 0.8 { count += 1; right += red && green && blue ? 1 : 0 }
        }
        #expect(count > 300 && Double(right) > 0.95 * Double(count), "\(right) of \(count)")
        // The base is not seen: it is not drawn.
        #expect(!zip(points.positions, points.colors).contains { $0.y < -0.022 && $1.y < 90 && $1.x > 130 && $1.z > 130 })
    }

    @Test("From one side only that side is drawn; a wrong first guess is forgotten") func onlyWhatIsSeen() throws {
        var cloud = PartCloud()
        // As in the real lever: the part located 11 cm above where it was.
        let wrong = (center: SIMD3<Float>(0.02, 0.11, 0), radius: Float(0.06))
        let one = cloud.add([try Self.view(0, heading: 90, elevation: 15)], guess: wrong)
        #expect(!one.isEmpty)
        let some = cloud.add(try Self.dome([60, 90, 120]), guess: wrong)
        #expect(!zip(some.positions, some.colors).contains { $0.x < -0.02 && $1.y > 130 && $1.x < 100 }, "nobody has seen the green side")
        let all = cloud.add(try Self.dome(stride(from: 0, to: 360, by: 30)), guess: wrong)
        #expect(all.positions.contains { $0.x < -0.025 })
        #expect(simd_length(all.center) < 0.006 && abs(all.radius - Float(simd_length(Self.half))) < 0.008, "\(all.center), \(all.radius)")
    }

    @Test("A wrong silhouette does not damage it; if the part moves, it starts over") func strays() throws {
        var cloud = PartCloud()
        let good = cloud.add(try Self.dome(stride(from: 0, to: 360, by: 40)), guess: Self.guess)
        let c = Self.camera(heading: 200, elevation: 30), p = Self.photo(c)
        let corner = LiveObjectMask(width: 40, height: 40, values: (0..<1600).map { $0 % 40 < 12 && $0 / 40 < 12 && $0 % 40 > 2 && $0 / 40 > 2 ? 255 : 0 })
        let bad = try #require(PartCloud.View(id: 900, camera: c, image: p.image, mask: corner))
        #expect(cloud.add([bad], guess: Self.guess) == good)
        // The sheet taken for the part, as many times as it happens.
        let sheet = LiveObjectMask(width: 40, height: 40, values: (0..<1600).map { $0 % 40 > 1 && $0 % 40 < 38 && $0 / 40 > 3 && $0 / 40 < 36 ? 255 : 0 })
        for i in 0..<4 { #expect(cloud.add([try #require(PartCloud.View(id: 950 + i, camera: c, image: p.image, mask: sheet))], guess: Self.guess) == good) }
        _ = cloud.add([try Self.view(0, heading: 0, elevation: 15)], guess: Self.guess)
        #expect(cloud.views.count == 27, "the same photo, taken again, replaces the previous one")
        // The same part, 15 cm away: photos of a world that is no longer the same.
        for i in 0..<3 {
            var moved = Self.camera(heading: Double(i) * 50, elevation: 30)
            let q = Self.photo(moved)
            moved.cameraToWorld.columns.3.x += 0.15
            _ = cloud.add([try #require(PartCloud.View(id: 1000 + i, camera: moved, image: q.image, mask: q.mask))], guess: Self.guess)
        }
        #expect(cloud.views.count == 3 && abs(cloud.drawn.center.x - 0.15) < 0.02)
    }

    @Test("Turning the part on the table goes on with the same points") func turned() throws {
        var cloud = PartCloud()
        // The photographer does not move: the part turns 120° each time, and its middle also shifts a bit.
        for turn in 0..<3 {
            let angle = Double(turn) * 120, middle = SIMD3(0.4 + 0.01 * Double(turn), -0.5, 0.2)
            let frame = PartCloud.Frame(anchor: middle, turned: angle)
            for (i, heading) in [-60.0, -30, 0, 30, 60].enumerated() {
                for (j, elevation) in [15.0, 45].enumerated() {
                    let seen = Self.photo(Self.camera(heading: heading - angle, elevation: elevation))
                    let world = Self.camera(heading: heading, elevation: elevation, center: middle)
                    let view = try #require(PartCloud.View(id: turn * 100 + i * 10 + j, camera: frame.camera(world), image: seen.image, mask: seen.mask))
                    _ = cloud.add([view], guess: Self.guess)
                }
            }
        }
        #expect(cloud.views.count == 30, "no photo contradicts the others")
        let errors = cloud.drawn.positions.map(Self.error).sorted()
        #expect(errors[errors.count * 9 / 10] < 0.006, "\(errors[errors.count * 9 / 10])")
        #expect(cloud.drawn.positions.contains { $0.x > 0.025 } && cloud.drawn.positions.contains { $0.x < -0.025 })
    }

    @Test("It is drawn as seen from the camera, with what is behind hidden") func drawing() throws {
        var cloud = PartCloud()
        let points = cloud.add(try Self.dome(stride(from: 0, to: 360, by: 30)), guess: Self.guess), n = 200
        let image = try #require(points.image(from: SIMD3(1, 0.05, 0), pixels: n))
        let data = try #require(image.dataProvider?.data as Data?)
        var red = 0, green = 0, box = (low: SIMD2(n, n), high: SIMD2(0, 0))
        for i in 0..<n * n where data[4 * i + 3] > 0 {
            box.low = pointwiseMin(box.low, SIMD2(i % n, i / n))
            box.high = pointwiseMax(box.high, SIMD2(i % n, i / n))
            let (r, g, b) = (data[4 * i], data[4 * i + 1], data[4 * i + 2])
            if r > 130, g < 100, b < 100 { red += 1 }
            if g > 130, r < 100, b < 100 { green += 1 }
        }
        #expect(red > 1000 && green * 50 < red, "red \(red), green \(green)")
        // From +x the box is 100 mm wide and 40 tall.
        let aspect = Double(box.high.x - box.low.x) / Double(box.high.y - box.low.y)
        #expect(aspect > 2 && aspect < 3, "\(aspect)")
        #expect(PartCloud.Points().image(from: SIMD3(0, 0, 1), pixels: n) == nil)
    }

    @Test("The part is placed from its silhouette and the height of the table", arguments: [20.0, 45, 70]) func placed(elevation: Double) throws {
        for heading in [0.0, 50, 90] {
            let c = Self.camera(heading: heading, elevation: elevation), box = try #require(Self.photo(c).mask.boundingBox)
            let o = SIMD3(c.cameraToWorld.columns.3.x, c.cameraToWorld.columns.3.y, c.cameraToWorld.columns.3.z)
            func ray(_ x: CGFloat, _ y: CGFloat) -> SIMD3<Double> { c.direction(normalized: CGPoint(x: x, y: y)) }
            let e = try #require(ObjectLocator.estimate(rayOrigin: o, bottom: ray(box.midX, box.maxY), top: ray(box.midX, box.minY), left: ray(box.minX, box.midY),
                                                        right: ray(box.maxX, box.midY), tableHeight: -Self.half.y))
            #expect(simd_length(e.center) < 0.035, "\(heading)°, \(elevation)°: \(e)")
            #expect(e.radius > 0.025 && e.radius < 0.075 && e.height >= 0.01 && e.height < 0.12, "\(heading)°, \(elevation)°: \(e)")
            // Knowing more or less where it is, it is never placed worse.
            let near = try #require(ObjectLocator.estimate(rayOrigin: o, bottom: ray(box.midX, box.maxY), top: ray(box.midX, box.minY), left: ray(box.minX, box.midY),
                                                           right: ray(box.maxX, box.midY), tableHeight: -Self.half.y, near: .zero))
            #expect(simd_length(SIMD2(near.center.x, near.center.z)) <= simd_length(SIMD2(e.center.x, e.center.z)) + 1e-9)
        }
    }

    @Test("A wrong start is corrected when the photos agree on another place, never under the table") func wrongStart() throws {
        let part = SIMD3<Double>(0.1, 0.42, -0.2)
        func rays(_ aim: SIMD3<Double>, _ headings: [Double]) -> [(origin: SIMD3<Double>, direction: SIMD3<Double>)] {
            headings.map { h in
                let a = h * .pi / 180, o = part + SIMD3(sin(a) * 0.2, 0.15, cos(a) * 0.2)
                return (o, simd_normalize(aim - o))
            }
        }
        let far = part + SIMD3(0.2, -0.35, 0.2)
        let fixed = try #require(ObjectLocator.refinedCenter(initial: far, rays: rays(part, [0, 20, 40, 60, 80, 100]), tableHeight: 0.4))
        #expect(simd_distance(fixed, part) < 0.001)
        #expect(ObjectLocator.refinedCenter(initial: far, rays: rays(part, [0, 5, 10, 15, 20, 25])) == nil, "all from the same side")
        let low = try #require(ObjectLocator.refinedCenter(initial: part, rays: rays(part - SIMD3(0, 0.07, 0), [0, 30, 60, 90, 120, 150]), tableHeight: 0.4))
        #expect(low.y >= 0.4)
    }
}
