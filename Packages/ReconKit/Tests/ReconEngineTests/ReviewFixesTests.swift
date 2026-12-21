import Foundation
import ScanCore
import simd
import Testing
@testable import ReconEngine

/// Casos encontrados en la revisión de dic. 2026: cada uno falló antes de su corrección.
@Suite("Correcciones de la revisión (motor)")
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

    // MARK: Poda

    @Test func aSteadyOrbitIsNotOneGiantBurst() {
        // 72 fotos a mano, 5° y 1,2 s entre tomas: antes se encadenaban en una sola "ráfaga" y quedaban 20.
        let shots = (0..<72).map { shot($0 + 1, at: Double($0) * 1.2, yaw: Double($0) * 5) }
        let q = Dictionary(uniqueKeysWithValues: shots.map { ($0.index, quality(1 + Double($0.index % 7) * 0.01)) })
        #expect(Curation.prune(shots: shots, quality: q).filter(\.keep).count == 72)
    }

    @Test func importedPhotosWithoutHeadingAreNeverPrunedAsBursts() {
        // Fotos importadas: sin rumbo y con fechas casi idénticas (la del archivo copiado).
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
        // La #1 está excluida a mano y sería la más nítida de su ráfaga: no debe ganarla ni volver a incluirse.
        let shots = [shot(1, at: 0, yaw: 10, excluded: true, reason: Curation.manualExclusionReason), shot(2, at: 0.3, yaw: 10), shot(3, at: 5, yaw: 40)]
        let decisions = Curation.prune(shots: shots, quality: [1: quality(9), 2: quality(1), 3: quality(1)], options: options)
        var manifest = SessionManifest(name: "x", captureMode: .heif48)
        manifest.shots = shots
        Curation.apply(decisions, to: &manifest)
        #expect(manifest.shots.map(\.excluded) == [true, false, false])
        #expect(manifest.shots[0].exclusionReason == Curation.manualExclusionReason)
    }

    // MARK: Cobertura

    /// Cámara que mira hacia −Z desde arriba (convención OpenGL), en el sistema de la pieza.
    func cameraAbove(_ x: Double, _ y: Double, height: Double = 300) -> PartCamera {
        PartCamera(shotIndex: 0, center: [x, y, height], rotation: matrix_identity_double3x3, fx: 3000, fy: 3000, cx: 2000, cy: 1500,
                   width: 4000, height: 3000, convention: .openGL)
    }

    @Test func thinPlateSeenFromAboveHasAnUnseenUnderside() throws {
        // Placa de 100 × 80 × 2 mm vista solo desde arriba. Propagando por distancia en el espacio, media cara inferior
        // heredaba el valor de la superior ("vista") y la zona sin ver se partía en trozos.
        var rng = SystemRandomNumberGenerator()
        let plate = MeshFixtures.gridBox(size: [100, 80, 2], cell: 1, rng: &rng)
        var cameras: [PartCamera] = []
        for x in stride(from: -60.0, through: 60, by: 30) { for y in stride(from: -40.0, through: 40, by: 40) { cameras.append(cameraAbove(x, y)) } }
        let result = CoverageAnalyzer.analyze(partMesh: plate, cameras: cameras, focalSource: "conocida")
        let top = 100.0 * 80, sides = 2 * 2 * (100.0 + 80), total = 2 * top + sides
        // La cara de arriba está bien vista y la de abajo no la ve ninguna cámara.
        #expect(abs(result.report.fractionWellSeen - top / total) < 0.03)
        #expect(result.report.fractionUnseen > top / total - 0.03)
        // Una sola zona sin ver: la cara inferior (80 cm²) junto con los cantos que las cámaras cenitales tampoco ven
        // (7,2 cm²). Antes salían nueve trozos de ~5 cm².
        #expect(result.report.regions.count == 1)
        let base = try #require(result.report.regions.first)
        #expect(base.normal.z < -0.7)
        #expect(base.areaSquareCentimeters > 78 && base.areaSquareCentimeters < 89)
    }

    // MARK: Vista previa en vivo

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
        #expect(hints.first?.hasPrefix("Sin alinear: #3, #9") == true)
        #expect(hints.filter { $0.contains("lado −X") }.count == 1)           // dos zonas del mismo lado → un aviso
        #expect(hints.contains { $0.contains("lado −X (7 cm²") })
        #expect(hints.contains { $0.hasPrefix("Falta la parte de arriba") })
        #expect(hints.last?.hasPrefix("La base no se ve") == true)           // la base, al final
        #expect(LivePreview.sample(manifest.shots, max: 5).map(\.index) == [1, 6, 11, 15, 20])
    }

    // MARK: Reconstrucción

    static func sessionWithPreviousResults() throws -> SessionFolder {
        let root = FileManager.default.temporaryDirectory.appending(path: "runner-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        var manifest = SessionManifest(name: "previa", captureMode: .heif48)
        let folder = try SessionFolder.create(at: root, manifest: manifest)
        for i in 1...4 {
            let path = "frames/000\(i).jpg"
            try Data("no es una imagen \(i)".utf8).write(to: try folder.resolve(path))
            manifest.shots.append(ShotRecord(index: i, frameFile: path, sha256: "x", byteCount: 10, ring: .mid))
        }
        manifest.calibration = ScaleCalibration(pointA: .init(x: 0, y: 0, z: 0), pointB: .init(x: 0.1, y: 0, z: 0), measuredMillimeters: 100, factor: 1)
        try folder.writeManifest(manifest)
        // Resultados de una reconstrucción anterior que no deben perderse si la nueva no llega a buen puerto.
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
        runner.cancel() // antes de empezar: antes se ignoraba y la reconstrucción seguía entera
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
            Issue.record("debía fallar: ninguna foto es legible")
        } catch {
            message = error.localizedDescription
        }
        #expect(failures == 4)
        // Mensaje legible (antes: "The operation couldn't be completed. (CoreOC… error 6.)") y nada destruido.
        #expect(message.contains("solo se pudieron leer 0 de 4 fotos"))
        #expect(try Self.previousResultsIntact(folder))
    }

    // MARK: Asistente

    @Test func hugeNumbersFromTheModelDoNotCrash() throws {
        let value = try JSONValue.parse(Data(#"{"indices":[99999999999999999999999, 3, 2.9]}"#.utf8))
        #expect(value["indices"]?.array?.compactMap(\.int) == [3, 2])
    }
}

/// Mallas de prueba (copia mínima de las de ScanCoreTests, que no se pueden importar desde aquí).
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

/// Vuelta 4: el STL del proceso automático debe seguir a la escala vigente.
@Suite("Proceso automático (vuelta 4)")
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

        // Lo que deja el proceso: STL con la escala del calibre.
        let first = try STLExport.export(folder: folder)
        var report = AutoReport(fingerprint: "x", startedAt: Date(), settings: "", steps: [], warnings: [], succeeded: true)
        report.scale = AutoPipeline.scaleInfo(try folder.readManifest())
        report.stl = .init(path: first.url.path, sizeMillimeters: [Double(first.summary.size.x), Double(first.summary.size.y),
                                                                     Double(first.summary.size.z)],
                           triangles: first.summary.triangleCount, cropped: false, orientation: "modelo")
        try ScanJSON.encoder().encode(report).write(to: AutoPipeline.reportURL(folder))
        #expect(!AutoPipeline.stlScaleIsStale(report, manifest: try folder.readManifest()))

        // Se vuelve a medir con calibre: un 1 % más. El STL guardado ya no vale…
        try folder.updateManifest { $0.calibration?.factor = 1010 }
        let changed = try folder.readManifest()
        #expect(AutoPipeline.stlScaleIsStale(report, manifest: changed))

        // …y se rehace sin reconstruir.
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

    /// Cancelar un reproceso (o cerrar la app a mitad) deja valiendo el resultado de antes, que sigue ahí.
    @Test func anInterruptedReprocessKeepsThePreviousResult() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "scanit-auto-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try SessionFolder.create(at: root, manifest: SessionManifest(name: "P", captureMode: .heif48))
        try FileManager.default.createDirectory(at: folder.exportsDirectory, withIntermediateDirectories: true)
        try Data([1]).write(to: folder.scaledSTLURL)
        func report(_ fingerprint: String, ok: Bool) -> AutoReport {
            AutoReport(fingerprint: fingerprint, startedAt: Date(timeIntervalSince1970: 1_800_000_000), settings: "", steps: [], warnings: [], succeeded: ok)
        }
        var good = report("antes", ok: true)
        good.finishedAt = Date(timeIntervalSince1970: 1_800_000_100)
        #expect(!good.shouldResume)
        var half = report("ahora", ok: false)
        #expect(half.shouldResume) // se retoma…
        half.attempts = 3
        #expect(!half.shouldResume) // …pero no para siempre
        try ScanJSON.encoder().encode(half).write(to: AutoPipeline.reportURL(folder))
        try ScanJSON.encoder().encode(good).write(to: AutoPipeline.previousReportURL(folder))
        AutoPipeline.restorePrevious(folder)
        let now = try #require(AutoPipeline.loadReport(folder))
        #expect(now.succeeded && now.fingerprint == "antes" && now.skippedFingerprint == "ahora")
        #expect(!FileManager.default.fileExists(atPath: AutoPipeline.previousReportURL(folder).path))
    }

    /// Dos procesos a la vez del mismo escaneo se pisaban (la app llegó a lanzar dos).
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

    /// La vista previa que recibe el iPhone es de la pieza, no de la mesa.
    @Test func theLivePreviewShowsOnlyThePart() throws {
        func box(_ c: SIMD3<Double>, _ s: SIMD3<Double>) throws -> TriangleMesh {
            try ShapeModel.parse(Data(#"{"parts":[{"shape":"box","center":[\#(c.x),\#(c.y),\#(c.z)],"size":[\#(s.x),\#(s.y),\#(s.z)]}]}"#.utf8)).printMesh(finest: 2)
                .subdivided(longestEdge: 12).sharingVertices()
        }
        // Mesa de 600 × 400, la pieza encima y una caja al fondo.
        var all = try box([0, 0, -5], [600, 400, 10])
        for m in try [box([10, 5, 49], [40, 30, 102]), box([220, 100, 60], [80, 80, 120])] {
            let n = UInt32(all.positions.count)
            all.positions += m.positions
            all.indices += m.indices.map { $0 + n }
        }
        let obj = OBJModel(mesh: all, uvs: [], cornerUVIndices: [], triangleMaterials: Array(repeating: 0, count: all.triangleCount), materials: [])
        // Cámaras alrededor de la pieza.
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
