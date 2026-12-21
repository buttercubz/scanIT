import CoreGraphics
import Foundation
import ImageIO
import simd
import Testing
import UniformTypeIdentifiers
@testable import ScanCore

/// Cases found in the Dec 2026 review: each one failed before its fix.
@Suite("Review fixes (ScanCore)")
struct ReviewFixesTests {
    // MARK: Sharpness

    @Test func uniformImageScoresZeroWhateverItsBrightness() throws {
        // Before, the image border counted as a step: a plain white background scored like a sharp photo.
        let scorer = try SharpnessScorer(analysisLongSide: 1024)
        let white = try scorer.score(cgImage: TestSupport.solid(size: 512, red: 1, green: 1, blue: 1)).laplacianVariance
        let gray = try scorer.score(cgImage: TestSupport.solid(size: 512, red: 0.5, green: 0.5, blue: 0.5)).laplacianVariance
        let sharp = try scorer.score(cgImage: TestSupport.checkerboard(size: 512, cell: 8)).laplacianVariance
        #expect(white < 1e-7 && gray < 1e-7)
        #expect(sharp > 1000 * max(white, 1e-9))
    }

    @Test func grayscaleImageIsScoredInsteadOfCrashing() throws {
        let side = 256
        let context = try #require(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        for y in stride(from: 0, to: side, by: 16) {
            for x in stride(from: 0, to: side, by: 16) {
                context.setFillColor(gray: (x / 16 + y / 16) % 2 == 0 ? 0.9 : 0.1, alpha: 1)
                context.fill(CGRect(x: x, y: y, width: 16, height: 16))
            }
        }
        let image = try #require(context.makeImage())
        #expect(image.colorSpace?.model == .monochrome)
        let quality = try SharpnessScorer(analysisLongSide: 256).score(cgImage: image)
        #expect(quality.laplacianVariance > 0)
    }

    // MARK: Import

    @Test func flatPhotoFolderIsImportedOnceAndReopened() throws {
        let dir = try TestSupport.temporaryDirectory()
        for i in 1...3 { try Data([UInt8(i), 2, 3]).write(to: dir.appending(path: "IMG_\(i).jpg")) }
        let (first, firstManifest) = try SessionFolder.openOrAdopt(dir)
        try first.updateManifest { $0.shots[0].excluded = true }
        // The second time must open the session already created: same identifier and the edits are still there.
        let (second, secondManifest) = try SessionFolder.openOrAdopt(dir)
        #expect(second.root == first.root)
        #expect(secondManifest.sessionID == firstManifest.sessionID)
        #expect(secondManifest.shots[0].excluded)
    }

    @Test func captureDateComesFromEXIFNotFromTheFile() throws {
        let dir = try TestSupport.temporaryDirectory()
        let url = dir.appending(path: "a.jpg")
        let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, TestSupport.solid(size: 16, red: 1, green: 0, blue: 0), [
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: "2026:03:04 10:20:30",
                kCGImagePropertyExifSubsecTimeOriginal: "250",
                kCGImagePropertyExifOffsetTimeOriginal: "+02:00",
            ],
        ] as CFDictionary)
        #expect(CGImageDestinationFinalize(dest))
        let date = try #require(SessionFolder.captureDate(of: url))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let expected = calendar.date(from: DateComponents(year: 2026, month: 3, day: 4, hour: 8, minute: 20, second: 30))!
        #expect(abs(date.timeIntervalSince(expected) - 0.25) < 0.001)
    }

    // MARK: Receiver

    @Test func receiverRefusesExportsAndDirectories() throws {
        let root = try TestSupport.temporaryDirectory()
        let receiver = TransferReceiver(sessionsRoot: root, serverName: "Mac")
        _ = try receiver.handle(.hello(TransferHello(sessionID: UUID(), sessionName: "s", deviceName: "i", fileCount: 1, totalBytes: 0)), payload: Data())
        // An iPhone cannot replace what the Mac reconstructed.
        #expect(throws: ScanCoreError.self) { try receiver.handle(.offer(path: "exports/obj", size: 1, sha256: "x"), payload: Data()) }
        #expect(throws: ScanCoreError.self) { try receiver.handle(.offer(path: "exports/poses.json", size: 1, sha256: "x"), payload: Data()) }
        #expect(try receiver.handle(.offer(path: "frames/0001.heic", size: 1, sha256: "x"), payload: Data())
                == [.offerReply(path: "frames/0001.heic", resumeFrom: 0)])
    }

    @Test func pairingGateLocksAfterRepeatedFailures() {
        let gate = PairingGate()
        let t0 = Date()
        for i in 0..<(PairingGate.maxFailures - 1) { gate.recordFailure(now: t0.addingTimeInterval(Double(i))) }
        #expect(!gate.isLocked(now: t0.addingTimeInterval(5)))
        gate.recordFailure(now: t0.addingTimeInterval(5))
        #expect(gate.isLocked(now: t0.addingTimeInterval(6)))
        // The pause is announced once, not on every cut connection.
        #expect(gate.shouldAnnounceLockout(now: t0.addingTimeInterval(6)))
        #expect(!gate.shouldAnnounceLockout(now: t0.addingTimeInterval(7)))
        // After the pause it works again.
        #expect(!gate.isLocked(now: t0.addingTimeInterval(5 + PairingGate.lockout + 1)))
        // Failures spaced farther apart than the window do not block.
        let spaced = PairingGate()
        for i in 0..<PairingGate.maxFailures { spaced.recordFailure(now: t0.addingTimeInterval(Double(i) * PairingGate.window)) }
        #expect(!spaced.isLocked(now: t0.addingTimeInterval(Double(PairingGate.maxFailures) * PairingGate.window)))
    }

    @Test func unreadableManifestIsRejectedBeforePublishing() throws {
        let root = try TestSupport.temporaryDirectory()
        let receiver = TransferReceiver(sessionsRoot: root, serverName: "Mac")
        let id = UUID()
        _ = try receiver.handle(.hello(TransferHello(sessionID: id, sessionName: "s", deviceName: "i", fileCount: 1, totalBytes: 0)), payload: Data())
        // A manifest of a future schema: this Mac cannot read it.
        let future = Data(#"{"schemaVersion": 99, "sessionID": "\#(id.uuidString)", "name": "x", "createdAt": "2026-12-18T00:00:00.000Z", "captureMode": "heif48"}"#.utf8)
        let sha = FileHasher.sha256Hex(of: future)
        _ = try receiver.handle(.offer(path: "session.json", size: Int64(future.count), sha256: sha), payload: Data())
        _ = try receiver.handle(.chunk(path: "session.json", offset: 0), payload: future)
        guard case .fileResult(_, let ok, let error)? = try receiver.handle(.complete(path: "session.json"), payload: Data()).first else {
            Issue.record("no fileResult"); return
        }
        #expect(!ok && error?.contains("update") == true)
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: id.uuidString).appending(path: "session.json").path))
    }

    @Test func emptyFileTransfers() throws {
        let root = try TestSupport.temporaryDirectory()
        let receiver = TransferReceiver(sessionsRoot: root, serverName: "Mac")
        _ = try receiver.handle(.hello(TransferHello(sessionID: UUID(), sessionName: "s", deviceName: "i", fileCount: 1, totalBytes: 0)), payload: Data())
        let sha = FileHasher.sha256Hex(of: Data())
        _ = try receiver.handle(.offer(path: "meta/0001.json", size: 0, sha256: sha), payload: Data())
        #expect(try receiver.handle(.complete(path: "meta/0001.json"), payload: Data()) == [.fileResult(path: "meta/0001.json", ok: true, error: nil)])
    }

    @Test func planDropsReferencesToAuxiliaryFilesThatNoLongerExist() throws {
        let dir = try TestSupport.temporaryDirectory()
        var (folder, manifest) = try TestSupport.makeSession(at: dir, count: 2, bytesPerFrame: 1000)
        manifest.shots[0].maskFile = SessionFolder.maskFileName(index: 1) // listed in the manifest but not on disk
        manifest.shots[0].maskSHA256 = "abc"
        try folder.writeManifest(manifest)
        let prepared = try TransferPlan.prepare(folder)
        #expect(prepared.files.map(\.path) == manifest.shots.map(\.frameFile))
        #expect(prepared.manifest.shots[0].maskFile == nil)
        // What is sent is consistent with the list: the manifest sent no longer mentions the mask.
        let sent = try ScanJSON.decoder().decode(SessionManifest.self, from: prepared.manifestData)
        #expect(sent.shots[0].maskFile == nil && sent.shots.count == 2)
        // A missing photo is an error.
        try FileManager.default.removeItem(at: try folder.resolve(manifest.shots[1].frameFile))
        #expect(throws: ScanCoreError.self) { try TransferPlan.prepare(folder) }
    }

    @Test func manifestSurvivesAnUnknownDerivedBlock() throws {
        let json = #"{"schemaVersion": 1, "sessionID": "\#(UUID().uuidString)", "name": "x", "createdAt": "2026-12-18T00:00:00.000Z", "captureMode": "heif48", "markerScale": {"forma": "from another version"}, "knownDimensions": "not a list", "shots": []}"#
        let manifest = try ScanJSON.decoder().decode(SessionManifest.self, from: Data(json.utf8))
        #expect(manifest.markerScale == nil && manifest.knownDimensions.isEmpty && manifest.name == "x")
    }

    // MARK: Scale from the sheet

    @Test func implausibleSheetMeasurementsAreRejected() throws {
        let obs = CalibrationSheetTests.scene(trueFactor: 1)
        // 13.96 "mm" (typed in cm) gave a scale 10 times smaller with a perfect residual and no warning at all.
        for bad in [13.96, 104.0, 1400.0, Double.nan, -140] {
            #expect(throws: ScanCoreError.self) {
                try MarkerScaleEstimator.estimate(observations: obs, sheet: CalibrationSheetInfo(
                    measuredHorizontalMillimeters: bad, measuredVerticalMillimeters: bad))
            }
        }
        // A normal printer deviation is accepted.
        let ok = CalibrationSheetInfo(measuredHorizontalMillimeters: 138.6, measuredVerticalMillimeters: 141.1)
        try ok.validate()
        #expect(abs((ok.maxDeviation ?? 0) - 0.01) < 0.001)
    }

    @Test func telephotoFocalHintDoesNotCrashAndIsRecovered() throws {
        // Normalized focal length 3.47 (5× telephoto): the search interval ended up inverted and the program stopped.
        let obs = CalibrationSheetTests.scene(trueFactor: 0.8, focal: 3.47)
        var options = MarkerScaleEstimator.Options()
        options.initialFocal = 3.47
        let e = try MarkerScaleEstimator.estimate(observations: obs, sheet: CalibrationSheetInfo(), options: options).estimate
        #expect(abs(e.factor / 0.8 - 1) < 0.01)
        #expect(abs(e.focalNormalized / 3.47 - 1) < 0.05)
    }

    @Test func collinearMarkersDoNotDefineASheetPlane() {
        // Only the top row (0, 1, 2): the scale would come out, but the sheet plane would be arbitrary.
        let obs = CalibrationSheetTests.scene(trueFactor: 1).map { o -> MarkerObservation in
            var o = o
            o.centers = o.centers.filter { $0.key <= 2 }
            return o
        }
        #expect(throws: MarkerScaleEstimator.EstimationError.collinearMarkers) {
            try MarkerScaleEstimator.estimate(observations: obs, sheet: CalibrationSheetInfo())
        }
        #expect(MarkerScaleEstimator.spansPlane([[-78, 105], [0, 105], [78, 0]]))
        #expect(!MarkerScaleEstimator.spansPlane([[-78, 105], [0, 105], [78, 105]]))
    }

    // MARK: Mesh

    @Test func sliverTriangleDoesNotOpenAClosedMesh() {
        // Tetrahedron with one edge split by an intermediate vertex and the sliver (zero area) that closes the seam.
        let a = SIMD3<Float>(0, 0, 0), b = SIMD3<Float>(10, 0, 0), c = SIMD3<Float>(0, 10, 0), d = SIMD3<Float>(0, 0, 10)
        let m = (a + b) / 2 // on edge a–b
        let mesh = TriangleMesh(positions: [a, b, c, d, m], indices: [
            0, 2, 1,          // base (uses the whole edge a–b)
            0, 4, 3, 4, 1, 3, // face a–b–d split in two by m
            1, 2, 3, 2, 0, 3,
            0, 1, 4,          // sliver a–b–m: three distinct vertices, zero area
        ])
        let analysis = MeshAnalyzer.analyze(mesh)
        #expect(analysis.isWatertight && analysis.holes.isEmpty)
        #expect(analysis.degenerateTriangles == 1)
        #expect(abs((analysis.volume ?? 0) - 1000.0 / 6) < 1e-3)
    }

    @Test func nonFiniteOBJCoordinatesAreAnErrorNotACrash() {
        #expect(throws: ScanCoreError.self) { try OBJReader.read(string: "v 0 0 0\nv nan 0 0\nv 0 1 0\nf 1 2 3\n") }
        #expect(throws: ScanCoreError.self) { try OBJReader.read(string: "v 0 0 0\nv 1e39 0 0\nv 0 1 0\nf 1 2 3\n") }
        #expect(throws: ScanCoreError.self) { try OBJReader.read(string: "v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 99999999999\n") }
    }

    @Test func coarseCylinderReportsItsFullArc() {
        var rng = SystemRandomNumberGenerator()
        // 12 facets: counting only centroids the arc came out 0.67 and a small hole could go unrecognized.
        let hole = MeshDiagnosticsTests.cylinder(center: [0, 0], radius: 4, z0: 0, z1: 12, segments: 12, rings: 6, inward: true, rng: &rng)
        let features = FeatureExtractor.extract(hole)
        let cylinder = features.cylinders.first
        #expect(cylinder != nil)
        #expect((cylinder?.arcCoverage ?? 0) > 0.95)
        #expect(cylinder?.isHole == true)
    }

    @Test func sphereIsNotMistakenForCylinders() {
        // A smooth sphere gave five "cylinders" of Ø89.6: any organic part filled up with false features.
        let sphere = TestSupport.sphere(radius: 45, segments: 96, rings: 48)
        #expect(FeatureExtractor.extract(sphere).cylinders.isEmpty)
    }

    @Test func stlExportReplacesThePreviousFileAtomically() throws {
        let dir = try TestSupport.temporaryDirectory()
        let url = dir.appending(path: "part.stl")
        try STLWriter.writeBinary(mesh: TestSupport.cube(side: 0.01), to: url, options: .millimeters(calibrationFactor: 1))
        try STLWriter.writeBinary(mesh: TestSupport.cube(side: 0.02), to: url, options: .millimeters(calibrationFactor: 1))
        let (triangles, _) = try STLReader.readBinary(url: url)
        #expect(triangles.count == 12)
        // No temporary files left alongside.
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["part.stl"])
    }
}
