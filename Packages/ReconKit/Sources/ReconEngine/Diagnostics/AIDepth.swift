import CoreGraphics
import CoreML
import Foundation
import ImageIO
import ScanCore
import simd

/// Profundidad por IA desde una sola foto («LiDAR virtual»): Depth Anything V2 Small de Apple (Core ML, Apache 2.0).
/// Da profundidad RELATIVA (sin escala): en cada foto se ajusta a la malla con las zonas donde la malla es fiable y lo
/// que queda es la forma que la IA ve y la malla no (abolladuras de las zonas brillantes, por ejemplo).
public enum AIDepth {
    /// Dónde se busca el modelo compilado (`.mlmodelc`) si no se da otra ruta.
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

        /// Profundidad relativa (salida tal cual del modelo, 518 × 392) de una imagen apaisada.
        func predict(_ image: CGImage) throws -> [Float] {
            guard let constraint = model.modelDescription.inputDescriptionsByName["image"]?.imageConstraint else {
                throw ScanCoreError.imageDecodingFailed("modelo sin entrada de imagen")
            }
            let input = try MLFeatureValue(cgImage: image, constraint: constraint, options: nil)
            let provider = try MLDictionaryFeatureProvider(dictionary: ["image": input])
            let out = try lock.withLock { try model.prediction(from: provider) }
            guard let buffer = out.featureValue(for: "depth")?.imageBufferValue else { throw ScanCoreError.imageDecodingFailed("sin salida") }
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
            let row = CVPixelBufferGetBytesPerRow(buffer)
            guard let base = CVPixelBufferGetBaseAddress(buffer) else { throw ScanCoreError.imageDecodingFailed("sin datos") }
            var values = [Float](repeating: 0, count: w * h)
            for y in 0..<h {
                let p = (base + y * row).assumingMemoryBound(to: Float16.self)
                for x in 0..<w { values[y * w + x] = Float(p[x]) }
            }
            return values
        }
    }

    /// Una foto ya pasada por la IA: su recuadro de la pieza y la profundidad relativa dentro de él.
    struct PhotoDepth {
        var camera: PartCamera
        /// Recuadro de la foto (píxeles de la foto entera) que se pasó a la IA, y cómo se colocó en la entrada.
        var crop: CGRect
        var scale: Double
        var offset: SIMD2<Double>
        var values: [Float]
        var width: Int, height: Int

        /// Valor de la IA en un píxel de la foto entera (`nil` fuera del recuadro).
        func value(at px: SIMD2<Double>) -> Float? {
            let x = Int(((px.x - crop.minX) * scale + offset.x).rounded(.down)), y = Int(((px.y - crop.minY) * scale + offset.y).rounded(.down))
            guard x >= 0, y >= 0, x < width, y < height else { return nil }
            return values[y * width + x]
        }
    }

    /// Recorta la pieza de la foto (con margen) y la coloca sin girar ni deformar en la entrada apaisada de la IA (con
    /// bordes negros): a más píxeles de la pieza, más detalle.
    static func photoDepth(model: Model, folder: SessionFolder, shot: ShotRecord, camera: PartCamera, box: CGRect) throws -> PhotoDepth? {
        let url = try folder.resolve(shot.frameFile)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let photo = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 2048,
              ] as CFDictionary) else { return nil }
        // Recuadro en píxeles de la foto decodificada.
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
        // CGContext con el origen abajo: se dibuja de modo que la fila 0 de la imagen quede arriba.
        ctx.draw(cut, in: CGRect(x: off.x, y: Double(H) - off.y - dh, width: dw, height: dh))
        guard let input = ctx.makeImage() else { return nil }
        let values = try model.predict(input)
        // Del píxel de la cámara (foto entera, tamaño de la cámara) al de la entrada.
        let cropCam = CGRect(x: crop.minX / k, y: crop.minY / k, width: crop.width / k, height: crop.height / k)
        return PhotoDepth(camera: camera, crop: cropCam, scale: s * k, offset: off, values: values, width: W, height: H)
    }

    public struct Result: Sendable {
        /// Por vértice de la malla: cuánto más lejos (mm, + = la malla está hundida respecto a lo que ve la IA) está la
        /// superficie de la malla que la de la IA, mediana de las fotos que lo ven de frente. `nan` sin datos.
        public var residual: [Double]
        /// Por foto: correlación entre la IA y la malla (1 = misma forma) y fotos usadas.
        public var photoFits: [(index: Int, correlation: Double)]
        public var seconds: Double
    }

    /// Rayo (unitario, sistema de la pieza) por un píxel de la cámara.
    static func ray(_ camera: PartCamera, _ px: SIMD2<Double>) -> SIMD3<Double> {
        let c: SIMD3<Double>
        switch camera.convention {
        case .openGL: c = SIMD3((px.x - camera.cx) / camera.fx, -(px.y - camera.cy) / camera.fy, -1)
        case .openCV: c = SIMD3((px.x - camera.cx) / camera.fx, (px.y - camera.cy) / camera.fy, 1)
        }
        return simd_normalize(camera.rotation * c)
    }

    /// Compara la IA con `mesh` (mm, sistema de las cámaras) en hasta `maxPhotos` fotos con máscara de la pieza.
    public static func analyze(mesh: TriangleMesh, cameras: [PartCamera], folder: SessionFolder, model: Model,
                               maxPhotos: Int = 30) throws -> Result {
        let start = Date()
        let manifest = try folder.readManifest()
        let shots = Dictionary(manifest.activeShots.map { ($0.index, $0) }, uniquingKeysWith: { a, _ in a })
        let rays = RayMesh(mesh: mesh)
        let points = mesh.positions.map { SIMD3<Double>($0) }
        let n = points.count
        // Normales por vértice (para saber qué fotos lo ven de frente).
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
            // Recuadro de la pieza en la foto: proyección de la malla.
            var lo = SIMD2<Double>(.infinity, .infinity), hi = -lo
            for p in stride(from: 0, to: n, by: max(1, n / 2000)).map({ points[$0] }) {
                guard let q = camera.pixel(p) else { continue }
                lo = simd_min(lo, q); hi = simd_max(hi, q)
            }
            guard hi.x > lo.x, hi.y > lo.y,
                  let depth = try photoDepth(model: model, folder: folder, shot: shot, camera: camera,
                                             box: CGRect(x: lo.x, y: lo.y, width: hi.x - lo.x, height: hi.y - lo.y)) else { continue }
            // Muestras: rayos por una rejilla del recuadro que tocan la malla, con su distancia y el valor de la IA.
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
            // La IA da profundidad inversa salvo escala y desplazamiento: ai ≈ a · (1/d) + b (mínimos cuadrados con
            // descarte de lo que más se aparta).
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
            // Por vértice visible y de frente: distancia de la malla menos la de la IA (sobre el mismo rayo).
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
