import AppKit
import Foundation
import Observation
import ReconEngine
import ScanCore

/// Estado del diagnóstico y del asistente con LLM de la sesión seleccionada.
///
/// Hay un solo modelo para todas las sesiones, así que cada trabajo largo (diagnóstico, revisión) lleva la sesión
/// para la que se lanzó y un número de generación: si al terminar la sesión en pantalla es otra, o se pidió
/// parar, su resultado se descarta en vez de aparecer en la sesión equivocada.
@MainActor
@Observable
public final class AssistantModel {
    public struct ChatItem: Identifiable {
        public enum Kind {
            case user(String)
            case assistant(String)
            case tool(name: String, summary: String, images: [NSImage], isError: Bool)
            case notice(String)
        }

        public let id = UUID()
        public var kind: Kind
    }

    // MARK: Ajustes (persisten entre sesiones)

    public var provider: ProviderID = ProviderID(rawValue: UserDefaults.standard.string(forKey: "assistantProvider") ?? "") ?? .claude {
        didSet {
            UserDefaults.standard.set(provider.rawValue, forKey: "assistantProvider")
            availableModels = []
            refreshKeyState()
        }
    }
    public var photosAllowed: Bool = UserDefaults.standard.object(forKey: "assistantPhotos") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(photosAllowed, forKey: "assistantPhotos")
            // El permiso vale desde este instante, también para la conversación abierta.
            toolbox?.photosAllowed = photosAllowed
        }
    }
    public var availableModels: [String] = []
    private var modelRevision = 0

    public var model: String {
        get {
            _ = modelRevision
            return UserDefaults.standard.string(forKey: "assistantModel.\(provider.rawValue)") ?? provider.defaultModel ?? ""
        }
        set {
            UserDefaults.standard.set(newValue, forKey: "assistantModel.\(provider.rawValue)")
            modelRevision += 1 // fuerza a la vista a releer
        }
    }

    /// Hay clave guardada para el proveedor elegido. Se guarda aquí: consultarlo al Llavero en cada redibujado
    /// (varias veces por pulsación de tecla) es lento y puede hacer aparecer el diálogo del Llavero a destiempo.
    public private(set) var hasKey = false

    // MARK: Diagnóstico

    public var diagnostics: Diagnostics.Context?
    public var report: DiagnosticsReport?
    public var diagnosticsStep: String?
    public var diagnosticsFolder: URL?

    // MARK: Conversación

    public var running = false
    public var chat: [ChatItem] = []
    public var assistantReport: AssistantReport?
    public var usage = TokenUsage()
    public var cost: Double?
    public var error: String?
    private var session: AssistantSession?
    private var toolbox: AssistantToolbox?
    private var task: Task<Void, Never>?
    /// Cambia cada vez que el estado se reinicia; los trabajos en curso comprueban que sigue siendo la suya.
    private var generation = 0
    /// Marca de la malla sobre la que se calculó el diagnóstico en memoria.
    private var diagnosticsStamp: Date?
    /// Se llama cuando algo guardado en la sesión cambió (p. ej. una cota confirmada) para refrescar la biblioteca.
    public var onSessionChanged: ((SessionFolder) -> Void)?

    public init() {
        refreshKeyState()
    }

    private func refreshKeyState() { hasKey = KeychainStore.exists(provider) }

    private static func meshStamp(_ folder: SessionFolder) -> Date? {
        guard let url = ReconOutputs.objURL(for: folder) else { return nil }
        return try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    /// Carga lo guardado de una sesión (informe de diagnóstico e informe del asistente) sin recalcular.
    /// Al cambiar de sesión se detiene lo que estuviera en marcha para la anterior.
    public func load(folder: SessionFolder) {
        guard diagnosticsFolder != folder.root else { return }
        reset(for: folder)
        report = (try? Data(contentsOf: Diagnostics.reportURL(folder))).flatMap { try? ScanJSON.decoder().decode(DiagnosticsReport.self, from: $0) }
        assistantReport = (try? Data(contentsOf: AssistantSession.reportURL(folder)))
            .flatMap { try? ScanJSON.decoder().decode(AssistantReport.self, from: $0) }
    }

    private func reset(for folder: SessionFolder?) {
        generation += 1
        task?.cancel()
        task = nil
        running = false
        diagnosticsStep = nil
        diagnosticsFolder = folder?.root
        diagnostics = nil
        diagnosticsStamp = nil
        report = nil
        assistantReport = nil
        session = nil
        toolbox = nil
        chat = []
        usage = TokenUsage()
        cost = nil
        error = nil
    }

    /// La malla o los datos de la sesión cambiaron (nueva reconstrucción, otra escala, otra cota): lo calculado ya no vale.
    public func invalidate(folder: SessionFolder) {
        guard diagnosticsFolder == folder.root else { return }
        reset(for: folder)
    }

    /// El diagnóstico en memoria corresponde a la malla actual de la sesión.
    private func diagnosticsAreCurrent(for folder: SessionFolder) -> Bool {
        diagnostics != nil && diagnosticsFolder == folder.root && diagnosticsStamp == Self.meshStamp(folder)
    }

    @discardableResult
    public func runDiagnostics(folder: SessionFolder) async -> Bool {
        guard diagnosticsStep == nil else { return false }
        if diagnosticsFolder != folder.root { reset(for: folder) }
        let mine = generation
        diagnosticsStep = "Preparando…"
        error = nil
        let progress: @Sendable (String) -> Void = { [weak self] step in
            Task { @MainActor in
                guard let self, self.generation == mine, self.diagnosticsStep != nil else { return }
                self.diagnosticsStep = step
            }
        }
        let stamp = Self.meshStamp(folder)
        let result = await Task.detached(priority: .userInitiated) { Result { try Diagnostics.run(folder: folder, progress: progress) } }.value
        // Si mientras tanto se cambió de sesión o se reinició, el resultado no es para lo que hay en pantalla.
        guard generation == mine else { return false }
        diagnosticsStep = nil
        switch result {
        case .success(let context):
            diagnostics = context
            diagnosticsStamp = stamp
            report = context.report
            return true
        case .failure(let failure):
            error = failure.localizedDescription
            return false
        }
    }

    // MARK: Claves y modelos

    public func saveKey(_ key: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do { try KeychainStore.save(trimmed, for: provider) } catch { self.error = error.localizedDescription }
        refreshKeyState()
    }

    public func deleteKey() {
        KeychainStore.delete(provider)
        refreshKeyState()
    }

    public func refreshModels() async {
        let provider = provider // el selector puede cambiar mientras llega la lista
        guard let key = KeychainStore.load(provider) else { error = ProviderError.missingKey(provider).localizedDescription; return }
        do {
            let models = switch provider {
            case .claude: try await ClaudeProvider.listModels(apiKey: key)
            case .openai: try await OpenAIProvider.listModels(apiKey: key)
            case .gemini: try await GeminiProvider.listModels(apiKey: key)
            }
            guard self.provider == provider else { return }
            availableModels = models
            if model.isEmpty, let first = models.first { model = first }
        } catch {
            self.error = error.localizedDescription
        }
    }

    // MARK: Revisión y preguntas

    public var canRun: Bool { !running && hasKey && !model.isEmpty }

    /// Por qué no se puede lanzar la revisión (para decírselo al usuario en vez de un botón gris sin explicación).
    public var blockedReason: String? {
        if !hasKey { return "Guarda primero la clave de \(provider.displayName)." }
        if model.isEmpty { return "Elige un modelo (botón Listar)." }
        return nil
    }

    public func review(folder: SessionFolder) {
        guard !running else { return }
        // Proveedor, modelo y clave se fijan AHORA, antes de cualquier espera: si el selector cambia durante el
        // diagnóstico, la clave de un proveedor no puede acabar enviada a otro.
        let provider = provider, model = model, photosAllowed = photosAllowed
        guard let key = KeychainStore.load(provider) else { error = ProviderError.missingKey(provider).localizedDescription; return }
        if diagnosticsFolder != folder.root { reset(for: folder) }
        let mine = generation
        running = true
        error = nil
        chat = [ChatItem(kind: .notice("Revisión con \(provider.displayName) · \(model)\(photosAllowed ? " · fotos permitidas" : " · sin fotos"))"))]
        task = Task { [weak self] in
            guard let self else { return }
            defer { if self.generation == mine { self.running = false } }
            if !self.diagnosticsAreCurrent(for: folder) {
                self.diagnostics = nil
                guard await self.runDiagnostics(folder: folder), self.generation == mine else { return }
            }
            guard let context = self.diagnostics, !Task.isCancelled else { return }
            let llm: any LLMProvider = switch provider {
            case .claude: ClaudeProvider(apiKey: key, model: model)
            case .openai: OpenAIProvider(apiKey: key, model: model)
            case .gemini: GeminiProvider(apiKey: key, model: model)
            }
            let toolbox = AssistantToolbox(context: context, photosAllowed: self.photosAllowed)
            let session = AssistantSession(provider: llm, toolbox: toolbox)
            self.toolbox = toolbox
            self.session = session
            do {
                let result = try await session.review(onEvent: self.handler(mine))
                guard self.generation == mine else { return }
                self.assistantReport = result
                if result == nil { self.chat.append(ChatItem(kind: .notice("El asistente no entregó el informe estructurado."))) }
            } catch is CancellationError {
                if self.generation == mine { self.chat.append(ChatItem(kind: .notice("Revisión detenida."))) }
            } catch {
                guard self.generation == mine else { return }
                self.error = Task.isCancelled ? nil : error.localizedDescription
                if Task.isCancelled { self.chat.append(ChatItem(kind: .notice("Revisión detenida."))) }
            }
        }
    }

    /// Se puede preguntar: hay conversación abierta y no hay un turno en marcha.
    public var canAsk: Bool { session != nil && !running }

    public func ask(_ question: String) {
        guard let session, !running, !question.isEmpty else { return }
        let mine = generation
        running = true
        chat.append(ChatItem(kind: .user(question)))
        task = Task { [weak self] in
            guard let self else { return }
            defer { if self.generation == mine { self.running = false } }
            do {
                try await session.ask(question, onEvent: self.handler(mine))
            } catch {
                guard self.generation == mine, !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
        }
    }

    /// Detiene la revisión o la pregunta en curso (la petición al proveedor se cancela: deja de gastar).
    public func stop() {
        guard running else { return }
        task?.cancel()
        task = nil
        running = false
        diagnosticsStep = nil
        // La conversación puede haber quedado a medias: hay que empezar otra revisión para seguir preguntando.
        session = nil
        toolbox = nil
        generation += 1
        chat.append(ChatItem(kind: .notice("Detenido. Lanza otra revisión para seguir.")))
    }

    private func handler(_ mine: Int) -> @Sendable (AssistantSession.Event) -> Void {
        { [weak self] event in
            Task { @MainActor in
                guard let self, self.generation == mine else { return }
                self.apply(event)
            }
        }
    }

    private func apply(_ event: AssistantSession.Event) {
        switch event {
        case .text(let t):
            chat.append(ChatItem(kind: .assistant(t)))
        case .toolCall:
            break
        case .toolResult(let name, let summary, let images, let isError):
            chat.append(ChatItem(kind: .tool(name: name, summary: summary, images: images.compactMap { NSImage(data: $0) }, isError: isError)))
        case .usage(let u, let c):
            usage = u
            cost = c
        case .stopped(let reason):
            switch reason {
            case .refusal(let why): chat.append(ChatItem(kind: .notice("El proveedor rechazó la petición: \(why ?? "sin explicación").")))
            case .maxTokens: chat.append(ChatItem(kind: .notice("Respuesta cortada por el límite de tokens.")))
            case .other(let m): chat.append(ChatItem(kind: .notice("Fin: \(m)")))
            default: break
            }
        case .finished(let report):
            if let report { assistantReport = report }
        }
    }

    // MARK: Propuestas de cotas

    public func confirm(_ proposal: DimensionMatchProposal, folder: SessionFolder) async {
        // Solo con el diagnóstico de ESTA sesión y de su malla actual: los puntos se guardan en sus coordenadas.
        guard let context = diagnostics, diagnosticsFolder == folder.root, context.folder == folder,
              diagnosticsStamp == Self.meshStamp(folder) else {
            error = "El diagnóstico ya no corresponde a la malla actual: genera el diagnóstico de nuevo."
            return
        }
        do {
            try DimensionMatcher.apply(proposal, context: context)
            assistantReport?.dimensionProposals.removeAll { $0 == proposal }
            // La propuesta confirmada no debe reaparecer al volver a abrir la sesión.
            if let report = assistantReport {
                try? ScanJSON.encoder().encode(report).write(to: AssistantSession.reportURL(folder), options: .atomic)
            }
            onSessionChanged?(folder)
            diagnosticsStep = nil
            await runDiagnostics(folder: folder)
        } catch {
            self.error = error.localizedDescription
        }
    }
}
