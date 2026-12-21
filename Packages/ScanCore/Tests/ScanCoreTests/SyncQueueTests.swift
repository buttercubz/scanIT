import Foundation
import Testing
@testable import ScanCore

@Suite("Upload queue to the Mac")
struct SyncQueueTests {
    let a = SessionFolder(root: URL(fileURLWithPath: "/tmp/scanit-queue/A"))
    let b = SessionFolder(root: URL(fileURLWithPath: "/tmp/scanit-queue/B"))

    @Test func aNewPhotoDoesNotAbortTheUploadInProgress() {
        var q = SyncQueue()
        q.request(a)
        #expect(q.next() == a)
        // Another photo arrives while uploading: it is only noted.
        q.request(a)
        q.finished(a, complete: true, isOpen: true)
        #expect(q.next() == a, "uploads again with the new photo")
        q.finished(a, complete: true, isOpen: true)
        #expect(q.next() == nil)
        #expect(q.contains(a), "the open session stays in the queue")
    }

    @Test func aFinishedScanKeepsUploadingAfterStartingAnother() {
        var q = SyncQueue()
        q.request(a)
        #expect(q.next() == a)
        // "Finish" and "New scan": A is not yet complete on the Mac; B starts.
        q.closed(a, complete: false)
        q.request(b)
        q.finished(a, complete: false, isOpen: false)
        #expect(q.next() == a, "A stays first until the Mac has all of it")
        q.finished(a, complete: true, isOpen: false)
        #expect(!q.contains(a))
        #expect(q.next() == b)
    }

    @Test func aFailingScanDoesNotBlockTheOthers() {
        var q = SyncQueue()
        q.request(a)
        q.request(b)
        #expect(q.next() == a)
        q.failed(a)
        #expect(q.next() == b, "the one that fails goes to the end")
        q.finished(b, complete: true, isOpen: false)
        #expect(q.next() == a)
    }

    @Test func cancelledScansAreDropped() {
        var q = SyncQueue()
        q.request(a)
        #expect(q.next() == a)
        q.remove(a)
        q.failed(a) // the upload cut off when discarding does not put it back
        q.finished(a, complete: false, isOpen: false)
        #expect(q.isEmpty && !q.hasWork)
    }

    @Test func survivesRelaunchByFolderName() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "scanit-queue-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let kept = SessionFolder(root: root.appending(path: "kept"))
        try kept.ensureDirectories()
        try kept.writeManifest(SessionManifest(name: "k", captureMode: .heif48))
        let q = SyncQueue.restore(names: ["kept", "deleted"], in: root)
        #expect(q.folders.count == 1 && q.contains(kept))
        #expect(q.hasWork, "after startup it is checked with the Mac")
        #expect(q.persistedNames == ["kept"])
    }
}
