import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreText
import Foundation

/// Calibration sheet v1: 8 QR codes at known positions around a free rectangle for the part, plus two pairs of crosses 140
/// mm apart to measure with calipers how the printer scaled.
///
/// Sheet frame (mm): origin at the center of the page, x to the right, y toward the top of the page, z out of the paper
/// (toward the part). Fits on A4 and Letter with margins ≥ 6 mm.
public enum CalibrationSheet {
    public static let layoutVersion = 1
    public static let payloadPrefix = "SCANIT1:"
    /// Side of the QR symbol (21 modules, version 1) in mm.
    public static let markerSide: Double = 22
    /// Nominal distance between crosses A–B (horizontal) and C–D (vertical).
    public static let nominalCheckDistance: Double = 140

    public struct Marker: Sendable, Equatable {
        public var id: Int
        /// Center in mm, sheet frame.
        public var center: SIMD2<Double>
    }

    public static let markers: [Marker] = [
        Marker(id: 0, center: [-78, 105]), Marker(id: 1, center: [0, 105]), Marker(id: 2, center: [78, 105]),
        Marker(id: 3, center: [78, 0]),
        Marker(id: 4, center: [78, -105]), Marker(id: 5, center: [0, -105]), Marker(id: 6, center: [-78, -105]),
        Marker(id: 7, center: [-78, 0]),
    ]

    /// Print control crosses: A–B horizontal and C–D vertical, both 140 mm apart.
    public static let checkA: SIMD2<Double> = [-70, -128]
    public static let checkB: SIMD2<Double> = [70, -128]
    public static let checkC: SIMD2<Double> = [-96, -70]
    public static let checkD: SIMD2<Double> = [-96, 70]

    /// Free rectangle for the part (mm, centered).
    public static let freeArea = CGSize(width: 130, height: 184)

    public enum Paper: String, Codable, Sendable, CaseIterable {
        case a4, letter

        public var sizeMillimeters: CGSize {
            switch self {
            case .a4: CGSize(width: 210, height: 297)
            case .letter: CGSize(width: 215.9, height: 279.4)
            }
        }

        public var displayName: String { self == .a4 ? "A4" : "Letter" }
    }

    public static func payload(for id: Int) -> String { "\(payloadPrefix)\(id)" }

    public static func markerID(fromPayload payload: String) -> Int? {
        guard payload.hasPrefix(payloadPrefix), let id = Int(payload.dropFirst(payloadPrefix.count)),
              markers.contains(where: { $0.id == id }) else { return nil }
        return id
    }

    /// Real marker centers correcting the printer's scale, from what was measured with calipers between the crosses (A–B
    /// horizontally, C–D vertically). Without a measurement, 100% printing is assumed.
    public static func centers(measuredHorizontal: Double?, measuredVertical: Double?) -> [Int: SIMD2<Double>] {
        let sx = (measuredHorizontal ?? nominalCheckDistance) / nominalCheckDistance
        let sy = (measuredVertical ?? nominalCheckDistance) / nominalCheckDistance
        return Dictionary(uniqueKeysWithValues: markers.map { ($0.id, SIMD2($0.center.x * sx, $0.center.y * sy)) })
    }

    // MARK: - Generation

    /// Actual-size PDF: it must be printed at 100% ("Actual size", without "Fit to page").
    public static func writePDF(to url: URL, paper: Paper) throws {
        let mmToPt = 72.0 / 25.4
        var box = CGRect(x: 0, y: 0, width: paper.sizeMillimeters.width * mmToPt, height: paper.sizeMillimeters.height * mmToPt)
        guard let ctx = CGContext(url as CFURL, mediaBox: &box, [
            kCGPDFContextTitle: "scanIT · calibration sheet v\(layoutVersion)",
            kCGPDFContextCreator: "scanIT",
        ] as CFDictionary) else { throw ScanCoreError.imageDecodingFailed("could not create the PDF") }
        ctx.beginPDFPage(nil)
        draw(in: ctx, paper: paper, unitsPerMM: mmToPt)
        ctx.endPDFPage()
        ctx.closePDF()
    }

    /// Image of the sheet (for the synthetic generator and the tests). `printScale` simulates a printer that does not print
    /// at 100%.
    public static func renderImage(paper: Paper, pixelsPerMM: Double, printScale: SIMD2<Double> = [1, 1]) -> CGImage {
        let w = Int((paper.sizeMillimeters.width * pixelsPerMM * printScale.x).rounded())
        let h = Int((paper.sizeMillimeters.height * pixelsPerMM * printScale.y).rounded())
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.scaleBy(x: printScale.x, y: printScale.y)
        draw(in: ctx, paper: paper, unitsPerMM: pixelsPerMM)
        return ctx.makeImage()!
    }

