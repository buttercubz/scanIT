import AppKit
import ReconEngine
import ScanCore
import SwiftUI

/// Panel de la IA, junto al visor: qué está haciendo, qué hay que revisar, las medidas de la pieza y la línea de tiempo.
struct AIPane: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem

    var body: some View {
        @Bindable var model = model
        let ai = model.ai
        Form {
            Section {
                if let activity = ai.activity {
                    AILiveRow(activity: activity, live: ai.isLive, image: ai.lookImage)
                    if ai.isLive {
                        Toggle("Enseñar el borrador en el visor", isOn: $model.followAI)
                            .help("Mientras la IA dibuja o ajusta el modelo, el visor lo enseña en vivo")
                    }
                    AIStepsList(steps: activity.steps)
                } else {
                    Text("Conecta tu IA (Claude, Codex, Gemini u otra) y pídele que mejore esta pieza: mira las fotos, mide, la corrige o la rehace con formas exactas. Aquí verás lo que hace en vivo.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Button { model.showConnectAI = true } label: { Label(ai.activity == nil ? "Conectar una IA…" : "Conectar otra IA…", systemImage: "cable.connector") }
            } header: { Text("IA conectada") }

            if let request = model.photoRequests[item.id], request.status != .cancelled { PhotoRequestSection(item: item, request: request) }
            if !ai.toReview.isEmpty || ai.notes != nil { AIReviewSection(notes: ai.notes, findings: ai.toReview) }
            if let exact = ai.exact { MeasuresSection(exact: exact) }
            AITimelineSection(item: item)

            Section {
                Toggle("Puede cambiar la pieza", isOn: $model.aiPermissions.edits)
                    .help("La reconstrucción nunca se toca y cada cambio se puede deshacer. Apagado, la IA solo mira y propone.")
                Toggle("Puede ver las fotos", isOn: $model.aiPermissions.photos)
                    .help("Las fotos que pida se envían a la IA que tengas conectada, con tu cuenta. Apagado, trabaja solo con la malla y sus medidas.")
            } header: { Text("Permisos") } footer: {
                Text("La app no guarda claves ni se conecta a ningún servicio: lo hace el programa de IA que tú uses.")
            }
        }
        .formStyle(.grouped)
        .onAppear { model.ai.load(folder: item.folder) }
        .onChange(of: item.id) { model.ai.load(folder: item.folder) }
    }
}

// MARK: - En vivo

/// Lo que hace ahora mismo, con la imagen que está mirando.
struct AILiveRow: View {
    let activity: AIActivity
    let live: Bool
    let image: NSImage?
    @ViewState private var showImage = false

    var body: some View {
        let last = activity.steps.last
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "sparkles")
                .font(.title3)
                .foregroundStyle(live ? AnyShellTint.live : AnyShellTint.idle)
                .symbolEffect(.pulse, isActive: live)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(live ? "\(activity.clientName) está trabajando" : "\(activity.clientName) trabajó en esta pieza").font(.callout.weight(.medium))
                if let last {
                    Text(live && last.finishedAt != nil ? "Pensando el siguiente paso…" : last.title).font(.callout)
                    if let detail = last.detail, !detail.isEmpty {
                        Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    if !live { Text(activity.updatedAt.formatted(.relative(presentation: .named))).font(.caption).foregroundStyle(.secondary) }
                }
            }
            Spacer(minLength: 4)
            if let image {
                Button { showImage = true } label: {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fill).frame(width: 64, height: 64).clipShape(.rect(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .help("Lo último que miró. Clic para verlo grande")
                .accessibilityLabel("Lo último que miró la IA")
                .popover(isPresented: $showImage, arrowEdge: .leading) {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fit).frame(maxWidth: 760, maxHeight: 760).padding(8)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private enum AnyShellTint { static let live = Color.accentColor, idle = Color.secondary }
}

struct AIStepsList: View {
    let steps: [AIActivity.Step]
    @ViewState private var open = false

    var body: some View {
        DisclosureGroup("Pasos (\(steps.count))", isExpanded: $open) {
            ForEach(steps.suffix(30).reversed()) { step in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Group {
                        if step.finishedAt == nil { ProgressView().controlSize(.mini) }
                        else { Image(systemName: step.failed ? "exclamationmark.circle" : "checkmark").foregroundStyle(step.failed ? .orange : .secondary) }
                    }
                    .frame(width: 16)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(step.title)
                        if let reason = step.reason, !reason.isEmpty { Text(reason).foregroundStyle(.secondary).lineLimit(3) }
                    }
                    Spacer(minLength: 4)
                    Text(step.startedAt.formatted(date: .omitted, time: .shortened)).foregroundStyle(.tertiary)
                }
                .font(.caption)
                .help(step.detail ?? step.title)
            }
        }
    }
}

// MARK: - Qué revisar

struct AIReviewSection: View {
    @Environment(StudioModel.self) private var model
    let notes: AIReport?
    let findings: [AIFinding]

    var body: some View {
        Section {
            if let notes, !notes.summary.isEmpty { Text(notes.summary).font(.callout) }
            ForEach(Array(findings.enumerated()), id: \.offset) { _, f in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: f.severity == "critical" ? "exclamationmark.octagon.fill" : f.severity == "warning" ? "exclamationmark.triangle.fill" : "eye")
                        .foregroundStyle(f.severity == "critical" ? .red : f.severity == "warning" ? .orange : .secondary)
                        .frame(width: 18)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(f.title).font(.callout)
                        if !f.recommendation.isEmpty { Text(f.recommendation).font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer(minLength: 4)
                    if let at = f.at {
                        let p = SIMD3(at[0], at[1], at[2])
                        Button(model.stageMark == p ? "Ocultar" : "Ver") { model.stageMark = model.stageMark == p ? nil : p; model.detailMode = .model }
                            .controlSize(.small)
                            .help("Señalar el sitio en el visor")
                    }
                }
            }
            if let plan = notes?.recapturePlan, !plan.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Para volver a fotografiar").font(.callout.weight(.medium))
                    ForEach(Array(plan.enumerated()), id: \.offset) { _, step in Text("· \(step.zone): \(step.how)").font(.caption) }
                }
            }
        } header: { Text("Qué revisar") } footer: {
            if let notes { Text("Lo dejó \(notes.author) \(notes.date.formatted(.relative(presentation: .named))).") }
        }
    }
}

