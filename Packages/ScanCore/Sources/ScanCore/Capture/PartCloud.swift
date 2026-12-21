import CoreGraphics
import Foundation
import simd

/// The part in colored points while it is being scanned, on any iPhone: no LiDAR and no reconstruction. It comes from what a
/// guided scan already has of each photo, its position (ARKit) and the silhouette of the part (Vision). Whatever falls outside
/// some silhouette is not part, and what is left takes its color from the photos that see it.
///
/// It is only for looking at: it does not see hollows (no silhouette shows them) and does not go to the Mac.
public struct PartCloud: Sendable {
    /// One photo, reduced to what is needed: the piece of it where the part is.
    public struct View: Sendable {
        /// Point of the dome: a photo taken again replaces the previous one.
        public let id: Int
        /// Size of the whole photo at the scale of the piece, and where the piece is in it.
        let photo: SIMD2<Float>
        let corner: SIMD2<Int32>
        let size: SIMD2<Int32>
        /// Part point → pixel of the photo at that scale (homogeneous, by rows) and optical center.
        let toPixel: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)
        let center: SIMD3<Float>
        /// 0 background, 1 a strip around the part that allows for ARKit's error, 2 its edge, 3 part.
        let mask: [UInt8]
        /// RGBA.
        let pixels: [UInt8]
        /// Ray through the middle of the silhouette and how much it opens (tangent of the half diagonal).
        let axis: SIMD3<Float>
        let spread: Float

        /// Long side of the piece.
        static let longSide = 300.0
        /// Width of the strip, compared with the part: ARKit's error grows with the distance, and the distance with the size.
        static let slack = 0.01

        /// - Parameters:
        ///   - camera: position of the photo in the axes of the part.
        ///   - image: the upright photo, at any size.
        /// `nil` if the silhouette is empty or the edge of the photo cuts it on two sides: it would carve what is there.
        public init?(id: Int, camera: ShotCamera, image: CGImage, mask: LiveObjectMask) {
            guard let box = mask.boundingBox, box.width * box.height > 0.0002 else { return nil }
            let cut = [box.minX < 0.004, box.maxX > 0.996, box.minY < 0.004, box.maxY > 0.996].filter { $0 }.count
            guard cut < 2 else { return nil }
            let full = SIMD2(Double(camera.size.width), Double(camera.size.height))
            let scale = min(1, Self.longSide / max(Double(box.width) * full.x, Double(box.height) * full.y))
            let photo = SIMD2(max(1, (full.x * scale).rounded()), max(1, (full.y * scale).rounded()))
            let slack = max(1, Int((max(Double(box.width) * photo.x, Double(box.height) * photo.y) * Self.slack).rounded())), margin = Double(slack + 2)
            let x0 = max(0, Int(Double(box.minX) * photo.x - margin)), y0 = max(0, Int(Double(box.minY) * photo.y - margin))
            let x1 = min(Int(photo.x), Int((Double(box.maxX) * photo.x + margin).rounded(.up)))
            let y1 = min(Int(photo.y), Int((Double(box.maxY) * photo.y + margin).rounded(.up)))
            let w = x1 - x0, h = y1 - y0
            guard w > 2, h > 2 else { return nil }
            var pixels = [UInt8](repeating: 0, count: w * h * 4)
            let drawn = pixels.withUnsafeMutableBytes { raw -> Bool in
                guard let context = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
                else { return false }
                context.interpolationQuality = .low
                // Core Graphics counts from the bottom.
                context.draw(image, in: CGRect(x: Double(-x0), y: Double(h) - (photo.y - Double(y0)), width: photo.x, height: photo.y))
                return true
            }
            guard drawn else { return nil }

            let m = camera.cameraToWorld.inverse
            let k = camera.intrinsics.scaled(to: PixelSize(width: Int(photo.x), height: Int(photo.y)))
            func row(_ i: Int) -> SIMD4<Double> { SIMD4(m[0][i], m[1][i], m[2][i], m[3][i]) }
            let depth = -row(2)
            // As `ShotCamera.project`: in portrait the sensor was turned 90°.
            let portrait = camera.size.height > camera.size.width
            let u = k.cx * depth + k.fx * (portrait ? row(1) : row(0))
            let v = k.cy * depth + (portrait ? k.fy * row(0) : -k.fy * row(1))
            let c = camera.cameraToWorld.columns.3
            let a = (Double(box.midX) * photo.x - k.cx) / k.fx, b = (Double(box.midY) * photo.y - k.cy) / k.fy
            let local = portrait ? SIMD3(b, a, -1) : SIMD3(a, -b, -1)
            let r = camera.cameraToWorld * SIMD4(local, 0)
            let halfWidth = Double(box.width) * photo.x / 2 / k.fx, halfHeight = Double(box.height) * photo.y / 2 / k.fy

            self.id = id
            self.photo = SIMD2<Float>(photo)
            corner = SIMD2(Int32(x0), Int32(y0))
            size = SIMD2(Int32(w), Int32(h))
            toPixel = (SIMD4<Float>(u), SIMD4<Float>(v), SIMD4<Float>(depth))
            center = SIMD3<Float>(Float(c.x), Float(c.y), Float(c.z))
            let part = (0..<w * h).map { i in
                mask.contains(normalized: CGPoint(x: (Double(x0 + i % w) + 0.5) / photo.x, y: (Double(y0 + i / w) + 0.5) / photo.y))
            }
            let strip = Self.grown(part, width: w, height: h, by: slack), core = Self.grown(part.map(!), width: w, height: h, by: slack)
            self.mask = (0..<w * h).map { part[$0] ? (core[$0] ? 2 : 3) : strip[$0] ? 1 : 0 }
            self.pixels = pixels
            axis = simd_normalize(SIMD3<Float>(Float(r.x), Float(r.y), Float(r.z)))
            spread = Float((halfWidth * halfWidth + halfHeight * halfHeight).squareRoot())
        }

