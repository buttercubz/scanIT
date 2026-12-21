import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import simd
import Vision

/// Silueta de la pieza, no de todo lo que destaca en la foto.
///
/// El segmentador de primer plano de Vision toma por «objeto» lo que se separa del fondo. Con la pieza sobre la hoja
/// de calibración (o sobre una alfombrilla, un plato…), hoja y pieza salen como una sola instancia y la silueta es la
/// de la hoja. Recortando la imagen alrededor de la pieza, la hoja se sale del recorte por los lados, pasa a ser fondo
/// y Vision devuelve solo la pieza (cable incluido). Aquí se eligen los recortes, se descarta lo que se comporta como
/// un apoyo (toca casi todos los bordes del recorte o contiene los códigos de la hoja) y se devuelve la silueta en el
/// encuadre de la imagen entera.
public enum PartSegmenter {
    public struct Hint: Sendable, Equatable {
        /// Dónde se espera la pieza (normalizado 0…1, origen arriba a la izquierda).
        public var region: CGRect?
        /// Un punto sobre la pieza (donde se toca o el centro de la pantalla).
        public var focus: CGPoint?
        /// Puntos que seguro son fondo: los centros de los códigos de la hoja. Una silueta que contenga dos o más es la hoja.
        public var background: [CGPoint]

        public init(region: CGRect? = nil, focus: CGPoint? = nil, background: [CGPoint] = []) {
            self.region = region
            self.focus = focus
            self.background = background
        }
    }

    public enum Method: String, Codable, Sendable {
        /// Recuadro ajustado de la malla (en el Mac, tras reconstruir).
        case box
        /// Recorte alrededor de donde se esperaba la pieza.
        case region
        /// Recorte alrededor del punto de enfoque (en la imagen entera salía la hoja).
        case focus
        /// Imagen entera (sin hoja, o sin pistas de dónde está la pieza).
        case whole
    }

    public struct Result: Sendable {
        /// Silueta en el encuadre de la imagen entera.
        public var mask: LiveObjectMask
        public var method: Method
        /// Recorte con el que salió (normalizado).
        public var crop: CGRect
    }

    // MARK: - Con Vision

    /// Segmenta `image` (ya en vertical). La silueta sale a `outputMaxSide` px de lado largo (o al tamaño de la imagen).
    /// `nil` si ningún recorte da algo que parezca la pieza.
    public static func segment(_ image: CGImage, hint: Hint, outputMaxSide: Int? = nil) async throws -> Result? {
        let scale = outputMaxSide.map { min(1, Double($0) / Double(max(image.width, image.height))) } ?? 1
        let outW = max(1, Int((Double(image.width) * scale).rounded())), outH = max(1, Int((Double(image.height) * scale).rounded()))
        var tried: [CGRect] = []
        for candidate in candidates(for: hint) {
            guard !tried.contains(where: { nearlyEqual($0, candidate.crop) }) else { continue }
            tried.append(candidate.crop)
            guard var attempt = try await run(image, crop: candidate.crop, hint: hint) else { continue }
            var used = candidate
            // La pieza se sale del recorte por un lado que no es el borde de la foto (un cable, una pieza más larga de lo
            // estimado): se prueba una vez con un recorte mayor alrededor de lo encontrado. Si ahí sale la hoja, vale el primero.
            if candidate.method != .whole, !attempt.cutSides.isEmpty {
                let found = attempt.bounds.union(hint.region ?? attempt.bounds)
                let bigger = expand(found, factor: 1.5, minSide: 0.2)
                if !nearlyEqual(bigger, candidate.crop), let grown = try await run(image, crop: bigger, hint: hint),
                   grown.bounds.width * grown.bounds.height >= attempt.bounds.width * attempt.bounds.height {
                    attempt = grown
                    used = Candidate(crop: bigger, method: candidate.method)
                }
            }
            let mask = try paste(attempt.buffer, crop: used.crop, width: outW, height: outH)
            return Result(mask: mask, method: used.method, crop: used.crop)
        }
        return nil
    }

