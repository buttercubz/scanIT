import Foundation
import simd
import Testing
@testable import ScanCore

@Suite("Calibration flow")
struct CalibrationFlowTests {
    @Test func printCheckClassifiesTheMeasurements() {
        #expect(CalibrationSheetInfo().printCheck == nil)
        guard case .exact(let d)? = CalibrationSheetInfo(measuredHorizontalMillimeters: 140.2, measuredVerticalMillimeters: 139.8).printCheck else {
            Issue.record("0.14% should be exact"); return
        }
        #expect(abs(d - 0.2 / 140) < 1e-9)
        guard case .normal? = CalibrationSheetInfo(measuredHorizontalMillimeters: 141.6, measuredVerticalMillimeters: 140.4).printCheck else {
            Issue.record("1.1% should be normal"); return
        }
        guard case .suspicious? = CalibrationSheetInfo(measuredHorizontalMillimeters: 133, measuredVerticalMillimeters: 133).printCheck else {
            Issue.record("5% (fit to page) should warn"); return
        }
        // 14 cm typed as "14": impossible.
        let typo = CalibrationSheetInfo(measuredHorizontalMillimeters: 14, measuredVerticalMillimeters: 140).printCheck
        #expect(typo?.isUsable == false)
        #expect(typo?.message.contains("millimeters") == true)
    }

    @Test func sheetGeometryForTheIllustration() {
        let a = CalibrationSheet.normalizedPoint(CalibrationSheet.checkA, paper: .a4)
        let b = CalibrationSheet.normalizedPoint(CalibrationSheet.checkB, paper: .a4)
        // A and B at the same height, at the bottom of the sheet; 140 mm of 210 mm wide.
        #expect(abs(a.y - b.y) < 1e-9 && a.y > 0.5)
        #expect(abs((b.x - a.x) - 140.0 / 210) < 1e-9)
        #expect(CalibrationSheet.isDetected(markerIDs: [99]) == false)
        #expect(CalibrationSheet.isDetected(markerIDs: [3]))
    }

    @Test func syntheticSheetVisibilityMatchesTheDetector() async throws {
        let scene = try SyntheticScene(options: { var o = SyntheticScene.Options(); o.withSheet = true; return o }())
        let pose = scene.pose(azimuth: 0.4, elevationDegrees: 40)
        let predicted = scene.visibleSheetMarkers(pose: pose, width: 1200, height: 1600)
        let image = try scene.render(azimuth: 0.4, elevationDegrees: 40, width: 1200, height: 1600)
        let detected = Set(try await MarkerDetector.detect(in: image).map(\.id))
        #expect(!predicted.isEmpty)
        // What is predicted visible is read by the detector (it may read one more, partially at the edge).
        #expect(predicted.isSubset(of: detected), "predicted \(predicted.sorted()) · detected \(detected.sorted())")
        // From very close and sideways, the part covers the sheet: nothing to confirm.
        #expect(scene.visibleSheetMarkers(pose: scene.pose(azimuth: 0, elevationDegrees: 2, distance: 0.12), width: 1200, height: 1600).isEmpty)
    }

    @Test func precisionDependsOnTheScaleSource() {
        var m = SessionManifest(name: "p", captureMode: .heif48)
        #expect(ScalePrecision.estimate(m) == nil)

        // ARKit only: ±1.5%.
        m.arkitScale = ARKitScaleEstimate(factor: 1.0, relativeMAD: 0.002, pairsUsed: 100, shotsUsed: 40, residualRMSMillimeters: 0.3)
        var p = try! #require(ScalePrecision.estimate(m))
        #expect(p.source == .arkit && abs(p.relative - 0.015) < 1e-9)
        #expect(p.describe(longestSide: 100) == "±1.5% · ±1.5 mm over 100 mm")

        // 50 mm caliper measurement: ±1%; and it warns if ARKit does not agree with it.
        m.calibration = ScaleCalibration(pointA: .init(x: 0, y: 0, z: 0), pointB: .init(x: 0.05, y: 0, z: 0), measuredMillimeters: 50, factor: 1.05)
        p = try! #require(ScalePrecision.estimate(m))
        #expect(p.source == .caliper && abs(p.relative - 0.01) < 1e-9)
        #expect(p.sourcesDisagree, "ARKit differs by 4.8% from the calipers")

        // What is expected between a 50 mm caliper measurement (±1%) and ARKit (±1.5%): 2σ = 3.6%.
        let expected = ScalePrecision.expectedDifference(.caliper, .arkit, in: m) ?? 0
        #expect(abs(expected - 2 * (0.01 * 0.01 + 0.015 * 0.015).squareRoot()) < 1e-9)

        // 50 mm caliper measurement (±1%) against ARKit (±1.5%) 1.2% apart: within what is expected.
        m.calibration?.factor = 1.012
        #expect(ScalePrecision.estimate(m)?.sourcesDisagree == false)
    }

    /// Before starting, the iPhone places the sheet with the markers it sees: its center is where the part is.
    @Test func placesTheSheetFromAFewMarkers() throws {
        let theta = 0.7, center = SIMD3<Double>(0.12, -0.31, -0.42)
        func world(_ m: CalibrationSheet.Marker) -> SIMD3<Double> {
            let v = m.center / 1000
            return center + SIMD3(v.x * cos(theta) + v.y * sin(theta), 0, v.x * sin(theta) - v.y * cos(theta))
        }
        var seen: [Int: SIMD3<Double>] = [:]
        for m in CalibrationSheet.markers where [0, 3, 5].contains(m.id) { seen[m.id] = world(m) + SIMD3(0.001, 0.0005, -0.001) }
        let placement = try #require(CalibrationSheet.place(markers: seen))
        #expect(simd_distance(placement.center, center) < 0.003)
        #expect(abs(placement.tableHeight - center.y) < 0.002)
        #expect(abs(placement.rotation - theta) < 0.02)
        // A single marker is not enough; markers that do not agree are rejected.
        #expect(CalibrationSheet.place(markers: [0: world(CalibrationSheet.markers[0])]) == nil)
        var wrong = seen
        wrong[3] = (wrong[3] ?? .zero) + SIMD3(0.2, 0, 0)
        #expect(CalibrationSheet.place(markers: wrong) == nil)
    }
}