        /// `n` pixels more on every side.
        private static func grown(_ mask: [Bool], width w: Int, height h: Int, by n: Int) -> [Bool] {
            var out = mask
            /// Along one line, both ways: how long ago the last `true` was.
            func spread(_ start: Int, _ stride: Int, _ count: Int, _ line: UnsafeMutableBufferPointer<Bool>, _ copy: inout [Bool]) {
                for k in 0..<count { copy[k] = line[start + k * stride] }
                var ago = n + 1
                for k in 0..<count {
                    ago = copy[k] ? 0 : ago + 1
                    if ago <= n { line[start + k * stride] = true }
                }
                ago = n + 1
                for k in (0..<count).reversed() {
                    ago = copy[k] ? 0 : ago + 1
                    if ago <= n { line[start + k * stride] = true }
                }
            }
            var copy = [Bool](repeating: false, count: max(w, h))
            out.withUnsafeMutableBufferPointer { line in
                for y in 0..<h { spread(y * w, 1, w, line, &copy) }
                for x in 0..<w { spread(x, w, h, line, &copy) }
            }
            return out
        }

        /// Silhouette with `n` pixels more, within the piece.
        func near(_ n: Int) -> [UInt8] { Self.grown(mask.map { $0 > 0 }, width: Int(size.x), height: Int(size.y), by: n).map { $0 ? 1 : 0 } }

        /// Pixel of the piece, or `nil` outside it.
        @inline(__always) func pixel(_ p: SIMD3<Float>) -> (x: Int, y: Int, depth: Float)? {
            let q = SIMD4(p, 1)
            let d = simd_dot(toPixel.2, q)
            guard d > 0.01 else { return nil }
            let x = simd_dot(toPixel.0, q) / d - Float(corner.x), y = simd_dot(toPixel.1, q) / d - Float(corner.y)
            guard x >= 0, y >= 0, x < Float(size.x), y < Float(size.y) else { return nil }
            return (Int(x), Int(y), d)
        }

