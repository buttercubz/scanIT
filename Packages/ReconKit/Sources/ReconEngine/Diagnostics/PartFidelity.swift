import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import ScanCore
import simd

/// Cuánto se parece la pieza que se imprime a la pieza REAL de las fotos, medido y no solo mirado:
/// - silueta de la malla frente a la máscara de la pieza en cada foto (dónde sobra material, dónde falta, en mm),
/// - espesor de pared en cada vértice,
/// - la foto recortada a la pieza (o con los dos contornos encima) para mirarlas de cerca.
public enum PartFidelity {
    // MARK: - La pieza que se imprime, vista por las cámaras

    /// La malla del STL (mm) y cada vértice en el sistema de las cámaras de la reconstrucción.
    public struct Printed: Sendable {
        public var mesh: TriangleMesh
        public var inCameras: [SIMD3<Double>]
    }

    public static func printed(folder: SessionFolder, context: Diagnostics.Context) throws -> Printed {
        let prepared = try PrintPart.prepare(folder: folder)
        let frame = prepared.part.frame, shift = SIMD3<Double>(0, 0, prepared.bedShift)
        let points = prepared.part.mesh.positions.map { context.frame.apply(frame.inverse(SIMD3<Double>($0) + shift)) }
        return Printed(mesh: prepared.part.mesh, inCameras: points)
    }

    // MARK: - Silueta frente a las fotos

    public struct PhotoFit: Sendable, Equatable {
        public var index: Int
        /// Intersección / unión de la silueta de la malla y la de la pieza en la foto.
        public var iou: Double
        /// Banda de malla fuera de la pieza real (sobra) y de pieza real sin malla (falta): percentil 95 en mm.
        public var excessMillimeters: Double
        public var missingMillimeters: Double
        /// Grosor medio de esas bandas a lo largo del contorno de la pieza (mm).
        public var excessMeanMillimeters: Double
        public var missingMeanMillimeters: Double
        /// Tamaño de un píxel de la comparación a la distancia de la pieza (por debajo, es ruido de la máscara).
        public var millimetersPerPixel: Double
        /// Dónde falta más (punto de la malla junto a esa zona, sistema del STL).
        public var missingNear: SIMD3<Double>?
        public var hasMask: Bool
    }

    /// Zona de la malla que cae fuera de la silueta real en muchas fotos: material que la pieza no tiene.
    public struct Zone: Sendable, Equatable {
        public var id: String
        public var center: SIMD3<Double>
        public var radius: Double
        public var vertices: Int
        /// Fracción de las fotos que la ven en que queda fuera (la peor de la zona).
        public var worstFraction: Double
        /// Cuánto se sale, de media, en las fotos en que queda fuera (mm, el peor vértice de la zona).
        public var protrusionMillimeters: Double
        public var text: String {
            String(format: "%@ sobra material: centro (%.1f, %.1f, %.1f) mm, radio %.1f mm, se sale de la silueta real hasta %.2f mm en el %.0f %% de las fotos que la ven",
                   id, center.x, center.y, center.z, radius, protrusionMillimeters, worstFraction * 100)
        }
    }

    public struct Check: Sendable {
        public var photos: [PhotoFit]
        public var zones: [Zone]
        /// Por vértice del STL: fracción de fotos en que cae fuera de la silueta real (para el mapa de color).
        public var vertexOutside: [Double]
        public var masksUsed: Int
        public var meanIoU: Double
    }

    struct Bitmap {
        var width: Int, height: Int
        var values: [UInt8]
        func at(_ x: Int, _ y: Int) -> Bool { values[y * width + x] > 127 }
    }