    /// Fotograma de la cámara (`orientation` lo gira a vertical, `.right` en un iPhone en vertical) a `workingMaxSide`.
    public static func segment(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation, hint: Hint,
                               workingMaxSide: CGFloat = 1280, outputMaxSide: Int = 192, context: CIContext) async throws -> Result? {
        let upright = CIImage(cvPixelBuffer: buffer).oriented(orientation)
        let s = min(1, workingMaxSide / max(upright.extent.width, upright.extent.height))
        let scaled = upright.transformed(by: CGAffineTransform(scaleX: s, y: s))
        guard let image = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return try await segment(image, hint: hint, outputMaxSide: outputMaxSide)
    }

    struct Attempt {
        var buffer: CVPixelBuffer
        /// Caja de lo elegido en la imagen entera (normalizada).
        var bounds: CGRect
        /// Lados del recorte que corta la pieza y que no son borde de la foto.
        var cutSides: Set<Side>
    }

    private static func run(_ image: CGImage, crop: CGRect, hint: Hint) async throws -> Attempt? {
        let px = CGRect(x: crop.minX * Double(image.width), y: crop.minY * Double(image.height),
                        width: crop.width * Double(image.width), height: crop.height * Double(image.height)).integral
        guard px.width >= 32, px.height >= 32, let cropped = image.cropping(to: px) else { return nil }
        let request = GenerateForegroundInstanceMaskRequest()
        guard let observation = try await request.perform(on: cropped, orientation: nil), !observation.allInstances.isEmpty else { return nil }
        let instances = Array(observation.allInstances)
        let local = hint.local(to: crop)
        var stats: [InstanceStats] = []
        for i in instances {
            guard let m = LiveObjectMask(buffer: try observation.generateMask(for: IndexSet(integer: i)), maxSide: 96) else { continue }
            stats.append(InstanceStats(mask: m, instance: i, hint: local))
        }
        let isWhole = nearlyEqual(crop, CGRect(x: 0, y: 0, width: 1, height: 1))
        guard let chosen = select(stats, cropped: !isWhole, hint: local) else { return nil }
        let set = IndexSet(chosen.map { stats[$0].instance })
        let buffer = try observation.generateScaledMask(for: set, scaledToImageFrom: ImageRequestHandler(cropped))
        let box = chosen.map { stats[$0].bounds }.reduce(CGRect.null) { $0.union($1) }
        let bounds = CGRect(x: crop.minX + box.minX * crop.width, y: crop.minY + box.minY * crop.height,
                            width: box.width * crop.width, height: box.height * crop.height)
        var cut = Set<Side>()
        for s in Side.allCases where chosen.contains(where: { stats[$0].touched.contains(s) }) && !s.isImageBorder(of: crop) {
            cut.insert(s)
        }
        return Attempt(buffer: buffer, bounds: bounds, cutSides: cut)
    }

    // MARK: - Decisiones (sin Vision, con tests)

    struct Candidate: Equatable {
        var crop: CGRect
        var method: Method
    }

    /// Recortes a probar, en orden: alrededor de la región esperada (holgado y ajustado), la imagen entera y, si se
    /// conoce el punto de enfoque, dos cuadrados a su alrededor (por si la imagen entera era la hoja).
    static func candidates(for hint: Hint) -> [Candidate] {
        var out: [Candidate] = []
        if let r = hint.region?.standardized, r.width > 0, r.height > 0 {
            out.append(Candidate(crop: expand(r, factor: 1.6, minSide: 0.22), method: .region))
            out.append(Candidate(crop: expand(r, factor: 1.25, minSide: 0.14), method: .region))
        }
        out.append(Candidate(crop: CGRect(x: 0, y: 0, width: 1, height: 1), method: .whole))
        if let f = hint.focus {
            for side in [0.6, 0.42] {
                out.append(Candidate(crop: expand(CGRect(x: f.x, y: f.y, width: 0, height: 0), factor: 1, minSide: side), method: .focus))
            }
        }
        return out
    }

    enum Side: CaseIterable, Hashable {
        case top, bottom, left, right

        /// Ese lado del recorte coincide con el borde de la foto (la pieza no se puede seguir más allá).
        func isImageBorder(of crop: CGRect) -> Bool {
            switch self {
            case .top: crop.minY <= 0.001
            case .bottom: crop.maxY >= 0.999
            case .left: crop.minX <= 0.001
            case .right: crop.maxX >= 0.999
            }
        }
    }

