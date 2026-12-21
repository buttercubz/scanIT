import AppKit
import Foundation
import Observation
import ReconEngine
import ScanCore

/// Diagnóstico de cada escaneo y lo que hace en él la IA conectada por MCP.
///
/// La IA trabaja en otro proceso (`MCPServer`) y deja en la carpeta del escaneo qué hace, los cambios, el borrador del modelo y
/// lo que hay que revisar; aquí se lee en cuanto cambia, sin recargar nada. La app no habla con ningún proveedor ni guarda claves.
@MainActor
@Observable
public final class AIModel {
    // MARK: Diagnóstico

    struct FolderState {
        var report: DiagnosticsReport?
        var step: String?
        var error: String?
        /// Los datos de la sesión cambiaron después del diagnóstico que se ve.
        var stale = false
    }
    private var states: [URL: FolderState] = [:]
    /// Sesión en pantalla.
    public private(set) var folder: SessionFolder?
    private var current: FolderState { folder.flatMap { states[$0.root] } ?? FolderState() }

    public var report: DiagnosticsReport? { current.report }
    public var diagnosticsStep: String? { current.step }
    public var diagnosticsIsStale: Bool { current.stale }
    public var error: String? { current.error }

    // MARK: IA

    /// Lo que va haciendo (nil si ninguna IA ha tocado este escaneo).
    public private(set) var activity: AIActivity?
    /// Hay una IA trabajando en este escaneo ahora mismo.
    public private(set) var isLive = false
    /// Imagen que está mirando.
    public private(set) var lookImage: NSImage?
    @ObservationIgnored private var lookImageName: String?
    /// Cambios de la pieza, del más antiguo al más nuevo.
    public private(set) var edits: [AssistantEdit] = []
    /// Momentos de la pieza que se pueden ver: el escaneo, los borradores del modelo y los cambios.
    public private(set) var steps: [EvolutionStep] = []
    /// Lo que dejó dicho para revisar.
    public private(set) var notes: AIReport?
    /// Versión exacta que se imprime, con sus medidas.
    public private(set) var exact: ExactModel?
    /// Fecha del borrador del modelo (cambia mientras la IA lo dibuja o lo ajusta).
    public private(set) var draftStamp: Date?
    public private(set) var measuresBusy = false

    /// Fechas de los archivos ya leídos.
    @ObservationIgnored private var stamps: [Date?] = []

    /// La pieza cambió (al deshacer o corregir una medida desde la app): hay que rehacer el STL y el visor.
    @ObservationIgnored public var onModelEdited: ((SessionFolder) -> Void)?

    public init() {}

    /// Muestra una sesión.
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
        // Sin caché: `URL` recuerda los valores que ya leyó.
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    /// Mira si la IA hizo algo desde la última vez. Cuesta unas consultas de fecha: se llama varias veces por segundo.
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

    /// Vuelve a leer los cambios (los hizo la propia app).
    public func reload() { stamps = []; poll() }

    /// Lo que hay que mirar antes de imprimir: lo que dijo la IA y lo que el modelo da por supuesto.
    public var toReview: [AIFinding] {
        let assumed = (exact?.model?.assumedParts ?? []).filter { a in notes?.findings.contains { $0.title.localizedCaseInsensitiveContains(a) } != true }
        return (notes?.findings ?? []) + assumed.map { AIFinding(severity: "info", title: "Supuesto, no se ve en las fotos: \($0)", recommendation: "Compruébalo en la pieza real", at: nil) }
    }

    // MARK: Cambios

    /// Cuántos cambios se deshacen al volver a como quedó la pieza tras `id` ("E0": antes de todos).
    public func editsAfter(_ id: String) -> [AssistantEdit] {
        let start = id == "E0" ? 0 : (edits.firstIndex { $0.id == id }.map { $0 + 1 } ?? edits.count)
        return edits[start...].filter { !$0.undone }
    }

    /// Vuelve a como estaba la pieza justo después de `id`.
    public func goBack(to id: String) {
        guard let folder, let first = editsAfter(id).first else { return }
        do {
            _ = try AssistantEditLog.undo(first.id, folder: folder)
            reload()
            onModelEdited?(folder)
        } catch { states[folder.root, default: FolderState()].error = error.localizedDescription }
    }

    /// Corrige medidas de la pieza a mano (sale una versión nueva y se puede deshacer).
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

    // MARK: Diagnóstico

    /// Los datos de la sesión cambiaron (otra escala, recorte, cota o malla): el diagnóstico que se ve se marca como de antes.
    public func invalidate(folder: SessionFolder) {
        if states[folder.root]?.report != nil { states[folder.root]?.stale = true }
        if folder == self.folder { reload() }
    }

    @discardableResult
    public func runDiagnostics(folder: SessionFolder) async -> Bool {
        let key = folder.root
        guard states[key]?.step == nil else { return false }
        states[key, default: FolderState()].step = "Preparando…"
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
