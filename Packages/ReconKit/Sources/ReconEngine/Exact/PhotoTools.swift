import CoreGraphics
import CoreText
import Foundation
import ImageIO
import ScanCore
import simd

/// Looking and measuring in the photos with calibrated cameras: a face of the part seen head-on with a ruler on top, a
/// detail enlarged to photo resolution, points located across photos and sections of the part. This way an engraved detail
/// of half a millimeter, which the mesh does not capture, can be measured and drawn into the model.
public enum PhotoTools {
    /// Cameras and parts in the STL system (the one the AI sees).
    public struct Bench: @unchecked Sendable {
        public var folder: SessionFolder
        public var manifest: SessionManifest
        public var cameras: [PartCamera]
        /// What is being looked at: the model draft if requested; otherwise, the part being printed.
        public var mesh: TriangleMesh
        public var rays: RayMesh
        public var refined: Bool

        public init(folder: SessionFolder, draft: Bool) throws {
            self.folder = folder
            manifest = try folder.readManifest()
            let prepared = try PrintPart.prepare(folder: folder)
            var frame = prepared.part.frame
            frame.translation.z -= prepared.bedShift
            guard let data = try? Data(contentsOf: folder.posesURL), let poses = try? ScanJSON.decoder().decode(PoseFile.self, from: data) else {
                throw ReconError.missingPoses
            }
            let exact = draft ? ExactModel.load(folder, id: ExactModel.draftID) : nil
            // With a fitted model, the repositioned cameras are the good ones; with the scanned mesh, its own.
            refined = (exact != nil || prepared.report.exactModel != nil) && CameraRefinement.load(folder, poses: poses) != nil
            cameras = Diagnostics.cameras(folder: folder, manifest: manifest, poses: poses, frame: frame, refined: refined).0
            mesh = try exact.map { try $0.placed(folder, in: frame) } ?? prepared.part.mesh
            rays = RayMesh(mesh: mesh)
        }

        func camera(_ index: Int) throws -> PartCamera {
            guard let c = cameras.first(where: { $0.shotIndex == index }) else { throw ShapeError("photo #\(index) does not exist or is not aligned") }
            return c
        }

        /// Is that point visible from the camera (with nothing of the part in front)?
        func sees(_ camera: PartCamera, _ p: SIMD3<Double>, slack: Double = 2.5) -> Bool {
            let d = simd_distance(p, camera.center)
            return rays.intersect(origin: SIMD3<Float>(camera.center), direction: SIMD3<Float>((p - camera.center) / d), minDistance: 1,
                                  maxDistance: Float(max(2, d - slack))) == nil
        }
    }

