import Foundation
import ScanCore
import Testing
@testable import CaptureApp

/// The guided capture from "Start" to a finished scan on disk, and what happens when something goes wrong halfway.
@MainActor
@Suite("Guided capture", .serialized)
struct GuidedCaptureTests {
    let model = CaptureModel(), source = FakeSource()
    var guided: GuidedController { model.guided }

    init() {
        try? FileManager.default.removeItem(at: CaptureModel.sessionsRoot)
        UserDefaults.standard.removeObject(forKey: "syncQueue")
        model.generateMasks = false
        model.usesRisers = false
        guided.voiceEnabled = false
        guided.reach = .full
        guided.source = source
        guided.activate()
    }

    func wait(_ what: Comment, _ seconds: Double = 40, until done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !done(), Date() < end { try await Task.sleep(for: .milliseconds(5)) }
        try #require(done(), what)
    }

    func start() async throws {
        try await wait("the outline of the part") { guided.mask != nil }
        await guided.begin()
        #expect(guided.phase == .scanning)
    }

    /// How many of the five sides that can be seen of the ball have points.
    func sides(_ cloud: PartCloud.Points?) -> Int {
        let p = cloud?.positions ?? []
        return [p.contains { $0.x > 0.03 }, p.contains { $0.x < -0.03 }, p.contains { $0.z > 0.03 }, p.contains { $0.z < -0.03 }, p.contains { $0.y > 0.03 }]
            .filter { $0 }.count
    }

    /// What is on disk is a whole scan: each photo with its checksum, and none twice.
    func saved() throws -> SessionManifest {
        let folder = try #require(model.folder), m = try folder.readManifest()
        for s in m.shots {
            #expect(try FileHasher.sha256Hex(of: folder.resolve(s.frameFile)) == s.sha256)
        }
        #expect(Set(m.shots.map(\.index)).count == m.shots.count)
        return m
    }

    @Test("A full dome: its 60 points photographed once, and the scan finished")
    func fullDome() async throws {
        model.usesRisers = true
        source.seesSheet = true
        try await wait("the sheet") { guided.sheetVisible }
        try await start()
        try await wait("the dome") { guided.phase == .passComplete }
        #expect(guided.captured.count == 60 && guided.flipIsNext)
        // The part in points: the 8 cm ball, whole except for its base.
        try await wait("the points") { sides(guided.cloud) == 5 }
        let cloud = try #require(guided.cloud)
        #expect(cloud.positions.count > 500 && abs(cloud.radius - Float(FakeSource.ball)) < 0.01, "\(cloud.positions.count) points, \(cloud.radius) m")
        guided.finish()
        let m = try saved()
        #expect(m.shots.count == 60 && Set(m.shots.compactMap(\.domeTarget)).count == 60 && m.shots.allSatisfy { $0.arkit?.pass == 1 })
        #expect(Set(m.shots.map(\.ring)) == [.low, .mid, .high])
        #expect(m.captureFinishedAt != nil && m.raisedMillimeters == model.riserHeight && m.guided?.passes.first?.capturedTargets.count == 60)
        #expect(guided.phase == .finished && !source.isRunning, "ARKit stops once finished: it heats the iPhone")
    }

    @Test("Flipping the part: another world, and its photos labeled as the bottom")
    func flipped() async throws {
        try await start()
        try await wait("the dome") { guided.phase == .passComplete }
        guided.flipPart()
        #expect(guided.phase == .aiming && source.worlds == 2)
        try await start()
        #expect(guided.cloud == nil, "the bottom starts its own points")
        try await wait("the bottom") { guided.phase == .passComplete }
        guided.finish()
        let m = try saved(), bottom = m.shots.filter { $0.ring == .flipped }
        #expect(!bottom.isEmpty && bottom.allSatisfy { $0.arkit?.pass == 2 } && m.shots.count == 60 + bottom.count)
        #expect(m.guided?.passes.map(\.flipped) == [false, true])
    }

