import AppKit
import Foundation
@testable import ReconEngine
import ScanCore
import simd
import Testing
@testable import ReconStudioUI

/// Scans made up for the tests of the Mac app: a 40 × 20 × 30 (model units × 1000) box seen by twelve cameras.
enum TestLibrary {
    static func root() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "scanit-ui-\(UUID().uuidString)", directoryHint: .isDirectory).standardizedFileURL
    }

    static func jpeg(_ shade: Double) throws -> Data {
        let c = try #require(CGContext(data: nil, width: 60, height: 80, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                       bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        c.setFillColor(CGColor(red: shade, green: 0.5, blue: 1 - shade, alpha: 1))
        c.fill(CGRect(x: 0, y: 0, width: 60, height: 80))
        let image = try #require(c.makeImage())
        return try #require(NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [:]))
    }

    /// - Parameter processed: with its mesh, its poses and the STL and report the processing leaves.
    static func add(_ name: String, to root: URL, age: TimeInterval = 0, photos: Int = 12, processed: Bool = false) throws -> SessionFolder {
        var manifest = SessionManifest(name: name, captureMode: .heif48)
        manifest.createdAt = Date(timeIntervalSince1970: 1_790_000_000 - age)
        manifest.captureFinishedAt = manifest.createdAt.addingTimeInterval(300)
        let folder = try SessionFolder.create(at: root.appending(path: manifest.sessionID.uuidString, directoryHint: .isDirectory), manifest: manifest)
        try FileManager.default.createDirectory(at: folder.root.appending(path: "frames"), withIntermediateDirectories: true)
        var entries: [PoseFile.Entry] = []
        for i in 0..<photos {
            let data = try jpeg(Double(i) / Double(photos)), file = String(format: "frames/%04d.jpg", i + 1)
            try data.write(to: folder.root.appending(path: file))
            manifest.shots.append(ShotRecord(index: i + 1, frameFile: file, sha256: FileHasher.sha256Hex(of: data), byteCount: Int64(data.count),
                                             intrinsics: CameraIntrinsics(fx: 60, fy: 60, cx: 30, cy: 40, referenceSize: .init(width: 60, height: 80)),
                                             imageSize: .init(width: 60, height: 80), ring: .mid))
            let az = Double(i) / Double(photos) * 2 * .pi, eye = SIMD3(cos(0.7) * cos(az), sin(0.7), cos(0.7) * sin(az)) * 0.25
            let f = simd_normalize(-eye), right = simd_normalize(simd_cross(f, [0, 1, 0])), q = simd_quatd(simd_double3x3(columns: (right, simd_cross(right, f), -f)))
            entries.append(.init(id: i + 1, pose: CameraPose(translation: SIMD3<Float>(eye), rotation: simd_quatf(
                ix: Float(q.imag.x), iy: Float(q.imag.y), iz: Float(q.imag.z), r: Float(q.real)))))
        }
        try folder.writeManifest(manifest)
        guard processed else { return folder }

        try FileManager.default.createDirectory(at: folder.modelOBJDirectory, withIntermediateDirectories: true)
        try boxOBJ.write(to: folder.modelOBJDirectory.appending(path: "baked_mesh.obj"), atomically: true, encoding: .utf8)
        try ScanJSON.encoder().encode(PoseFile(entries: entries)).write(to: folder.posesURL)
        try folder.updateManifest {
            $0.calibration = try? Calibration.make(pointA: [-0.02, 0, 0], pointB: [0.02, 0, 0], measuredMillimeters: 40)
            $0.preferredScaleSource = .caliper
        }
        let done = manifest.createdAt.addingTimeInterval(900)
        try ScanJSON.encoder().encode(AutoReport(fingerprint: AutoPipeline.fingerprint(manifest), startedAt: done, finishedAt: done, settings: "",
                                                 steps: [], warnings: [], succeeded: true)).write(to: folder.exportsDirectory.appending(path: "auto.json"))
        _ = try AutoPipeline.refreshSTL(folder: folder)
        return folder
    }

    /// Closed box, each face with 8 × 8 squares that share their corners.
    static let boxOBJ: String = {
        let n = 8, h = SIMD3<Double>(0.020, 0.010, 0.015)
        var ids: [SIMD3<Int>: Int] = [:], vertices = "", faces = ""
        func id(_ p: SIMD3<Int>) -> Int {
            if let i = ids[p] { return i }
            let v = (SIMD3<Double>(p) / Double(n) * 2 - 1) * h
            vertices += "v \(v.x) \(v.y) \(v.z)\n"
            ids[p] = ids.count + 1
            return ids.count
        }
        for axis in 0..<3 { for side in [0, n] { for i in 0..<n { for j in 0..<n {
            func corner(_ a: Int, _ b: Int) -> Int {
                var p = SIMD3<Int>.zero
                p[axis] = side; p[(axis + 1) % 3] = a; p[(axis + 2) % 3] = b
                return id(p)
            }
            let q = [corner(i, j), corner(i + 1, j), corner(i + 1, j + 1), corner(i, j + 1)], o = side == n ? q : q.reversed()
            faces += "f \(o[0]) \(o[1]) \(o[2])\nf \(o[0]) \(o[2]) \(o[3])\n"
        } } } }
        return vertices + faces
    }()

    @MainActor static func wait(_ seconds: Double = 10, until done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !done(), Date() < end { try await Task.sleep(for: .milliseconds(15)) }
        #expect(done())
    }
}