    /// Color photo, portrait, whole.
    struct ColorPhoto {
        var width: Int, height: Int
        var pixels: [UInt8] // RGBX
        init?(_ url: URL) {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                      kCGImageSourceThumbnailMaxPixelSize: 4032] as CFDictionary) else { return nil }
            let w = image.width, h = image.height
            var v = [UInt8](repeating: 0, count: w * h * 4)
            let ok = v.withUnsafeMutableBytes { b -> Bool in
                guard let c = CGContext(data: b.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
                c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
                return true
            }
            guard ok else { return nil }
            width = w; height = h; pixels = v
        }
        /// `nil` outside the photo.
        func at(_ p: SIMD2<Double>) -> SIMD3<Float>? {
            let x = p.x - 0.5, y = p.y - 0.5
            guard x >= 0, y >= 0, x < Double(width - 1), y < Double(height - 1) else { return nil }
            let i = Int(x), j = Int(y), fx = Float(x - Double(i)), fy = Float(y - Double(j))
            func px(_ a: Int, _ b: Int) -> SIMD3<Float> { let o = (b * width + a) * 4; return SIMD3(Float(pixels[o]), Float(pixels[o + 1]), Float(pixels[o + 2])) }
            return (px(i, j) * (1 - fx) + px(i + 1, j) * fx) * (1 - fy) + (px(i, j + 1) * (1 - fx) + px(i + 1, j + 1) * fx) * fy
        }
    }

    // MARK: - A face, head-on and with a ruler

    public struct FaceOptions: Sendable {
        /// System of the face (the model's, if there is one) and plane: u, v in the plane; `at`, its height.
        public var place = try! ShapePlacement()
        public var plane = ShapeModel.Plane.xz
        public var at = 0.0
        /// Where to look from: +1 from the positive side of the normal, −1 from the negative side.
        public var side = 1.0
        public var lo = SIMD2<Double>(0, 0)
        public var hi = SIMD2<Double>(10, 10)
        /// Specific photo; `nil`: the one that sees it best.
        public var photo: Int?
        /// Boost the contrast (dark parts).
        public var enhance = true
        /// Relief map: combines several photos and shows in dark everything that stands out (lines, lettering, slots),
        /// whether it is shiny or not. Depending on how the light hits it, the same line comes out light in one photo and
        /// dark in another.
        public var relief = false
        /// Draw the edges of the model or of the part on top.
        public var edges = false
        /// Place each pixel on the surface of the part (not on a plane): what is more recessed or more protruding than the
        /// plane also stays in place. Requires a reliable model or mesh.
        public var onSurface = true
        public init() {}
    }

    /// Point of the part that corresponds to (u, v) looking at a face head-on: the one on the surface if there is one near
    /// the plane, and otherwise the one on the plane.
    static func point(_ bench: Bench, _ place: ShapePlacement, _ plane: ShapeModel.Plane, _ at: Double, _ side: Double, _ q: SIMD2<Double>, onSurface: Bool,
                      reach: Double = 12) -> SIMD3<Double> {
        let p = place.world(plane.join(q, at))
        guard onSurface else { return p }
        let n = place.rotation * plane.join(.zero, 1) * (side < 0 ? -1 : 1), from = p + n * reach
        guard let hit = bench.rays.intersect(origin: SIMD3<Float>(from), direction: SIMD3<Float>(-n), minDistance: 0.01, maxDistance: Float(2 * reach)) else { return p }
        // If it started inside the part, the first thing crossed is the back face: it is not valid.
        let (a, b, c) = bench.mesh.triangle(hit.triangle), face = simd_cross(b - a, c - a)
        return simd_dot(SIMD3<Double>(face), n) > 0 ? SIMD3<Double>(hit.point) : p
    }

    public struct Picture: @unchecked Sendable {
        public var image: CGImage
        public var text: String
        public var photo: Int
        /// Area of the part it shows (so the app can highlight it).
        public var center: SIMD3<Double>
        public var radius: Double
    }

    public static func face(_ bench: Bench, _ o: FaceOptions) throws -> Picture {
        let size = o.hi - o.lo
        guard size.min() > 0.5, size.max() < 1000 else { throw ShapeError("the box [u0, v0, u1, v1] must measure between 0.5 and 1000 mm") }
        let rotation = o.place.rotation, k0 = o.place.scale
        func world(_ u: Double, _ v: Double) -> SIMD3<Double> { o.place.world(o.plane.join(SIMD2(u, v), o.at)) }
        let center = world((o.lo.x + o.hi.x) / 2, (o.lo.y + o.hi.y) / 2)
        let normal = rotation * o.plane.join(.zero, 1) * (o.side < 0 ? -1 : 1)
        let corners = [world(o.lo.x, o.lo.y), world(o.hi.x, o.lo.y), world(o.hi.x, o.hi.y), world(o.lo.x, o.hi.y)]

        // Which photos see it best: head-on, close, whole and with nothing in front.
        func resolution(_ c: PartCamera) -> Double {
            let view = simd_normalize(c.center - center), cosine = simd_dot(view, normal)
            guard cosine > 0.25 else { return 0 }
            let inside = (corners + [center]).filter { c.project($0) != nil }.count
            guard inside >= 3 else { return 0 }
            return c.fx / simd_distance(c.center, center) * cosine * Double(inside) / 5
        }
        let sharp = Dictionary(uniqueKeysWithValues: bench.cameras.map { ($0.shotIndex, bench.folder.readMeta(index: $0.shotIndex)?.quality?.laplacianVariance ?? 0) })
        let typical = max(1e-9, sharp.values.sorted()[max(0, sharp.count / 2)])
        var ranked: [(camera: PartCamera, score: Double, resolution: Double)] = []
        if let wanted = o.photo {
            let c = try bench.camera(wanted), r = resolution(c)
            guard r > 0 else { throw ShapeError("photo #\(wanted) does not see that face (or sees it edge-on): try another one or change side") }
            ranked = [(c, r, r)]
        } else {
            ranked = bench.cameras.compactMap { c in
                let r = resolution(c)
                guard r > 0, bench.sees(c, center) || bench.sees(c, corners[0] * 0.3 + corners[2] * 0.7) else { return nil }
                return (c, r * pow(min(3, max(0.2, (sharp[c.shotIndex] ?? typical) / typical)), 0.25), r)
            }.sorted { $0.score > $1.score }
        }
        guard let best = ranked.first else {
            let facing = bench.cameras.filter { resolution($0) > 0 }.count
            throw ShapeError(facing > 0 ? "\(facing) photos point that way, but the part itself blocks that plane: at has to be the surface (e.g. the face, not the center of the part)"
                : "no photo looks at that face head-on: try the other side, or check plane and rect")
        }
        let scale = min(1200 / size.x, 1200 / size.y, 40) // px per mm
        let w = max(2, Int(size.x * scale)), h = max(2, Int(size.y * scale))
        // View from the side of the normal: otherwise the face would come out mirrored.
        let e1 = rotation * (o.plane.join([1, 0], 0)), e2 = rotation * (o.plane.join([0, 1], 0))
        let mirrored = simd_dot(simd_cross(e1, e2), normal) < 0
        // Where each pixel of the image is on the part (once, for all photos).
        let onSurface = o.onSurface && bench.refined
        let spots = UnsafeMutableBufferPointer<SIMD3<Double>>.allocate(capacity: w * h)
        _ = spots.initialize(from: repeatElement(.zero, count: w * h))
        defer { spots.deallocate() }
        nonisolated(unsafe) let spot = spots
        DispatchQueue.concurrentPerform(iterations: h) { y in
            for x in 0..<w {
                let u = mirrored ? o.hi.x - (Double(x) + 0.5) / scale : o.lo.x + (Double(x) + 0.5) / scale
                spot[y * w + x] = point(bench, o.place, o.plane, o.at, o.side, SIMD2(u, o.hi.y - (Double(y) + 0.5) / scale), onSurface: onSurface)
            }
        }
        func straight(_ camera: PartCamera) throws -> [SIMD3<Float>] {
            guard let shot = bench.manifest.shot(index: camera.shotIndex), let photo = ColorPhoto(try bench.folder.resolve(shot.frameFile)) else {
                throw ShapeError("could not read photo #\(camera.shotIndex)")
            }
            let k = SIMD2(Double(photo.width) / camera.width, Double(photo.height) / camera.height)
            var pixels = [SIMD3<Float>](repeating: SIMD3(repeating: 128), count: w * h)
            for i in 0..<(w * h) { if let q = camera.pixel(spots[i]), let c = photo.at(q * k) { pixels[i] = c } }
            return pixels
        }
        let window = max(12, Int(6 * scale)), soft = 0.09 * scale
        // Combining photos only makes sense with the cameras well placed.
        let used = o.relief && bench.refined && o.photo == nil ? Array(ranked.filter { $0.resolution > best.resolution * 0.55 }.prefix(7)) : [best]
        var pixels: [SIMD3<Float>]
        if o.relief {
            var sum = [Float](repeating: 0, count: w * h)
            for r in used {
                var p = try straight(r.camera)
                enhance(&p, w, h, window: window, soft: soft)
                for i in p.indices { let d = (p[i].x - 128) / 42; sum[i] += min(9, d * d) }
            }
            pixels = sum.map { SIMD3(repeating: 235 - 95 * max(0, ($0 / Float(used.count)).squareRoot() - 0.45)) }
        } else {
            pixels = try straight(best.camera)
            if o.enhance { enhance(&pixels, w, h, window: window, soft: soft) }
        }
        let place: (SIMD2<Double>) -> SIMD2<Double> = { q in
            SIMD2((mirrored ? o.hi.x - q.x : q.x - o.lo.x) * scale, (o.hi.y - q.y) * scale)
        }
        let names: (String, String) = switch o.plane { case .xy: ("x", "y"); case .xz: ("x", "z"); case .yz: ("y", "z") }
        let segments = o.edges ? edgeSegments(bench, near: center, reach: simd_length(size) * k0 / 2 + 5, from: center + normal * 400) : []
        let image = try draw(pixels, w, h) { c in
            for s in segments {
                func flat(_ p: SIMD3<Double>) -> SIMD2<Double> { place(o.plane.split2(o.place.local(p))) }
                line(c, flat(s.0), flat(s.1), CGColor(red: 1, green: 0.2, blue: 0.8, alpha: 0.9), 1.5)
            }
            ruler(c, lo: o.lo, hi: o.hi, scale: scale, width: Double(w), height: Double(h), names: names, place: place)
        }
        // How misleading the photo's angle is.
        let look = simd_normalize(center - best.camera.center), along = simd_dot(look, normal)
        let drift = SIMD2(-simd_dot(look, simd_normalize(e1)) / along, -simd_dot(look, simd_normalize(e2)) / along)
        let others = ranked.dropFirst().prefix(4).map { "#\($0.camera.shotIndex)" }.joined(separator: ", ")
        let text = String(format: "Photo #%d laid head-on over the plane %@ = %.2f mm (%@ horizontal, %@ vertical%@). ", best.camera.shotIndex,
                          o.plane == .xy ? "z" : o.plane == .xz ? "y" : "x", o.at, names.0, names.1, mirrored ? "; the horizontal axis increases to the left" : "")
            + String(format: "Actual resolution: %.1f photo pixels per mm. ", best.resolution)
            + (onSurface ? "Projected onto the part's surface: what the model already has right stays in place even if it is not in that plane; " : "Only what is in that plane stays in place; ")
            + String(format: "what in reality protrudes 1 mm more comes out shifted (%+.2f, %+.2f) mm in (%@, %@), and what is recessed, the other way round.", drift.x, drift.y, names.0, names.1)
            + (o.relief ? " Relief map from \(used.count) photo(s) (\(used.map { "#\($0.camera.shotIndex)" }.joined(separator: ", "))): dark = line, edge or letter; color changes also show up." : "")
            + (others.isEmpty ? "" : " Other photos that see it well: \(others).") + (bench.refined ? "" : " Cameras not repositioned: positions may jitter ~1 mm until a model is fitted (fit_model).")
        return Picture(image: image, text: text, photo: best.camera.shotIndex, center: center, radius: simd_length(size) * k0 / 2)
    }

    // MARK: - A detail, enlarged

    public static func zoom(_ bench: Bench, index: Int, center: SIMD3<Double>, radius: Double, enhance wanted: Bool, edges: Bool) throws -> Picture {
        guard radius >= 1, radius <= 400 else { throw ShapeError("radius between 1 and 400 mm") }
        let camera = try bench.camera(index)
        guard let q = camera.pixel(center) else { throw ShapeError("that point is behind photo #\(index)") }
        guard let shot = bench.manifest.shot(index: index), let photo = ColorPhoto(try bench.folder.resolve(shot.frameFile)) else { throw ShapeError("could not read photo #\(index)") }
        let perMM = camera.fx / simd_distance(camera.center, center), half = max(40, radius * perMM)
        let scale = min(6, 1100 / (2 * half)), n = max(2, Int(2 * half * scale))
        let k = Double(photo.width) / camera.width, corner = q - half
        var pixels = [SIMD3<Float>](repeating: .zero, count: n * n)
        for y in 0..<n { for x in 0..<n {
            pixels[y * n + x] = photo.at((corner + (SIMD2(Double(x), Double(y)) + 0.5) / scale) * k) ?? .zero
        } }
        if wanted { stretch(&pixels) }
        let segments = edges ? edgeSegments(bench, near: center, reach: radius * 1.6, from: camera.center) : []
        let image = try draw(pixels, n, n) { c in
            for s in segments {
                guard let a = camera.pixel(s.0), let b = camera.pixel(s.1) else { continue }
                line(c, (a - corner) * scale, (b - corner) * scale, CGColor(red: 1, green: 0.2, blue: 0.8, alpha: 0.9), 1.5)
            }
            // Markers with the pixels of the whole photo: they are the coordinates that locate_points asks for.
            let step = nice(half * 2 / 6)
            var v = (corner.x / step).rounded(.up) * step
            while v < corner.x + 2 * half { tick(c, SIMD2((v - corner.x) * scale, 0), String(Int(v)), vertical: true); v += step }
            v = (corner.y / step).rounded(.up) * step
            while v < corner.y + 2 * half { tick(c, SIMD2(0, (v - corner.y) * scale), String(Int(v)), vertical: false); v += step }
        }
        let text = String(format: "Photo #%d enlarged around (%.1f, %.1f, %.1f), %.1f mm radius. The edge markers are pixels of the whole photo (x on top, y on the left): %.1f px = 1 mm here. To locate a point in 3D, give its pixels in two or more photos to locate_points.",
                          index, center.x, center.y, center.z, radius, perMM) + (bench.sees(camera, center) ? "" : " From this photo that point is HIDDEN by the part.")
        return Picture(image: image, text: text, photo: index, center: center, radius: radius)
    }

    /// Photos that best see a point, from best to worst.
    public static func bestPhotos(_ bench: Bench, for p: SIMD3<Double>, count: Int = 6) -> [Int] {
        bench.cameras.filter { $0.project(p) != nil && bench.sees($0, p) }
            .sorted { $0.fx / simd_distance($0.center, p) > $1.fx / simd_distance($1.center, p) }.prefix(count).map(\.shotIndex)
    }

    // MARK: - Points across photos

    public struct Located: Sendable {
        public var name: String
        public var point: SIMD3<Double>
        /// How far apart the point's rays are (mm); `nil` if it came from a single photo onto the surface.
        public var error: Double?
        /// Angle between the most separated views: with a small one, depth is uncertain.
        public var angle: Double
    }

    public static func locate(_ bench: Bench, name: String, views: [(photo: Int, pixel: SIMD2<Double>)]) throws -> Located {
        guard !views.isEmpty else { throw ShapeError("\(name): at least one photo is needed") }
        let rays = try views.map { try PhotoFit.ray(bench.camera($0.photo), $0.pixel) }
        if rays.count == 1 {
            guard let hit = bench.rays.intersect(origin: SIMD3<Float>(rays[0].origin), direction: SIMD3<Float>(rays[0].direction), minDistance: 1, maxDistance: 5000) else {
                throw ShapeError("\(name): that pixel does not fall on the part; give one more photo")
            }
            return Located(name: name, point: SIMD3<Double>(hit.point), error: nil, angle: 0)
        }
        // Closest point to all the rays.
        var A = simd_double3x3(0), b = SIMD3<Double>.zero
        for r in rays {
            let d = r.direction, P = matrix_identity_double3x3 - simd_double3x3(columns: (d * d.x, d * d.y, d * d.z))
            A += P
            b += P * r.origin
        }
        var angle = 0.0
        for i in rays.indices { for j in 0..<i { angle = max(angle, acos(min(1, abs(simd_dot(rays[i].direction, rays[j].direction)))) * 180 / .pi) } }
        guard angle > 2 else { throw ShapeError("\(name): those photos are almost in the same place (\(String(format: "%.1f", angle))°); use more widely separated views") }
        let p = A.inverse * b
        let e = rays.map { r in simd_length((p - r.origin) - r.direction * simd_dot(p - r.origin, r.direction)) }
        return Located(name: name, point: p, error: (e.map { $0 * $0 }.reduce(0, +) / Double(e.count)).squareRoot(), angle: angle)
    }

    // MARK: - Sections

    public struct Loop: Sendable {
        public var points: [SIMD2<Double>]
        public var closed: Bool
        public var area: Double
        /// If it is a circle: center, radius and how far it deviates (mm).
        public var circle: (center: SIMD2<Double>, radius: Double, error: Double)?
        /// If it has curves: the few points that describe it with `smooth`.
        public var curve: ShapeCurve.Fit?
    }

    /// Section of a mesh by the plane `at` of the `frame` system, in that plane.
    public static func section(_ mesh: TriangleMesh, place: ShapePlacement, plane: ShapeModel.Plane, at: Double,
                               tolerance: Double = 0.25) throws -> [Loop] {
        let local = mesh.positions.map { p -> (SIMD2<Double>, Double) in plane.split(place.local(SIMD3<Double>(p))) }
        // A hair off the plane: a vertex exactly on it would split the outline.
        let h = at + 1.37e-5
        // Vertices in the same spot become one: a scanned mesh has double edges that would cut the outline.
        var welded: [SIMD3<Float>: UInt32] = [:]
        let same = mesh.positions.enumerated().map { i, p -> UInt32 in
            if let j = welded[p] { return j }
            welded[p] = UInt32(i)
            return UInt32(i)
        }
        // Each cut triangle gives a segment between two of its edges. They are chained by the edges they share, without
        // trusting which way each triangle faces.
        func key(_ a: UInt32, _ b: UInt32) -> UInt64 { UInt64(min(a, b)) << 32 | UInt64(max(a, b)) }
        var point: [UInt64: SIMD2<Double>] = [:], links: [UInt64: [UInt64]] = [:]
        for t in stride(from: 0, to: mesh.indices.count - 2, by: 3) {
            let v = [same[Int(mesh.indices[t])], same[Int(mesh.indices[t + 1])], same[Int(mesh.indices[t + 2])]]
            let above = v.map { local[Int($0)].1 > h }
            guard above[0] != above[1] || above[1] != above[2] else { continue }
            var ends: [UInt64] = []
            for k in 0..<3 where above[k] != above[(k + 1) % 3] {
                let a = v[k], b = v[(k + 1) % 3], e = key(a, b), (p, x) = local[Int(a)], (q, y) = local[Int(b)]
                if point[e] == nil { point[e] = p + (q - p) * ((h - x) / (y - x)) }
                ends.append(e)
            }
            guard ends.count == 2, ends[0] != ends[1] else { continue }
            links[ends[0], default: []].append(ends[1])
            links[ends[1], default: []].append(ends[0])
        }
        var loops: [Loop] = [], used: Set<UInt64> = []
        // First those with an end (open outlines), from their tip; then the closed ones.
        for start in links.keys.sorted(by: { (links[$0]!.count == 1 ? 0 : 1, $0) < (links[$1]!.count == 1 ? 0 : 1, $1) }) where !used.contains(start) {
            var chain = [start]
            used.insert(start)
            while let next = links[chain.last!]!.first(where: { !used.contains($0) }) { chain.append(next); used.insert(next) }
            let points = chain.map { point[$0]! }, closed = chain.count > 2 && links[chain.last!]!.contains(start)
            guard points.count >= 3 else { continue }
            let area = abs(Polygon2.area(points))
            guard area > 0.2 else { continue }
            var loop = Loop(points: Polygon2.simplify(points, tolerance), closed: closed, area: area, circle: Polygon2.circle(points))
            // Only worth it if it says the same with far fewer points than the straight segments.
            if closed, loop.circle == nil, loop.points.count >= 10, let fit = ShapeCurve.fit(points, tolerance: tolerance), fit.points.count * 5 <= loop.points.count * 3 { loop.curve = fit }
            loops.append(loop)
        }
        return loops.sorted { $0.area > $1.area }
    }

    /// Drawing of several overlaid sections with a ruler (the first in black, the second in magenta).
    public static func drawSections(_ sets: [[Loop]], plane: ShapeModel.Plane) throws -> CGImage {
        let all = sets.flatMap { $0.flatMap(\.points) }
        guard !all.isEmpty else { throw ShapeError("the plane does not cut the part") }
        let lo0 = all.reduce(SIMD2(repeating: Double.infinity), simd_min), hi0 = all.reduce(SIMD2(repeating: -Double.infinity), simd_max)
        let margin = max(3, (hi0 - lo0).max() * 0.06), lo = lo0 - margin, hi = hi0 + margin, size = hi - lo
        let scale = min(1100 / size.x, 1100 / size.y, 60), w = Int(size.x * scale), h = Int(size.y * scale)
        let place: (SIMD2<Double>) -> SIMD2<Double> = { SIMD2(($0.x - lo.x) * scale, (hi.y - $0.y) * scale) }
        let names: (String, String) = switch plane { case .xy: ("x", "y"); case .xz: ("x", "z"); case .yz: ("y", "z") }
        return try draw([SIMD3<Float>](repeating: SIMD3(repeating: 250), count: w * h), w, h) { c in
            ruler(c, lo: lo, hi: hi, scale: scale, width: Double(w), height: Double(h), names: names, place: place, onWhite: true)
            let colors = [CGColor(gray: 0.1, alpha: 1), CGColor(red: 0.9, green: 0.1, blue: 0.7, alpha: 1), CGColor(red: 0.1, green: 0.4, blue: 1, alpha: 1)]
            for (k, set) in sets.enumerated() { for l in set {
                for i in l.points.indices where l.closed || i + 1 < l.points.count { line(c, place(l.points[i]), place(l.points[(i + 1) % l.points.count]), colors[k % 3], 2) }
            } }
        }
    }

    // MARK: - Drawing

    /// Contrast of the whole image, opening up the shadows (to look closely without bringing out the noise).
    static func stretch(_ p: inout [SIMD3<Float>]) {
        let gray = p.map { 0.3 * $0.x + 0.59 * $0.y + 0.11 * $0.z }.sorted()
        guard let lo = gray.isEmpty ? nil : gray[gray.count / 200], case let hi = gray[gray.count * 199 / 200], hi - lo > 1 else { return }
        // Let the dark half take up more: the gamma comes from where the midtone falls.
        let mid = max(0.02, (gray[gray.count / 3] - lo) / (hi - lo)), gamma = min(1, max(0.35, log(0.4) / log(min(0.95, mid))))
        for i in p.indices {
            let v = simd_clamp((p[i] - lo) / (hi - lo), SIMD3(repeating: 0), SIMD3(repeating: 1))
            p[i] = SIMD3(pow(v.x, gamma), pow(v.y, gamma), pow(v.z, gamma)) * 255
        }
    }

    /// Local contrast: each area to its mean and its variation (a black part shows its engravings).
    /// `soft`: prior smoothing (px) so the boost does not bring out the noise. The result is in gray: on a dark part,
    /// boosted color is just compression blotches.
    static func enhance(_ p: inout [SIMD3<Float>], _ w: Int, _ h: Int, window: Int, soft: Double) {
        var gray = p.map { 0.3 * $0.x + 0.59 * $0.y + 0.11 * $0.z }
        if soft > 0.4 {
            let r = min(24, Int((soft * 2.5).rounded(.up)))
            let kernel = (-r...r).map { Float(exp(-Double($0 * $0) / (2 * soft * soft))) }, total = kernel.reduce(0, +)
            for horizontal in [true, false] {
                var out = gray
                for y in 0..<h { for x in 0..<w {
                    var s: Float = 0
                    for k in -r...r {
                        let q = horizontal ? y * w + min(w - 1, max(0, x + k)) : min(h - 1, max(0, y + k)) * w + x
                        s += gray[q] * kernel[k + r]
                    }
                    out[y * w + x] = s / total
                } }
                gray = out
            }
        }
        var sum = [Double](repeating: 0, count: (w + 1) * (h + 1)), square = sum
        for y in 0..<h {
            var a = 0.0, b = 0.0
            for x in 0..<w {
                let v = Double(gray[y * w + x])
                a += v; b += v * v
                sum[(y + 1) * (w + 1) + x + 1] = sum[y * (w + 1) + x + 1] + a
                square[(y + 1) * (w + 1) + x + 1] = square[y * (w + 1) + x + 1] + b
            }
        }
        for y in 0..<h { for x in 0..<w {
            let x0 = max(0, x - window), x1 = min(w, x + window + 1), y0 = max(0, y - window), y1 = min(h, y + window + 1), n = Double((x1 - x0) * (y1 - y0))
            func box(_ s: [Double]) -> Double { s[y1 * (w + 1) + x1] - s[y0 * (w + 1) + x1] - s[y1 * (w + 1) + x0] + s[y0 * (w + 1) + x0] }
            let mean = box(sum) / n, deviation = max(1.6, (max(0, box(square) / n - mean * mean)).squareRoot())
            let gain = Float(min(9, 42 / deviation))
            p[y * w + x] = SIMD3(repeating: (gray[y * w + x] - Float(mean)) * gain + 128)
        } }
    }

    static func draw(_ pixels: [SIMD3<Float>], _ w: Int, _ h: Int, _ overlay: (CGContext) -> Void) throws -> CGImage {
        guard w > 0, h > 0, let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue), let data = c.data else { throw ShapeError("could not create the image") }
        let out = data.assumingMemoryBound(to: UInt8.self)
        for i in 0..<(w * h) { for k in 0..<3 { out[4 * i + k] = UInt8(max(0, min(255, pixels[i][k]))) }; out[4 * i + 3] = 255 }
        c.translateBy(x: 0, y: CGFloat(h))
        c.scaleBy(x: 1, y: -1)
        overlay(c)
        guard let image = c.makeImage() else { throw ShapeError("could not create the image") }
        return image
    }

    static func nice(_ raw: Double) -> Double {
        let p = pow(10, floor(log10(max(raw, 1e-9)))), m = raw / p
        return (m < 1.5 ? 1 : m < 3.5 ? 2 : m < 7.5 ? 5 : 10) * p
    }

    static func line(_ c: CGContext, _ a: SIMD2<Double>, _ b: SIMD2<Double>, _ color: CGColor, _ width: Double) {
        c.setStrokeColor(color)
        c.setLineWidth(width)
        c.move(to: CGPoint(x: a.x, y: a.y))
        c.addLine(to: CGPoint(x: b.x, y: b.y))
        c.strokePath()
    }

    static func label(_ c: CGContext, _ text: String, _ p: SIMD2<Double>, onWhite: Bool = false) {
        let font = CTFontCreateWithName("Menlo-Bold" as CFString, 13, nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): onWhite ? CGColor(gray: 0.25, alpha: 1) : CGColor(red: 1, green: 0.95, blue: 0.2, alpha: 1)]))
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)
        if !onWhite {
            c.setFillColor(CGColor(gray: 0, alpha: 0.6))
            c.fill(CGRect(x: p.x - 1, y: p.y - 12, width: width + 3, height: 15))
        }
        c.saveGState()
        c.translateBy(x: p.x, y: p.y)
        c.scaleBy(x: 1, y: -1)
        c.textPosition = .zero
        CTLineDraw(line, c)
        c.restoreGState()
    }

    static func tick(_ c: CGContext, _ p: SIMD2<Double>, _ text: String, vertical: Bool) {
        line(c, p, vertical ? p + SIMD2(0, 9) : p + SIMD2(9, 0), CGColor(red: 1, green: 0.95, blue: 0.2, alpha: 1), 2)
        label(c, text, vertical ? p + SIMD2(3, 22) : p + SIMD2(12, 5))
    }

    /// Millimeter grid with its numbers.
    static func ruler(_ c: CGContext, lo: SIMD2<Double>, hi: SIMD2<Double>, scale: Double, width: Double, height: Double, names: (String, String),
                      place: (SIMD2<Double>) -> SIMD2<Double>, onWhite: Bool = false) {
        let step = nice((hi - lo).max() / 10), color = onWhite ? CGColor(red: 0.4, green: 0.6, blue: 0.8, alpha: 0.45) : CGColor(red: 1, green: 0.95, blue: 0.2, alpha: 0.3)
        func text(_ v: Double) -> String { step < 1 ? String(format: "%.1f", v) : String(format: "%.0f", v) }
        var u = (lo.x / step).rounded(.up) * step
        while u <= hi.x {
            let x = place(SIMD2(u, lo.y)).x
            line(c, SIMD2(x, 0), SIMD2(x, height), color, 1)
            label(c, (abs(u) < 1e-9 ? "\(names.0) 0" : text(u)), SIMD2(min(x + 2, width - 40), 13), onWhite: onWhite)
            u += step
        }
        var v = (lo.y / step).rounded(.up) * step
        while v <= hi.y {
            let y = place(SIMD2(lo.x, v)).y
            line(c, SIMD2(0, y), SIMD2(width, y), color, 1)
            label(c, (abs(v) < 1e-9 ? "\(names.1) 0" : text(v)), SIMD2(2, max(28, y - 2)), onWhite: onWhite)
            v += step
        }
    }

    /// Sharp edges of the part near a point and visible from `eye`.
    static func edgeSegments(_ bench: Bench, near center: SIMD3<Double>, reach: Double, from eye: SIMD3<Double>, angle: Double = 22) -> [(SIMD3<Double>, SIMD3<Double>)] {
        let m = bench.mesh, p = m.positions
        var normals: [UInt64: SIMD3<Float>] = [:], out: [(SIMD3<Double>, SIMD3<Double>)] = []
        let limit = Float(cos(angle * .pi / 180)), c = SIMD3<Float>(center), r = Float(reach)
        for t in stride(from: 0, to: m.indices.count - 2, by: 3) {
            let v = [m.indices[t], m.indices[t + 1], m.indices[t + 2]]
            guard simd_distance(p[Int(v[0])], c) < r else { continue }
            let n = simd_cross(p[Int(v[1])] - p[Int(v[0])], p[Int(v[2])] - p[Int(v[0])]), l = simd_length(n)
            guard l > 0 else { continue }
            for k in 0..<3 {
                let a = v[k], b = v[(k + 1) % 3], key = UInt64(min(a, b)) << 32 | UInt64(max(a, b))
                guard let other = normals[key] else { normals[key] = n / l; continue }
                if simd_dot(other, n / l) < limit {
                    let x = SIMD3<Double>(p[Int(a)]), y = SIMD3<Double>(p[Int(b)]), mid = (x + y) / 2, d = simd_distance(mid, eye)
                    if bench.rays.intersect(origin: SIMD3<Float>(eye), direction: SIMD3<Float>((mid - eye) / d), minDistance: 1, maxDistance: Float(max(2, d - 0.6))) == nil {
                        out.append((x, y))
                    }
                }
                if out.count > 60000 { return out }
            }
        }
        return out
    }
}