    @Test("From the front, turning the part in thirds: the three passes add up to the dome")
    func turns() async throws {
        guided.reach = .front
        for turn in 1...guided.turnsTotal {
            try await start()
            try await wait("turn \(turn)") { guided.phase == .passComplete }
            if turn < guided.turnsTotal { #expect(guided.canTurnPart); guided.turnPart() }
        }
        #expect(!guided.canTurnPart && guided.remainingInPart == 0)
        try await wait("the points of the three turns together") { sides(guided.cloud) == 5 }
        guided.finish()
        let m = try saved()
        #expect(m.shots.count == 60 && Set(m.shots.compactMap(\.domeTarget)).count == 60)
        #expect(m.guided?.passes.map { ($0.rotationDegrees ?? 0).rounded() } == [0, 120, 240])
    }

    @Test("A call in the middle: the photos taken stay and the scan goes on in another pass")
    func interruption() async throws {
        try await start()
        try await wait("some photos") { model.shotCount >= 8 }
        source.onInterruption?()
        #expect(guided.phase == .aiming && source.worlds == 2 && model.messageIsWarning)
        try await wait("the photo in progress") { !guided.isCapturing }
        let before = model.shotCount
        try await start()
        try await wait("more photos") { model.shotCount >= before + 3 }
        guided.finish()
        let m = try saved()
        #expect(Set(m.shots.compactMap { $0.arkit?.pass }) == [1, 2] && m.shots.count >= before + 3)
    }

    @Test("Blurry or failed photos are taken again")
    func retakes() async throws {
        try await start()
        try await wait("some photos") { model.shotCount >= 6 }
        source.blurryPhotos = 1
        try await wait("the blurry one") { source.blurryPhotos == 0 }
        source.failedPhotos = 2
        try await wait("the dome") { guided.phase == .passComplete }
        let m = try saved()
        #expect(source.failedPhotos == 0 && source.shots == 61 && m.shots.count == 60 && Set(m.shots.compactMap(\.domeTarget)).count == 60)
        #expect(guided.blurryTargets.isEmpty)
    }

    @Test("Without seeing the part it asks before starting blind")
    func blindStart() async throws {
        source.seesPart = false
        try await wait("a frame") { guided.overlay.frame != nil }
        await guided.begin()
        #expect(guided.phase == .aiming && model.messageIsWarning && model.folder == nil && model.savedSessions().isEmpty, "no empty scan is left")
        await guided.begin()
        #expect(guided.phase == .scanning && model.message?.contains("assumed") == true)
    }

    @Test("One side cannot be reached: it is skipped and completed by turning the part")
    func skippedSide() async throws {
        try await start()
        try await wait("some photos") { model.shotCount >= 5 && guided.nextTarget != nil }
        guided.skipSide()
        let skipped = guided.skipped
        #expect(!skipped.isEmpty)
        try await wait("the reachable side") { guided.phase == .passComplete }
        #expect(guided.captured.count == 60 - skipped.count && guided.canRotateForSkipped && !guided.flipIsNext)
        guided.rotatePart()
        try await start()
        try await wait("the other side") { guided.phase == .passComplete }
        guided.finish()
        #expect(Set(try saved().shots.compactMap(\.domeTarget)).count == 60)
    }

    @Test("Cancelling deletes the photos and leaves the app ready for another part")
    func cancelling() async throws {
        try await start()
        try await wait("some photos") { model.shotCount >= 3 }
        let folder = try #require(model.folder)
        guided.cancel()
        try await Task.sleep(for: .milliseconds(300)) // a photo may have been halfway
        #expect(!FileManager.default.fileExists(atPath: folder.root.path) && model.folder == nil && model.savedSessions().isEmpty)
        #expect(guided.phase == .aiming && guided.captured.isEmpty)
        try await start()
    }
}

/// Manual mode and the scans saved on the phone, with the simulated camera.
@MainActor
@Suite("Manual capture and saved scans", .serialized)
struct ManualCaptureTests {
    let model = CaptureModel()

    init() async {
        try? FileManager.default.removeItem(at: CaptureModel.sessionsRoot)
        UserDefaults.standard.removeObject(forKey: "syncQueue")
        model.generateMasks = false
        model.captureStyle = .manual
        await model.reconfigureCamera()
    }

    @Test("Photos with depth; the last one can be undone and its number is not used again")
    func photosAndUndo() async throws {
        await model.capture()
        await model.capture()
        let folder = try #require(model.folder), first = try folder.readManifest()
        #expect(first.shots.map(\.index) == [1, 2] && first.shots.allSatisfy { $0.depthFile != nil } && first.camera != nil && model.isLocked)
        let undone = try #require(first.shots.last)
        model.undoLast()
        #expect(try !FileManager.default.fileExists(atPath: folder.resolve(undone.frameFile).path))
        await model.capture()
        #expect(try folder.readManifest().shots.map(\.index) == [1, 3])
        model.finishScan()
        #expect(model.scanFinished && (try? folder.readManifest().captureFinishedAt) != nil)
    }

    @Test("A scan left halfway because the app closed can be finished or deleted")
    func leftHalfway() async throws {
        await model.capture()
        let folder = try #require(model.folder)
        #expect(!model.finishOrphan(folder), "it is the open one")
        // As after opening the app again.
        let later = CaptureModel()
        #expect(later.savedSessions().map(\.0) == [folder] && later.folder == nil)
        #expect(later.finishOrphan(folder) && later.isPendingUpload(folder))
        #expect(try folder.readManifest().captureFinishedAt == folder.readManifest().shots.last?.capturedAt)
        later.delete(folder)
        #expect(later.savedSessions().isEmpty && !later.isPendingUpload(folder))
    }
}
