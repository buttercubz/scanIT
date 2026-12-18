import Foundation
import ScanCore
import Testing
@testable import ReconStudioUI

/// «Probé la IA, estaba mostrando resultados y de un momento a otro se quitó todo»: cualquier cambio en la sesión
/// (o cambiar de sesión) borraba la conversación y cortaba la revisión.
@MainActor
@Suite("Asistente: la conversación no se pierde")
struct AssistantModelTests {
    func makeFolder(_ name: String, root: URL) throws -> SessionFolder {
        let folder = SessionFolder(root: root.appending(path: name, directoryHint: .isDirectory))
        try folder.ensureDirectories()
        return folder
    }

    func writeTranscript(_ folder: SessionFolder) throws {
        let items = [AssistantModel.SavedChatItem(role: "notice", text: "Revisión con Claude"),
                     AssistantModel.SavedChatItem(role: "tool", text: "3 huecos", tool: "get_diagnostics", isError: false),
                     AssistantModel.SavedChatItem(role: "assistant", text: "La base está poco vista.")]
        try ScanJSON.encoder().encode(items).write(to: AssistantModel.transcriptURL(folder))
    }

    @Test func aChangeInTheSessionKeepsTheConversation() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "scanit-assistant-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try makeFolder("A", root: root)
        try writeTranscript(a)
        let model = AssistantModel()
        model.load(folder: a)
        #expect(model.chat.count == 3)
        #expect(!model.isStale)

        // Otra escala, recorte o cota: antes se borraba todo; ahora se queda, marcado como de antes.
        model.invalidate(folder: a)
        #expect(model.chat.count == 3)
        #expect(model.isStale)
    }

    @Test func switchingSessionsAndBackRestoresTheConversation() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "scanit-assistant-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try makeFolder("A", root: root), b = try makeFolder("B", root: root)
        try writeTranscript(a)
        let model = AssistantModel()
        model.load(folder: a)
        model.invalidate(folder: a)
        model.load(folder: b)
        #expect(model.chat.isEmpty, "la otra sesión no hereda la conversación")
        model.load(folder: a)
        #expect(model.chat.count == 3, "al volver, la conversación sigue ahí")
        #expect(model.isStale, "y sigue marcada como de antes")
        if case .assistant(let text) = model.chat.last?.kind { #expect(text == "La base está poco vista.") } else { Issue.record("falta la respuesta") }
    }
}