/// What the Mac app does with the library, the scale and the queue, without opening a window.
@MainActor
@Suite("Mac app", .serialized)
struct StudioModelTests {
    @Test("The newest scan opens, and choosing another keeps what was chosen")
    func library() throws {
        let root = TestLibrary.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let old = try TestLibrary.add("Old", to: root, age: 1000), new = try TestLibrary.add("New", to: root)
        let model = StudioModel(sessionsRoot: root)
        #expect(model.sessions.map(\.manifest.name) == ["New", "Old"] && model.selected?.manifest.name == "New")
        model.select(old.root)
        model.select(nil) // a click on the empty space of the list
        #expect(model.selectedID == old.root)
        // One that is gone from disk leaves the list and another one is shown.
        try FileManager.default.removeItem(at: old.root)
        model.refresh(old.root)
        #expect(model.sessions.map(\.id) == [new.root] && model.selectedID == new.root)
    }

    @Test("Photos left out stay out after opening again")
    func excludedPhotos() throws {
        let root = TestLibrary.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try TestLibrary.add("Part", to: root)
        let model = StudioModel(sessionsRoot: root)
        model.toggleExcluded(3)
        model.toggleExcluded(5)
        model.toggleExcluded(5)
        #expect(model.selected?.manifest.activeShots.count == 11)
        #expect(try folder.readManifest().shots.filter(\.excluded).map(\.index) == [3])
        model.includeAll()
        #expect(StudioModel(sessionsRoot: root).selected?.manifest.activeShots.count == 12)
    }

    @Test("Moving to the Trash shows the next one, and Undo brings it back")
    func trashAndUndo() throws {
        let root = TestLibrary.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let folders = try (0..<3).map { try TestLibrary.add("Part \($0)", to: root, age: Double($0) * 100, photos: 1) }
        let model = StudioModel(sessionsRoot: root)
        model.select(folders[1].root)
        model.trashSession()
        let undo = try #require(model.banner?.action)
        #expect(!FileManager.default.fileExists(atPath: folders[1].root.path) && model.selectedID == folders[2].root)
        model.perform(undo)
        #expect(model.sessions.map(\.id) == folders.map(\.root) && model.selectedID == folders[1].root && model.banner == nil)
    }

