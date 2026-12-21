import Foundation
import simd
import Testing
@testable import ScanCore

@Suite("Single capture")
struct UnifiedCaptureTests {
    @Test func frontPassGoesBottomUpAndAsksForDistance() {
        var g = FrontPassGuide()
        #expect(g.total == 30 && g.currentBand == .low && !g.isComplete)
        #expect(g.advice(elevationDegrees: -10) == .keepGoing(.low, remaining: 12))
        #expect(g.advice(elevationDegrees: -45) == .lower(.low))
        g.record(elevationDegrees: -10, distance: 0.34)
        #expect(g.advice(elevationDegrees: -10) == .closer)
        g.record(elevationDegrees: -10, distance: 0.10)
        #expect(g.advice(elevationDegrees: -10) == .farther)
        for _ in 0..<20 { g.record(elevationDegrees: -10, distance: 0.2) }
        // Extra ones on one ring do not complete the others.
        #expect(g.completed == 12 && g.currentBand == .mid)
        #expect(g.advice(elevationDegrees: -10) == .higher(.mid))
        for _ in 0..<12 { g.record(elevationDegrees: -45, distance: 0.2) }
        #expect(g.advice(elevationDegrees: -45) == .higher(.high))
        for _ in 0..<6 { g.record(elevationDegrees: -75, distance: nil) }
        #expect(g.isComplete && g.advice(elevationDegrees: -75) == .complete)
        #expect(FrontPassGuide(reach: .front).total < FrontPassGuide(reach: .half).total)
    }

    @Test func distanceComesFromTheNearestThingInTheCenter() throws {
        // Part at 0.2 m in the center, background at 0.7 m, in the offset disparity that the front camera gives.
        let (w, h) = (60, 80)
        var v = [Float](repeating: 1 / 0.7 + DepthEncoding.trueDepthOffset, count: w * h)
        for y in 28..<52 { for x in 24..<36 { v[y * w + x] = 1 / 0.2 + DepthEncoding.trueDepthOffset } }
        let d = try #require(DepthEncoding.inverseMeters.partDistance(values: v, width: w, height: h))
        #expect(abs(d - 0.2) < 0.005)
        #expect(DepthEncoding.inverseMeters.partDistance(values: [Float](repeating: .nan, count: w * h), width: w, height: h) == nil)
    }

    @Test func shrunkSheetIsNoticed() {
        func verdict(printed: Double, measured: Double, noise: Double = 0.003) -> SheetSizeCheck.Verdict {
            var c = SheetSizeCheck()
            var g = SystemRandomNumberGenerator()
            let real = CalibrationSheet.centers(measuredHorizontal: 140 * printed, measuredVertical: 140 * printed)
            let told = CalibrationSheet.centers(measuredHorizontal: measured, measuredVertical: measured)
            #expect(c.verdict == .measuring)
            for _ in 0..<12 {
                c.add(world: real.mapValues { p in
                    SIMD3(p.x / 1000 + .random(in: -noise...noise, using: &g), 0.7, -p.y / 1000 + .random(in: -noise...noise, using: &g))
                }, nominal: told)
            }
            return c.verdict
        }
        #expect(verdict(printed: 1, measured: 140) == .matches)
        // A4 "fit" onto Letter without having measured: it warns and says by how much.
        if case .wrongSize(let s) = verdict(printed: 0.94, measured: 140) { #expect(abs(s - 0.94) < 0.015) } else { Issue.record("did not warn") }
        // The same sheet, measured with a ruler: everything checks out.
        #expect(verdict(printed: 0.94, measured: 131.6) == .matches)
    }

    @Test func trueDepthIsSuggestedOnlyWhenItHelps() {
        let blower = PartAppearance(features: 4, brightness: 0.1), can = PartAppearance(features: 60, brightness: 0.5)
        #expect(PartAppearance.frontPassReason(blower, hasSheet: true) != nil && blower.advice != nil)
        #expect(PartAppearance.frontPassReason(can, hasSheet: true) == nil && can.advice == nil)
        #expect(PartAppearance.frontPassReason(can, hasSheet: false) != nil)
    }

    @Test func lostExposureLockIsDetected() {
        #expect(ExposureLock.holds(lockedSeconds: 0.01, photoSeconds: 0.0101))
        #expect(!ExposureLock.holds(lockedSeconds: 0.01, photoSeconds: 1.0 / 24)) // the real scan
    }

    @Test func reviewListsWhatToRepeat() {
        #expect(CaptureReview(shift: (0.006, 1)).isClean)
        let r = CaptureReview(blurry: [7, 3], skipped: 2, shift: (0.03, 0), front: FrontPassGuide())
        #expect(r.repeatable == [3, 7] && r.issues.count == 4)
        var shutter = GuidedShutter(dome: .standard(), center: .zero)
        shutter.markCaptured(3, distance: 0.3)
        shutter.markCaptured(4, distance: 0.3)
        shutter.reopen([3])
        #expect(shutter.captured == [4])
    }

    @Test("A low part is not asked for nearly horizontally, and if no low photos come out it carries on with the rest")
    func lowRingThatCannotBeReached() {
        let small = FrontPassGuide(objectHeight: 0.05), tall = FrontPassGuide(objectHeight: 0.2)
        #expect(small.goals[.low] == 0 && small.currentBand == .mid && small.goals[.mid]! > tall.goals[.mid]!)
        #expect(tall == FrontPassGuide())

        var g = FrontPassGuide()
        for _ in 0..<4 { g.record(elevationDegrees: -10, distance: 0.2) }
        #expect(g.currentBand == .low)
        let changed = g.giveUpLow()
        #expect(changed)
        #expect(g.currentBand == .mid && g.goals[.low] == 4 && g.goals[.mid] == 16) // the 8 that were missing, half
        let again = g.giveUpLow()
        #expect(!again) // mid-height and from above is always possible
        #expect(!g.isComplete)
        for _ in 0..<16 { g.record(elevationDegrees: -40, distance: 0.2) }
        for _ in 0..<6 { g.record(elevationDegrees: -75, distance: 0.2) }
        #expect(g.isComplete && g.completed == 26)
    }
}
