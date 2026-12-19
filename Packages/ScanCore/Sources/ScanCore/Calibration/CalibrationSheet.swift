import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreText
import Foundation

/// Hoja de calibración v1: 8 códigos QR a posiciones conocidas alrededor de un recuadro libre para la pieza,
/// más dos pares de cruces a 140 mm para medir con el calibre cómo escaló la impresora.
///
/// Sistema de la hoja (mm): origen en el centro de la página, x a la derecha, y hacia arriba de la página,
/// z saliendo del papel (hacia la pieza). Cabe en A4 y en Carta con márgenes ≥ 6 mm.
public enum CalibrationSheet {
    public static let layoutVersion = 1
    public static let payloadPrefix = "SCANIT1:"
    /// Lado del símbolo QR (21 módulos, versión 1) en mm.
    public static let markerSide: Double = 22
    /// Distancia nominal entre las cruces A–B (horizontal) y C–D (vertical).
    public static let nominalCheckDistance: Double = 140

    public struct Marker: Sendable, Equatable {
        public var id: Int
        /// Centro en mm, sistema de la hoja.
        public var center: SIMD2<Double>
    }

    public static let markers: [Marker] = [
        Marker(id: 0, center: [-78, 105]), Marker(id: 1, center: [0, 105]), Marker(id: 2, center: [78, 105]),
        Marker(id: 3, center: [78, 0]),
        Marker(id: 4, center: [78, -105]), Marker(id: 5, center: [0, -105]), Marker(id: 6, center: [-78, -105]),
        Marker(id: 7, center: [-78, 0]),
    ]

    /// Cruces de control de impresión: A–B horizontal y C–D vertical, ambas a 140 mm.
    public static let checkA: SIMD2<Double> = [-70, -128]
    public static let checkB: SIMD2<Double> = [70, -128]
    public static let checkC: SIMD2<Double> = [-96, -70]
    public static let checkD: SIMD2<Double> = [-96, 70]

    /// Recuadro libre para la pieza (mm, centrado).
    public static let freeArea = CGSize(width: 130, height: 184)

    public enum Paper: String, Codable, Sendable, CaseIterable {
        case a4, letter

        public var sizeMillimeters: CGSize {
            switch self {
            case .a4: CGSize(width: 210, height: 297)
            case .letter: CGSize(width: 215.9, height: 279.4)
            }
        }

        public var displayName: String { self == .a4 ? "A4" : "Carta (Letter)" }
    }

    public static func payload(for id: Int) -> String { "\(payloadPrefix)\(id)" }

    public static func markerID(fromPayload payload: String) -> Int? {
        guard payload.hasPrefix(payloadPrefix), let id = Int(payload.dropFirst(payloadPrefix.count)),
              markers.contains(where: { $0.id == id }) else { return nil }
        return id
    }

    /// Centros reales de los marcadores corrigiendo la escala de la impresora, a partir de lo medido con el calibre
    /// entre las cruces (A–B en horizontal, C–D en vertical). Sin medición se asume impresión al 100 %.
    public static func centers(measuredHorizontal: Double?, measuredVertical: Double?) -> [Int: SIMD2<Double>] {
        let sx = (measuredHorizontal ?? nominalCheckDistance) / nominalCheckDistance
        let sy = (measuredVertical ?? nominalCheckDistance) / nominalCheckDistance
        return Dictionary(uniqueKeysWithValues: markers.map { ($0.id, SIMD2($0.center.x * sx, $0.center.y * sy)) })
    }

    // MARK: - Generación

    /// PDF a tamaño real: debe imprimirse al 100 % ("Tamaño real", sin "Ajustar a la página").
    public static func writePDF(to url: URL, paper: Paper) throws {
        let mmToPt = 72.0 / 25.4
        var box = CGRect(x: 0, y: 0, width: paper.sizeMillimeters.width * mmToPt, height: paper.sizeMillimeters.height * mmToPt)
        guard let ctx = CGContext(url as CFURL, mediaBox: &box, [
            kCGPDFContextTitle: "scanIT · hoja de calibración v\(layoutVersion)",
            kCGPDFContextCreator: "scanIT",
        ] as CFDictionary) else { throw ScanCoreError.imageDecodingFailed("no se pudo crear el PDF") }
        ctx.beginPDFPage(nil)
        draw(in: ctx, paper: paper, unitsPerMM: mmToPt)
        ctx.endPDFPage()
        ctx.closePDF()
    }