/// Outline utilities.
enum Polygon2 {
    static func area(_ p: [SIMD2<Double>]) -> Double {
        p.indices.reduce(0) { s, i in let b = p[(i + 1) % p.count]; return s + p[i].x * b.y - b.x * p[i].y } / 2
    }

    /// Douglas-Peucker on a closed outline.
    static func simplify(_ p: [SIMD2<Double>], _ tolerance: Double) -> [SIMD2<Double>] {
        guard p.count > 4 else { return p }
        let far = p.indices.max { simd_distance(p[$0], p[0]) < simd_distance(p[$1], p[0]) }!
        func reduce(_ a: Int, _ b: Int) -> [SIMD2<Double>] {
            guard b - a > 1 else { return [p[a % p.count]] }
            let x = p[a % p.count], y = p[b % p.count], d = y - x, l = simd_length(d)
            var best = 0.0, at = a
            for i in (a + 1)..<b {
                let w = p[i % p.count] - x
                let e = l > 1e-12 ? abs(d.x * w.y - d.y * w.x) / l : simd_length(w)
                if e > best { best = e; at = i }
            }
            return best <= tolerance ? [x] : reduce(a, at) + reduce(at, b)
        }
        return reduce(0, far) + reduce(far, p.count)
    }

    static func circle(_ p: [SIMD2<Double>]) -> (center: SIMD2<Double>, radius: Double, error: Double)? {
        guard p.count >= 12 else { return nil }
        // Least squares (Kåsa), with the points distributed by length.
        var m = simd_double3x3(0), b = SIMD3<Double>.zero
        let c0 = p.reduce(.zero, +) / Double(p.count)
        for i in p.indices {
            let q = p[i] - c0, w = simd_distance(p[i], p[(i + 1) % p.count]), row = SIMD3(q.x, q.y, 1), z = simd_length_squared(q)
            m += simd_double3x3(columns: (row * row.x, row * row.y, row * row.z)) * w
            b += row * z * w
        }
        guard abs(m.determinant) > 1e-12 else { return nil }
        let s = m.inverse * b, c = SIMD2(s.x, s.y) / 2, r = (max(0, s.z + simd_length_squared(c))).squareRoot()
        let e = p.map { abs(simd_distance($0 - c0, c) - r) }.sorted()
        // It has to go (almost) all the way around: a slightly curved wall also "fits" a huge circle.
        var seen: Set<Int> = []
        for q in p { let v = q - c0 - c; seen.insert(Int((atan2(v.y, v.x) + .pi) / (2 * .pi) * 24) % 24) }
        guard seen.count >= 20 else { return nil }
        guard e[e.count * 9 / 10] < max(0.35, r * 0.04) else { return nil }
        return (c0 + c, r, e[e.count / 2])
    }
}