    /// Silueta de la malla vista por una cámara, en una rejilla de `width × height` (filas de arriba abajo, como las fotos).
    static func silhouette(of points: [SIMD3<Double>], indices: [UInt32], camera: PartCamera, width: Int, height: Int) -> Bitmap? {
        let sx = Double(width) / camera.width, sy = Double(height) / camera.height
        let px = points.map { camera.pixel($0).map { SIMD2($0.x * sx, $0.y * sy) } }
        // Triángulo a triángulo, por filas: un píxel cuenta si su centro cae dentro. (Con un trazado de Core Graphics, una
        // malla exacta de 170 000 triángulos tardaba medio minuto en compararse con todas las fotos.)
        var values = [UInt8](repeating: 0, count: width * height)
        values.withUnsafeMutableBufferPointer { out in
            for t in stride(from: 0, to: indices.count - 2, by: 3) {
                guard let a = px[Int(indices[t])], let b = px[Int(indices[t + 1])], let c = px[Int(indices[t + 2])] else { continue }
                let y0 = max(0, Int((min(a.y, b.y, c.y) - 0.5).rounded(.up))), y1 = min(height - 1, Int((max(a.y, b.y, c.y) - 0.5).rounded(.down)))
                guard y0 <= y1 else { continue }
                for y in y0...y1 {
                    let v = Double(y) + 0.5
                    var lo = Double.infinity, hi = -Double.infinity
                    for (p, q) in [(a, b), (b, c), (c, a)] where (p.y <= v) != (q.y <= v) {
                        let x = p.x + (v - p.y) / (q.y - p.y) * (q.x - p.x)
                        lo = min(lo, x); hi = max(hi, x)
                    }
                    guard lo <= hi else { continue }
                    let x0 = max(0, Int((lo - 0.5).rounded(.up))), x1 = min(width - 1, Int((hi - 0.5).rounded(.down)))
                    if x0 <= x1 { for x in x0...x1 { out[y * width + x] = 255 } }
                }
            }
        }
        return Bitmap(width: width, height: height, values: values)
    }

    /// Distancia (en píxeles, aproximación de chaflán 3-4) de cada píxel al más cercano marcado.
    static func distance(to marked: Bitmap) -> [Float] {
        let w = marked.width, h = marked.height
        var d = [Float](repeating: .greatestFiniteMagnitude, count: w * h)
        for i in 0..<(w * h) where marked.values[i] > 127 { d[i] = 0 }
        for y in 0..<h { for x in 0..<w {
            var v = d[y * w + x]
            if x > 0 { v = min(v, d[y * w + x - 1] + 1) }
            if y > 0 {
                v = min(v, d[(y - 1) * w + x] + 1)
                if x > 0 { v = min(v, d[(y - 1) * w + x - 1] + 1.414) }
                if x < w - 1 { v = min(v, d[(y - 1) * w + x + 1] + 1.414) }
            }
            d[y * w + x] = v
        } }
        for y in stride(from: h - 1, through: 0, by: -1) { for x in stride(from: w - 1, through: 0, by: -1) {
            var v = d[y * w + x]
            if x < w - 1 { v = min(v, d[y * w + x + 1] + 1) }
            if y < h - 1 {
                v = min(v, d[(y + 1) * w + x] + 1)
                if x < w - 1 { v = min(v, d[(y + 1) * w + x + 1] + 1.414) }
                if x > 0 { v = min(v, d[(y + 1) * w + x - 1] + 1.414) }
            }
            d[y * w + x] = v
        } }
        return d
    }

    static func percentile(_ values: [Float], _ q: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let s = values.sorted()
        return Double(s[min(s.count - 1, Int(Double(s.count - 1) * q))])
    }

    nonisolated(unsafe) private static var cache: [String: Check] = [:]
    private static let cacheLock = NSLock()

