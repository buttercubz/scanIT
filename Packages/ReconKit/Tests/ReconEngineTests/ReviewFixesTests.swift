import Foundation
import ScanCore
import simd
import Testing
@testable import ReconEngine

/// Cases found in the Dec 2026 review: each one failed before its fix.
@Suite("Fixes from the review (engine)")
struct EngineReviewFixesTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func shot(_ i: Int, at seconds: Double, yaw: Double?, excluded: Bool = false, reason: String? = nil) -> ShotRecord {
        ShotRecord(index: i, frameFile: "frames/\(i).heic", sha256: "s\(i)", byteCount: 0, ring: .mid, yawDegrees: yaw,
                   capturedAt: t0.addingTimeInterval(seconds), excluded: excluded, exclusionReason: reason)
    }

    func quality(_ v: Double) -> FrameQuality {
        FrameQuality(laplacianVariance: v, lumaMean: 0.5, lumaVariance: 0.05, clippedHighFraction: 0, clippedLowFraction: 0,
                     analysisSize: .init(width: 2048, height: 1536))
    }

    // MARK: Pruning

    @Test func aSteadyOrbitIsNotOneGiantBurst() {
        // 72 photos by hand, 5° and 1.2 s between shots: before, they chained into a single "burst" and 20 were left.
        let shots = (0..<72).map { shot($0 + 1, at: Double($0) * 1.2, yaw: Double($0) * 5) }
        let q = Dictionary(uniqueKeysWithValues: shots.map { ($0.index, quality(1 + Double($0.index % 7) * 0.01)) })
        #expect(Curation.prune(shots: shots, quality: q).filter(\.keep).count == 72)
    }

    @Test func importedPhotosWithoutHeadingAreNeverPrunedAsBursts() {
        // Imported photos: no heading and with almost identical dates (that of the copied file).
        let shots = (0..<150).map { shot($0 + 1, at: Double($0) * 0.02, yaw: nil) }
        let q = Dictionary(uniqueKeysWithValues: shots.map { ($0.index, quality(1)) })
        #expect(Curation.prune(shots: shots, quality: q).filter(\.keep).count == 150)
    }

    @Test func aDoubleTapStillKeepsOnlyTheSharpest() {
        var options = Curation.Options()
        options.minimumKept = 0
        let shots = [shot(1, at: 0, yaw: 10), shot(2, at: 0.3, yaw: 10.5), shot(3, at: 3, yaw: 25)]
        let d = Curation.prune(shots: shots, quality: [1: quality(1), 2: quality(1.5), 3: quality(1.2)], options: options)
        #expect(d.map(\.keep) == [false, true, true])
    }

    @Test func manualExclusionsSurviveAndDoNotCompete() {
        var options = Curation.Options()
        options.minimumKept = 0
        // #1 is excluded by hand and would be the sharpest of its burst: it must not win it or be included again.
        let shots = [shot(1, at: 0, yaw: 10, excluded: true, reason: Curation.manualExclusionReason), shot(2, at: 0.3, yaw: 10), shot(3, at: 5, yaw: 40)]
        let decisions = Curation.prune(shots: shots, quality: [1: quality(9), 2: quality(1), 3: quality(1)], options: options)
        var manifest = SessionManifest(name: "x", captureMode: .heif48)
        manifest.shots = shots
        Curation.apply(decisions, to: &manifest)
        #expect(manifest.shots.map(\.excluded) == [true, false, false])
        #expect(manifest.shots[0].exclusionReason == Curation.manualExclusionReason)
    }

    // MARK: Coverage

    /// Camera looking toward −Z from above (OpenGL convention), in the part's system.
    func cameraAbove(_ x: Double, _ y: Double, height: Double = 300) -> PartCamera {
        PartCamera(shotIndex: 0, center: [x, y, height], rotation: matrix_identity_double3x3, fx: 3000, fy: 3000, cx: 2000, cy: 1500,
                   width: 4000, height: 3000, convention: .openGL)
    }

    @Test func thinPlateSeenFromAboveHasAnUnseenUnderside() throws {
        // Plate of 100 × 80 × 2 mm seen only from above. Propagating by distance in space, half of the bottom face
        // inherited the value of the top one ("seen") and the unseen area split into pieces.
        var rng = SystemRandomNumberGenerator()
        let plate = MeshFixtures.gridBox(size: [100, 80, 2], cell: 1, rng: &rng)
        var cameras: [PartCamera] = []
        for x in stride(from: -60.0, through: 60, by: 30) { for y in stride(from: -40.0, through: 40, by: 40) { cameras.append(cameraAbove(x, y)) } }
        let result = CoverageAnalyzer.analyze(partMesh: plate, cameras: cameras, focalSource: "known")
        let top = 100.0 * 80, sides = 2 * 2 * (100.0 + 80), total = 2 * top + sides
        // The top face is well seen and no camera sees the bottom one.
        #expect(abs(result.report.fractionWellSeen - top / total) < 0.03)
        #expect(result.report.fractionUnseen > top / total - 0.03)
        // A single unseen area: the bottom face (80 cm²) together with the edges that the overhead cameras do not see
        // either (7.2 cm²). Before, nine pieces of ~5 cm² came out.
        #expect(result.report.regions.count == 1)
        let base = try #require(result.report.regions.first)
        #expect(base.normal.z < -0.7)
        #expect(base.areaSquareCentimeters > 78 && base.areaSquareCentimeters < 89)
    }

    // MARK: Live preview

    @Test func liveHintsAreGroupedOrderedAndPutTheBaseLast() {
        func region(_ id: String, area: Double, normal: SIMD3<Double>, views: Int) -> CoverageReport.Region {
            .init(id: id, areaSquareCentimeters: area, centroid: Vector3(x: 0, y: 0, z: 0), normal: Vector3(x: normal.x, y: normal.y, z: normal.z),
                  maxViews: views, direction: CoverageAnalyzer.describe(normal))
        }
        let coverage = CoverageReport(cameras: 20, sampledTriangles: 100, fractionWellSeen: 0.6, fractionWeak: 0.3, fractionUnseen: 0.2, regions: [
            region("Z1", area: 30, normal: [0, 0, -1], views: 0), region("Z2", area: 5, normal: [-1, 0, 0], views: 1),
            region("Z3", area: 2, normal: [-1, 0, 0], views: 1), region("Z4", area: 4, normal: [0, 0, 1], views: 1),
        ], focalSource: "exif")
        var manifest = SessionManifest(name: "x", captureMode: .heif48)
        manifest.shots = (1...20).map { ShotRecord(index: $0, frameFile: "frames/\($0).heic", sha256: "", byteCount: 0, ring: $0 < 15 ? .low : .mid) }
        let hints = LivePreview.hints(manifest: manifest, used: 20, unaligned: [3, 9], coverage: coverage)
        #expect(hints.first?.hasPrefix("Not aligned: #3, #9") == true)
        #expect(hints.filter { $0.contains("side −X") }.count == 1)           // two zones on the same side → one notice
        #expect(hints.contains { $0.contains("side −X (7 cm²") })
        #expect(hints.contains { $0.hasPrefix("The top is missing") })
        #expect(hints.last?.hasPrefix("The base is not visible") == true)           // the base, last
        #expect(LivePreview.sample(manifest.shots, max: 5).map(\.index) == [1, 6, 11, 15, 20])
    }

    // MARK: Reconstruction

    static func sessionWithPreviousResults() throws -> SessionFolder {
        let root = FileManager.default.temporaryDirectory.appending(path: "runner-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        var manifest = SessionManifest(name: "previous", captureMode: .heif48)
        let folder = try SessionFolder.create(at: root, manifest: manifest)
        for i in 1...4 {
            let path = "frames/000\(i).jpg"
            try Data("is not an image \(i)".utf8).write(to: try folder.resolve(path))
            manifest.shots.append(ShotRecord(index: i, frameFile: path, sha256: "x", byteCount: 10, ring: .mid))
        }
        manifest.calibration = ScaleCalibration(pointA: .init(x: 0, y: 0, z: 0), pointB: .init(x: 0.1, y: 0, z: 0), measuredMillimeters: 100, factor: 1)
        try folder.writeManifest(manifest)
        // Results of an earlier reconstruction that must not be lost if the new one does not succeed.
        try FileManager.default.createDirectory(at: folder.modelOBJDirectory, withIntermediateDirectories: true)
        try Data("v 0 0 0\n".utf8).write(to: folder.modelOBJDirectory.appending(path: "model.obj"))
        try Data("{}".utf8).write(to: folder.posesURL)
        return folder
    }

    static func previousResultsIntact(_ folder: SessionFolder) throws -> Bool {
        let fm = FileManager.default
        let leftovers = try fm.contentsOfDirectory(atPath: folder.exportsDirectory.path).filter { $0.hasPrefix(".run-") }
        let calibration = try folder.readManifest().calibration
        return fm.fileExists(atPath: folder.modelOBJDirectory.appending(path: "model.obj").path)
            && fm.fileExists(atPath: folder.posesURL.path) && calibration != nil && leftovers.isEmpty
    }

    @Test(.timeLimit(.minutes(2)))
    func cancellingBeforeTheSessionExistsCancelsAndKeepsPreviousResults() async throws {
        let folder = try Self.sessionWithPreviousResults()
        var settings = ReconSettings()
        settings.detail = .preview
        let runner = ReconRunner(folder: folder, settings: settings)
        runner.cancel() // before starting: before, it was ignored and the reconstruction went on in full
        var cancelled = false
        do {
            for try await event in runner.run() { if case .finished(let record) = event, record.cancelled { cancelled = true } }
        } catch is CancellationError {
            cancelled = true
        }
        #expect(cancelled)
        #expect(try Self.previousResultsIntact(folder))
    }

    @Test(.timeLimit(.minutes(3)))
    func aFailedRunReportsWhyAndKeepsPreviousResults() async throws {
        guard ReconSettings.memoryTier().physicalMemoryGB > 0 else { return }
        let folder = try Self.sessionWithPreviousResults()
        var settings = ReconSettings()
        settings.detail = .preview
        var failures = 0
        var message = ""
        do {
            for try await event in ReconRunner(folder: folder, settings: settings).run() {
                if case .sampleLoadFailed = event { failures += 1 }
            }
            Issue.record("should have failed: no photo is readable")
        } catch {
            message = error.localizedDescription
        }
        #expect(failures == 4)
        // Readable message (before: "The operation couldn't be completed. (CoreOC… error 6.)") and nothing destroyed.
        #expect(message.contains("only 0 of 4 photos could be read"))
        #expect(try Self.previousResultsIntact(folder))
    }

    // MARK: Assistant

    @Test func hugeNumbersFromTheModelDoNotCrash() throws {
        let value = try JSONValue.parse(Data(#"{"indices":[99999999999999999999999, 3, 2.9]}"#.utf8))
        #expect(value["indices"]?.array?.compactMap(\.int) == [3, 2])
    }
}

/// Test meshes (minimal copy of the ones in ScanCoreTests, which cannot be imported from here).
enum MeshFixtures {
    static func gridBox(size: SIMD3<Double>, cell: Double, rng: inout SystemRandomNumberGenerator) -> TriangleMesh {
        var positions: [SIMD3<Float>] = []
        var indices: [UInt32] = []
        let h = size / 2
        let faces: [(SIMD3<Double>, SIMD3<Double>, SIMD3<Double>)] = [
            ([1, 0, 0], [0, 1, 0], [0, 0, 1]), ([-1, 0, 0], [0, 0, 1], [0, 1, 0]),
            ([0, 1, 0], [0, 0, 1], [1, 0, 0]), ([0, -1, 0], [1, 0, 0], [0, 0, 1]),
            ([0, 0, 1], [1, 0, 0], [0, 1, 0]), ([0, 0, -1], [0, 1, 0], [1, 0, 0]),
        ]
        for (nrm, u, v) in faces {
            let du = simd_dot(simd_abs(u), size), dv = simd_dot(simd_abs(v), size)
            let nu = max(1, Int((du / cell).rounded())), nv = max(1, Int((dv / cell).rounded()))
            let origin = nrm * simd_dot(simd_abs(nrm), h) - u * simd_dot(simd_abs(u), h) - v * simd_dot(simd_abs(v), h)
            let base = UInt32(positions.count)
            for j in 0...nv {
                for i in 0...nu { positions.append(SIMD3<Float>(origin + u * (du * Double(i) / Double(nu)) + v * (dv * Double(j) / Double(nv)))) }
            }
            let stride = UInt32(nu + 1)
            for j in 0..<UInt32(nv) {
                for i in 0..<UInt32(nu) {
                    let a = base + j * stride + i, b = a + 1, c = a + stride, d = c + 1
                    indices += [a, b, d, a, d, c]
                }
            }
        }
        return TriangleMesh(positions: positions, indices: indices)
    }
}

/// Round 4: the STL of the automatic process must follow the current scale.
@Suite("Automatic process (round 4)")
struct AutoPipelineRoundFourTests {
    @Test func theSTLFollowsTheScaleAfterProcessing() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "scanit-stale-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = SessionFolder(root: root)
        try folder.ensureDirectories()
        var m = SessionManifest(name: "s", captureMode: .heif48)
        m.calibration = ScaleCalibration(pointA: .init(x: 0, y: 0, z: 0), pointB: .init(x: 0.1, y: 0, z: 0),
                                         measuredMillimeters: 100, factor: 1000)
        try folder.writeManifest(m)
        try FileManager.default.createDirectory(at: folder.modelOBJDirectory, withIntermediateDirectories: true)
        var obj = ""
        for z in [0.0, 0.03] { for y in [0.0, 0.04] { for x in [0.0, 0.05] { obj += "v \(x) \(y) \(z)\n" } } }
        obj += "f 1 2 4 3\nf 5 7 8 6\nf 1 5 6 2\nf 3 4 8 7\nf 1 3 7 5\nf 2 6 8 4\n"
        try obj.write(to: folder.modelOBJDirectory.appending(path: "baked_mesh.obj"), atomically: true, encoding: .utf8)

        // What the process leaves: STL with the calipers scale.
        let first = try STLExport.export(folder: folder)
        var report = AutoReport(fingerprint: "x", startedAt: Date(), settings: "", steps: [], warnings: [], succeeded: true)
        report.scale = AutoPipeline.scaleInfo(try folder.readManifest())
        report.stl = .init(path: first.url.path, sizeMillimeters: [Double(first.summary.size.x), Double(first.summary.size.y),
                                                                     Double(first.summary.size.z)],
                           triangles: first.summary.triangleCount, cropped: false, orientation: "model")
        try ScanJSON.encoder().encode(report).write(to: AutoPipeline.reportURL(folder))
        #expect(!AutoPipeline.stlScaleIsStale(report, manifest: try folder.readManifest()))

        // It is measured again with calipers: 1% more. The saved STL is no longer valid…
        try folder.updateManifest { $0.calibration?.factor = 1010 }
        let changed = try folder.readManifest()
        #expect(AutoPipeline.stlScaleIsStale(report, manifest: changed))

        // …and it is redone without reconstructing.
        let refreshed = try AutoPipeline.refreshSTL(folder: folder)
        let before = try #require(report.stl?.sizeMillimeters.max()), after = try #require(refreshed.stl?.sizeMillimeters.max())
        #expect(abs(after / before - 1.01) < 1e-4)
        #expect(refreshed.scale?.factor == 1010)
        #expect(!AutoPipeline.stlScaleIsStale(refreshed, manifest: changed))
        #expect(AutoPipeline.loadReport(folder) == refreshed)
    }

    @Test func thePruneDoesNotBringBackRepeatedPhotos() {
        var shots = (1...30).map { ShotRecord(index: $0, frameFile: "f\($0)", sha256: "\($0)", byteCount: 1, ring: .low) }
        shots[4].excluded = true
        shots[4].exclusionReason = ShotRecord.repeatedReason
        let quality = Dictionary(uniqueKeysWithValues: shots.map { ($0.index, FrameQuality(laplacianVariance: 100, lumaMean: 0.5, lumaVariance: 0.05, clippedHighFraction: 0, clippedLowFraction: 0, analysisSize: PixelSize(width: 10, height: 10))) })
        let decisions = Curation.prune(shots: shots, quality: quality)
        var m = SessionManifest(name: "P", captureMode: .heif48)
        m.shots = shots
        Curation.apply(decisions, to: &m)
        #expect(m.shots.filter(\.excluded).map(\.index) == [5] && m.shots[4].exclusionReason == ShotRecord.repeatedReason)
    }

    /// Canceling a reprocessing (or closing the app halfway) leaves the previous result valid, and it is still there.
    @Test func anInterruptedReprocessKeepsThePreviousResult() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "scanit-auto-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try SessionFolder.create(at: root, manifest: SessionManifest(name: "P", captureMode: .heif48))
        try FileManager.default.createDirectory(at: folder.exportsDirectory, withIntermediateDirectories: true)
        try Data([1]).write(to: folder.scaledSTLURL)
        func report(_ fingerprint: String, ok: Bool) -> AutoReport {
            AutoReport(fingerprint: fingerprint, startedAt: Date(timeIntervalSince1970: 1_800_000_000), settings: "", steps: [], warnings: [], succeeded: ok)
        }
        var good = report("before", ok: true)
        good.finishedAt = Date(timeIntervalSince1970: 1_800_000_100)
        #expect(!good.shouldResume)
        var half = report("now", ok: false)
        #expect(half.shouldResume) // it is resumed…
        half.attempts = 3
        #expect(!half.shouldResume) // …but not forever
        try ScanJSON.encoder().encode(half).write(to: AutoPipeline.reportURL(folder))
        try ScanJSON.encoder().encode(good).write(to: AutoPipeline.previousReportURL(folder))
        AutoPipeline.restorePrevious(folder)
        let now = try #require(AutoPipeline.loadReport(folder))
        #expect(now.succeeded && now.fingerprint == "before" && now.skippedFingerprint == "now")
        #expect(!FileManager.default.fileExists(atPath: AutoPipeline.previousReportURL(folder).path))
    }

    /// Two processes at once on the same scan overwrote each other (the app once launched two).
    @Test func aScanIsProcessedOnceAtATime() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "scanit-lock-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try SessionFolder.create(at: root, manifest: SessionManifest(name: "P", captureMode: .heif48))
        try FileManager.default.createDirectory(at: folder.exportsDirectory, withIntermediateDirectories: true)
        #expect(!AutoPipeline.isRunning(folder))
        let fd = try #require(AutoPipeline.lock(folder))
        #expect(AutoPipeline.isRunning(folder))
        await #expect(throws: AutoPipeline.AlreadyRunning.self) { try await AutoPipeline.Run(folder: folder).run() }
        close(fd)
        #expect(!AutoPipeline.isRunning(folder))
    }

    /// The preview the iPhone receives is of the part, not of the table.
    @Test func theLivePreviewShowsOnlyThePart() throws {
        func box(_ c: SIMD3<Double>, _ s: SIMD3<Double>) throws -> TriangleMesh {
            try ShapeModel.parse(Data(#"{"parts":[{"shape":"box","center":[\#(c.x),\#(c.y),\#(c.z)],"size":[\#(s.x),\#(s.y),\#(s.z)]}]}"#.utf8)).printMesh(finest: 2)
                .subdivided(longestEdge: 12).sharingVertices()
        }
        // 600 × 400 table, the part on top and a box in the background.
        var all = try box([0, 0, -5], [600, 400, 10])
        for m in try [box([10, 5, 49], [40, 30, 102]), box([220, 100, 60], [80, 80, 120])] {
            let n = UInt32(all.positions.count)
            all.positions += m.positions
            all.indices += m.indices.map { $0 + n }
        }
        let obj = OBJModel(mesh: all, uvs: [], cornerUVIndices: [], triangleMaterials: Array(repeating: 0, count: all.triangleCount), materials: [])
        // Cameras around the part.
        let poses = PoseFile(entries: (0..<12).map { k in
            let a = Float(k) / 12 * 2 * .pi, eye = SIMD3<Float>(10, 5, 50) + SIMD3(cos(a), sin(a), 0.5) * 300
            let z = simd_normalize(eye - [10, 5, 50]), x = simd_normalize(simd_cross([0, 0, 1], z)), y = simd_cross(z, x)
            return .init(id: k + 1, pose: CameraPose(translation: eye, rotation: simd_quatf(simd_float3x3(x, y, z))))
        })
        let focus = LivePreview.focus(poses)
        #expect(simd_distance(focus, [10, 5, 50]) < 0.5)
        let piece = try #require(LivePreview.piece(of: obj, above: [0, 0, 1], offset: 5, lookingAt: focus)), b = piece.mesh.bounds
        #expect(abs(b.max.x - 30) < 0.5 && abs(b.min.x + 10) < 0.5 && abs(b.max.z - 100) < 0.5 && b.min.z < 20)
        #expect(piece.triangleMaterials.count == piece.mesh.triangleCount)
        #expect(LivePreview.piece(of: obj, above: [0, 0, 1], offset: 500, lookingAt: focus) == nil)
    }
}
