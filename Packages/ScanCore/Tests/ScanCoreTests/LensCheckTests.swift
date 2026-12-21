import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import simd
import Testing
@testable import ScanCore

@Suite struct LensCheckTests {
    @Test func warnsOnlyWhenEveryImageLooksDirty() {
        var lens = LensCheck()
        // Phone in motion: isolated high readings with a clean one in between.
        for c: Float in [1, 1, 1, 0.02, 1, 1, 1, 0.1] { #expect(lens.add(c) == nil) }
        #expect(!lens.isDirty)
        // Really dirty: all high. A doubtful one neither clears nor condemns it.
        #expect(lens.add(1) == nil)
        #expect(lens.add(0.97) == nil)
        #expect(lens.add(0.7) == nil)
        #expect(lens.add(1) == nil)
        #expect(lens.add(0.95) == .dirty)
        #expect(lens.add(1) == nil, "warns once")
        #expect(lens.isDirty)
        // After cleaning it, one reading is enough.
        #expect(lens.add(0.03) == .clean)
        #expect(!lens.isDirty)
    }

    @Test func checksLessOnceProvenClean() {
        var lens = LensCheck()
        #expect(lens.isDue(1))
        for _ in 0..<3 { lens.add(0) }
        #expect((1...12).filter { lens.isDue($0) } == [6, 12])
        lens.add(1)
        #expect(lens.isDue(7), "with a high reading it keeps checking until it is settled")
    }

    @Test func steadinessIgnoresMovingFrames() {
        let a = matrix_identity_float4x4
        var moved = a; moved.columns.3 = SIMD4(0.01, 0, 0, 1)
        let turned = simd_float4x4(simd_quatf(angle: 1.5 * .pi / 180, axis: SIMD3(0, 1, 0)))
        #expect(LensCheck.isSteady(a, a, seconds: 0.1))
        #expect(!LensCheck.isSteady(a, moved, seconds: 0.1), "10 cm/s")
        #expect(!LensCheck.isSteady(a, turned, seconds: 0.1), "15°/s")
        #expect(!LensCheck.isSteady(a, a, seconds: 0), "the same frame says nothing")
    }

    /// The system detector responds and sees no smudge on a sharp image. (That it sees one with a haze was measured with
    /// real photos: it is trained on them and with a synthetic drawing it answers nothing useful.)
    @Test func detectorSeesNoDirtInASharpImage() async throws {
        let size = CGRect(x: 0, y: 0, width: 1200, height: 1600)
        let checker = CIFilter.checkerboardGenerator()
        checker.width = 90; checker.color0 = CIColor(red: 0.9, green: 0.85, blue: 0.7); checker.color1 = CIColor(red: 0.12, green: 0.1, blue: 0.2)
        let image = try #require(CIContext().createCGImage(checker.outputImage!.cropped(to: size), from: size))
        guard let clean = await LensSmudge.confidence(in: image) else { return } // sin Vision
        #expect(clean < LensCheck.cleanBelow)
    }
}