    /// Compara la pieza que se imprime con la silueta de la pieza en cada foto que tenga máscara de la pieza.
    /// `nil` si no hay poses o ninguna foto tiene máscara de la pieza sola.
    public static func check(folder: SessionFolder, context: Diagnostics.Context, longSide: Int = 1024) throws -> Check? {
        let manifest = try folder.readManifest()
        let key = folder.root.path + "|" + ((try? ScanJSON.encoder().encode(manifest.printPrep ?? PrintPrep())).map { String(decoding: $0, as: UTF8.self) } ?? "")
            + "|" + (AssistantEditLog.reconstructionStamp(folder) ?? "") + "|" + String(longSide) + "|" + CameraRefinement.stamp(folder)
            + "|" + (((try? folder.root.appending(path: "masks").resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate)
                .map { String($0.timeIntervalSince1970) } ?? "")
            + (PrintPart.checkingDraft ? "|borrador " + String(ExactModel.load(folder, id: ExactModel.draftID)?.date.timeIntervalSince1970 ?? 0) : "")
        if let hit = cacheLock.withLock({ cache[key] }) { return hit }

        let printed = try printed(folder: folder, context: context)
        let shots = Dictionary(manifest.activeShots.map { ($0.index, $0) }, uniquingKeysWith: { a, _ in a })
        let ci = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])
        let n = printed.inCameras.count
        let stl = printed.mesh.positions.map { SIMD3<Double>($0) }
        let center = printed.inCameras.reduce(SIMD3<Double>(), +) / Double(max(1, n))
        let cameras = context.cameras

        // Cada foto por separado y en paralelo; por vértice: −1 no la ve, 0 dentro de la silueta real, > 0 mm fuera.
        @Sendable func evaluate(_ camera: PartCamera) -> (PhotoFit, [Float])? {
            guard let shot = shots[camera.shotIndex], shot.hasPartMask, let path = shot.maskFile, let url = try? folder.resolve(path),
                  let raster = SilhouetteCarve.Raster(url: url, longSide: longSide, dilation: 0, context: ci) else { return nil }
            let mask = Bitmap(width: raster.width, height: raster.height, values: raster.values)
            guard let mesh = silhouette(of: printed.inCameras, indices: printed.mesh.indices, camera: camera,
                                        width: mask.width, height: mask.height) else { return nil }
            let w = mask.width, h = mask.height
            // mm por píxel de esta rejilla a la distancia de la pieza.
            let depth = simd_distance(camera.center, center)
            let mmPerPixel = depth / camera.fx * (camera.width / Double(w))
            let toMask = distance(to: mask), toMesh = distance(to: mesh)
            var inter = 0, union = 0, maskArea = 0
            var excess: [Float] = [], missing: [Float] = []
            var worstMissing: (Float, Int)?
            for i in 0..<(w * h) {
                let a = mask.values[i] > 127, b = mesh.values[i] > 127
                if a { maskArea += 1 }
                if a && b { inter += 1 }
                if a || b { union += 1 }
                if b && !a { excess.append(toMask[i]) }
                if a && !b {
                    missing.append(toMesh[i])
                    if toMesh[i] > (worstMissing?.0 ?? 0) { worstMissing = (toMesh[i], i) }
                }
            }
            guard union > 0, maskArea > 50 else { return nil }
            // Píxeles del contorno de la pieza: para pasar de área de banda a grosor medio.
            var contour = 0
            for y in 1..<(h - 1) { for x in 1..<(w - 1) where mask.values[y * w + x] > 127 {
                let i = y * w + x
                if mask.values[i - 1] <= 127 || mask.values[i + 1] <= 127 || mask.values[i - w] <= 127 || mask.values[i + w] <= 127 { contour += 1 }
            } }
            contour = max(contour, 1)
            // Los bordes de una máscara bailan ±1 píxel: por debajo de 1,5 px no cuenta.
            let ex = excess.filter { $0 > 1.5 }, mi = missing.filter { $0 > 1.5 }
            var near: SIMD3<Double>?
            var votes = [Float](repeating: -1, count: n)
            var best = Double.greatestFiniteMagnitude
            let target = worstMissing.map { SIMD2(Double($0.1 % w) / Double(w) * camera.width, Double($0.1 / w) / Double(h) * camera.height) }
            for k in 0..<n {
                guard let q = camera.pixel(printed.inCameras[k]) else { continue }
                if let target, mi.count > 20 {
                    let d = simd_distance(q, target)
                    if d < best { best = d; near = stl[k] }
                }
                let x = Int(q.x / camera.width * Double(w)), y = Int(q.y / camera.height * Double(h))
                guard x >= 0, y >= 0, x < w, y < h else { continue }
                let d = toMask[y * w + x]
                votes[k] = d > 1.5 ? Float(Double(d) * mmPerPixel) : 0
            }
            let fit = PhotoFit(index: camera.shotIndex, iou: Double(inter) / Double(union),
                               excessMillimeters: ex.count > 20 ? percentile(ex, 0.95) * mmPerPixel : 0,
                               missingMillimeters: mi.count > 20 ? percentile(mi, 0.95) * mmPerPixel : 0,
                               excessMeanMillimeters: Double(excess.count) / Double(contour) * mmPerPixel,
                               missingMeanMillimeters: Double(missing.count) / Double(contour) * mmPerPixel,
                               millimetersPerPixel: mmPerPixel, missingNear: near, hasMask: true)
            return (fit, votes)
        }
        let results = UnsafeMutableBufferPointer<(PhotoFit, [Float])?>.allocate(capacity: cameras.count)
        _ = results.initialize(from: repeatElement(nil, count: cameras.count))
        defer { results.deinitialize(); results.deallocate() }
        nonisolated(unsafe) let out = results
        DispatchQueue.concurrentPerform(iterations: cameras.count) { c in out[c] = evaluate(cameras[c]) }

