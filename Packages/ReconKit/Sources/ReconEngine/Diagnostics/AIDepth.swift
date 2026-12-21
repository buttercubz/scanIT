import CoreGraphics
import CoreML
import Foundation
import ImageIO
import ScanCore
import simd

/// AI depth from a single photo ("virtual LiDAR"): Apple's Depth Anything V2 Small (Core ML, Apache 2.0). It gives RELATIVE
/// depth (no scale): on each photo it is fitted to the mesh using the zones where the mesh is reliable, and what remains is
/// the shape the AI sees and the mesh does not (dents in shiny zones, for example).
public enum AIDepth {
    /// Where the compiled model (`.mlmodelc`) is looked for if no other path is given.
    public static var defaultModelURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "ReconStudio/Models/DepthAnythingV2SmallF16.mlmodelc", directoryHint: .isDirectory)
    }

    public final class Model: @unchecked Sendable {
        let model: MLModel
        let width = 518, height = 392
        private let lock = NSLock()

        public init(url: URL = AIDepth.defaultModelURL) throws {
            let config = MLModelConfiguration()
            config.computeUnits = .all
            model = try MLModel(contentsOf: url, configuration: config)
        }

        /// Relative depth (the model's raw output, 518 × 392) of a landscape image.
        func predict(_ image: CGImage) throws -> [Float] {
            guard let constraint = model.modelDescription.inputDescriptionsByName["image"]?.imageConstraint else {
                throw ScanCoreError.imageDecodingFailed("model without image input")
            }
            let input = try MLFeatureValue(cgImage: image, constraint: constraint, options: nil)
            let provider = try MLDictionaryFeatureProvider(dictionary: ["image": input])
            let out = try lock.withLock { try model.prediction(from: provider) }
            guard let buffer = out.featureValue(for: "depth")?.imageBufferValue else { throw ScanCoreError.imageDecodingFailed("no output") }
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
            let row = CVPixelBufferGetBytesPerRow(buffer)
            guard let base = CVPixelBufferGetBaseAddress(buffer) else { throw ScanCoreError.imageDecodingFailed("no data") }
            var values = [Float](repeating: 0, count: w * h)
            for y in 0..<h {
                let p = (base + y * row).assumingMemoryBound(to: Float16.self)
                for x in 0..<w { values[y * w + x] = Float(p[x]) }
            }
            return values
        }
    }

    /// A photo already run through the AI: its part box and the relative depth inside it.
    struct PhotoDepth {
        var camera: PartCamera
        /// Box of the photo (full-photo pixels) passed to the AI, and how it was placed in the input.
        var crop: CGRect
        var scale: Double
        var offset: SIMD2<Double>
        var values: [Float]
        var width: Int, height: Int

        /// AI value at a pixel of the full photo (`nil` outside the box).
        func value(at px: SIMD2<Double>) -> Float? {
            let x = Int(((px.x - crop.minX) * scale + offset.x).rounded(.down)), y = Int(((px.y - crop.minY) * scale + offset.y).rounded(.down))
            guard x >= 0, y >= 0, x < width, y < height else { return nil }
            return values[y * width + x]
        }
    }

    /// Crops the part from the photo (with margin) and places it without rotating or distorting into the AI's landscape
    /// input (with black borders): the more pixels of the part, the more detail.
    static func photoDepth(model: Model, folder: SessionFolder, shot: ShotRecord, camera: PartCamera, box: CGRect) throws -> PhotoDepth? {
        let url = try folder.resolve(shot.frameFile)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let photo = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 2048,
              ] as CFDictionary) else { return nil }
        // Box in pixels of the decoded photo.
        let k = Double(photo.width) / camera.width
        var crop = CGRect(x: box.minX * k, y: box.minY * k, width: box.width * k, height: box.height * k)
        crop = crop.insetBy(dx: -crop.width * 0.15, dy: -crop.height * 0.15)
            .intersection(CGRect(x: 0, y: 0, width: photo.width, height: photo.height)).integral
        guard crop.width > 8, crop.height > 8, let cut = photo.cropping(to: crop) else { return nil }
        let W = model.width, H = model.height
        let s = min(Double(W) / crop.width, Double(H) / crop.height)
        let dw = crop.width * s, dh = crop.height * s
        let off = SIMD2((Double(W) - dw) / 2, (Double(H) - dh) / 2)
        guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.setFillColor(gray: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
        ctx.interpolationQuality = .high
        // CGContext with the origin at the bottom: drawn so that row 0 of the image ends up on top.
        ctx.draw(cut, in: CGRect(x: off.x, y: Double(H) - off.y - dh, width: dw, height: dh))
        guard let input = ctx.makeImage() else { return nil }
        let values = try model.predict(input)
        // From the camera pixel (full photo, camera size) to the input pixel.
        let cropCam = CGRect(x: crop.minX / k, y: crop.minY / k, width: crop.width / k, height: crop.height / k)
        return PhotoDepth(camera: camera, crop: cropCam, scale: s * k, offset: off, values: values, width: W, height: H)
    }

    public struct Result: Sendable {
        /// Per mesh vertex: how much farther (mm, + = the mesh is sunken relative to what the AI sees) the mesh surface is
        /// than the AI's, median of the photos that see it head-on. `nan` without data.
        public var residual: [Double]
        /// Per photo: correlation between the AI and the mesh (1 = same shape) and photos used.
        public var photoFits: [(index: Int, correlation: Double)]
        public var seconds: Double
    }

    /// Ray (unit, part coordinate system) through a camera pixel.
    static func ray(_ camera: PartCamera, _ px: SIMD2<Double>) -> SIMD3<Double> {
        let c: SIMD3<Double>
        switch camera.convention {
        case .openGL: c = SIMD3((px.x - camera.cx) / camera.fx, -(px.y - camera.cy) / camera.fy, -1)
        case .openCV: c = SIMD3((px.x - camera.cx) / camera.fx, (px.y - camera.cy) / camera.fy, 1)
        }
        return simd_normalize(camera.rotation * c)
    }

    /// Compares the AI with `mesh` (mm, camera coordinate system) on up to `maxPhotos` photos with a part mask.
    public static func analyze(mesh: TriangleMesh, cameras: [PartCamera], folder: SessionFolder, model: Model,
                               maxPhotos: Int = 30) throws -> Result {
        let start = Date()
        let manifest = try folder.readManifest()
        let shots = Dictionary(manifest.activeShots.map { ($0.index, $0) }, uniquingKeysWith: { a, _ in a })
        let rays = RayMesh(mesh: mesh)
        let points = mesh.positions.map { SIMD3<Double>($0) }
        let n = points.count
        // Per-vertex normals (to know which photos see it head-on).
        var normals = [SIMD3<Double>](repeating: .zero, count: n)
        for t in stride(from: 0, to: mesh.indices.count - 2, by: 3) {
            let a = Int(mesh.indices[t]), b = Int(mesh.indices[t + 1]), c = Int(mesh.indices[t + 2])
            let f = simd_cross(points[b] - points[a], points[c] - points[a])
            normals[a] += f; normals[b] += f; normals[c] += f
        }
        normals = normals.map { simd_length($0) > 0 ? simd_normalize($0) : .zero }
        let usable = cameras.filter { shots[$0.shotIndex]?.hasPartMask == true }
        let step = max(1, usable.count / maxPhotos)
        var perVertex = [[Double]](repeating: [], count: n)
        var fits: [(Int, Double)] = []
        for camera in stride(from: 0, to: usable.count, by: step).map({ usable[$0] }) {
            guard let shot = shots[camera.shotIndex] else { continue }
            // Part box in the photo: projection of the mesh.
            var lo = SIMD2<Double>(.infinity, .infinity), hi = -lo
            for p in stride(from: 0, to: n, by: max(1, n / 2000)).map({ points[$0] }) {
                guard let q = camera.pixel(p) else { continue }
                lo = simd_min(lo, q); hi = simd_max(hi, q)
            }
            guard hi.x > lo.x, hi.y > lo.y,
                  let depth = try photoDepth(model: model, folder: folder, shot: shot, camera: camera,
                                             box: CGRect(x: lo.x, y: lo.y, width: hi.x - lo.x, height: hi.y - lo.y)) else { continue }
            // Samples: rays through a grid of the box that hit the mesh, with their distance and the AI value.
            var samples: [(inv: Double, ai: Double)] = []
            let gx = 60, gy = 90
            for j in 0..<gy { for i in 0..<gx {
                let px = SIMD2(lo.x + (hi.x - lo.x) * (Double(i) + 0.5) / Double(gx), lo.y + (hi.y - lo.y) * (Double(j) + 0.5) / Double(gy))
                let dir = ray(camera, px)
                guard let hit = rays.intersect(origin: SIMD3<Float>(camera.center), direction: SIMD3<Float>(dir)),
                      let v = depth.value(at: px) else { continue }
                samples.append((1 / Double(hit.distance), Double(v)))
            } }
            guard samples.count > 200 else { continue }
            // The AI gives inverse depth up to scale and offset: ai ≈ a · (1/d) + b (least squares, discarding what
            // deviates the most).
            func fit(_ s: [(inv: Double, ai: Double)]) -> (a: Double, b: Double)? {
                let m = Double(s.count)
                let mx = s.map(\.inv).reduce(0, +) / m, my = s.map(\.ai).reduce(0, +) / m
                let sxx = s.map { ($0.inv - mx) * ($0.inv - mx) }.reduce(0, +), sxy = s.map { ($0.inv - mx) * ($0.ai - my) }.reduce(0, +)
                guard sxx > 0 else { return nil }
                let a = sxy / sxx
                return (a, my - a * mx)
            }
            guard var line = fit(samples) else { continue }
            for _ in 0..<2 {
                let errors = samples.map { abs($0.ai - (line.a * $0.inv + line.b)) }.sorted()
                let cut = errors[Int(Double(errors.count) * 0.8)]
                let kept = samples.filter { abs($0.ai - (line.a * $0.inv + line.b)) <= cut }
                guard let refit = fit(kept) else { break }
                line = refit
            }
            let xs = samples.map(\.inv), ys = samples.map(\.ai)
            let mx = xs.reduce(0, +) / Double(xs.count), my = ys.reduce(0, +) / Double(ys.count)
            let cov = zip(xs, ys).map { ($0 - mx) * ($1 - my) }.reduce(0, +)
            let vx = xs.map { ($0 - mx) * ($0 - mx) }.reduce(0, +), vy = ys.map { ($0 - my) * ($0 - my) }.reduce(0, +)
            let r = cov / max(1e-12, (vx * vy).squareRoot())
            fits.append((camera.shotIndex, r))
            guard r > 0.6, abs(line.a) > 1e-12 else { continue }
            // Per visible, front-facing vertex: mesh distance minus the AI's (on the same ray).
            for v in 0..<n {
                let p = points[v]
                let toCamera = camera.center - p
                let d = simd_length(toCamera)
                guard simd_dot(normals[v], toCamera / d) > 0.5, let q = camera.pixel(p), let ai = depth.value(at: q) else { continue }
                let dir = ray(camera, q)
                guard let hit = rays.intersect(origin: SIMD3<Float>(camera.center), direction: SIMD3<Float>(dir)),
                      abs(Double(hit.distance) - d) < 1.0 else { continue }
                let inv = (Double(ai) - line.b) / line.a
                guard inv > 1e-6 else { continue }
                perVertex[v].append(d - 1 / inv)
            }
        }
        let residual = perVertex.map { list -> Double in
            guard list.count >= 2 else { return .nan }
            let s = list.sorted()
            return s[s.count / 2]
        }
        return Result(residual: residual, photoFits: fits, seconds: Date().timeIntervalSince(start))
    }
}
