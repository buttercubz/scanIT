import AppKit
import Foundation
import Observation
import ReconEngine
import ScanCore

/// Diagnosis of each scan and what the AI connected over MCP does in it.
///
/// The AI works in another process (`MCPServer`) and leaves in the scan folder what it is doing, the changes, the model
/// draft and what needs checking; here it is read as soon as it changes, without reloading anything. The app does not talk
/// to any provider or store keys.
@MainActor
@Observable
public final class AIModel {
    // MARK: Diagnosis

    struct FolderState {
        var report: DiagnosticsReport?
        var step: String?
        var error: String?
        /// The session data changed after the diagnosis on screen.
        var stale = false
    }
    private var states: [URL: FolderState] = [:]
    /// Session on screen.
    public private(set) var folder: SessionFolder?
    private var current: FolderState { folder.flatMap { states[$0.root] } ?? FolderState() }

    public var report: DiagnosticsReport? { current.report }
    public var diagnosticsStep: String? { current.step }
    public var diagnosticsIsStale: Bool { current.stale }
    public var error: String? { current.error }

    // MARK: AI

    /// What it is doing (nil if no AI has touched this scan).
    public private(set) var activity: AIActivity?
    /// An AI is working on this scan right now.
    public private(set) var isLive = false
    /// Image it is looking at.
    public private(set) var lookImage: NSImage?
    @ObservationIgnored private var lookImageName: String?
    /// Changes to the part, from oldest to newest.
    public private(set) var edits: [AssistantEdit] = []
    /// Moments of the part that can be viewed: the scan, the model drafts and the changes.
    public private(set) var steps: [EvolutionStep] = []
    /// What it left noted for review.
    public private(set) var notes: AIReport?
    /// Exact version being printed, with its dimensions.
    public private(set) var exact: ExactModel?
    /// Date of the model draft (it changes while the AI draws or fits it).
    public private(set) var draftStamp: Date?
    public private(set) var measuresBusy = false

    /// Dates of the files already read.
    @ObservationIgnored private var stamps: [Date?] = []

    /// The part changed (by undoing or correcting a measurement from the app): the STL and the viewer must be redone.
    @ObservationIgnored public var onModelEdited: ((SessionFolder) -> Void)?

    public init() {}

    /// Shows a session.
    public func load(folder: SessionFolder) {
        guard self.folder != folder else { return }
        self.folder = folder
        if states[folder.root] == nil {
            states[folder.root] = FolderState(report: (try? Data(contentsOf: Diagnostics.reportURL(folder)))
                .flatMap { try? ScanJSON.decoder().decode(DiagnosticsReport.self, from: $0) })
        }
        (stamps, lookImage, lookImageName) = ([], nil, nil)
        poll()
    }

    private static func date(_ url: URL) -> Date? {
        // Without cache: `URL` remembers the values it already read.
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    /// Checks whether the AI has done anything since last time. It costs a few date queries: it is called several times per
    /// second.
    public func poll() {
        guard let folder else { return }
        let draft = ExactModel.directory(folder).appending(path: "\(ExactModel.draftID).mesh")
        let now = [AIActivity.url(folder), AssistantEditLog.url(folder), AIReport.url(folder), folder.manifestURL, draft, Evolution.draftsURL(folder)].map(Self.date)
        if now != stamps {
            let old = stamps.count == now.count ? stamps : [Date?](repeating: .distantPast, count: now.count)
            stamps = now
            if old[0] != now[0] { readActivity(folder) }
            if old[1] != now[1] { edits = AssistantEditLog.load(folder) }
            if old[2] != now[2] { notes = AIReport.load(folder) }
            if old[3] != now[3] {
                let id = (try? folder.readManifest())?.printPrep?.exactModel
                let version = id.flatMap { try? ModelWorkshop.current($0, folder: folder) }
                if exact != version { exact = version }
            }
            if draftStamp != now[4] { draftStamp = now[4] }
            if old[1] != now[1] || old[5] != now[5] { steps = Evolution.steps(folder, edits: edits) }
        }
        let live = activity?.isLive() ?? false
        if live != isLive { isLive = live }
    }

    private func readActivity(_ folder: SessionFolder) {
        activity = AIActivity.load(folder)
        guard let name = activity?.steps.last(where: { $0.image != nil })?.image, name != lookImageName else { return }
        lookImageName = name
        lookImage = NSImage(contentsOf: AIActivity.imagesDirectory(folder).appending(path: name))
    }

    /// Reads the changes again (the app itself made them).
    public func reload() { stamps = []; poll() }

    /// What to look at before printing: what the AI said and what the model takes for granted.
    public var toReview: [AIFinding] {
        let assumed = (exact?.model?.assumedParts ?? []).filter { a in notes?.findings.contains { $0.title.localizedCaseInsensitiveContains(a) } != true }
        return (notes?.findings ?? []) + assumed.map { AIFinding(severity: "info", title: "Assumed, not visible in the photos: \($0)", recommendation: "Check it on the real part", at: nil) }
    }

    // MARK: Changes

    /// How many changes are undone when going back to how the part was after `id` ("E0": before all of them).
    public func editsAfter(_ id: String) -> [AssistantEdit] {
        let start = id == "E0" ? 0 : (edits.firstIndex { $0.id == id }.map { $0 + 1 } ?? edits.count)
        return edits[start...].filter { !$0.undone }
    }

    /// Returns to how the part was right after `id`.
    public func goBack(to id: String) {
        guard let folder, let first = editsAfter(id).first else { return }
        do {
            _ = try AssistantEditLog.undo(first.id, folder: folder)
            reload()
            onModelEdited?(folder)
        } catch { states[folder.root, default: FolderState()].error = error.localizedDescription }
    }

    /// Corrects part measurements by hand (produces a new version and can be undone).
    public func setMeasures(_ changes: [String: Double]) async -> String? {
        guard let folder, !measuresBusy else { return nil }
        measuresBusy = true
        defer { measuresBusy = false }
        let result = await Task.detached(priority: .userInitiated) { Result { _ = try ModelWorkshop.setMeasures(changes, folder: folder) } }.value
        reload()
        if case .failure(let error) = result { return error.localizedDescription }
        onModelEdited?(folder)
        return nil
    }

    // MARK: Diagnosis

    /// The session data changed (another scale, crop, dimension or mesh): the diagnosis on screen is marked as outdated.
    public func invalidate(folder: SessionFolder) {
        if states[folder.root]?.report != nil { states[folder.root]?.stale = true }
        if folder == self.folder { reload() }
    }

    @discardableResult
    public func runDiagnostics(folder: SessionFolder) async -> Bool {
        let key = folder.root
        guard states[key]?.step == nil else { return false }
        states[key, default: FolderState()].step = "Preparing…"
        states[key]?.error = nil
        let progress: @Sendable (String) -> Void = { [weak self] step in
            Task { @MainActor in if self?.states[key]?.step != nil { self?.states[key]?.step = step } }
        }
        let result = await Task.detached(priority: .userInitiated) { Result { try Diagnostics.run(folder: folder, progress: progress).report } }.value
        states[key]?.step = nil
        switch result {
        case .success(let report):
            states[key]?.report = report
            states[key]?.stale = false
            return true
        case .failure(let failure):
            states[key]?.error = failure.localizedDescription
            return false
        }
    }
}
