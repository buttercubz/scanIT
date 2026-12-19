import AppKit
import Foundation
import Observation
import ReconEngine
import ScanCore

/// Estado del diagnóstico y del asistente con LLM, por sesión.
///
/// Cada sesión tiene el suyo (`FolderState`). Cambiar de sesión lo aparca, no lo borra: una revisión en marcha sigue,
/// lo que diga se anota en su sesión y se ve al volver. Si los datos de la sesión cambian (escala, recorte, cotas,
/// malla), lo calculado no se tira: se marca como de antes (`isStale`) y la próxima revisión recalcula. Antes, ambas
/// cosas borraban la conversación y cortaban la revisión a medias, con los tokens ya gastados.
@MainActor
@Observable
public final class AssistantModel {
    public struct ChatItem: Identifiable {
        public enum Kind {
            case user(String)
            case assistant(String)
            /// Resumen del razonamiento del modelo.
            case thinking(String)
            case tool(name: String, summary: String, images: [NSImage], isError: Bool)
            case notice(String)
        }

        public let id = UUID()
        public var kind: Kind
        /// Paso de herramienta en marcha (se ve con su indicador hasta que llega el resultado).
        public var running = false
        /// Argumentos con los que se llamó la herramienta (JSON), para enseñar qué pidió el modelo.
        public var arguments: String?