// MARK: - Medidas

/// Las medidas con nombre de la pieza exacta: se corrigen escribiendo un número.
struct MeasuresSection: View {
    @Environment(StudioModel.self) private var model
    let exact: ExactModel
    @ViewState private var draft: [String: Double] = [:]
    @ViewState private var error: String?

    @ViewState private var showAll = false
    /// Las que caben sin tapar la línea de tiempo; el resto, a petición (siempre a la vista las que se están cambiando).
    static let few = 6

    static func label(_ name: String, _ note: String?) -> String {
        let text = note ?? name.replacingOccurrences(of: "_", with: " ")
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    /// Solo lo que se nota en el campo: al pasar por él se redondea a dos decimales, y eso no es un cambio.
    var changed: [String: Double] { draft.filter { k, v in exact.model?.params[k].map { abs($0.value - v) >= 0.0051 } ?? false } }

    var body: some View {
        if let shape = exact.model {
            Section {
                if shape.params.isEmpty { Text("Este modelo no tiene medidas con nombre.").foregroundStyle(.secondary) }
                let names = shape.params.keys.sorted()
                ForEach(names.enumerated().filter { showAll || $0.offset < Self.few || changed[$0.element] != nil }.map(\.element), id: \.self) { name in
                    let p = shape.params[name]!
                    LabeledContent {
                        HStack(spacing: 6) {
                            if let s = exact.sigmas[name] {
                                Text("±" + s.formatted(.number.precision(.fractionLength(s < 0.095 ? 2 : 1)))).font(.caption).foregroundStyle(s > 0.6 ? .orange : .secondary)
                                    .help(s > 0.6 ? "Las fotos no la determinan bien: compruébala" : "Lo que puede fallar según las fotos")
                            }
                            TextField(name, value: Binding(get: { draft[name] ?? p.value }, set: { draft[name] = $0 }), format: .number.precision(.fractionLength(0...2)))
                                .labelsHidden()
                                .multilineTextAlignment(.trailing)
                                .frame(width: 72)
                                .foregroundStyle(changed[name] != nil ? Color.accentColor : .primary)
                        }
                    } label: {
                        Text(Self.label(name, p.note))
                    }
                    .help(name)
                }
                if names.count > Self.few {
                    Button(showAll ? "Ver menos" : "Ver las \(names.count) medidas") { withAnimation { showAll.toggle() } }.buttonStyle(.link)
                }
                if model.ai.measuresBusy {
                    HStack { ProgressView().controlSize(.small); Text("Rehaciendo la pieza…").foregroundStyle(.secondary) }
                } else if !changed.isEmpty {
                    HStack {
                        Button("Aplicar \(changed.count == 1 ? "el cambio" : "los \(changed.count) cambios")") {
                            let changes = changed
                            Task { error = await model.ai.setMeasures(changes); if error == nil { draft = [:] } }
                        }
                        .buttonStyle(.borderedProminent)
                        Button("Descartar") { draft = [:]; error = nil }
                    }
                }
                if let error { Label(error, systemImage: "xmark.octagon").font(.caption).foregroundStyle(.red) }
            } header: { Text("Medidas de la pieza (\(exact.id))") } footer: {
                VStack(alignment: .leading, spacing: 2) {
                    if let b = shape.base, abs(b.scale - 1) > 1e-6 {
                        Text(String(format: "La escala cambió después de hacer el modelo: cada mm escrito aquí son %.4f mm reales.", b.scale)).foregroundStyle(.orange)
                    }
                    Text("En milímetros (y grados). Cada cambio saca una versión nueva y se puede deshacer en la línea de tiempo.")
                    if let e = exact.medianError { Text(String(format: "Error típico frente a las fotos: %.2f mm.", e)) }
                }
            }
            .onChange(of: exact.id) { draft = [:] }
        } else {
            Section("Pieza que se imprime") {
                Text("\(exact.id): \(exact.kept == true ? "la pieza de antes de volver a procesar" : "malla hecha fuera" + (exact.importedFrom.map { " (\($0))" } ?? "")). No tiene medidas que cambiar aquí.").font(.callout)
            }
        }
    }
}

// MARK: - Línea de tiempo

/// Cada cambio de la pieza, en orden: qué, quién, por qué y cómo quedó. Se puede ver en cualquier punto y volver a él.
struct AITimelineSection: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem
    @ViewState private var confirmBack: String?