        var seen = [Int](repeating: 0, count: n), outside = [Int](repeating: 0, count: n)
        var protrusion = [Double](repeating: 0, count: n)
        var photos: [PhotoFit] = []
        for result in results {
            guard let (fit, votes) = result else { continue }
            photos.append(fit)
            for k in 0..<n where votes[k] >= 0 {
                seen[k] += 1
                if votes[k] > 0 { outside[k] += 1; protrusion[k] += Double(votes[k]) }
            }
        }
        guard !photos.isEmpty else { return nil }

        let fraction = (0..<n).map { seen[$0] >= 3 ? Double(outside[$0]) / Double(seen[$0]) : 0 }
        let meanOut = (0..<n).map { outside[$0] > 0 ? protrusion[$0] / Double(outside[$0]) : 0 }
        let zones = cluster(stl, flagged: (0..<n).filter { fraction[$0] >= 0.3 && meanOut[$0] >= 0.3 }, fraction: fraction, protrusion: meanOut)
        let result = Check(photos: photos.sorted { $0.iou < $1.iou }, zones: zones, vertexOutside: fraction,
                           masksUsed: photos.count, meanIoU: photos.map(\.iou).reduce(0, +) / Double(photos.count))
        cacheLock.withLock {
            if cache.count > 8 { cache.removeAll() }
            cache[key] = result
        }
        return result
    }

    /// Agrupa los vértices marcados en zonas (rejilla de 2,5 mm, vecinos en 3D), de la peor a la menos grave.
    static func cluster(_ p: [SIMD3<Double>], flagged: [Int], fraction: [Double], protrusion: [Double], cell: Double = 2.5) -> [Zone] {
        struct Key: Hashable { var x, y, z: Int }
        func key(_ q: SIMD3<Double>) -> Key { Key(x: Int((q.x / cell).rounded(.down)), y: Int((q.y / cell).rounded(.down)), z: Int((q.z / cell).rounded(.down))) }
        var cells: [Key: [Int]] = [:]
        for i in flagged { cells[key(p[i]), default: []].append(i) }
        var visited: Set<Key> = []
        var zones: [Zone] = []
        for start in cells.keys where !visited.contains(start) {
            var stack = [start], members: [Int] = []
            visited.insert(start)
            while let k = stack.popLast() {
                members += cells[k] ?? []
                for dx in -1...1 { for dy in -1...1 { for dz in -1...1 {
                    let nk = Key(x: k.x + dx, y: k.y + dy, z: k.z + dz)
                    if cells[nk] != nil, !visited.contains(nk) { visited.insert(nk); stack.append(nk) }
                } } }
            }
            guard members.count >= 6 else { continue }
            let c = members.map { p[$0] }.reduce(SIMD3<Double>(), +) / Double(members.count)
            let r = members.map { simd_distance(p[$0], c) }.max() ?? 0
            zones.append(Zone(id: "", center: c, radius: r, vertices: members.count,
                              worstFraction: members.map { fraction[$0] }.max() ?? 0,
                              protrusionMillimeters: members.map { protrusion[$0] }.max() ?? 0))
        }
        zones.sort { $0.protrusionMillimeters * Double($0.vertices).squareRoot() > $1.protrusionMillimeters * Double($1.vertices).squareRoot() }
        return zones.prefix(10).enumerated().map { i, z in var z = z; z.id = "F\(i + 1)"; return z }
    }

    // MARK: - Espesor de pared

    /// Espesor en cada vértice: distancia hasta la otra cara siguiendo la normal hacia dentro (∞ si no hay otra cara
    /// a menos de `maxDistance`).
    public static func wallThickness(_ mesh: TriangleMesh, maxDistance: Double = 40) -> [Double] {
        let n = mesh.positions.count
        var normals = [SIMD3<Float>](repeating: .zero, count: n)
        for t in 0..<mesh.triangleCount {
            let i = (Int(mesh.indices[3 * t]), Int(mesh.indices[3 * t + 1]), Int(mesh.indices[3 * t + 2]))
            let a = mesh.positions[i.0], b = mesh.positions[i.1], c = mesh.positions[i.2]
            let f = simd_cross(b - a, c - a)
            normals[i.0] += f; normals[i.1] += f; normals[i.2] += f
        }
        let rays = RayMesh(mesh: mesh)
        let results = UnsafeMutableBufferPointer<Double>.allocate(capacity: n)
        _ = results.initialize(from: repeatElement(Double.infinity, count: n))
        defer { results.deallocate() }
        nonisolated(unsafe) let out = results
        let positions = mesh.positions, frozen = normals
        let chunks = max(1, min(64, n / 2000))
        DispatchQueue.concurrentPerform(iterations: chunks) { c in
            for i in stride(from: c, to: n, by: chunks) {
                let len = simd_length(frozen[i])
                guard len > 0 else { continue }
                let inward = -frozen[i] / len
                if let hit = rays.intersect(origin: positions[i] + inward * 0.01, direction: inward,
                                            minDistance: 0.02, maxDistance: Float(maxDistance)) {
                    out[i] = Double(hit.distance) + 0.01
                }
            }
        }
        return Array(out)
    }

    // MARK: - Fotos de la pieza

    public enum PhotoView: String, Sendable, CaseIterable {
        /// La pieza recortada de la foto (el fondo apagado), a la máxima resolución posible.
        case cutout
        /// La foto con el contorno de la pieza (máscara) en verde.
        case outline
        /// Contorno real (verde) y silueta de la malla que se imprime (magenta); sobra en magenta, falta en cian.
        case compare
    }

    /// Foto `index` recortada a la pieza según `view`. `printed`: para `compare`.
    public static func photo(folder: SessionFolder, context: Diagnostics.Context, index: Int, view: PhotoView,
                             printed: Printed?, maxSide: Int = 1400) throws -> CGImage {
        let manifest = try folder.readManifest()
        guard let shot = manifest.shot(index: index) else { throw ScanCoreError.imageDecodingFailed("no existe la foto #\(index)") }
        let photoURL = try folder.resolve(shot.frameFile)
        guard let source = CGImageSourceCreateWithURL(photoURL as CFURL, nil),
              let photo = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 2400,
              ] as CFDictionary) else { throw ScanCoreError.imageDecodingFailed(photoURL.lastPathComponent) }
        let w = photo.width, h = photo.height
        var mask: Bitmap?
        if shot.hasPartMask, let path = shot.maskFile, let url = try? folder.resolve(path),
           let raster = SilhouetteCarve.Raster(url: url, longSide: max(w, h), dilation: 0,
                                               context: CIContext(options: [.workingColorSpace: NSNull()])),
           raster.width == w, raster.height == h {
            mask = Bitmap(width: w, height: h, values: raster.values)
        }
        var mesh: Bitmap?
        if view == .compare, let printed, let camera = context.cameras.first(where: { $0.shotIndex == index }) {
            mesh = silhouette(of: printed.inCameras, indices: printed.mesh.indices, camera: camera, width: w, height: h)
        }
        // Encuadre: la pieza (máscara y malla) con un 15 % de margen.
        var lo = SIMD2<Int>(w, h), hi = SIMD2<Int>(0, 0)
        for b in [mask, mesh].compactMap({ $0 }) {
            for y in stride(from: 0, to: h, by: 2) { for x in stride(from: 0, to: w, by: 2) where b.at(x, y) {
                lo = simd_min(lo, SIMD2(x, y)); hi = simd_max(hi, SIMD2(x, y))
            } }
        }
        var crop = CGRect(x: 0, y: 0, width: w, height: h)
        if hi.x > lo.x, hi.y > lo.y {
            let m = Int(Double(max(hi.x - lo.x, hi.y - lo.y)) * 0.15) + 8
            let x0 = max(0, lo.x - m), y0 = max(0, lo.y - m), x1 = min(w, hi.x + m), y1 = min(h, hi.y + m)
            crop = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
        }
        let cw = Int(crop.width), chh = Int(crop.height)
        // Capa encima: fondo apagado, contornos y diferencias.
        var overlay = [UInt8](repeating: 0, count: cw * chh * 4)
        func paint(_ x: Int, _ y: Int, _ c: (UInt8, UInt8, UInt8, UInt8)) {
            let i = ((y - Int(crop.minY)) * cw + (x - Int(crop.minX))) * 4
            // Premultiplicado.
            let a = Double(c.3) / 255
            overlay[i] = UInt8(Double(c.0) * a); overlay[i + 1] = UInt8(Double(c.1) * a); overlay[i + 2] = UInt8(Double(c.2) * a)
            overlay[i + 3] = c.3
        }
        func edge(_ b: Bitmap, _ x: Int, _ y: Int) -> Bool {
            guard b.at(x, y) else { return false }
            let r = max(1, w / 900)
            for dy in -r...r { for dx in -r...r {
                let xx = x + dx, yy = y + dy
                if xx < 0 || yy < 0 || xx >= w || yy >= h || !b.at(xx, yy) { return true }
            } }
            return false
        }
        for y in Int(crop.minY)..<Int(crop.maxY) { for x in Int(crop.minX)..<Int(crop.maxX) {
            let inMask = mask?.at(x, y), inMesh = mesh?.at(x, y)
            switch view {
            case .cutout:
                if inMask == false { paint(x, y, (110, 110, 110, 200)) }
            case .outline:
                if let mask, edge(mask, x, y) { paint(x, y, (40, 220, 60, 255)) }
            case .compare:
                if let mesh, edge(mesh, x, y) { paint(x, y, (235, 40, 200, 255)); continue }
                if let mask, edge(mask, x, y) { paint(x, y, (40, 220, 60, 255)); continue }
                if inMesh == true, inMask == false { paint(x, y, (235, 40, 200, 110)) }
                if inMesh == false, inMask == true { paint(x, y, (30, 200, 235, 110)) }
            }
        } }
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let cropped = photo.cropping(to: crop),
              let provider = CGDataProvider(data: Data(overlay) as CFData),
              let layer = CGImage(width: cw, height: chh, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: cw * 4, space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider,
                                  decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw ScanCoreError.imageDecodingFailed("recorte de la foto #\(index)")
        }
        let s = min(1, Double(maxSide) / Double(max(cw, chh)))
        let ow = max(1, Int(Double(cw) * s)), oh = max(1, Int(Double(chh) * s))
        guard let ctx = CGContext(data: nil, width: ow, height: oh, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw ScanCoreError.imageDecodingFailed("foto #\(index)")
        }
        ctx.interpolationQuality = .high
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: ow, height: oh))
        ctx.draw(layer, in: CGRect(x: 0, y: 0, width: ow, height: oh))
        guard let image = ctx.makeImage() else { throw ScanCoreError.imageDecodingFailed("foto #\(index)") }
        return image
    }
}