    /// Imagen de la hoja (para el generador sintético y los tests). `printScale` simula una impresora que no imprime al 100 %.
    public static func renderImage(paper: Paper, pixelsPerMM: Double, printScale: SIMD2<Double> = [1, 1]) -> CGImage {
        let w = Int((paper.sizeMillimeters.width * pixelsPerMM * printScale.x).rounded())
        let h = Int((paper.sizeMillimeters.height * pixelsPerMM * printScale.y).rounded())
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.scaleBy(x: printScale.x, y: printScale.y)
        draw(in: ctx, paper: paper, unitsPerMM: pixelsPerMM)
        return ctx.makeImage()!
    }

    /// Dibuja la hoja en un contexto con origen abajo a la izquierda (PDF o mapa de bits de Core Graphics).
    static func draw(in ctx: CGContext, paper: Paper, unitsPerMM k: Double) {
        let size = paper.sizeMillimeters
        func pt(_ p: SIMD2<Double>) -> CGPoint { CGPoint(x: (size.width / 2 + p.x) * k, y: (size.height / 2 + p.y) * k) }

        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: size.width * k, height: size.height * k))

        // Recuadro libre para la pieza.
        ctx.setStrokeColor(CGColor(gray: 0.75, alpha: 1))
        ctx.setLineWidth(0.3 * k)
        ctx.setLineDash(phase: 0, lengths: [3 * k, 2 * k])
        let fa = CGRect(origin: pt([-freeArea.width / 2, -freeArea.height / 2]),
                        size: CGSize(width: freeArea.width * k, height: freeArea.height * k))
        ctx.stroke(fa)
        ctx.setLineDash(phase: 0, lengths: [])

        // Marcadores QR como vector (módulos nítidos al imprimir).
        ctx.setFillColor(CGColor(gray: 0, alpha: 1))
        for marker in markers {
            guard let modules = qrModules(payload(for: marker.id)) else { continue }
            let n = modules.count
            let m = markerSide / Double(n)
            let topLeft = marker.center + SIMD2(-markerSide / 2, markerSide / 2)
            for (r, row) in modules.enumerated() {
                for (c, dark) in row.enumerated() where dark {
                    let p = pt(topLeft + SIMD2(Double(c) * m, -Double(r + 1) * m))
                    // Un pelo de solape evita líneas blancas entre módulos al rasterizar.
                    ctx.fill(CGRect(x: p.x, y: p.y, width: m * k + 0.02 * k, height: m * k + 0.02 * k))
                }
            }
            // Número fuera del recuadro libre: encima en la fila superior, debajo en el resto.
            let labelOffset = marker.center.y > 50 ? markerSide / 2 + 1.5 : -markerSide / 2 - 3.5
            label("\(marker.id)", at: pt(marker.center + SIMD2(0, labelOffset)), size: 2.4 * k, in: ctx, centered: true)
        }

        // Cruces de control A–B (horizontal) y C–D (vertical).
        ctx.setStrokeColor(CGColor(gray: 0, alpha: 1))
        ctx.setLineWidth(0.2 * k)
        for (name, p, offset) in [("A", checkA, SIMD2(-4.5, 1.0)), ("B", checkB, SIMD2(2.5, 1.0)),
                                  ("C", checkC, SIMD2(2.5, -3.5)), ("D", checkD, SIMD2(2.5, 1.0))] {
            let c = pt(p)
            ctx.strokeLineSegments(between: [CGPoint(x: c.x - 3 * k, y: c.y), CGPoint(x: c.x + 3 * k, y: c.y),
                                             CGPoint(x: c.x, y: c.y - 3 * k), CGPoint(x: c.x, y: c.y + 3 * k)])
            label(name, at: pt(p + offset), size: 3 * k, in: ctx, centered: false)
        }

        let lines = [
            "scanIT · hoja de calibración v\(layoutVersion) · \(paper.displayName)",
            "Imprime al 100 % (tamaño real). Mide con el calibre A–B y C–D (nominal 140 mm) y escribe las medidas en ReconStudio.",
            "Coloca la pieza dentro del recuadro. La hoja debe quedar plana y quieta; retírala para la pasada con la pieza volteada.",
        ]
        for (i, text) in lines.enumerated() {
            label(text, at: pt([-size.width / 2 + 8, size.height / 2 - 8 - Double(i) * 4.2]), size: (i == 0 ? 3.2 : 2.5) * k,
                  in: ctx, centered: false)
        }
    }

    private static func label(_ text: String, at p: CGPoint, size: CGFloat, in ctx: CGContext, centered: Bool) {
        let font = CTFontCreateWithName("Helvetica" as CFString, size, nil)
        let attributed = NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0.25, alpha: 1),
        ])
        let line = CTLineCreateWithAttributedString(attributed)
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)
        ctx.textPosition = CGPoint(x: centered ? p.x - width / 2 : p.x, y: p.y)
        CTLineDraw(line, ctx)
    }

    /// Matriz de módulos del QR (true = negro), sin la zona de silencio que añade Core Image.
    static func qrModules(_ text: String) -> [[Bool]]? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let image = filter.outputImage,
              let cg = CIContext(options: [.workingColorSpace: NSNull()]).createCGImage(image, from: image.extent) else { return nil }
        let w = cg.width, h = cg.height
        var gray = [UInt8](repeating: 255, count: w * h)
        guard let bctx = CGContext(data: &gray, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                   space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        bctx.interpolationQuality = .none
        bctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        // `gray` queda con la fila 0 arriba. Se recorta al rectángulo de módulos oscuros.
        var minX = w, maxX = -1, minY = h, maxY = -1
        for y in 0..<h { for x in 0..<w where gray[y * w + x] < 128 {
            minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
        } }
        guard maxX >= minX, maxY >= minY else { return nil }
        return (minY...maxY).map { y in (minX...maxX).map { x in gray[y * w + x] < 128 } }
    }
}