    var body: some View {
        let edits = model.ai.edits, now = edits.last { !$0.undone }?.id ?? "E0", steps = model.evolutionSteps
        Section {
            if edits.isEmpty, steps.isEmpty {
                Text("Aún no hay cambios. Cada paso de la IA (y cada medida que corrijas) quedará aquí, y podrás ver en el visor cómo evoluciona la pieza.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                if steps.count > 1 {
                    Button { model.showEvolution() } label: {
                        Label("Ver cómo ha evolucionado", systemImage: "play.fill").frame(maxWidth: .infinity)
                    }
                    .controlSize(.large)
                    .help("Recorre en el visor los \(steps.count) momentos de la pieza, del escaneo a la de ahora")
                } else {
                    Text("De estos cambios solo se guardó el texto. Desde el próximo cambio podrás ver en el visor cómo evoluciona la pieza.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                DraftsRow(title: "Borrador en curso", steps: drafts(steps, after: edits.last?.date, until: nil), viewing: model.evolution?.step) { model.showEvolution(at: $0) }
                ForEach(Array(edits.enumerated().reversed()), id: \.element.id) { i, edit in
                    TimelineRow(title: edit.title, subtitle: "\(edit.author ?? "La IA") · \(edit.date.formatted(date: .abbreviated, time: .shortened))", reason: edit.reason,
                                changes: Self.changes(edit), symbol: Self.symbol(edit.tool), isNow: edit.id == now, undone: edit.undone,
                                viewing: viewing(edit.id), canView: steps.contains { $0.id == edit.id }, canGoBack: !edit.undone && edit.id != now,
                                newScan: edit.id == now && edit.tool == AssistantEditLog.reprocessed ? { model.useNewScan(item.id) } : nil,
                                view: { toggle(edit.id) }, back: { confirmBack = edit.id })
                    DraftsRow(title: "Pasos del modelo", steps: drafts(steps, after: i > 0 ? edits[i - 1].date : nil, until: edit.date), viewing: model.evolution?.step) {
                        model.showEvolution(at: $0)
                    }
                }
                TimelineRow(title: "Escaneo original", subtitle: "Antes de los cambios", reason: "", changes: edits.first?.before.map { Self.size($0) } ?? "",
                            symbol: "camera.viewfinder", isNow: now == "E0", undone: false, viewing: viewing("E0"), canView: steps.first?.id == "E0", canGoBack: now != "E0",
                            view: { toggle("E0") }, back: { confirmBack = "E0" })
            }
        } header: { Text("Línea de tiempo") }
        .confirmationDialog(backTitle, isPresented: Binding(get: { confirmBack != nil }, set: { if !$0 { confirmBack = nil } }), presenting: confirmBack) { id in
            Button("Volver aquí", role: .destructive) { model.evolution = nil; model.ai.goBack(to: id) }
            Button("Cancelar", role: .cancel) {}
        } message: { id in
            Text("Se deshacen: " + model.ai.editsAfter(id).map { "«\($0.title)»" }.joined(separator: ", ") + ". La malla escaneada no se toca.")
        }
    }

    private var backTitle: String {
        let n = confirmBack.map { model.ai.editsAfter($0).count } ?? 0
        return n == 1 ? "¿Deshacer el último cambio?" : "¿Volver a este punto y deshacer \(n) cambios?"
    }

    private func viewing(_ id: String) -> Bool { model.evolution?.step == id }
    private func toggle(_ id: String) { if viewing(id) { model.evolution = nil } else { model.showEvolution(at: id) } }

    /// Los borradores que hubo entre dos cambios.
    private func drafts(_ steps: [EvolutionStep], after: Date?, until: Date?) -> [EvolutionStep] {
        steps.filter { $0.isDraft && $0.date > (after ?? .distantPast) && $0.date <= (until ?? .distantFuture) }
    }

    static func symbol(_ tool: String) -> String {
        switch tool {
        case "apply_model", "use_model", "import_model": "cube"
        case "set_measures": "pencil.and.ruler"
        case "set_scale", "add_known_dimension": "ruler"
        case "clean_remnants", "set_crop": "scissors"
        case AssistantEditLog.reprocessed: "arrow.triangle.2.circlepath"
        case AssistantEditLog.newScan: "camera.viewfinder"
        default: "wand.and.stars"
        }
    }
    static func size(_ s: PrintSnapshot) -> String {
        s.sizeMillimeters.count == 3 ? String(format: "%.1f × %.1f × %.1f mm", s.sizeMillimeters[0], s.sizeMillimeters[1], s.sizeMillimeters[2]) : ""
    }

    /// Lo que cambió de verdad, en una línea.
    static func changes(_ e: AssistantEdit) -> String {
        guard let a = e.after else { return "" }
        var parts = [size(a)]
        if let b = e.before {
            if b.holes != a.holes { parts.append("huecos \(b.holes) → \(a.holes)") }
            if b.watertight != a.watertight { parts.append(a.watertight ? "ahora cerrada" : "queda abierta") }
        }
        if let error = e.photoError { parts.append(String(format: "error en fotos %.2f mm", error)) }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

/// Los borradores por los que pasó el modelo antes de un cambio, plegados: son muchos y pequeños.
struct DraftsRow: View {
    let title: String
    let steps: [EvolutionStep]
    let viewing: String?
    let show: (String) -> Void

    var body: some View {
        if !steps.isEmpty {
            DisclosureGroup {
                ForEach(steps.reversed()) { s in
                    Button { show(s.id) } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: viewing == s.id ? "eye.fill" : "circle.fill").font(.system(size: viewing == s.id ? 9 : 5)).frame(width: 12)
                                .foregroundStyle(viewing == s.id ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                            Text(s.title).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                            if let e = s.photoError { Text(String(format: "%.2f mm", e)).monospacedDigit().foregroundStyle(.secondary) }
                        }
                        .font(.caption)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .help("Verlo en el visor")
                }
            } label: { Text("\(title) (\(steps.count))").font(.caption).foregroundStyle(.secondary) }
        }
    }
}

struct TimelineRow: View {
    let title: String, subtitle: String, reason: String, changes: String, symbol: String
    let isNow: Bool, undone: Bool, viewing: Bool, canView: Bool, canGoBack: Bool
    /// Solo en un reprocesado que conservó la pieza: imprimir la reconstrucción nueva.
    var newScan: (() -> Void)? = nil
    let view: () -> Void, back: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(isNow ? Color.accentColor : .secondary)
                .frame(width: 22, height: 22)
                .background(Circle().fill(isNow ? Color.accentColor.opacity(0.15) : .clear))
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title).font(.callout.weight(isNow ? .semibold : .regular)).strikethrough(undone)
                    if isNow { Text("Actual").font(.caption2.weight(.semibold)).foregroundStyle(.tint) }
                    if undone { Text("Deshecho").font(.caption2).foregroundStyle(.secondary) }
                }
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
                if !changes.isEmpty { Text(changes).font(.caption.monospacedDigit()) }
                if !reason.isEmpty { Text(reason).font(.caption).foregroundStyle(.secondary).lineLimit(3).help(reason) }
                if canView || canGoBack || newScan != nil {
                    HStack(spacing: 10) {
                        if canView { Button(viewing ? "Dejar de verla" : "Ver así", action: view) }
                        if canGoBack { Button("Volver aquí…", action: back) }
                        if let newScan { Button("Usar el escaneo nuevo", action: newScan).help("Imprimir la reconstrucción nueva. La pieza de antes sigue en la línea de tiempo.") }
                    }
                    .buttonStyle(.link).font(.caption)
                }
            }
        }
        .opacity(undone ? 0.55 : 1)
    }
}