    /// Lo que se sabe de una instancia de Vision, en coordenadas del recorte (0…1).
    struct InstanceStats {
        var instance: Int
        var area: Double
        var bounds: CGRect
        var centroid: CGPoint
        /// Lados del recorte que toca (aunque sea un píxel).
        var touched: Set<Side>
        var backgroundHits: Int
        /// Fracción de la instancia dentro de la región esperada (1 si no hay región).
        var insideRegion: Double
        var containsFocus: Bool

        init(mask m: LiveObjectMask, instance: Int, hint: Hint) {
            self.instance = instance
            area = m.area
            bounds = m.boundingBox ?? .null
            centroid = m.centroid ?? CGPoint(x: 0.5, y: 0.5)
            // Fracción de cada borde que ocupa: cualquier contacto dice que la pieza sigue fuera del recorte (un cable
            // fino también); más del 12 % de tres o cuatro lados es lo que hace un apoyo (hoja, mesa).
            func edge(_ count: Int, _ inside: (Int) -> Bool) -> Double {
                Double((0..<count).filter(inside).count) / Double(max(1, count))
            }
            let edges: [(Side, Double)] = [
                (.top, edge(m.width) { m.contains(x: $0, y: 0) }),
                (.bottom, edge(m.width) { m.contains(x: $0, y: m.height - 1) }),
                (.left, edge(m.height) { m.contains(x: 0, y: $0) }),
                (.right, edge(m.height) { m.contains(x: m.width - 1, y: $0) }),
            ]
            touched = Set(edges.filter { $0.1 > 0 }.map(\.0))
            wideTouched = Set(edges.filter { $0.1 > 0.12 }.map(\.0))
            backgroundHits = hint.background.filter { m.contains(normalized: $0) }.count
            if let r = hint.region {
                var inside = 0, total = 0
                for y in 0..<m.height {
                    for x in 0..<m.width where m.contains(x: x, y: y) {
                        total += 1
                        if r.contains(CGPoint(x: (Double(x) + 0.5) / Double(m.width), y: (Double(y) + 0.5) / Double(m.height))) { inside += 1 }
                    }
                }
                insideRegion = total > 0 ? Double(inside) / Double(total) : 0
            } else {
                insideRegion = 1
            }
            containsFocus = hint.focus.map { m.contains(normalized: $0) } ?? false
        }

        /// Lados ocupados en más del 12 %: un apoyo (hoja, mesa) se sale así por tres o cuatro lados.
        var wideTouched: Set<Side>

        init(instance: Int, area: Double, bounds: CGRect, centroid: CGPoint, touched: Set<Side>, wideTouched: Set<Side>,
             backgroundHits: Int, insideRegion: Double, containsFocus: Bool) {
            self.instance = instance
            self.area = area
            self.bounds = bounds
            self.centroid = centroid
            self.touched = touched
            self.wideTouched = wideTouched
            self.backgroundHits = backgroundHits
            self.insideRegion = insideRegion
            self.containsFocus = containsFocus
        }

        /// Hoja, mesa o alfombrilla: contiene códigos de la hoja o, dentro de un recorte, se sale por tres o más lados
        /// o lo llena casi entero.
        func isSupport(cropped: Bool) -> Bool {
            backgroundHits >= 2 || (cropped && (wideTouched.count >= 3 || area > 0.8))
        }
    }

    /// Índices de `stats` que forman la pieza, o `nil` si no hay nada que lo parezca. Con región: lo que cae sobre todo
    /// dentro de ella; con punto de enfoque: la instancia bajo el punto (o la más cercana) y las que la tocan; sin pistas,
    /// todo lo que no sea apoyo.
    static func select(_ stats: [InstanceStats], cropped: Bool, hint: Hint) -> [Int]? {
        let candidates = stats.indices.filter { !stats[$0].isSupport(cropped: cropped) && stats[$0].area > 0.0005 }
        guard !candidates.isEmpty else { return nil }
        var chosen: [Int]
        if hint.region != nil {
            chosen = candidates.filter { stats[$0].insideRegion >= 0.25 }
        } else if let focus = hint.focus {
            let primary = candidates.first { stats[$0].containsFocus }
                ?? candidates.min { hypot(stats[$0].centroid.x - focus.x, stats[$0].centroid.y - focus.y)
                    < hypot(stats[$1].centroid.x - focus.x, stats[$1].centroid.y - focus.y) }!
            let near = stats[primary].bounds.insetBy(dx: -0.05, dy: -0.05)
            chosen = candidates.filter { $0 == primary || stats[$0].bounds.intersects(near) }
        } else {
            chosen = candidates
        }
        return chosen.isEmpty ? nil : chosen
    }

