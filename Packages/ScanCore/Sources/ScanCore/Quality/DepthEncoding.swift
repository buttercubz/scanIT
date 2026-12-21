import CoreGraphics
import CoreVideo
import Foundation
import ImageIO

/// Cómo vienen los valores de un mapa de profundidad.
///
/// La cámara frontal (TrueDepth) de un iPhone 15 Plus guardó **disparidad** (1/m) con el formato de profundidad: el bote
/// a 17 cm valía 5,9 en vez de 0,17 y la pared a 70 cm, 1,4. Así la escala no encontraba la pieza («solo 22 rayos
/// coinciden»). En vez de fiarse de la etiqueta, se mira la propia imagen: la pieza está más cerca que lo que la rodea, así
/// que en metros vale menos que su alrededor y en disparidad, más.
public enum DepthEncoding: String, Codable, Sendable, Equatable {
    case meters
    case inverseMeters

    /// Los valores en metros (los no válidos quedan en 0).
    public func meters(_ values: [Float]) -> [Float] {
        switch self {
        case .meters: values
        case .inverseMeters: values.map { $0.isFinite && $0 > Self.trueDepthOffset + 0.05 ? 1 / ($0 - Self.trueDepthOffset) : 0 }
        }
    }

    /// Desfase (1/m) de la disparidad TrueDepth: valor = 1/distancia + 0,205. Ajustado contra el plano de la hoja en tres
    /// escaneos reales (0,224, 0,190 y 0,203, iPhone 15 Plus); no depende de a qué tamaño se imprimiera la hoja. Sin
    /// restarlo la distancia salía corta, y más cuanto más lejos (−4 % a 20 cm, −8 % a 40 cm).
    public static let trueDepthOffset: Float = 0.205
}

public enum DepthEncodingCheck {
    public struct Vote: Sendable, Equatable {
        /// Mediana de los valores dentro de la pieza y alrededor.
        public var inside: Float
        public var outside: Float
        public var says: DepthEncoding
    }

    /// Voto de una toma. `inside(x, y)` dice si el píxel (en la rejilla de la profundidad) es de la pieza. Sin bastantes
    /// píxeles a cada lado, o si dentro y fuera casi no se distinguen (±5 %), no vota.
    public static func vote(values: [Float], width: Int, height: Int, inside: (Int, Int) -> Bool) -> Vote? {
        var a: [Float] = [], b: [Float] = []
        for y in 0..<height {
            for x in 0..<width {
                let v = values[y * width + x]
                guard v.isFinite, v > 0 else { continue }
                if inside(x, y) { a.append(v) } else { b.append(v) }
            }
        }
        let minimum = max(20, width * height / 200)
        guard a.count >= minimum, b.count >= minimum else { return nil }
        let m1 = median(a), m2 = median(b)
        guard abs(m1 - m2) > 0.05 * max(m1, m2) else { return nil }
        return Vote(inside: m1, outside: m2, says: m1 < m2 ? .meters : .inverseMeters)
    }

    /// Sin fondo con el que comparar (nada detrás a su alcance), por el valor: una pieza escaneada con la frontal está a
    /// menos de 80 cm, así que en metros vale < 0,8 y en disparidad > 1,4. `nil` con pocos datos.
    public static func magnitudeVote(values: [Float], width: Int, height: Int, inside: (Int, Int) -> Bool) -> Vote? {
        var a: [Float] = []
        for y in 0..<height { for x in 0..<width where inside(x, y) {
            let v = values[y * width + x]
            if v.isFinite, v > 0 { a.append(v) }
        } }
        guard a.count >= max(20, width * height / 200) else { return nil }
        let m = median(a)
        return Vote(inside: m, outside: .nan, says: m > 1.1 ? .inverseMeters : .meters)
    }

    /// Mayoría de votos; `nil` sin votos o con empate.
    public static func decide(_ votes: [Vote]) -> DepthEncoding? {
        let inverse = votes.filter { $0.says == .inverseMeters }.count
        let meters = votes.count - inverse
        return inverse == meters ? nil : inverse > meters ? .inverseMeters : .meters
    }