// MARK: - Conectar

/// Cómo conectar cada programa de IA: la app es el servidor MCP, así que es copiar una línea.
struct ConnectAIView: View {
    @Environment(\.dismiss) private var dismiss
    @ViewState private var client = Client.claudeCode
    @ViewState private var copied = false

    enum Client: String, CaseIterable, Identifiable {
        case claudeCode = "Claude Code", claudeDesktop = "Claude (app)", codex = "Codex", gemini = "Gemini CLI", other = "Otra"
        var id: String { rawValue }
    }

    /// Este mismo programa, arrancado como servidor.
    static var executable: String { Bundle.main.executablePath ?? "/Applications/ReconStudio.app/Contents/MacOS/ReconStudio" }
    static var json: String {
        "{\n  \"mcpServers\": {\n    \"scanit\": {\n      \"command\": \"\(executable)\",\n      \"args\": [\"mcp\"]\n    }\n  }\n}"
    }

    var text: String {
        switch client {
        case .claudeCode: "claude mcp add --scope user scanit -- \"\(Self.executable)\" mcp"
        case .codex: "codex mcp add scanit -- \"\(Self.executable)\" mcp"
        case .gemini: "gemini mcp add --scope user scanit \"\(Self.executable)\" mcp"
        case .claudeDesktop, .other: Self.json
        }
    }
    var how: String {
        switch client {
        case .claudeCode: "Pega esta línea en el Terminal y abre una conversación nueva de Claude Code."
        case .claudeDesktop: "En Claude: Ajustes › Desarrollador › Editar configuración. Añade esto al archivo (si ya hay otros servidores, solo la parte de scanit) y vuelve a abrir la app."
        case .codex: "Pega esta línea en el Terminal y abre una conversación nueva de Codex."
        case .gemini: "Pega esta línea en el Terminal y abre Gemini CLI."
        case .other: "Vale cualquier programa que admita servidores MCP locales (stdio). La mayoría usan este formato."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Conectar una IA").font(.title2.weight(.semibold))
            Text("La IA que ya uses, con tu cuenta, puede ver tus escaneos, medirlos en las fotos y mejorar la pieza. ReconStudio es el servidor: no hace falta instalar nada más ni dar ninguna clave.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Picker("Programa", selection: $client) { ForEach(Client.allCases) { Text($0.rawValue).tag($0) } }
                .pickerStyle(.segmented).labelsHidden()
            Text(how).fixedSize(horizontal: false, vertical: true)
            Text(text)
                .font(.callout.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(.background.secondary, in: .rect(cornerRadius: 8))
            HStack {
                Button(copied ? "Copiado" : "Copiar", systemImage: copied ? "checkmark" : "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    copied = true
                }
                .buttonStyle(.borderedProminent)
                Spacer()
                Button("Cerrar") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Divider()
            Text("Después, pídele algo como:").font(.callout)
            Text("«Con scanit, mira mi último escaneo y rehaz la pieza con formas exactas; cuando termines dime qué tengo que revisar.»")
                .italic().textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
        .frame(width: 560)
        .onChange(of: client) { copied = false }
    }
}
