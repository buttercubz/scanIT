import Foundation

/// How the size of the printed sheet is known. The scale cannot be more accurate than this.
public enum SheetMeasureMethod: String, Codable, Sendable, CaseIterable {
    case calipers, ruler
    /// Nobody measured it: the app worked it out from what LiDAR, TrueDepth or ARKit say.
    case estimated

    public var displayName: String {
        switch self {
        case .calipers: "Calipers"
        case .ruler: "Ruler"
        case .estimated: "Calculated"
        }
    }

    /// Typical error over the 140 mm: calipers ±0.3 mm between the centers of the crosses, a ruler ±0.7 mm, a calculation ±2 mm.
    public var relativeUncertainty: Double {
        switch self {
        case .calipers: 0.002
        case .ruler: 0.005
        case .estimated: 0.015
        }
    }
}

extension CalibrationSheetInfo {
    /// Someone put a ruler or calipers on the paper (not worked out by the app).
    public var isMeasuredByHand: Bool { isMeasured && method != .estimated }

    /// Uncertainty that the sheet contributes to the scale. Measurements from before the method was asked count as a ruler.
    public var relativeUncertainty: Double {
        isMeasured ? (method ?? .ruler).relativeUncertainty : 0.012
    }

    /// Printed size against nominal (0.92 = everything shrunk to 92%).
    public var printedScale: Double {
        ((measuredHorizontalMillimeters ?? CalibrationSheet.nominalCheckDistance)
            + (measuredVerticalMillimeters ?? CalibrationSheet.nominalCheckDistance)) / (2 * CalibrationSheet.nominalCheckDistance)
    }

    /// The same sheet with its size multiplied by `ratio`, as calculated by the app.
    public func resized(by ratio: Double) -> CalibrationSheetInfo {
        let n = CalibrationSheet.nominalCheckDistance
        return CalibrationSheetInfo(layoutVersion: layoutVersion, measuredHorizontalMillimeters: (measuredHorizontalMillimeters ?? n) * ratio,
                                    measuredVerticalMillimeters: (measuredVerticalMillimeters ?? n) * ratio, method: .estimated)
    }
}

/// What the other scale sources of a scan say about the real size of the printed sheet.
///
/// A sheet "fitted to the page" (an A4 on Letter paper comes out at 92–94%) makes the whole part a different size and,
/// without this, nothing says why: only that "the sources differ". Depth and ARKit measure in real meters, so they tell
/// how much A–B really measures.
public struct SheetSizeEvidence: Sendable, Equatable {
    /// Real size of the sheet divided by the one the scale was computed with.
    public var ratio: Double
    /// Uncertainty of `ratio`.
    public var relative: Double
    public var sources: [ScaleSource]
    /// The sheet as the scale was computed with it.
    public var used: CalibrationSheetInfo
    /// Uncertainty of the sheet's own scale, with the error its held-out markers give.
    var sheetRelative: Double

    /// `nil` if there is no sheet scale or nothing to compare it with. The LiDAR source is also TrueDepth.
    public init?(_ m: SessionManifest) {
        guard let e = m.markerScale, e.factor > 0 else { return nil }
        let others = m.availableScales.filter { $0.source != .markers && $0.factor > 0 }.compactMap { s in
            ScalePrecision.uncertainty(of: s.source, in: m).map { (source: s.source, ratio: s.factor / e.factor, sigma: max(0.002, $0.relative)) }
        }
        guard !others.isEmpty else { return nil }
        let weights = others.map { 1 / ($0.sigma * $0.sigma) }, total = weights.reduce(0, +)
        let mean = zip(others, weights).map { $0.ratio * $1 }.reduce(0, +) / total
        // If they do not agree with each other, the calculation is worth less than each one claims.
        let spread = others.map { abs($0.ratio - mean) }.max() ?? 0
        ratio = mean
        relative = max((1 / total).squareRoot(), spread)
        sources = others.map(\.source)
        used = e.sheet
        sheetRelative = ScalePrecision.uncertainty(of: .markers, in: m)?.relative ?? e.sheet.relativeUncertainty
    }

    /// The difference is more than the sheet and the other sources can explain (2σ of both).
    public var contradictsSheet: Bool {
        abs(ratio - 1) > 2 * (sheetRelative * sheetRelative + relative * relative).squareRoot()
    }

    /// The sheet with the size the other sources give it; `nil` if it is not believable for a print (it would be something
    /// else: bent sheet, wrong depth).
    public var corrected: CalibrationSheetInfo? {
        let c = used.resized(by: ratio)
        return (try? c.validate()) == nil ? nil : c
    }

    /// "129 mm" or "128.6 and 130.2 mm" if the two axes differ.
    public static func describe(_ s: CalibrationSheetInfo) -> String {
        let n = CalibrationSheet.nominalCheckDistance
        let h = s.measuredHorizontalMillimeters ?? n, v = s.measuredVerticalMillimeters ?? n
        return abs(h - v) < 0.5 ? String(format: "%.0f mm", (h + v) / 2) : String(format: "%.1f and %.1f mm", h, v)
    }

    /// What to tell the user, with real millimeters. `nil` if the sheet and the other sources agree.
    public var warning: String? {
        guard contradictsSheet else { return nil }
        let from = sources.map { s in s == .lidar ? "depth" : s == .arkit ? "ARKit" : "calipers" }.joined(separator: " and ")
        guard let corrected else {
            return "The sheet does not match the size measured by \(from) (\(ScalePrecision.percent(abs(ratio - 1))) apart): check that it was flat and still."
        }
        let told = used.isMeasured ? "you entered \(Self.describe(used))" : "it was assumed to be printed at 100% (140 mm)"
        return "According to \(from), A–B and C–D on the sheet measure about \(Self.describe(corrected)), and \(told). Measure them with a ruler: the whole part would be \(ScalePrecision.percent(abs(ratio - 1))) \(ratio < 1 ? "smaller" : "larger")."
    }
}
