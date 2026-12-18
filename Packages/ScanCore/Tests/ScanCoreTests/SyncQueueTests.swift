import Foundation
import Testing
@testable import ScanCore

@Suite("Cola de subida al Mac")
struct SyncQueueTests {
    let a = SessionFolder(root: URL(fileURLWithPath: "/tmp/scanit-queue/A"))
    let b = SessionFolder(root: URL(fileURLWithPath: "/tmp/scanit-queue/B"))

    @Test func aNewPhotoDoesNotAbortTheUploadInProgress() {
        var q = SyncQueue()
        q.request(a)
        #expect(q.next() == a)
        // Llega otra foto mientras se sube: solo queda anotada.
        q.request(a)
        q.finished(a, complete: true, isOpen: true)
        #expect(q.next() == a, "se vuelve a subir con la foto nueva")
        q.finished(a, complete: true, isOpen: true)
        #expect(q.next() == nil)
        #expect(q.contains(a), "la sesión abierta sigue en la cola")
    }

    @Test func aFinishedScanKeepsUploadingAfterStartingAnother() {
        var q = SyncQueue()
        q.request(a)
        #expect(q.next() == a)
        // «Terminar» y «Nuevo escaneo»: A aún no está entera en el Mac; empieza B.
        q.closed(a, complete: false)
        q.request(b)
        q.finished(a, complete: false, isOpen: false)
        #expect(q.next() == a, "A sigue primero hasta que el Mac la tenga entera")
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
        #expect(q.next() == b, "la que falla pasa al final")
        q.finished(b, complete: true, isOpen: false)
        #expect(q.next() == a)
    }

    @Test func cancelledScansAreDropped() {
        var q = SyncQueue()
        q.request(a)
        #expect(q.next() == a)
        q.remove(a)
        q.failed(a) // la subida cortada al descartar no la vuelve a meter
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
        #expect(q.hasWork, "tras arrancar se comprueba con el Mac")
        #expect(q.persistedNames == ["kept"])
    }
}