    /// Draws the sheet in a context with the origin at the bottom left (PDF or Core Graphics bitmap).
    static func draw(in ctx: CGContext, paper: Paper, unitsPerMM k: Double) {
        let size = paper.sizeMillimeters
        func pt(_ p: SIMD2<Double>) -> CGPoint { CGPoint(x: (size.width / 2 + p.x) * k, y: (size.height / 2 + p.y) * k) }

        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: size.width * k, height: size.height * k))

        // Free rectangle for the part.
        ctx.setStrokeColor(CGColor(gray: 0.75, alpha: 1))
        ctx.setLineWidth(0.3 * k)
        ctx.setLineDash(phase: 0, lengths: [3 * k, 2 * k])
        let fa = CGRect(origin: pt([-freeArea.width / 2, -freeArea.height / 2]),
                        size: CGSize(width: freeArea.width * k, height: freeArea.height * k))
        ctx.stroke(fa)
        ctx.setLineDash(phase: 0, lengths: [])

        // QR markers as vectors (sharp modules when printed).
        for marker in markers {
            guard let modules = qrModules(payload(for: marker.id)) else { continue }
            // For each one: the label of the previous marker leaves its own gray, and a gray module prints as dots.
            ctx.setFillColor(CGColor(gray: 0, alpha: 1))
            let n = modules.count
            let m = markerSide / Double(n)
            let topLeft = marker.center + SIMD2(-markerSide / 2, markerSide / 2)
            for (r, row) in modules.enumerated() {
                for (c, dark) in row.enumerated() where dark {
                    let p = pt(topLeft + SIMD2(Double(c) * m, -Double(r + 1) * m))
                    // A hair of overlap avoids white lines between modules when rasterizing.
                    ctx.fill(CGRect(x: p.x, y: p.y, width: m * k + 0.02 * k, height: m * k + 0.02 * k))
                }
            }
            // Number outside the free rectangle: above in the top row, below in the rest.
            let labelOffset = marker.center.y > 50 ? markerSide / 2 + 1.5 : -markerSide / 2 - 3.5
            label("\(marker.id)", at: pt(marker.center + SIMD2(0, labelOffset)), size: 2.4 * k, in: ctx, centered: true)
        }

        // Control crosses A–B (horizontal) and C–D (vertical).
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
            "scanIT · calibration sheet v\(layoutVersion) · \(paper.displayName)",
            "Print at 100% (actual size). Measure A–B and C–D with calipers (nominal 140 mm) and enter the measurements in ReconStudio.",
            "Place the part inside the rectangle. The sheet must stay flat and still; remove it for the pass with the part flipped.",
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

    /// Module matrix of the QR (true = black), without the quiet zone that Core Image adds.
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
        // `gray` ends up with row 0 at the top. Cropped to the rectangle of dark modules.
        var minX = w, maxX = -1, minY = h, maxY = -1
        for y in 0..<h { for x in 0..<w where gray[y * w + x] < 128 {
            minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
        } }
        guard maxX >= minX, maxY >= minY else { return nil }
        return (minY...maxY).map { y in (minX...maxX).map { x in gray[y * w + x] < 128 } }
    }
}

/// Measurements of the printed sheet, and what they were taken with.
public struct CalibrationSheetInfo: Codable, Sendable, Equatable {
    public var layoutVersion: Int
    public var measuredHorizontalMillimeters: Double?
    public var measuredVerticalMillimeters: Double?
    /// `nil` in measurements from before it was asked.
    public var method: SheetMeasureMethod?

    public init(layoutVersion: Int = CalibrationSheet.layoutVersion, measuredHorizontalMillimeters: Double? = nil,
                measuredVerticalMillimeters: Double? = nil, method: SheetMeasureMethod? = nil) {
        self.layoutVersion = layoutVersion
        self.measuredHorizontalMillimeters = measuredHorizontalMillimeters
        self.measuredVerticalMillimeters = measuredVerticalMillimeters
        self.method = method
    }

    public var isMeasured: Bool { measuredHorizontalMillimeters != nil && measuredVerticalMillimeters != nil }

    /// Largest believable deviation from the nominal 140 mm. A home printer deviates 0.5–1.5%; more than 10% is almost
    /// certainly a typing mistake (cm instead of mm) or a print "fitted to page".
    public static let maxPlausibleDeviation = 0.10

    /// Largest relative deviation of the measurements from nominal (0.01 = 1%); `nil` if there are no measurements.
    public var maxDeviation: Double? {
        [measuredHorizontalMillimeters, measuredVerticalMillimeters].compactMap { $0 }
            .map { abs($0 / CalibrationSheet.nominalCheckDistance - 1) }.max()
    }

    /// Rejects impossible measurements. This is the most dangerous input in the app: the scale from the sheet takes
    /// priority and, on an iPhone without LiDAR, nothing contradicts it; a mistyped measurement would give a part of a
    /// different size with no warning at all.
    public func validate() throws {
        for (name, value) in [("A–B", measuredHorizontalMillimeters), ("C–D", measuredVerticalMillimeters)] {
            guard let value else { continue }
            guard value.isFinite, value > 0, abs(value / CalibrationSheet.nominalCheckDistance - 1) <= Self.maxPlausibleDeviation else {
                throw ScanCoreError.invalidCalibration(
                    "\(name) = \(value) mm is not believable (the nominal distance is 140 mm). Enter it in millimeters; if it really measures that, reprint the sheet at 100%, without “fit to page”")
            }
        }
    }

    public var centers: [Int: SIMD2<Double>] {
        CalibrationSheet.centers(measuredHorizontal: measuredHorizontalMillimeters, measuredVertical: measuredVerticalMillimeters)
    }

    /// Corners of each QR on the sheet (mm, y up), in the order Vision gives them: top left, top right, bottom right,
    /// bottom left of the code itself (Vision names them by their finder patterns, not by how they appear in the photo),
    /// with the same print correction as the centers.
    public var corners: [Int: [SIMD2<Double>]] {
        let sx = (measuredHorizontalMillimeters ?? CalibrationSheet.nominalCheckDistance) / CalibrationSheet.nominalCheckDistance
        let sy = (measuredVerticalMillimeters ?? CalibrationSheet.nominalCheckDistance) / CalibrationSheet.nominalCheckDistance
        let h = CalibrationSheet.markerSide / 2
        return centers.mapValues { c in
            [c + SIMD2(-h * sx, h * sy), c + SIMD2(h * sx, h * sy), c + SIMD2(h * sx, -h * sy), c + SIMD2(-h * sx, -h * sy)]
        }
    }
}