        /// Focal length in pixels of the piece.
        var focal: Float { simd_length(SIMD3(toPixel.0.x - photo.x / 2 * toPixel.2.x, toPixel.0.y - photo.x / 2 * toPixel.2.y, toPixel.0.z - photo.x / 2 * toPixel.2.z)) }
    }

    /// Axes of the part in one pass: they turn with it when it is turned on the table, so the photos before and after the turn
    /// carve the same volume.
    public struct Frame: Sendable, Equatable {
        /// A point that moves with the part (the part itself or, better, the sheet if it was turned with it), in the ARKit world
        /// of the pass, and where it is in the axes of the part.
        public var anchor: SIMD3<Double>
        public var place: SIMD3<Double>
        /// How much the part has turned since the first pass (degrees, like the headings of the dome).
        public var turned: Double

        public init(anchor: SIMD3<Double>, place: SIMD3<Double> = .zero, turned: Double = 0) {
            (self.anchor, self.place, self.turned) = (anchor, place, turned)
        }

        private var back: simd_quatd { simd_quatd(angle: -turned * .pi / 180, axis: SIMD3(0, 1, 0)) }

        /// World → part.
        public func point(_ p: SIMD3<Double>) -> SIMD3<Double> { back.act(p - anchor) + place }
        public func direction(_ d: SIMD3<Double>) -> SIMD3<Double> { back.act(d) }

        public func camera(_ camera: ShotCamera) -> ShotCamera {
            var out = camera
            let m = camera.cameraToWorld, t = point(SIMD3(m.columns.3.x, m.columns.3.y, m.columns.3.z))
            func turn(_ c: SIMD4<Double>) -> SIMD4<Double> { SIMD4(direction(SIMD3(c.x, c.y, c.z)), 0) }
            out.cameraToWorld = simd_double4x4(columns: (turn(m.columns.0), turn(m.columns.1), turn(m.columns.2), SIMD4(t, 1)))
            return out
        }
    }

    /// What is drawn.
    public struct Points: Sendable, Equatable {
        /// In the axes of the part (m).
        public var positions: [SIMD3<Float>] = []
        public var colors: [SIMD3<UInt8>] = []
        public var center: SIMD3<Float> = .zero
        /// Radius that holds them all, and side of the cell each one stands for.
        public var radius: Float = 0
        public var cell: Float = 0
        public var isEmpty: Bool { positions.isEmpty }
    }

    /// Cells of the volume: first the whole region, to find where the part is in it, and then only its box.
    static let coarse = 40, fine = 180_000
    /// Share of the photos that can leave a point outside without it being discarded: ARKit drifts, and some silhouette misses a
    /// corner. With few photos, none.
    static let tolerance: Float = 0.05

    public private(set) var views: [View] = []
    /// Photos that contradict the rest, in a row, and what is carved so far (painted or not), to notice.
    private var strays: [View] = []
    private var skin: (points: [SIMD3<Float>], cell: Float) = ([], 0)
    public private(set) var drawn = Points()

    public init() {}

    /// Adds photos and carves again, once. A photo that does not match the others is left out: Vision sometimes takes the sheet or
    /// something else for the part. Three in a row that place the part elsewhere mean that it has moved: it starts over with them.
    /// - Parameter guess: where the part was located and its radius (m, axes of the part). It matters only in the first photos.
    @discardableResult
    public mutating func add(_ new: [View], guess: (center: SIMD3<Float>, radius: Float)) -> Points {
        var changed = false
        for view in new {
            let match = views.count >= 5 ? match(view) : .good
            if match == .larger { continue }
            if match == .elsewhere {
                strays.append(view)
                guard strays.count >= 3 else { continue }
                views = strays
            } else if let i = views.firstIndex(where: { $0.id == view.id }) {
                views[i] = view
            } else {
                views.append(view)
            }
            strays = []
            changed = true
        }
        if changed { drawn = carved(guess: guess) }
        return drawn
    }

    private enum Match { case good, larger, elsewhere }

    /// What is carved so far is always larger than the part, so it covers a good silhouette whole. In a real scan of a lever, the
    /// good ones were covered 95–100% and the ones that had taken the sheet for the part, 10–27%.
    private func match(_ view: View) -> Match {
        guard skin.points.count > 20 else { return .good }
        let w = Int(view.size.x), h = Int(view.size.y), focal = view.focal
        var covered = [Bool](repeating: false, count: w * h), inside = 0
        for p in skin.points {
            guard let s = view.pixel(p) else { continue }
            if view.mask[s.y * w + s.x] > 0 { inside += 1 }
            let r = Int((skin.cell * focal / s.depth * 0.6).rounded(.up))
            for y in max(0, s.y - r)...min(h - 1, s.y + r) {
                for x in max(0, s.x - r)...min(w - 1, s.x + r) { covered[y * w + x] = true }
            }
        }
        var both = 0, all = 0
        for i in covered.indices where view.mask[i] >= 2 {
            all += 1
            if covered[i] { both += 1 }
        }
        if both * 2 >= all { return .good }
        return inside * 2 >= skin.points.count ? .larger : .elsewhere
    }

    // MARK: Where and how big

    /// Middle and radius of the part according to the silhouettes: where their axes cross. While they hardly open (first photos),
    /// the crossing says nothing about the distance: `guess`, the part as it was located at the start, decides.
    func region(guess: (center: SIMD3<Float>, radius: Float)) -> (center: SIMD3<Float>, radius: Float) {
        var a = simd_float3x3(diagonal: .init(repeating: 0)), b = SIMD3<Float>.zero
        for v in views {
            let d = v.axis, m = simd_float3x3(diagonal: .init(repeating: 1)) - simd_float3x3(columns: (d * d.x, d * d.y, d * d.z))
            a += m
            b += m * v.center
        }
        // A little pull toward the guess: it only counts while the axes are almost parallel.
        let pull: Float = 0.05 * Float(max(1, views.count))
        a += simd_float3x3(diagonal: .init(repeating: pull * openness))
        b += guess.center * pull * openness
        let center = a.inverse * b
        guard center.x.isFinite, center.y.isFinite, center.z.isFinite else { return guess }
        let radii = views.map { $0.spread * max(0.02, simd_dot(center - $0.center, $0.axis)) }.sorted()
        return (center, radii.isEmpty ? guess.radius : radii[(radii.count - 1) * 3 / 4])
    }

    /// 1 with all the photos from the same side; 0 when the angle between some two of them passes 60°.
    var openness: Float {
        guard let first = views.first else { return 1 }
        let widest = views.map { simd_dot($0.axis, first.axis) }.min() ?? 1
        return max(0, min(1, (widest - 0.5) / 0.5))
    }

    // MARK: Points

    /// Box of cells.
    private struct Grid {
        var origin: SIMD3<Float>
        var step: Float
        var n: SIMD3<Int>
        var count: Int { n.x * n.y * n.z }
        @inline(__always) func point(_ x: Int, _ y: Int, _ z: Int) -> SIMD3<Float> { origin + SIMD3(Float(x), Float(y), Float(z)) * step }
    }

    /// Carves the volume with all the silhouettes and colors what is left.
    private mutating func carved(guess: (center: SIMD3<Float>, radius: Float)) -> Points {
        skin = ([], 0)
        guard !views.isEmpty else { return Points() }
        let region = region(guess: guess), half = region.radius * 1.15
        var grid = Grid(origin: .zero, step: 2 * half / Float(Self.coarse), n: SIMD3(repeating: Self.coarse))
        grid.origin = region.center - SIMD3(repeating: half - grid.step / 2)
        // A thin part can pass between the middles of the big cells: here they count if the silhouette is close.
        let rough = carve(grid, center: region.center, radius: half, reach: 0.9)
        var low = grid.n, high = SIMD3<Int>(repeating: -1)
        for z in 0..<grid.n.z {
            for y in 0..<grid.n.y {
                for x in 0..<grid.n.x where rough[(z * grid.n.y + y) * grid.n.x + x] {
                    low = pointwiseMin(low, SIMD3(x, y, z))
                    high = pointwiseMax(high, SIMD3(x, y, z))
                }
            }
        }
        guard high.x >= 0 else { return Points() }
        let from = grid.point(low.x, low.y, low.z) - grid.step, to = grid.point(high.x, high.y, high.z) + grid.step, box = to - from
        // No finer than the photos.
        let pixel = views.map { simd_distance($0.center, region.center) / $0.focal }.sorted()[views.count / 2]
        let step = max(cbrt(box.x * box.y * box.z / Float(Self.fine)), pixel * 0.9)
        let size = SIMD3<Int>((box.x / step).isFinite ? Int(box.x / step) + 1 : 1, Int(box.y / step) + 1, Int(box.z / step) + 1)
        grid = Grid(origin: from, step: step, n: size)
        let inside = Self.largest(carve(grid, center: region.center, radius: half, reach: 0), grid.n)

        // Skin: cells with some empty neighbor, and which way they face.
        var skin: [SIMD3<Float>] = [], normals: [SIMD3<Float>] = []
        let n = grid.n
        inside.withUnsafeBufferPointer { cells in
            @inline(__always) func at(_ x: Int, _ y: Int, _ z: Int) -> Bool {
                x >= 0 && y >= 0 && z >= 0 && x < n.x && y < n.y && z < n.z && cells[(z * n.y + y) * n.x + x]
            }
            for z in 0..<n.z {
                for y in 0..<n.y {
                    for x in 0..<n.x where cells[(z * n.y + y) * n.x + x] {
                        if at(x - 1, y, z), at(x + 1, y, z), at(x, y - 1, z), at(x, y + 1, z), at(x, y, z - 1), at(x, y, z + 1) { continue }
                        var g = SIMD3<Float>.zero
                        for dz in -2...2 {
                            for dy in -2...2 {
                                for dx in -2...2 where at(x + dx, y + dy, z + dz) { g += SIMD3(Float(dx), Float(dy), Float(dz)) }
                            }
                        }
                        let length = simd_length(g)
                        skin.append(grid.point(x, y, z))
                        normals.append(length > 0 ? -g / length : .zero)
                    }
                }
            }
        }
        self.skin = (skin, step)
        return colored(skin, normals: normals, cell: step)
    }

    /// Only the biggest piece: the rest is something from the background that got into some silhouette.
    private static func largest(_ inside: [Bool], _ n: SIMD3<Int>) -> [Bool] {
        var piece = [Int32](repeating: 0, count: inside.count), sizes: [Int] = [0], stack: [Int] = []
        let steps = [1, -1, n.x, -n.x, n.x * n.y, -n.x * n.y]
        for start in inside.indices where inside[start] && piece[start] == 0 {
            let id = Int32(sizes.count)
            sizes.append(0)
            piece[start] = id
            stack.append(start)
            while let i = stack.popLast() {
                sizes[Int(id)] += 1
                let x = i % n.x, y = i / n.x % n.y
                for (k, d) in steps.enumerated() {
                    let j = i + d
                    if (k == 0 && x == n.x - 1) || (k == 1 && x == 0) || (k == 2 && y == n.y - 1) || (k == 3 && y == 0) || j < 0 || j >= inside.count { continue }
                    if inside[j], piece[j] == 0 {
                        piece[j] = id
                        stack.append(j)
                    }
                }
            }
        }
        guard sizes.count > 2, let best = sizes.indices.max(by: { sizes[$0] < sizes[$1] }) else { return inside }
        // A thin part can come out in several pieces: the ones that are not tiny stay.
        return piece.map { $0 > 0 && (Int($0) == best || sizes[Int($0)] * 5 > sizes[best]) }
    }

    /// Cells inside the silhouettes. `reach`: how far (in cells) the silhouette can be from the middle of the cell.
    private func carve(_ grid: Grid, center: SIMD3<Float>, radius: Float, reach: Float) -> [Bool] {
        let n = grid.n, step = grid.step
        var seen = [UInt8](repeating: 0, count: grid.count), outside = seen
        seen.withUnsafeMutableBufferPointer { seen in
            outside.withUnsafeMutableBufferPointer { outside in
                for view in views {
                    let w = Int(view.size.x), h = Int(view.size.y), corner = SIMD2<Float>(Float(view.corner.x), Float(view.corner.y))
                    let far = reach > 0 ? Int((reach * step * view.focal / max(0.05, simd_distance(view.center, center))).rounded(.up)) : 0
                    let mask = far > 0 ? view.near(far) : view.mask
                    let (mu, mv, md) = view.toPixel
                    // Along x the three coordinates grow by the same amount in every cell.
                    let grow = SIMD3(mu.x, mv.x, md.x) * step
                    mask.withUnsafeBufferPointer { mask in
                        for z in 0..<n.z {
                            for y in 0..<n.y {
                                let p = SIMD4(grid.point(0, y, z), 1)
                                var q = SIMD3(simd_dot(mu, p), simd_dot(mv, p), simd_dot(md, p))
                                var i = (z * n.y + y) * n.x
                                for _ in 0..<n.x {
                                    if q.z > 0.01 {
                                        let u = q.x / q.z, v = q.y / q.z
                                        if u >= 0, v >= 0, u < view.photo.x, v < view.photo.y {
                                            seen[i] &+= 1
                                            let x = Int(u - corner.x + 1) - 1, y = Int(v - corner.y + 1) - 1
                                            let part = u >= corner.x && v >= corner.y && x < w && y < h && mask[y * w + x] > 0
                                            if !part { outside[i] &+= 1 }
                                        }
                                    }
                                    q += grow
                                    i += 1
                                }
                            }
                        }
                    }
                }
            }
        }
        var inside = [Bool](repeating: false, count: seen.count)
        let limit = radius * radius
        for z in 0..<n.z {
            for y in 0..<n.y {
                for x in 0..<n.x {
                    let i = (z * n.y + y) * n.x + x
                    guard seen[i] > 0, Float(outside[i]) <= Self.tolerance * Float(seen[i]) else { continue }
                    inside[i] = simd_length_squared(grid.point(x, y, z) - center) <= limit
                }
            }
        }
        return inside
    }

    /// Color of each point: the photos that see it, above all the ones that see it from the front. What no photo sees is left out.
    private func colored(_ skin: [SIMD3<Float>], normals: [SIMD3<Float>], cell: Float) -> Points {
        var sum = [SIMD4<Float>](repeating: .zero, count: skin.count)
        for view in views {
            let w = Int(view.size.x), h = Int(view.size.y), focal = view.focal
            var nearest = [Float](repeating: .infinity, count: w * h)
            let spots = skin.map { view.pixel($0) }
            for case let s? in spots {
                let r = Int((cell * focal / s.depth * 0.6).rounded(.up))
                for y in max(0, s.y - r)...min(h - 1, s.y + r) {
                    for x in max(0, s.x - r)...min(w - 1, s.x + r) where s.depth < nearest[y * w + x] { nearest[y * w + x] = s.depth }
                }
            }
            for (i, spot) in spots.enumerated() {
                guard let s = spot, view.mask[s.y * w + s.x] >= 2, s.depth < nearest[s.y * w + s.x] + 2.5 * cell else { continue }
                let facing = simd_dot(normals[i], simd_normalize(view.center - skin[i]))
                guard facing > 0.1 else { continue }
                // At the edge of the silhouette the color is half background: only if there is nothing better.
                let o = (s.y * w + s.x) * 4, weight = facing * facing * facing * facing * (view.mask[s.y * w + s.x] == 3 ? 1 : 0.001)
                sum[i] += SIMD4(Float(view.pixels[o]), Float(view.pixels[o + 1]), Float(view.pixels[o + 2]), 1) * weight
            }
        }
        // What faces the table is not seen, and points no photo sees well (only at the edge of the silhouette) are usually paper:
        // with enough photos they are left out.
        let enough: Float = views.count < 8 ? 0 : 0.004
        let kept = sum.indices.filter { sum[$0].w > enough && normals[$0].y > -0.6 }
        // Exposure of its own: a black part would not be seen, neither over the camera nor over anything dark.
        let light = kept.map { max(sum[$0].x, sum[$0].y, sum[$0].z) / sum[$0].w }.sorted()
        let gain = light.isEmpty ? 1 : max(1, min(4, 160 / max(1, light[light.count / 2])))
        var out = Points(cell: cell), low = SIMD3<Float>(repeating: .infinity), high = -low
        for i in kept {
            out.positions.append(skin[i])
            // A little light from above gives relief to parts of a single color.
            let c = sum[i] / sum[i].w * gain * (0.82 + 0.18 * normals[i].y)
            out.colors.append(SIMD3(UInt8(min(255, c.x)), UInt8(min(255, c.y)), UInt8(min(255, c.z))))
            low = simd_min(low, skin[i])
            high = simd_max(high, skin[i])
        }
        guard !out.isEmpty else { return out }
        out.center = (low + high) / 2
        out.radius = out.positions.map { simd_distance($0, out.center) }.max() ?? 0
        return out
    }
}

