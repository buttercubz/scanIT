import AppKit
import Foundation
import Observation
import ReconEngine
import ScanCore

/// Estado del diagnóstico y del asistente con LLM de la sesión seleccionada.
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
        }
    }
    public var photosAllowed: Bool = UserDefaults.standard.object(forKey: "assistantPhotos") as? Bool ?? true {
        didSet { UserDefaults.standard.set(photosAllowed, forKey: "assistantPhotos") }
    }
    public var availableModels: [String] = []
    public var keyRevision = 0

    public var model: String {
        get { UserDefaults.standard.string(forKey: "assistantModel.\(provider.rawValue)") ?? provider.defaultModel ?? "" }
        set {
            UserDefaults.standard.set(newValue, forKey: "assistantModel.\(provider.rawValue)")
            keyRevision += 1 // fuerza a la vista a releer
        }
    }

    public var hasKey: Bool {
        _ = keyRevision
        return KeychainStore.load(provider) != nil
    }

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

    public init() {}

    /// Carga lo guardado de una sesión (informe de diagnóstico e informe del asistente) sin recalcular.
    public func load(folder: SessionFolder) {
        guard diagnosticsFolder != folder.root else { return }
        diagnosticsFolder = folder.root
        diagnostics = nil
        session = nil
        chat = []
        usage = TokenUsage()
        cost = nil
        error = nil
        report = (try? Data(contentsOf: Diagnostics.reportURL(folder))).flatMap { try? ScanJSON.decoder().decode(DiagnosticsReport.self, from: $0) }
        assistantReport = (try? Data(contentsOf: AssistantSession.reportURL(folder)))
            .flatMap { try? ScanJSON.decoder().decode(AssistantReport.self, from: $0) }
    }

    public func runDiagnostics(folder: SessionFolder) async {
        diagnosticsStep = "Preparando…"
        error = nil
        let progress: @Sendable (String) -> Void = { [weak self] step in Task { @MainActor in self?.diagnosticsStep = step } }
        do {
            let context = try await Task.detached(priority: .userInitiated) { try Diagnostics.run(folder: folder, progress: progress) }.value
            diagnostics = context
            report = context.report
            diagnosticsFolder = folder.root
        } catch {
            self.error = error.localizedDescription
        }
        diagnosticsStep = nil
    }

    // MARK: Claves y modelos

    public func saveKey(_ key: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do { try KeychainStore.save(trimmed, for: provider) } catch { self.error = error.localizedDescription }
        keyRevision += 1
    }

    public func deleteKey() {
        KeychainStore.delete(provider)
        keyRevision += 1
    }

    public func refreshModels() async {
        guard let key = KeychainStore.load(provider) else { error = ProviderError.missingKey(provider).localizedDescription; return }
        do {
            availableModels = switch provider {
            case .claude: try await ClaudeProvider.listModels(apiKey: key)
            case .openai: try await OpenAIProvider.listModels(apiKey: key)
            case .gemini: try await GeminiProvider.listModels(apiKey: key)
            }
            if model.isEmpty, let first = availableModels.first { model = first }
        } catch {
            self.error = error.localizedDescription
        }
    }

    // MARK: Revisión y preguntas

    public var canRun: Bool { !running && hasKey && !model.isEmpty }

    public func review(folder: SessionFolder) async {
        guard let key = KeychainStore.load(provider) else { error = ProviderError.missingKey(provider).localizedDescription; return }
        running = true
        error = nil
        chat = [ChatItem(kind: .notice("Revisión con \(provider.displayName) · \(model)\(photosAllowed ? " · fotos permitidas" : "")"))]
        defer { running = false }
        if diagnostics == nil || diagnosticsFolder != folder.root { await runDiagnostics(folder: folder) }
        guard let context = diagnostics else { return }
        let llm: any LLMProvider = switch provider {
        case .claude: ClaudeProvider(apiKey: key, model: model)
        case .openai: OpenAIProvider(apiKey: key, model: model)
        case .gemini: GeminiProvider(apiKey: key, model: model)
        }
        let session = AssistantSession(provider: llm, toolbox: AssistantToolbox(context: context, photosAllowed: photosAllowed))
        self.session = session
        do {
            assistantReport = try await session.review(onEvent: handler())
            if assistantReport == nil { chat.append(ChatItem(kind: .notice("El asistente no entregó el informe estructurado."))) }
        } catch {
            self.error = error.localizedDescription
        }
    }

    public func ask(_ question: String) async {
        guard let session, !question.isEmpty else { return }
        running = true
        defer { running = false }
        chat.append(ChatItem(kind: .user(question)))
        do { try await session.ask(question, onEvent: handler()) } catch { self.error = error.localizedDescription }
    }

    private func handler() -> @Sendable (AssistantSession.Event) -> Void {
        { [weak self] event in
            Task { @MainActor in self?.apply(event) }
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
        guard let context = diagnostics else { return }
        do {
            try DimensionMatcher.apply(proposal, context: context)
            assistantReport?.dimensionProposals.removeAll { $0 == proposal }
            await runDiagnostics(folder: folder)
        } catch {
            self.error = error.localizedDescription
        }
    }
}
