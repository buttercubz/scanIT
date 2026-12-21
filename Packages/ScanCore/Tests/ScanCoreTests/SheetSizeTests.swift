import Foundation
import Testing
@testable import ScanCore

@Suite struct SheetSizeTests {
    /// A scan whose sheet scale was computed with `sheet`, and what the other sources say about its real size.
    static func session(sheet: CalibrationSheetInfo, depth: Double? = nil, arkit: Double? = nil) -> SessionManifest {
        var m = SessionManifest(name: "sheet", captureMode: .heif48)
        m.markerScale = MarkerScaleEstimate(
            factor: 0.5, relativeMAD: 0.0005, markersUsed: 8, sightingsUsed: 200, shotsUsed: 60, reprojectionRMSPixels: 0.5, residualRMSMillimeters: 0.2,
            residualMaxMillimeters: 0.4, anisotropy: 0, focalNormalized: 0.8, focalSource: "estimated", convention: .openGL, sheet: sheet,
            sheetRotation: [0, 0, 0, 1], sheetTranslationMillimeters: [0, 0, 0], estimatedAt: Date())
        if let depth {
            m.depthScale = DepthScaleEstimate(factor: 0.5 * depth, relativeMAD: 0.002, samplesUsed: 1000, shotsUsed: 40, residualRMSMillimeters: 0.4, residualP90Millimeters: 0.8)
        }
        if let arkit { m.arkitScale = ARKitScaleEstimate(factor: 0.5 * arkit, relativeMAD: 0.005, pairsUsed: 100, shotsUsed: 40, residualRMSMillimeters: 2) }
        return m
    }

    static func measured(_ mm: Double, _ method: SheetMeasureMethod?) -> CalibrationSheetInfo {
        CalibrationSheetInfo(measuredHorizontalMillimeters: mm, measuredVerticalMillimeters: mm, method: method)
    }

    @Test func aShrunkSheetIsExplainedInMillimeters() throws {
        let e = try #require(SheetSizeEvidence(Self.session(sheet: CalibrationSheetInfo(), depth: 0.92, arkit: 0.93)))
        #expect(e.contradictsSheet && e.sources == [.lidar, .arkit])
        // Depth (±0.5%) weighs more than ARKit (±1.5%).
        #expect(abs(e.ratio - 0.921) < 0.001)
        let fixed = try #require(e.corrected)
        #expect(abs((fixed.measuredHorizontalMillimeters ?? 0) - 129) < 0.5 && fixed.method == .estimated)
        #expect(e.warning?.contains("129 mm") == true && e.warning?.contains("smaller") == true)
    }

    @Test func whatEachSourceCanExplainIsNotAProblem() {
        // ARKit alone, 3% off an unmeasured sheet (2σ = 3.8%): nothing to say. 6% off: there is.
        #expect(SheetSizeEvidence(Self.session(sheet: CalibrationSheetInfo(), arkit: 0.97))?.warning == nil)
        #expect(SheetSizeEvidence(Self.session(sheet: CalibrationSheetInfo(), arkit: 0.94))?.warning != nil)
        // Already typed as it is: everything matches.
        #expect(SheetSizeEvidence(Self.session(sheet: Self.measured(129, .ruler), depth: 1.003, arkit: 1.01))?.warning == nil)
        // Nothing to compare with.
        #expect(SheetSizeEvidence(Self.session(sheet: CalibrationSheetInfo())) == nil)
    }

    @Test func anImpossibleSizeIsNotProposed() throws {
        let e = try #require(SheetSizeEvidence(Self.session(sheet: CalibrationSheetInfo(), depth: 0.6)))
        #expect(e.corrected == nil && e.warning?.contains("flat") == true)
    }

    @Test func accuracyDependsOnWhatItWasMeasuredWith() {
        func relative(_ s: CalibrationSheetInfo) -> Double { ScalePrecision.estimate(Self.session(sheet: s))?.relative ?? 0 }
        #expect(abs(relative(Self.measured(140, .calipers)) - 0.002) < 0.0002)
        #expect(abs(relative(Self.measured(140, .ruler)) - 0.005) < 0.0002)
        #expect(relative(Self.measured(140, nil)) == relative(Self.measured(140, .ruler)))
        #expect(abs(relative(Self.measured(129, .estimated)) - 0.015) < 0.0002)
        #expect(!Self.measured(129, .estimated).isMeasuredByHand && Self.measured(129, nil).isMeasuredByHand)
    }

    @Test func oldSheetsStillOpenAndSmallPrintsAreExplained() throws {
        let old = try JSONDecoder().decode(CalibrationSheetInfo.self, from: Data(#"{"layoutVersion":1,"measuredHorizontalMillimeters":129,"measuredVerticalMillimeters":129}"#.utf8))
        #expect(old.method == nil && old.isMeasured)
        guard case .suspicious(let d)? = old.printCheck else { Issue.record("8% off is not normal"); return }
        #expect(d < 0 && old.printCheck?.message.contains("7.9% smaller") == true)
    }
}