extension PartCloud.Points {
    /// Drawing of the points seen from `direction` (from the part toward the viewer, y up), on a transparent background.
    /// - Parameter radius: how much fits in half the image (m); `nil`, all of it.
    public func image(from direction: SIMD3<Float>, pixels n: Int, radius: Float? = nil) -> CGImage? {
        guard !isEmpty, n > 8 else { return nil }
        let back = simd_normalize(direction)
        // Looking straight down there is no "up": the head of the image is then the far side.
        let side = simd_cross(SIMD3<Float>(0, 1, 0), back)
        let right = simd_length(side) > 0.02 ? simd_normalize(side) : SIMD3(1, 0, 0), up = simd_cross(back, right)
        let scale = Float(n) / 2 * 0.96 / max(radius ?? self.radius, 1e-4), dot = max(1, Int((cell * scale * 0.8).rounded()))
        let cover = Int((cell * scale * 0.75).rounded(.up))
        var nearest = [Float](repeating: -.infinity, count: n * n)
        var spots: [(x: Int, y: Int, depth: Float)] = []
        spots.reserveCapacity(positions.count)
        for p in positions {
            let d = p - center
            let s = (x: Int(Float(n) / 2 + simd_dot(d, right) * scale), y: Int(Float(n) / 2 - simd_dot(d, up) * scale), depth: simd_dot(d, back))
            spots.append(s)
            guard s.x >= 0, s.y >= 0, s.x < n, s.y < n else { continue }
            for y in max(0, s.y - cover)...min(n - 1, s.y + cover) {
                for x in max(0, s.x - cover)...min(n - 1, s.x + cover) where s.depth > nearest[y * n + x] { nearest[y * n + x] = s.depth }
            }
        }
        var pixels = [UInt8](repeating: 0, count: n * n * 4)
        for (i, s) in spots.enumerated() {
            guard s.x >= 0, s.y >= 0, s.x < n, s.y < n, s.depth > nearest[s.y * n + s.x] - 1.8 * cell else { continue }
            let c = colors[i]
            for y in s.y..<min(n, s.y + dot) {
                for x in s.x..<min(n, s.x + dot) {
                    let o = (y * n + x) * 4
                    (pixels[o], pixels[o + 1], pixels[o + 2], pixels[o + 3]) = (c.x, c.y, c.z, 255)
                }
            }
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(width: n, height: n, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: n * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

/// Computes the points off the main thread.
public actor PartCloudBuilder {
    private var cloud = PartCloud()

    public init() {}

    public struct Photo: Sendable {
        /// Point of the dome.
        var id: Int
        var camera: ShotCamera
        var image: CGImage
        var mask: LiveObjectMask

        public init(id: Int, camera: ShotCamera, image: CGImage, mask: LiveObjectMask) {
            (self.id, self.camera, self.image, self.mask) = (id, camera, image, mask)
        }
    }

    public func add(_ photos: [Photo], guess: (center: SIMD3<Float>, radius: Float)) -> PartCloud.Points {
        cloud.add(photos.compactMap { PartCloud.View(id: $0.id, camera: $0.camera, image: $0.image, mask: $0.mask) }, guess: guess)
    }
}