    @Test("A new measurement redoes the STL on its own, at the right size")
    func scaleRedoesTheSTL() async throws {
        let root = TestLibrary.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try TestLibrary.add("Box", to: root, processed: true)
        let model = StudioModel(sessionsRoot: root)
        func size() -> [Double] { (AutoPipeline.loadReport(folder)?.stl?.sizeMillimeters ?? []).sorted() }
        #expect(model.selected?.autoUpToDate == true)
        #expect(zip(size(), [20, 30, 40]).allSatisfy { abs($0 - $1) < 0.05 })

        model.calibrate(a: [-0.02, 0, 0], b: [0.02, 0, 0], millimeters: 60)
        try await TestLibrary.wait { abs((size().last ?? 0) - 60) < 0.05 }
        #expect(zip(size(), [30, 45, 60]).allSatisfy { abs($0 - $1) < 0.08 })
        let points = try STLReader.readBinary(url: folder.scaledSTLURL).triangles.flatMap { [$0.0, $0.1, $0.2] }
        let low = points.reduce(points[0], simd_min), high = points.reduce(points[0], simd_max)
        #expect(abs(simd_reduce_max(high - low) - 60) < 0.05 && abs(low.z) < 0.01, "in mm and resting on the bed")

        // Heights no riser has are not saved.
        model.setRaised(200)
        #expect(model.selected?.manifest.raisedMillimeters == nil && model.banner?.text.contains("Risers") == true)
        model.setRaised(12)
        #expect(try folder.readManifest().raisedMillimeters == 12)
    }

    @Test("Known dimensions: decimal comma, and nothing is saved if it is not a number")
    func dimensions() throws {
        let root = TestLibrary.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try TestLibrary.add("Box", to: root)
        let model = StudioModel(sessionsRoot: root)
        model.addKnownDimension(name: "Hole", kind: .diameter, nominal: "8,25", tolerance: "0,1", anchors: [], axis: nil)
        model.addKnownDimension(name: "Bad", kind: .diameter, nominal: "eight", tolerance: "", anchors: [], axis: nil)
        let saved = try folder.readManifest().knownDimensions
        #expect(saved.map(\.nominalMillimeters) == [8.25] && saved.first?.toleranceMillimeters == 0.1)
        model.deleteKnownDimension(try #require(saved.first?.id))
        #expect(try folder.readManifest().knownDimensions.isEmpty)
    }

    @Test("Importing: a scan, loose photos, and nothing left behind if there is nothing to import")
    func importing() async throws {
        let root = TestLibrary.root(), outside = TestLibrary.root()
        defer { for u in [root, outside] { try? FileManager.default.removeItem(at: u) } }
        let scan = try TestLibrary.add("From a friend", to: outside, photos: 2)
        let loose = outside.appending(path: "AirDrop", directoryHint: .isDirectory), empty = outside.appending(path: "Empty", directoryHint: .isDirectory)
        for u in [loose, empty] { try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true) }
        for i in 0..<3 { try TestLibrary.jpeg(Double(i) / 3).write(to: loose.appending(path: "IMG_\(i).jpg")) }
        let model = StudioModel(sessionsRoot: root)
        for (url, count) in [(scan.root, 1), (loose, 2), (empty, 2)] {
            model.importFolder(url)
            try await TestLibrary.wait { !model.isImporting }
            #expect(model.sessions.count == count)
        }
        #expect(Set(model.sessions.map(\.manifest.shots.count)) == [2, 3] && model.banner?.text.hasPrefix("Could not import") == true)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).count == 2)
        #expect(FileManager.default.fileExists(atPath: scan.root.path), "the original is not touched")
    }