    // MARK: - Geometría

    /// La caja de una silueta anterior sigue valiendo como pista si el punto de enfoque cae en ella (con margen): si se
    /// apunta a otro sitio, se busca de nuevo.
    public static func contains(_ box: CGRect, focus: CGPoint) -> Bool {
        expand(box, factor: 1.6, minSide: 0.12).contains(focus)
    }

    /// Agranda `r` alrededor de su centro (y al menos hasta `minSide` por lado), sin salirse de la imagen: si toca un
    /// borde, se desplaza hacia dentro en vez de encogerse.
    static func expand(_ r: CGRect, factor: Double, minSide: Double) -> CGRect {
        let w = min(1, max(r.width * factor, minSide)), h = min(1, max(r.height * factor, minSide))
        var x = r.midX - w / 2, y = r.midY - h / 2
        x = min(max(0, x), 1 - w)
        y = min(max(0, y), 1 - h)
        return CGRect(x: x, y: y, width: w, height: h)
    }

    static func nearlyEqual(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 0.01 && abs(a.minY - b.minY) < 0.01 && abs(a.width - b.width) < 0.01 && abs(a.height - b.height) < 0.01
    }

    /// Pega la máscara del recorte (cualquier formato de Vision) en un lienzo del tamaño de la imagen entera.
    static func paste(_ buffer: CVPixelBuffer, crop: CGRect, width: Int, height: Int) throws -> LiveObjectMask {
        var out = [UInt8](repeating: 0, count: width * height)
        let bw = CVPixelBufferGetWidth(buffer), bh = CVPixelBufferGetHeight(buffer)
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer), bw > 0, bh > 0 else { throw ScanCoreError.imageDecodingFailed("máscara") }
        let row = CVPixelBufferGetBytesPerRow(buffer), format = CVPixelBufferGetPixelFormatType(buffer)
        let x0 = max(0, Int((crop.minX * Double(width)).rounded(.down))), x1 = min(width, Int((crop.maxX * Double(width)).rounded(.up)))
        let y0 = max(0, Int((crop.minY * Double(height)).rounded(.down))), y1 = min(height, Int((crop.maxY * Double(height)).rounded(.up)))
        for y in y0..<y1 {
            let v = ((Double(y) + 0.5) / Double(height) - crop.minY) / crop.height
            guard v >= 0, v < 1 else { continue }
            let line = base.advanced(by: min(bh - 1, Int(v * Double(bh))) * row)
            for x in x0..<x1 {
                let u = ((Double(x) + 0.5) / Double(width) - crop.minX) / crop.width
                guard u >= 0, u < 1 else { continue }
                let sx = min(bw - 1, Int(u * Double(bw)))
                let value: Float
                switch format {
                case kCVPixelFormatType_OneComponent32Float: value = line.assumingMemoryBound(to: Float.self)[sx]
                case kCVPixelFormatType_OneComponent16Half: value = Float(line.assumingMemoryBound(to: Float16.self)[sx])
                default: value = Float(line.assumingMemoryBound(to: UInt8.self)[sx]) / 255
                }
                if value > 0.5 { out[y * width + x] = 255 }
            }
        }
        return LiveObjectMask(width: width, height: height, values: out)
    }
}

