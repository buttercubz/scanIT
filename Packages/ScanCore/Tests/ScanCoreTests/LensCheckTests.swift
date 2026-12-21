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
        // Teléfono en movimiento: altas sueltas con una limpia entre medias.
        for c: Float in [1, 1, 1, 0.02, 1, 1, 1, 0.1] { #expect(lens.add(c) == nil) }
        #expect(!lens.isDirty)
        // Sucia de verdad: todas altas. Una dudosa no la absuelve ni la condena.
        #expect(lens.add(1) == nil)
        #expect(lens.add(0.97) == nil)
        #expect(lens.add(0.7) == nil)
        #expect(lens.add(1) == nil)
        #expect(lens.add(0.95) == .dirty)
        #expect(lens.add(1) == nil, "se avisa una vez")
        #expect(lens.isDirty)
        // Al limpiarla, una lectura basta.
        #expect(lens.add(0.03) == .clean)
        #expect(!lens.isDirty)
    }

    @Test func checksLessOnceProvenClean() {
        var lens = LensCheck()
        #expect(lens.isDue(1))
        for _ in 0..<3 { lens.add(0) }
        #expect((1...12).filter { lens.isDue($0) } == [6, 12])
        lens.add(1)
        #expect(lens.isDue(7), "con una lectura alta se mira seguido hasta aclararlo")
    }

    @Test func steadinessIgnoresMovingFrames() {
        let a = matrix_identity_float4x4
        var moved = a; moved.columns.3 = SIMD4(0.01, 0, 0, 1)
        let turned = simd_float4x4(simd_quatf(angle: 1.5 * .pi / 180, axis: SIMD3(0, 1, 0)))
        #expect(LensCheck.isSteady(a, a, seconds: 0.1))
        #expect(!LensCheck.isSteady(a, moved, seconds: 0.1), "10 cm/s")
        #expect(!LensCheck.isSteady(a, turned, seconds: 0.1), "15°/s")
        #expect(!LensCheck.isSteady(a, a, seconds: 0), "el mismo fotograma no dice nada")
    }

    /// El detector del sistema responde y no ve suciedad en una imagen nítida. (Que la vea con un velo se midió con
    /// fotos reales: está entrenado con ellas y con un dibujo sintético no contesta nada útil.)
    @Test func detectorSeesNoDirtInASharpImage() async throws {
        let size = CGRect(x: 0, y: 0, width: 1200, height: 1600)
        let checker = CIFilter.checkerboardGenerator()
        checker.width = 90; checker.color0 = CIColor(red: 0.9, green: 0.85, blue: 0.7); checker.color1 = CIColor(red: 0.12, green: 0.1, blue: 0.2)
        let image = try #require(CIContext().createCGImage(checker.outputImage!.cropped(to: size), from: size))
        guard let clean = await LensSmudge.confidence(in: image) else { return } // sin Vision
        #expect(clean < LensCheck.cleanBelow)
    }
}
