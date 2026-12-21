import Foundation
import Testing
@testable import ReconEngine
@testable import ScanCore

@Suite("Manual mode masks")
struct ManualMasksTests {
    @Test func masksMadeBlindAreRedoneOnce() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "masks-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        var m = SessionManifest(name: "manual", captureMode: .heif48)
        let folder = try SessionFolder.create(at: root, manifest: m)
        try FileManager.default.createDirectory(at: folder.exportsDirectory, withIntermediateDirectories: true)
        var s = ShotRecord(index: 1, frameFile: "frames/0001.heic", sha256: "a", byteCount: 1, ring: .low)
        m.shots = [s]
        #expect(!PartMasks.madeWithoutRegion(folder: folder, manifest: m)) // without masks there is nothing to redo
        s.maskFile = SessionFolder.partMaskFileName(index: 1)
        m.shots = [s]
        #expect(PartMasks.madeWithoutRegion(folder: folder, manifest: m)) // the iPhone ones
        for (source, blind) in [("none", true), ("mesh", false)] {
            let report = PartMasks.Report(generatedAt: Date(), regionSource: source, shots: [], failed: [], seconds: 1)
            try ScanJSON.encoder().encode(report).write(to: PartMasks.reportURL(folder))
            #expect(PartMasks.madeWithoutRegion(folder: folder, manifest: m) == blind)
        }
        m.guided = GuidedCaptureInfo() // the guided one already knows where the part is
        #expect(!PartMasks.madeWithoutRegion(folder: folder, manifest: m))
    }
}
