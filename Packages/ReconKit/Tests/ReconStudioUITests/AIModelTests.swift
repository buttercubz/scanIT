import Foundation
import ReconEngine
import ScanCore
import Testing
@testable import ReconStudioUI

/// The app shows what the connected AI (another process) does by reading what it leaves in the folder, without reloading.
@MainActor
@Suite("AI panel")
struct AIModelTests {
    func makeFolder(_ name: String, root: URL) throws -> SessionFolder {
        let folder = try SessionFolder.create(at: root.appending(path: name, directoryHint: .isDirectory), manifest: SessionManifest(name: name, captureMode: .heif48))
        try FileManager.default.createDirectory(at: folder.exportsDirectory, withIntermediateDirectories: true)
        return folder
    }

    @Test func whatTheAIDoesShowsUpWithoutReloading() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "scanit-ai-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try makeFolder("A", root: root), b = try makeFolder("B", root: root)
        let model = AIModel(), recorder = AIActivityRecorder()
        recorder.client = "claude-code"
        model.load(folder: a)
        #expect(model.activity == nil && !model.isLive && model.edits.isEmpty && model.toReview.isEmpty)

        let step = recorder.begin(a, tool: "fit_model", args: ["reason": "dimensions by eye"])
        model.poll()
        #expect(model.isLive && model.activity?.clientName == "Claude" && model.activity?.steps.last?.finishedAt == nil)
        recorder.progress(a, step, "Round 3: error 0.21 mm")
        try await Task.sleep(for: .milliseconds(20))
        model.poll()
        #expect(model.activity?.steps.last?.detail == "Round 3: error 0.21 mm")
        recorder.end(a, step, parts: [.text("Fitted in 3 s\nmore text")], failed: false, look: nil, outcome: "Matches to 0.18 mm")
        let report = AIReport(author: "Claude", date: Date(), summary: "Done.", findings: [AIFinding(severity: "warning", title: "Assumed base", recommendation: "Measure it")], recapturePlan: [])
        try ScanJSON.encoder().encode(report).write(to: AIReport.url(a))
        try await Task.sleep(for: .milliseconds(20))
        model.poll()
        #expect(model.activity?.steps.last?.detail == "Matches to 0.18 mm" && model.toReview.map(\.title) == ["Assumed base"])

        // Another session inherits nothing; on returning, it is still there.
        model.load(folder: b)
        #expect(model.activity == nil && model.notes == nil && !model.isLive)
        model.load(folder: a)
        #expect(model.activity?.steps.count == 1 && model.notes?.summary == "Done.")
    }

    /// The walk through the moments of the part: forward, back, what is compared with what and what happens on reaching the
    /// end.
    @Test func theEvolutionPlayerStepsThroughWhatWasKept() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "scanit-evo-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try makeFolder("A", root: root), shelf = folder.exportsDirectory.appending(path: "ai_history")
        try FileManager.default.createDirectory(at: shelf, withIntermediateDirectories: true)
        for id in ["E0", "D1", "D2"] { try Data().write(to: shelf.appending(path: "\(id).mesh")) }
        let day = Date(timeIntervalSince1970: 1_800_000_000)
        try ScanJSON.encoder().encode([1, 2, 3].map { EvolutionStep(id: "D\($0)", date: day.addingTimeInterval(Double($0)), title: "Step \($0)", author: "Claude", tool: "edit_model", photoError: 0.3 - 0.05 * Double($0)) })
            .write(to: Evolution.draftsURL(folder))
        let studio = StudioModel(sessionsRoot: root)
        studio.select(try #require(studio.sessions.first?.id))
        studio.ai.reload()
        #expect(studio.evolutionSteps.map(\.id) == ["E0", "D1", "D2"]) // D3 did not keep its shape: it is not offered
        #expect(studio.stagePreview == nil)

        studio.showEvolution()
        #expect(studio.evolution?.playing == true && studio.stagePreview?.source == .history("E0"))
        studio.evolution?.mode = .change
        #expect(studio.stagePreview?.source == .history("E0")) // the first one has nothing to compare with
        studio.moveEvolution(1)
        studio.moveEvolution(1)
        #expect(studio.stagePreview?.source == .change(from: "D1", to: "D2") && studio.evolution?.playing == false)
        studio.evolution?.mode = .total
        #expect(studio.stagePreview?.source == .change(from: "E0", to: "D2"))
        studio.moveEvolution(5)
        #expect(studio.evolution?.step == "D2")
        #expect(EvolutionBar.detail(studio.evolutionSteps, 2).contains("0.25 → 0.20 mm") || EvolutionBar.detail(studio.evolutionSteps, 2).contains("0,25 → 0,20 mm"))
        studio.evolution = nil
        #expect(studio.stagePreview == nil)
    }

    @Test func goingBackCountsWhatIsUndone() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "scanit-ai-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try makeFolder("A", root: root)
        func edit(_ id: String, undone: Bool) -> [String: Any] {
            ["id": id, "date": "2026-12-21T05:00:00.000Z", "tool": "edit_mesh", "title": "Change \(id)", "reason": "", "touchedSilhouette": false, "undone": undone]
        }
        try JSONSerialization.data(withJSONObject: [edit("E1", undone: false), edit("E2", undone: true), edit("E3", undone: false)]).write(to: AssistantEditLog.url(folder))
        let model = AIModel()
        model.load(folder: folder)
        #expect(model.edits.count == 3)
        #expect(model.editsAfter("E0").map(\.id) == ["E1", "E3"] && model.editsAfter("E1").map(\.id) == ["E3"] && model.editsAfter("E3").isEmpty)
    }
}