    @Test("Half-received scans are listed apart and can be deleted")
    func incompleteTransfers() async throws {
        let root = TestLibrary.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let whole = try TestLibrary.add("Whole", to: root, photos: 1)
        let half = root.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: half, withIntermediateDirectories: true)
        try Data(count: 5000).write(to: half.appending(path: "0001.heic"))
        let model = StudioModel(sessionsRoot: root)
        try await TestLibrary.wait { !model.incompleteTransfers.isEmpty }
        #expect(model.sessions.count == 1 && model.incompleteTransfers.first?.bytes == 5000)
    }

    @Test("A scan that cannot be reconstructed says why and does not block the queue")
    func failedProcessing() async throws {
        let root = TestLibrary.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try TestLibrary.add("Two photos", to: root, photos: 2), b = try TestLibrary.add("One photo", to: root, age: 50, photos: 1)
        let model = StudioModel(sessionsRoot: root)
        model.process(a.root)
        model.process(b.root)
        #expect(model.isQueuedOrProcessing(a.root) && model.isQueuedOrProcessing(b.root))
        model.process(a.root)
        #expect(model.banner?.text == "This session is already processing")
        try await TestLibrary.wait(40) { !model.isQueuedOrProcessing(a.root) && !model.isQueuedOrProcessing(b.root) }
        guard case .failed(let reason) = model.phase else { Issue.record("it should have failed: \(model.phase)"); return }
        #expect(!reason.isEmpty && model.banner?.text.contains("Could not process") == true && !model.isReconstructing)
        #expect(!model.sessions.contains { $0.hasSTL })
    }

    @Test("The AI asks to process: without permission, the user decides")
    func processingRequestNeedsPermission() throws {
        let root = TestLibrary.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try TestLibrary.add("Box", to: root, processed: true)
        let model = StudioModel(sessionsRoot: root)
        model.aiPermissions.edits = false
        try ProcessingRequest(detail: nil, excludePhotos: [4], reason: "photo 4 is blurry", reconstructionBefore: nil).save(folder)
        model.checkExternalChanges()
        #expect(ProcessingRequest.load(folder)?.status == .rejected && !model.isQueuedOrProcessing(folder.root))
        #expect(model.banner?.action == .acceptProcessingRequest(folder.root) && model.banner?.text.contains("photo 4 is blurry") == true)
        #expect(try folder.readManifest().activeShots.count == 12, "no photo is left out until the user accepts")
    }

    @Test("What another program changes in the part is noticed and said")
    func outsideChanges() throws {
        let root = TestLibrary.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try TestLibrary.add("Box", to: root, processed: true)
        let model = StudioModel(sessionsRoot: root), revision = model.cropRevision
        model.checkExternalChanges()
        #expect(model.banner == nil)
        let edit: [String: Any] = ["id": "E1", "date": "2026-12-21T05:00:00.000Z", "tool": "edit_mesh", "title": "Flat base", "reason": "", "author": "Claude",
                                   "touchedSilhouette": false, "undone": false]
        try JSONSerialization.data(withJSONObject: [edit]).write(to: AssistantEditLog.url(folder))
        model.checkExternalChanges()
        #expect(model.banner?.text.contains("Claude applied E1 “Flat base”") == true && model.cropRevision > revision)
    }

    @Test("Asking the iPhone for the bottom: it waits, it can be declined or cancelled")
    func requestedPhotos() async throws {
        let root = TestLibrary.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try TestLibrary.add("Box", to: root, processed: true)
        let model = StudioModel(sessionsRoot: root), item = try #require(model.selected)
        model.requestPhotos(item, zones: [])
        #expect(!model.preparingPhotoRequest, "there is nothing to ask for")
        model.requestPhotos(item, zones: nil)
        try await TestLibrary.wait(30) { !model.preparingPhotoRequest }
        let request = try #require(model.photoRequests[item.id])
        #expect(request.status == .waiting && !request.views.isEmpty && request.sessionID == item.manifest.sessionID && PhotoRequest.load(folder) == request)
        #expect(try await ScreensTests.colors(AIPane(item: item).environment(model)) > 5)

        var state = LiveCaptureState()
        (state.photoRequest, state.photoRequestShots) = (request.id, 2)
        model.photoRequestProgress(state)
        #expect(model.photoRequests[item.id]?.shotsDone == 2)
        state.photoRequestDeclined = request.id
        model.photoRequestProgress(state)
        #expect(PhotoRequest.load(folder)?.status == .declined && model.banner?.text.contains("not now") == true)

        model.requestPhotos(item, zones: nil)
        try await TestLibrary.wait(30) { !model.preparingPhotoRequest }
        model.cancelPhotoRequest(item)
        #expect(PhotoRequest.load(folder)?.status == .cancelled)
    }

    @Test("File names the Finder accepts") func fileNames() {
        #expect(StudioModel.fileName(for: "Lid 3/4: left") == "Lid 3-4- left" && StudioModel.fileName(for: "  ") == "part")
    }

    @Test("Of the live view, only the latest frame counts") func previewSlot() {
        let slot = PreviewSlot()
        #expect(slot.put(Data([1])) && !slot.put(Data([2])))
        #expect(slot.take() == Data([2]) && slot.take() == nil && slot.put(Data([3])))
    }
}