/// Medidas de la hoja impresa tomadas con el calibre.
public struct CalibrationSheetInfo: Codable, Sendable, Equatable {
    public var layoutVersion: Int
    public var measuredHorizontalMillimeters: Double?
    public var measuredVerticalMillimeters: Double?

    public init(layoutVersion: Int = CalibrationSheet.layoutVersion, measuredHorizontalMillimeters: Double? = nil,
                measuredVerticalMillimeters: Double? = nil) {
        self.layoutVersion = layoutVersion
        self.measuredHorizontalMillimeters = measuredHorizontalMillimeters
        self.measuredVerticalMillimeters = measuredVerticalMillimeters
    }

    public var isMeasured: Bool { measuredHorizontalMillimeters != nil && measuredVerticalMillimeters != nil }

    /// Desviación máxima creíble respecto a los 140 mm nominales. Una impresora doméstica se desvía 0,5–1,5 %;
    /// más de un 10 % es casi seguro un error al teclear (cm en vez de mm) o una impresión «ajustada a la página».
    public static let maxPlausibleDeviation = 0.10

    /// Mayor desviación relativa de lo medido respecto al nominal (0.01 = 1 %); `nil` si no hay medidas.
    public var maxDeviation: Double? {
        [measuredHorizontalMillimeters, measuredVerticalMillimeters].compactMap { $0 }
            .map { abs($0 / CalibrationSheet.nominalCheckDistance - 1) }.max()
    }

    /// Rechaza medidas imposibles. Es la entrada más peligrosa de la app: la escala por hoja tiene prioridad y, en un
    /// iPhone sin LiDAR, nada la contradice; una medida mal tecleada daría una pieza de otro tamaño sin ningún aviso.
    public func validate() throws {
        for (name, value) in [("A–B", measuredHorizontalMillimeters), ("C–D", measuredVerticalMillimeters)] {
            guard let value else { continue }
            guard value.isFinite, value > 0, abs(value / CalibrationSheet.nominalCheckDistance - 1) <= Self.maxPlausibleDeviation else {
                throw ScanCoreError.invalidCalibration(
                    "\(name) = \(value) mm no es creíble (la distancia nominal es 140 mm). Escríbela en milímetros; si de verdad mide eso, reimprime la hoja al 100 %, sin «ajustar a la página»")
            }
        }
    }

    public var centers: [Int: SIMD2<Double>] {
        CalibrationSheet.centers(measuredHorizontal: measuredHorizontalMillimeters, measuredVertical: measuredVerticalMillimeters)
    }

    /// Esquinas de cada QR en la hoja (mm, y hacia arriba), en el orden en que las da Vision: arriba izquierda, arriba
    /// derecha, abajo derecha, abajo izquierda del propio código (Vision las nombra por sus patrones de esquina, no por cómo
    /// aparecen en la foto), con la misma corrección de impresión que los centros.
    public var corners: [Int: [SIMD2<Double>]] {
        let sx = (measuredHorizontalMillimeters ?? CalibrationSheet.nominalCheckDistance) / CalibrationSheet.nominalCheckDistance
        let sy = (measuredVerticalMillimeters ?? CalibrationSheet.nominalCheckDistance) / CalibrationSheet.nominalCheckDistance
        let h = CalibrationSheet.markerSide / 2
        return centers.mapValues { c in
            [c + SIMD2(-h * sx, h * sy), c + SIMD2(h * sx, h * sy), c + SIMD2(h * sx, -h * sy), c + SIMD2(-h * sx, -h * sy)]
        }
    }
}