extension PartSegmenter.Hint {
    /// Las pistas en coordenadas de un recorte (lo que queda fuera se descarta).
    func local(to crop: CGRect) -> PartSegmenter.Hint {
        func map(_ p: CGPoint) -> CGPoint { CGPoint(x: (p.x - crop.minX) / crop.width, y: (p.y - crop.minY) / crop.height) }
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        let r = region.map { CGRect(x: ($0.minX - crop.minX) / crop.width, y: ($0.minY - crop.minY) / crop.height,
                                    width: $0.width / crop.width, height: $0.height / crop.height) }
        return PartSegmenter.Hint(region: r, focus: focus.map(map).flatMap { unit.contains($0) ? $0 : nil },
                                  background: background.map(map).filter { unit.contains($0) })
    }
}

// MARK: - Dónde cae la pieza en una foto guiada

/// Cámara de una toma con pose de ARKit: proyecta puntos del mundo de su pasada en la foto ya girada a vertical.
public struct ShotCamera: Sendable {
    /// Cámara → mundo (ejes de ARKit en la orientación nativa del sensor).
    public var cameraToWorld: simd_double4x4
    /// Intrínsecos de la foto vertical, a `size`.
    public var intrinsics: CameraIntrinsics
    public var size: PixelSize

    public init(cameraToWorld: simd_double4x4, intrinsics: CameraIntrinsics, size: PixelSize) {
        self.cameraToWorld = cameraToWorld
        self.intrinsics = intrinsics.scaled(to: size)
        self.size = size
    }

    public init?(shot: ShotRecord) {
        guard let t = shot.arkit?.transform, t.count == 16, let k = shot.intrinsics else { return nil }
        let m = simd_double4x4(columns: (SIMD4(t[0], t[1], t[2], t[3]), SIMD4(t[4], t[5], t[6], t[7]),
                                         SIMD4(t[8], t[9], t[10], t[11]), SIMD4(t[12], t[13], t[14], t[15])))
        self.init(cameraToWorld: m, intrinsics: k, size: shot.imageSize ?? k.referenceSize)
    }

    /// Píxel del punto en la foto, o `nil` si queda detrás de la cámara. ARKit da la pose en la orientación del sensor
    /// (horizontal); si la foto es vertical es que se giró 90° a la derecha: u = cx + fx·y/z, v = cy + fy·x/z.
    public func project(_ p: SIMD3<Double>) -> SIMD2<Double>? {
        let c = cameraToWorld.inverse * SIMD4(p, 1)
        guard c.z < -1e-6 else { return nil }
        let z = -c.z, k = intrinsics
        if size.height > size.width { return SIMD2(k.cx + k.fx * c.y / z, k.cy + k.fy * c.x / z) }
        return SIMD2(k.cx + k.fx * c.x / z, k.cy - k.fy * c.y / z)
    }

    /// Caja (normalizada, origen arriba a la izquierda) que ocupa en la foto un cilindro vertical: la pieza tal como la
    /// estimó el iPhone. `nil` si queda casi entero fuera del encuadre o detrás.
    public func region(center: SIMD3<Double>, radius: Double, bottom: Double, top: Double) -> CGRect? {
        var pts: [SIMD2<Double>] = []
        var behind = 0
        for y in [bottom, (bottom + top) / 2, top] {
            for k in 0..<16 {
                let a = Double(k) / 16 * 2 * .pi
                if let p = project(SIMD3(center.x + radius * cos(a), y, center.z + radius * sin(a))) { pts.append(p) } else { behind += 1 }
            }
        }
        guard behind < 8, let minX = pts.map(\.x).min(), let maxX = pts.map(\.x).max(),
              let minY = pts.map(\.y).min(), let maxY = pts.map(\.y).max() else { return nil }
        let w = Double(size.width), h = Double(size.height)
        let box = CGRect(x: minX / w, y: minY / h, width: (maxX - minX) / w, height: (maxY - minY) / h)
        let visible = box.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !visible.isNull, visible.width * visible.height >= 0.3 * box.width * box.height else { return nil }
        return visible
    }

    /// Región de la pieza de una pasada guiada en esta foto.
    public func region(for pass: GuidedCaptureInfo.Pass) -> CGRect? {
        let c = pass.center.simd
        var bottom = c.y - pass.height / 2
        if let table = pass.tableHeight { bottom = min(bottom, table) }
        return region(center: c, radius: pass.radius, bottom: bottom, top: c.y + pass.height / 2)
    }
}