    /// Decisión para las tomas TrueDepth de una sesión, con la máscara de la pieza de cada una (o, sin máscara, el
    /// centro de la foto, donde se apunta a la pieza). Sin tomas TrueDepth o sin votos, metros.
    ///
    /// Lee todos los mapas (unos 3 s de CPU con 60 tomas) y la piden el visor, la escala y el diagnóstico: se recuerda mientras no
    /// cambien las tomas ni sus máscaras.
    public static func trueDepthEncoding(folder: SessionFolder, manifest: SessionManifest) -> (encoding: DepthEncoding, votes: [Vote]) {
        let shots = manifest.shots.filter { $0.depthSource == .truedepth && !$0.excluded && $0.depthFile != nil }
        guard !shots.isEmpty else { return (.meters, []) }
        let directories = Set(shots.flatMap { [$0.depthFile, $0.maskFile] }.compactMap { $0.map { ($0 as NSString).deletingLastPathComponent } })
        let dates = directories.sorted().map { d in
            ((try? FileManager.default.attributesOfItem(atPath: folder.root.appending(path: d).path))?[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? 0
        }
        let key = "\(folder.root.path)|\(dates)|" + shots.map { "\($0.index):\($0.depthFile ?? ""):\($0.maskFile ?? "")" }.joined(separator: ",")
        if let known = lock.withLock({ cache[key] }) { return known }
        let result = measureEncoding(folder: folder, shots: shots)
        lock.withLock {
            if cache.count > 8 { cache.removeAll() }
            cache[key] = result
        }
        return result
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: (encoding: DepthEncoding, votes: [Vote])] = [:]

    private static func measureEncoding(folder: SessionFolder, shots: [ShotRecord]) -> (encoding: DepthEncoding, votes: [Vote]) {
        var votes: [Vote] = []
        for shot in shots {
            guard let file = shot.depthFile, let url = try? folder.resolve(file),
                  let (values, w, h) = try? AuxiliaryImageIO.readDepthValues(from: url) else { continue }
            let mask = shot.maskFile.flatMap { try? folder.resolve($0) }.flatMap { readMaskGrid(from: $0, width: w, height: h) }
            let inside: (Int, Int) -> Bool = if let mask {
                { x, y in mask[y * w + x] }
            } else {
                { x, y in abs(Double(x) / Double(w) - 0.5) < 0.2 && abs(Double(y) / Double(h) - 0.5) < 0.2 }
            }
            if let vote = Self.vote(values: values, width: w, height: h, inside: inside)
                ?? Self.magnitudeVote(values: values, width: w, height: h, inside: inside) { votes.append(vote) }
        }
        return (decide(votes) ?? .meters, votes)
    }

    /// Codificación de la profundidad de cada toma: las TrueDepth según `trueDepth`; las demás, metros.
    public static func encoding(of shot: ShotRecord, trueDepth: DepthEncoding) -> DepthEncoding {
        shot.depthSource == .truedepth ? trueDepth : .meters
    }

    /// Máscara reducida a la rejilla de la profundidad (misma orientación vertical que la profundidad).
    static func readMaskGrid(from url: URL, width: Int, height: Int) -> [Bool]? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              // Una máscara apaisada con profundidad vertical (o al revés) no se corresponde: mejor no votar.
              (image.width >= image.height) == (width >= height) else { return nil }
        var bytes = [UInt8](repeating: 0, count: width * height)
        let ok = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        // En la memoria del contexto la primera fila es la de arriba de la imagen, como en la profundidad.
        return ok ? bytes.map { $0 >= 128 } : nil
    }

    static func median(_ v: [Float]) -> Float {
        let s = v.sorted()
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }
}

extension AuxiliaryImageIO {
    /// Profundidad de un TIFF en metros según su codificación.
    public static func readDepthMeters(from url: URL, encoding: DepthEncoding) throws -> (values: [Float], width: Int, height: Int) {
        let (values, w, h) = try readDepthValues(from: url)
        return (encoding.meters(values), w, h)
    }
}