        public init(kind: Kind, running: Bool = false, arguments: String? = nil) {
            self.kind = kind
            self.running = running
            self.arguments = arguments
        }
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
            // El permiso vale desde este instante, también para las conversaciones abiertas.
            for key in states.keys { states[key]?.toolbox?.photosAllowed = photosAllowed }
        }
    }
    /// El asistente puede reparar la pieza por su cuenta (preparación para imprimir, recorte, restos de hoja; nunca la
    /// reconstrucción y todo se puede deshacer). Sin permiso solo propone.
    public var editsAllowed: Bool = UserDefaults.standard.object(forKey: "assistantEdits") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(editsAllowed, forKey: "assistantEdits")
            for key in states.keys { states[key]?.toolbox?.editsAllowed = editsAllowed }
        }
    }
    /// Procesamiento con IA: al terminar el proceso automático, el asistente deja la pieza lo mejor posible (aplica y
    /// comprueba arreglos). Apagado: el proceso es solo el determinista, sin coste ni conexión.
    public var improveAfterProcessing: Bool = UserDefaults.standard.object(forKey: "assistantImproveAfterProcessing") as? Bool ?? false {
        didSet { UserDefaults.standard.set(improveAfterProcessing, forKey: "assistantImproveAfterProcessing") }
    }
    public var availableModels: [String] = []
    private var modelRevision = 0
    /// Cambios del asistente en la sesión en pantalla (se relee al terminar cada turno y al deshacer).
    public private(set) var edits: [AssistantEdit] = []
    private var editsFolder: URL?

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

    // MARK: Estado por sesión

    struct FolderState {
        var diagnostics: Diagnostics.Context?
        /// Marca de la malla sobre la que se calculó `diagnostics` (nil: hay que recalcular).
        var diagnosticsStamp: Date?
        var report: DiagnosticsReport?
        var diagnosticsStep: String?
        var chat: [ChatItem] = []
        var assistantReport: AssistantReport?
        var usage = TokenUsage()
        var cost: Double?
        var error: String?
        var session: AssistantSession?
        var toolbox: AssistantToolbox?
        var task: Task<Void, Never>?
        var running = false
        /// Identifica el trabajo en marcha: lo que llegue de uno anterior (parado o sustituido) se descarta.
        var token = UUID()
        /// Los datos de la sesión cambiaron después de la revisión / del diagnóstico que se ve.
        var reviewStale = false
        var diagnosticsStale = false
        /// Propuestas del asistente que el usuario ya aplicó.
        var appliedActions: Set<String> = []
        /// Cambios del asistente ya comunicados a la app (para no rehacer el STL dos veces).
        var editsReported = 0
    }

    private var states: [URL: FolderState] = [:]
    /// Sesiones vistas, la más reciente al final (para soltar lo pesado de las viejas).
    private var recent: [URL] = []
    /// Sesión en pantalla.
    public private(set) var diagnosticsFolder: URL?
    private var globalError: String?

    private var current: FolderState { diagnosticsFolder.flatMap { states[$0] } ?? FolderState() }

    private func mutate(_ key: URL, _ body: (inout FolderState) -> Void) {
        var state = states[key] ?? FolderState()
        body(&state)
        states[key] = state
    }

    public var diagnostics: Diagnostics.Context? { current.diagnostics }
    public var report: DiagnosticsReport? { current.report }
    public var diagnosticsStep: String? { current.diagnosticsStep }
    public var running: Bool { current.running }
    public var chat: [ChatItem] { current.chat }
    public var assistantReport: AssistantReport? { current.assistantReport }
    public var usage: TokenUsage { current.usage }
    public var cost: Double? { current.cost }
    /// La revisión que se ve se hizo con datos que ya cambiaron.
    public var isStale: Bool { current.reviewStale }
    /// El diagnóstico que se ve se calculó con datos que ya cambiaron.
    public var diagnosticsIsStale: Bool { current.diagnosticsStale }
    public var error: String? {
        get { current.error ?? globalError }
        set {
            if let key = diagnosticsFolder { mutate(key) { $0.error = newValue } } else { globalError = newValue }
        }
    }

    /// Se llama cuando algo guardado en la sesión cambió (p. ej. una cota confirmada) para refrescar la biblioteca.
    public var onSessionChanged: ((SessionFolder) -> Void)?
    /// La app aplica un cambio propuesto por el asistente.
    public var onApplyAction: ((ProposedAction, SessionFolder) -> Void)?
    /// El asistente cambió la pieza (o se deshizo un cambio suyo): la app rehace el STL y el visor.
    public var onModelEdited: ((SessionFolder) -> Void)?

    /// Relee los cambios del asistente de una sesión.
    public func loadEdits(folder: SessionFolder) {
        editsFolder = folder.root
        edits = AssistantEditLog.load(folder)
    }

    /// Deshace un cambio del asistente desde la interfaz.
    public func undo(_ edit: AssistantEdit, folder: SessionFolder) {
        do {
            guard try AssistantEditLog.undo(edit.id, folder: folder) != nil else { return }
            mutate(folder.root) { $0.chat.append(ChatItem(kind: .notice("Deshecho: \(edit.title)"))) }
            loadEdits(folder: folder)
            onModelEdited?(folder)
            saveTranscript(folder.root)
        } catch {
            self.error = error.localizedDescription
        }
    }

    public func isApplied(_ action: ProposedAction) -> Bool { current.appliedActions.contains(action.id) }

    /// El contexto de la sesión tal como se le manda al modelo (necesita el diagnóstico calculado).
    public var contextPreview: String? { current.diagnostics.map { AssistantToolbox.sessionBrief($0) } }

    public func apply(_ action: ProposedAction, folder: SessionFolder) {
        mutate(folder.root) { state in
            state.appliedActions.insert(action.id)
            state.chat.append(ChatItem(kind: .notice("Aplicado: \(action.title)")))
        }
        onApplyAction?(action, folder)
        saveTranscript(folder.root)
    }

    public init() {
        refreshKeyState()
    }

    private func refreshKeyState() { hasKey = KeychainStore.exists(provider) }

    private static func meshStamp(_ folder: SessionFolder) -> Date? {
        guard let url = ReconOutputs.objURL(for: folder) else { return nil }
        return try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    private static func decode<T: Decodable>(_ type: T.Type, _ url: URL) -> T? {
        (try? Data(contentsOf: url)).flatMap { try? ScanJSON.decoder().decode(T.self, from: $0) }
    }

    /// Muestra una sesión: lo que ya tenía en memoria (aunque haya una revisión en marcha) o lo guardado en disco.
    public func load(folder: SessionFolder) {
        let key = folder.root
        guard diagnosticsFolder != key else { return }
        if let previous = diagnosticsFolder { saveTranscript(previous) }
        diagnosticsFolder = key
        loadEdits(folder: folder)
        globalError = nil
        recent.removeAll { $0 == key }
        recent.append(key)
        if states[key] == nil {
            var state = FolderState()
            state.report = Self.decode(DiagnosticsReport.self, Diagnostics.reportURL(folder))
            state.assistantReport = Self.decode(AssistantReport.self, AssistantSession.reportURL(folder))
            state.chat = Self.loadTranscript(folder)
            states[key] = state
        }
        trimMemory()
    }

    /// Lo pesado (malla del diagnóstico, conversación con el proveedor) se suelta de las sesiones que no se ven y no
    /// tienen nada en marcha, salvo las tres más recientes. La conversación escrita y los informes se quedan.
    private func trimMemory() {
        let keep = Set(recent.suffix(3))
        for key in states.keys where !keep.contains(key) && key != diagnosticsFolder && states[key]?.running != true {
            mutate(key) { $0.diagnostics = nil; $0.diagnosticsStamp = nil; $0.session = nil; $0.toolbox = nil }
        }
    }

    /// Los datos de la sesión cambiaron (otra escala, recorte, cota o malla): lo que se ve se marca como de antes y
    /// la próxima revisión recalcula el diagnóstico. No se borra nada ni se corta lo que esté en marcha.
    public func invalidate(folder: SessionFolder) {
        guard states[folder.root] != nil else { return }
        mutate(folder.root) { state in
            state.diagnosticsStamp = nil
            if state.report != nil { state.diagnosticsStale = true }
            if state.assistantReport != nil || !state.chat.isEmpty { state.reviewStale = true }
        }
    }

    /// El diagnóstico en memoria corresponde a la malla y los datos actuales de la sesión.
    private func diagnosticsAreCurrent(for folder: SessionFolder) -> Bool {
        guard let state = states[folder.root], state.diagnostics != nil, let stamp = state.diagnosticsStamp else { return false }
        return stamp == Self.meshStamp(folder)
    }

    @discardableResult
    public func runDiagnostics(folder: SessionFolder) async -> Bool {
        await computeDiagnostics(folder: folder) != nil
    }

    private func computeDiagnostics(folder: SessionFolder) async -> Diagnostics.Context? {
        let key = folder.root
        guard states[key]?.diagnosticsStep == nil else { return nil }
        mutate(key) { $0.diagnosticsStep = "Preparando…"; $0.error = nil }
        let progress: @Sendable (String) -> Void = { [weak self] step in
            Task { @MainActor in
                guard let self, self.states[key]?.diagnosticsStep != nil else { return }
                self.mutate(key) { $0.diagnosticsStep = step }
            }
        }
        let stamp = Self.meshStamp(folder)
        let result = await Task.detached(priority: .userInitiated) { Result { try Diagnostics.run(folder: folder, progress: progress) } }.value
        // Si se paró mientras tanto, el resultado no se usa.
        guard states[key]?.diagnosticsStep != nil else { return nil }
        switch result {
        case .success(let context):
            mutate(key) { state in
                state.diagnosticsStep = nil
                state.diagnostics = context
                state.diagnosticsStamp = stamp
                state.report = context.report
                state.diagnosticsStale = false
            }
            return context
        case .failure(let failure):
            mutate(key) { $0.diagnosticsStep = nil; $0.error = failure.localizedDescription }
            return nil
        }
    }

    // MARK: Conversación guardada

    /// La conversación (sin imágenes) se guarda en la sesión: sobrevive a cambiar de sesión y a cerrar la app.
    struct SavedChatItem: Codable {
        var role: String
        var text: String
        var tool: String?
        var isError: Bool?
        var arguments: String?
    }

    static func transcriptURL(_ folder: SessionFolder) -> URL { folder.exportsDirectory.appending(path: "assistant_chat.json") }

    private func saveTranscript(_ key: URL) {
        guard let chat = states[key]?.chat, !chat.isEmpty else { return }
        let items: [SavedChatItem] = chat.map { item in
            switch item.kind {
            case .user(let t): SavedChatItem(role: "user", text: t)
            case .assistant(let t): SavedChatItem(role: "assistant", text: t)
            case .thinking(let t): SavedChatItem(role: "thinking", text: t)
            case .notice(let t): SavedChatItem(role: "notice", text: t)
            case .tool(let name, let summary, _, let isError):
                SavedChatItem(role: "tool", text: summary, tool: name, isError: isError, arguments: item.arguments)
            }
        }
        let folder = SessionFolder(root: key)
        try? FileManager.default.createDirectory(at: folder.exportsDirectory, withIntermediateDirectories: true)
        try? ScanJSON.encoder().encode(items).write(to: Self.transcriptURL(folder), options: .atomic)
    }

    static func loadTranscript(_ folder: SessionFolder) -> [ChatItem] {
        guard let items = decode([SavedChatItem].self, transcriptURL(folder)) else { return [] }
        return items.map { item in
            switch item.role {
            case "user": ChatItem(kind: .user(item.text))
            case "assistant": ChatItem(kind: .assistant(item.text))
            case "thinking": ChatItem(kind: .thinking(item.text))
            case "tool": ChatItem(kind: .tool(name: item.tool ?? "", summary: item.text, images: [], isError: item.isError ?? false),
                                  arguments: item.arguments)
            default: ChatItem(kind: .notice(item.text))
            }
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

    /// Hay una revisión o mejora en marcha para esa sesión.
    public func isRunning(_ folder: SessionFolder) -> Bool { states[folder.root]?.running == true }

    public func review(folder: SessionFolder, goal: AssistantSession.Goal = .review) {
        let key = folder.root
        guard states[key]?.running != true else { return }
        // Proveedor, modelo y clave se fijan AHORA, antes de cualquier espera: si el selector cambia durante el
        // diagnóstico, la clave de un proveedor no puede acabar enviada a otro.
        let provider = provider, model = model, photosAllowed = photosAllowed
        guard let apiKey = KeychainStore.load(provider) else { error = ProviderError.missingKey(provider).localizedDescription; return }
        let mine = UUID()
        mutate(key) { state in
            state.task?.cancel()
            state.token = mine
            state.running = true
            state.error = nil
            state.reviewStale = false
            state.session = nil
            state.toolbox = nil
            state.editsReported = 0
            state.usage = TokenUsage()
            state.cost = nil
            state.chat = [ChatItem(kind: .notice("\(goal == .improve ? "Mejora con IA" : "Revisión") con \(provider.displayName) · \(model)\(photosAllowed ? " · fotos permitidas" : " · sin fotos")"))]
        }
        let task = Task { [weak self] in
            guard let self else { return }
            defer { self.finish(key, token: mine) }
            var context = self.diagnosticsAreCurrent(for: folder) ? self.states[key]?.diagnostics : nil
            if context == nil { context = await self.computeDiagnostics(folder: folder) }
            guard let context, self.states[key]?.token == mine, !Task.isCancelled else { return }
            let llm: any LLMProvider = switch provider {
            case .claude: ClaudeProvider(apiKey: apiKey, model: model)
            case .openai: OpenAIProvider(apiKey: apiKey, model: model)
            case .gemini: GeminiProvider(apiKey: apiKey, model: model)
            }
            // Mejorar con IA lleva implícito el permiso de cambiar la pieza (para eso se eligió).
            let toolbox = AssistantToolbox(context: context, photosAllowed: self.photosAllowed,
                                           editsAllowed: goal == .improve || self.editsAllowed)
            let session = AssistantSession(provider: llm, toolbox: toolbox)
            self.mutate(key) { $0.toolbox = toolbox; $0.session = session }
            do {
                let result = try await session.review(goal: goal, onEvent: self.handler(key, mine))
                guard self.states[key]?.token == mine else { return }
                self.mutate(key) { state in
                    if let result { state.assistantReport = result }
                    else { state.chat.append(ChatItem(kind: .notice("El asistente no entregó el informe estructurado."))) }
                }
            } catch is CancellationError {
                if self.states[key]?.token == mine { self.mutate(key) { $0.chat.append(ChatItem(kind: .notice("Revisión detenida."))) } }
            } catch {
                guard self.states[key]?.token == mine else { return }
                let cancelled = Task.isCancelled
                self.mutate(key) { state in
                    state.error = cancelled ? nil : error.localizedDescription
                    if cancelled { state.chat.append(ChatItem(kind: .notice("Revisión detenida."))) }
                }
            }
        }
        mutate(key) { $0.task = task }
    }

    /// Fin de una revisión o pregunta (también si la sesión ya no está en pantalla): se guarda la conversación.
    private func finish(_ key: URL, token: UUID) {
        guard states[key]?.token == token else { return }
        // Cambios nuevos del asistente en este turno: la app rehace el STL y el visor.
        let made = states[key]?.toolbox?.editCount ?? 0
        if made > (states[key]?.editsReported ?? 0) {
            mutate(key) { $0.editsReported = made }
            let folder = SessionFolder(root: key)
            if editsFolder == key || diagnosticsFolder == key { loadEdits(folder: folder) }
            onModelEdited?(folder)
        }
        mutate(key) { state in
            state.running = false
            state.task = nil
            for i in state.chat.indices where state.chat[i].running { state.chat[i].running = false }
        }
        saveTranscript(key)
        trimMemory()
    }

    /// Se puede preguntar: hay conversación abierta y no hay un turno en marcha.
    public var canAsk: Bool { current.session != nil && !current.running }

    public func ask(_ question: String) {
        guard let key = diagnosticsFolder, let session = states[key]?.session, states[key]?.running == false,
              !question.isEmpty else { return }
        let mine = UUID()
        mutate(key) { state in
            state.token = mine
            state.running = true
            state.chat.append(ChatItem(kind: .user(question)))
        }
        let task = Task { [weak self] in
            guard let self else { return }
            defer { self.finish(key, token: mine) }
            do {
                try await session.ask(question, onEvent: self.handler(key, mine))
            } catch {
                guard self.states[key]?.token == mine, !Task.isCancelled else { return }
                self.mutate(key) { $0.error = error.localizedDescription }
            }
        }
        mutate(key) { $0.task = task }
    }

    /// Detiene la revisión o la pregunta en curso de la sesión en pantalla (la petición al proveedor se cancela).
    public func stop() {
        guard let key = diagnosticsFolder, states[key]?.running == true || states[key]?.diagnosticsStep != nil else { return }
        mutate(key) { state in
            state.task?.cancel()
            state.task = nil
            state.running = false
            state.diagnosticsStep = nil
            // La conversación puede haber quedado a medias: hay que empezar otra revisión para seguir preguntando.
            state.session = nil
            state.toolbox = nil
            state.editsReported = 0
            state.token = UUID()
            for i in state.chat.indices where state.chat[i].running { state.chat[i].running = false }
            state.chat.append(ChatItem(kind: .notice("Detenido. Lanza otra revisión para seguir.")))
        }
        saveTranscript(key)
    }

    private func handler(_ key: URL, _ mine: UUID) -> @Sendable (AssistantSession.Event) -> Void {
        { [weak self] event in
            Task { @MainActor in
                guard let self, self.states[key]?.token == mine else { return }
                self.apply(event, to: key)
            }
        }
    }

    private func apply(_ event: AssistantSession.Event, to key: URL) {
        mutate(key) { state in
            switch event {
            case .thinking(let t):
                state.chat.append(ChatItem(kind: .thinking(t)))
            case .text(let t):
                state.chat.append(ChatItem(kind: .assistant(t)))
            case .toolCall(let name, let arguments):
                // El paso se ve en cuanto empieza, con su indicador; el resultado lo completa.
                state.chat.append(ChatItem(kind: .tool(name: name, summary: "", images: [], isError: false), running: true, arguments: arguments))
            case .toolResult(let name, let summary, let images, let isError):
                let result = ChatItem.Kind.tool(name: name, summary: summary, images: images.compactMap { NSImage(data: $0) }, isError: isError)
                if let i = state.chat.lastIndex(where: { item in
                    if item.running, case .tool(let n, _, _, _) = item.kind { return n == name }
                    return false
                }) {
                    state.chat[i].kind = result
                    state.chat[i].running = false
                } else {
                    state.chat.append(ChatItem(kind: result))
                }
            case .usage(let u, let c):
                state.usage = u
                state.cost = c
            case .stopped(let reason):
                switch reason {
                case .refusal(let why): state.chat.append(ChatItem(kind: .notice("El proveedor rechazó la petición: \(why ?? "sin explicación")."))) 
                case .maxTokens: state.chat.append(ChatItem(kind: .notice("Respuesta cortada por el límite de tokens.")))
                case .other(let m): state.chat.append(ChatItem(kind: .notice("Fin: \(m)")))
                default: break
                }
            case .finished(let report):
                if let report { state.assistantReport = report }
            }
        }
    }

    // MARK: Propuestas de cotas

    public func confirm(_ proposal: DimensionMatchProposal, folder: SessionFolder) async {
        let key = folder.root
        // Solo con el diagnóstico de ESTA sesión y de su malla actual: los puntos se guardan en sus coordenadas.
        guard let context = states[key]?.diagnostics, context.folder == folder, diagnosticsAreCurrent(for: folder) else {
            error = "El diagnóstico ya no corresponde a la malla actual: genera el diagnóstico de nuevo."
            return
        }
        do {
            try DimensionMatcher.apply(proposal, context: context)
            mutate(key) { $0.assistantReport?.dimensionProposals.removeAll { $0 == proposal } }
            // La propuesta confirmada no debe reaparecer al volver a abrir la sesión.
            if let report = states[key]?.assistantReport {
                try? ScanJSON.encoder().encode(report).write(to: AssistantSession.reportURL(folder), options: .atomic)
            }
            onSessionChanged?(folder)
            await runDiagnostics(folder: folder)
        } catch {
            self.error = error.localizedDescription
        }
    }
}
