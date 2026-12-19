import AppKit
import ReconEngine
import ScanCore
import SwiftUI

// MARK: - Diagnóstico (sin LLM)

struct DiagnosticsTab: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem

    var assistant: AssistantModel { model.assistant }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Button {
                        Task { await assistant.runDiagnostics(folder: item.folder) }
                    } label: { Label("Generar diagnóstico", systemImage: "stethoscope") }
                    .buttonStyle(.borderedProminent)
                    .disabled(assistant.diagnosticsStep != nil || !item.hasModel || model.selectedIsReconstructing)
                    if let step = assistant.diagnosticsStep { ProgressView().controlSize(.small); Text(step).foregroundStyle(.secondary) }
                    Spacer()
                    if let r = assistant.report { Text("Generado \(r.generatedAt.formatted(date: .abbreviated, time: .shortened))").foregroundStyle(.secondary) }
                }
                if !item.hasModel {
                    Text("Reconstruye primero (con salida OBJ y poses) para poder diagnosticar.").foregroundStyle(.secondary)
                }
                if let error = assistant.error { Label(error, systemImage: "xmark.octagon").foregroundStyle(.red) }
                if assistant.report != nil, assistant.diagnosticsIsStale {
                    Label("Calculado con los datos de antes: la escala, el recorte, las cotas o la malla cambiaron después. «Generar diagnóstico» lo pone al día.",
                          systemImage: "clock.arrow.circlepath")
                        .font(.caption).foregroundStyle(.orange)
                }
                if let r = assistant.report { content(r) }
                if item.hasModel { ReferencePartSection(item: item) }
            }
            .padding()
        }
        .onAppear { assistant.load(folder: item.folder) }
    }

    @ViewBuilder
    private func meshAndCoverage(_ r: DiagnosticsReport) -> some View {
            GroupBox("Malla") {
                Grid(alignment: .leading, verticalSpacing: 4) {
                    GridRow { Text("Triángulos"); Text("\(r.mesh.triangleCount)") }
                    GridRow { Text("Cerrada"); Text(r.mesh.isWatertight ? "sí" : "no (\(r.mesh.holes.count) huecos)") }
                    GridRow { Text("Componentes"); Text("\(r.mesh.components.count) (\(r.mesh.components.filter(\.isFloater).count) sueltas)") }
                    GridRow { Text("Tamaño"); Text(String(format: "%.1f × %.1f × %.1f mm", r.mesh.boundsMax.x - r.mesh.boundsMin.x,
                                                          r.mesh.boundsMax.y - r.mesh.boundsMin.y, r.mesh.boundsMax.z - r.mesh.boundsMin.z)) }
                    if let v = r.mesh.volume { GridRow { Text("Volumen"); Text(String(format: "%.1f cm³", v / 1000)) } }
                    GridRow { Text("Escala"); Text(String(format: "×%.5f (%@)", r.scale.factor, r.scale.source)) }
                }
                .font(.caption)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let cov = r.coverage {
                GroupBox("Cobertura de cámaras") {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(String(format: "%.0f %% bien vista · %.0f %% débil · %d cámaras", cov.fractionWellSeen * 100, cov.fractionWeak * 100, cov.cameras))
                        ForEach(cov.regions, id: \.id) { z in
                            Text(String(format: "%@ %@: %.1f cm², máx %d vistas", z.id, z.direction, z.areaSquareCentimeters, z.maxViews))
                        }
                    }
                    .font(.caption)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
    }

    @ViewBuilder
    func content(_ r: DiagnosticsReport) -> some View {
        GroupBox("Problemas detectados (\(r.issues.count))") {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(r.issues) { issue in IssueRow(issue: issue) }
                if r.issues.isEmpty { Text("Sin problemas detectados por las reglas.").foregroundStyle(.secondary) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        let images = r.images
        if !images.isEmpty {
            GroupBox("Vistas") {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 10)], spacing: 10) {
                    ForEach(images, id: \.id) { ref in
                        VStack(spacing: 4) {
                            DiskImage(url: item.folder.root.appending(path: ref.file)).frame(height: 160)
                            Text("\(ref.view.displayName) · \(ref.mode.rawValue)").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }

        // Lado a lado si caben; si no, una debajo de otra (ventana estrecha o inspector abierto).
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 16) { meshAndCoverage(r) }
            VStack(alignment: .leading, spacing: 12) { meshAndCoverage(r) }
        }

        GroupBox("Rasgos detectados") {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(r.features.cylinders, id: \.id) { c in
                    Text(String(format: "%@ · %@ Ø%.2f mm · largo %.1f mm · arco %.0f %% · residuo %.3f mm", c.id,
                                c.isHole ? "agujero" : "resalte", c.diameter, c.length, c.arcCoverage * 100, c.residualRMS))
                }
                ForEach(r.features.planes, id: \.id) { p in
                    Text(String(format: "%@ · cara %@ · %.1f cm² · planitud %.2f mm", p.id, CoverageAnalyzer.describe(p.normal.simd),
                                p.area / 100, p.flatnessRMS))
                }
                if r.features.planes.isEmpty && r.features.cylinders.isEmpty { Text("Ninguno (superficie orgánica).").foregroundStyle(.secondary) }
            }
            .font(.caption.monospaced())
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        if !r.knownDimensions.isEmpty {
            GroupBox("Cotas conocidas") {
                Grid(alignment: .leading, verticalSpacing: 4) {
                    ForEach(r.knownDimensions, id: \.id) { d in
                        GridRow {
                            Text("\(d.id) \(d.name)")
                            Text(String(format: "%.2f ± %.2f", d.nominalMillimeters, d.toleranceMillimeters))
                            Text(d.measuredMillimeters.map { String(format: "%.2f mm", $0) } ?? "—")
                            Text(d.status == .ok ? "OK" : d.status == .outOfTolerance ? "Fuera" : "Sin resolver")
                                .foregroundStyle(d.status == .ok ? .green : d.status == .outOfTolerance ? .red : .orange)
                        }
                    }
                }
                .font(.caption)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

struct IssueRow: View {
    let issue: DiagnosticIssue

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: issue.severity == .critical ? "exclamationmark.octagon.fill"
                  : issue.severity == .warning ? "exclamationmark.triangle.fill" : "info.circle")
                .foregroundStyle(issue.severity == .critical ? .red : issue.severity == .warning ? .orange : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(issue.message)
                Text("→ \(issue.recommendation)").font(.caption).foregroundStyle(.secondary)
                if !issue.evidence.isEmpty {
                    Text(issue.evidence.joined(separator: " · ")).font(.caption2.monospaced()).foregroundStyle(.tertiary)
                }
            }
        }
    }
}

// MARK: - Asistente

struct AssistantTab: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem
    @ViewState private var keyInput = ""
    @ViewState private var question = ""

    @ViewState private var pane = Pane.review

    enum Pane: String, CaseIterable { case review = "Revisión", chat = "Conversación" }

    var assistant: AssistantModel { model.assistant }

    /// Ancho a partir del cual caben las dos columnas (revisión y conversación) sin apretar la barra lateral ni el
    /// inspector. Por debajo se muestra una y un selector arriba, como en una ventana estrecha de Mail o Notas.
    static let twoColumnWidth: CGFloat = 720

    var body: some View {
        GeometryReader { geo in
            if geo.size.width >= Self.twoColumnWidth {
                HSplitView {
                    review.frame(minWidth: 320, idealWidth: 420)
                    conversation.frame(minWidth: 320)
                }
            } else {
                VStack(spacing: 0) {
                    Picker("Vista del asistente", selection: $pane) {
                        ForEach(Pane.allCases, id: \.self) { p in
                            Text(p == .chat && !assistant.chat.isEmpty ? "\(p.rawValue) (\(assistant.chat.count))" : p.rawValue).tag(p)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    Divider()
                    switch pane {
                    case .review: review
                    case .chat: conversation
                    }
                }
            }
        }
        .onAppear { assistant.load(folder: item.folder) }
    }

    /// Ajustes + resultados estructurados.
    private var review: some View {
        @Bindable var assistant = model.assistant
        return ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    GroupBox("Proveedor") {
                        VStack(alignment: .leading, spacing: 8) {
                            Picker("Proveedor", selection: $assistant.provider) {
                                ForEach(ProviderID.allCases, id: \.self) { Text($0.displayName).tag($0) }
                            }
                            .onChange(of: assistant.provider) { keyInput = "" }
                            HStack {
                                if assistant.availableModels.isEmpty {
                                    TextField("Modelo", text: Binding(get: { assistant.model }, set: { assistant.model = $0 }))
                                } else {
                                    Picker("Modelo", selection: Binding(get: { assistant.model }, set: { assistant.model = $0 })) {
                                        ForEach(assistant.availableModels, id: \.self) { Text($0).tag($0) }
                                    }
                                }
                                Button("Listar") { Task { await assistant.refreshModels() } }.disabled(!assistant.hasKey)
                            }
                            if assistant.hasKey {
                                HStack {
                                    Label("Clave guardada en el Llavero", systemImage: "key.fill").foregroundStyle(.green)
                                    Spacer()
                                    Button("Borrar") { assistant.deleteKey() }
                                }
                            } else {
                                HStack {
                                    SecureField("Clave de API", text: $keyInput)
                                    Button("Guardar") { assistant.saveKey(keyInput); keyInput = "" }
                                }
                            }
                            Toggle("Permitir que repare la pieza", isOn: $assistant.editsAllowed)
                                .help("Con permiso, el asistente aplica él mismo los arreglos (reparar, aislar la pieza, quitar restos de hoja, abolladuras de piezas de revolución…) y comprueba el resultado. Solo cambia cómo se prepara la pieza para imprimir, nunca la reconstrucción, y cada cambio se puede deshacer. Sin permiso, solo los propone.")
                            Toggle("Permitir enviar fotos de la captura (reducidas a 1280 px)", isOn: $assistant.photosAllowed)
                            Text(assistant.photosAllowed
                                 ? "Se envían al proveedor elegido el informe, renders de la malla (con su textura) y las fotos que pida. Los datos salen del Mac: revisa la política de retención del proveedor."
                                 : "Se envían al proveedor elegido el informe y renders sombreados de la malla, sin textura ni fotos. Los datos salen del Mac: revisa la política de retención del proveedor.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        // Proveedor, modelo y clave no se tocan a mitad de una revisión.
                        .disabled(assistant.running)
                    }

                    HStack {
                        Button {
                            assistant.review(folder: item.folder)
                        } label: { Label("Revisar escaneo", systemImage: "sparkles") }
                        .buttonStyle(.borderedProminent)
                        .disabled(!assistant.canRun || !item.hasModel || model.selectedIsReconstructing)
                        if assistant.running {
                            ProgressView().controlSize(.small)
                            Button("Detener", role: .destructive) { assistant.stop() }
                        }
                        Spacer()
                        if assistant.usage.input > 0 {
                            Text("\(assistant.usage.input + assistant.usage.output) tokens\(assistant.cost.map { String(format: " · ~%.3f $", $0) } ?? "")")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if !assistant.running, let reason = assistant.blockedReason ?? (item.hasModel ? nil : "Reconstruye primero la sesión.") {
                        Text(reason).font(.caption).foregroundStyle(.secondary)
                    }
                    if let error = assistant.error {
                        Label(error, systemImage: "xmark.octagon").foregroundStyle(.red).font(.caption).textSelection(.enabled)
                    }
                    DisclosureGroup {
                        if let brief = assistant.contextPreview {
                            Text(brief)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(8)
                                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
                        } else {
                            Text("Se prepara al revisar: diagnóstico, captura (pasadas, ISO, fotos excluidas), escala con sus incertidumbres, proceso automático y recorte, más vistas renderizadas\(assistant.photosAllowed ? " y las fotos que pida" : "").")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    } label: {
                        Label("Qué recibe el asistente", systemImage: "doc.text.magnifyingglass").font(.callout)
                    }
                    if assistant.isStale, !assistant.running {
                        VStack(alignment: .leading, spacing: 6) {
                            Label("Esta revisión se hizo con los datos de antes: la escala, el recorte, las cotas o la malla cambiaron después. Sigue a la vista; «Revisar de nuevo» la pone al día.",
                                  systemImage: "clock.arrow.circlepath")
                                .font(.caption).foregroundStyle(.orange)
                            Button("Revisar de nuevo") { assistant.review(folder: item.folder) }
                                .controlSize(.small)
                                .disabled(!assistant.canRun || !item.hasModel || model.selectedIsReconstructing)
                        }
                    }

                    if !assistant.edits.isEmpty {
                        AssistantEditsBox(edits: assistant.edits) { edit in assistant.undo(edit, folder: item.folder) }
                    }

                    if let report = assistant.assistantReport {
                        GroupBox("Hallazgos · \(report.model)") {
                            VStack(alignment: .leading, spacing: 10) {
                                if !report.summary.isEmpty { Text(report.summary).font(.callout) }
                                ForEach(Array(report.findings.enumerated()), id: \.offset) { _, f in
                                    IssueRow(issue: DiagnosticIssue(id: "", severity: DiagnosticIssue.Severity(rawValue: f.severity) ?? .info,
                                                                    category: f.category, message: f.title, evidence: f.evidence,
                                                                    recommendation: f.recommendation))
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if !report.recapturePlan.isEmpty {
                            GroupBox("Qué repetir") {
                                VStack(alignment: .leading, spacing: 4) {
                                    ForEach(Array(report.recapturePlan.enumerated()), id: \.offset) { i, step in
                                        Text("\(i + 1). \(step.zone): \(step.how)")
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        if let actions = report.actions, !actions.isEmpty {
                            GroupBox {
                                VStack(alignment: .leading, spacing: 10) {
                                    ForEach(actions) { action in
                                        HStack(alignment: .top, spacing: 10) {
                                            Image(systemName: "wand.and.stars").foregroundStyle(.tint).frame(width: 18)
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(action.title).font(.callout.weight(.medium))
                                                Text(action.reason).font(.caption).foregroundStyle(.secondary)
                                            }
                                            Spacer(minLength: 8)
                                            if assistant.isApplied(action) {
                                                Label("Aplicado", systemImage: "checkmark.circle.fill").labelStyle(.titleAndIcon)
                                                    .font(.caption).foregroundStyle(.green)
                                            } else {
                                                Button("Aplicar") { assistant.apply(action, folder: item.folder) }
                                                    .buttonStyle(.glassProminent)
                                                    .controlSize(.small)
                                                    .disabled(model.selectedIsReconstructing)
                                            }
                                        }
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            } label: {
                                Label("Cambios que propone", systemImage: "wand.and.stars")
                            }
                        }
                        if !report.dimensionProposals.isEmpty {
                            GroupBox("Propuestas para tus cotas") {
                                VStack(alignment: .leading, spacing: 6) {
                                    ForEach(report.dimensionProposals) { p in
                                        HStack {
                                            VStack(alignment: .leading) {
                                                Text("\(p.dimensionID) ↔ \(p.featureIDs.joined(separator: " + "))").bold()
                                                Text(p.explanation).font(.caption).foregroundStyle(.secondary)
                                            }
                                            Spacer()
                                            Button("Confirmar") { Task { await assistant.confirm(p, folder: item.folder) } }
                                                .disabled(assistant.diagnostics == nil)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .padding()
            }
    }

    private var conversation: some View {
        VStack(spacing: 0) {
            if assistant.chat.isEmpty {
                ContentUnavailableView {
                    Label("Sin conversación", systemImage: "sparkles")
                } description: {
                    Text("«Revisar escaneo» le da al asistente el diagnóstico, la captura, la escala y el proceso. Aquí verás lo que piensa y cada paso que da.")
                }
                .frame(maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(assistant.chat) { item in ChatRow(item: item).id(item.id) }
                            if assistant.running, !(assistant.chat.last?.running ?? false) {
                                HStack(spacing: 8) {
                                    ProgressView().controlSize(.small)
                                    Text(assistant.diagnosticsStep ?? "Pensando…").font(.caption).foregroundStyle(.secondary)
                                }
                                .id("working")
                            }
                        }
                        .padding(14)
                    }
                    .onChange(of: assistant.chat.count) {
                        withAnimation(.snappy) {
                            if assistant.running { proxy.scrollTo("working", anchor: .bottom) }
                            else if let last = assistant.chat.last?.id { proxy.scrollTo(last, anchor: .bottom) }
                        }
                    }
                }
            }
            Divider()
            HStack(spacing: 8) {
                TextField(assistant.canAsk || assistant.running ? "Pregunta al asistente sobre este escaneo…"
                          : "Lanza una revisión para poder preguntar", text: $question, axis: .vertical)
                    .lineLimit(1...4)
                    .textFieldStyle(.plain)
                    .onSubmit { send() }
                Button { send() } label: { Image(systemName: "arrow.up.circle.fill").font(.title2) }
                    .buttonStyle(.plain)
                    .foregroundStyle(question.isEmpty || !assistant.canAsk ? Color.secondary : Color.accentColor)
                    .disabled(question.isEmpty || !assistant.canAsk)
                    .help("Enviar")
                if assistant.running {
                    Button(role: .destructive) { assistant.stop() } label: { Image(systemName: "stop.circle.fill").font(.title2) }
                        .buttonStyle(.plain)
                        .help("Detener")
                }
            }
            .padding(10)
            .background(.bar)
        }
    }

    func send() {
        // La tecla Retorno llega aquí aunque el botón esté desactivado: misma condición que el botón.
        guard assistant.canAsk, !question.isEmpty else { return }
        let q = question
        question = ""
        assistant.ask(q)
    }
}

/// Imagen del disco cargada fuera del cuerpo de la vista (antes se releía del disco en cada redibujado).
struct DiskImage: View {
    let url: URL
    @ViewState private var image: NSImage?

    var body: some View {
        ZStack {
            if let image { Image(nsImage: image).resizable().scaledToFit() } else { Rectangle().fill(.quaternary) }
        }
        .task(id: url) {
            let url = url
            image = await Task.detached(priority: .utility) { NSImage(contentsOf: url) }.value
        }
    }
}

struct ChatRow: View {
    let item: AssistantModel.ChatItem

    var body: some View {
        switch item.kind {
        case .user(let t):
            Text(t)
                .textSelection(.enabled)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(Color.accentColor.opacity(0.18), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .frame(maxWidth: .infinity, alignment: .trailing)
        case .assistant(let t):
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "sparkles").foregroundStyle(.tint).frame(width: 18)
                Text((try? AttributedString(markdown: t, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(t))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(10)
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        case .thinking(let t):
            ThinkingRow(text: t)
        case .tool(let name, let summary, let images, let isError):
            ToolStepRow(name: name, arguments: item.arguments, summary: summary, images: images, isError: isError, running: item.running)
        case .notice(let t):
            Label(t, systemImage: "info.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
        }
    }
}

/// El razonamiento del modelo: plegado (primeras líneas) y desplegable entero.
struct ThinkingRow: View {
    let text: String
    @ViewState private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { withAnimation(.snappy) { expanded.toggle() } } label: {
                HStack(spacing: 6) {
                    Image(systemName: "brain").foregroundStyle(.purple)
                    Text("Razonamiento").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(expanded ? "Ocultar el razonamiento" : "Ver el razonamiento entero")
            Text((try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text))
                .font(.callout)
                .italic()
                .foregroundStyle(.secondary)
                .lineLimit(expanded ? nil : 3)
                .textSelection(.enabled)
        }
        .padding(.leading, 10)
        .overlay(alignment: .leading) { Capsule().fill(.purple.opacity(0.35)).frame(width: 2) }
    }
}

/// Un paso del asistente: qué herramienta usa, con qué y cómo ha ido.
struct ToolStepRow: View {
    let name: String
    let arguments: String?
    let summary: String
    let images: [NSImage]
    let isError: Bool
    let running: Bool

    var body: some View {
        let step = AssistantStepStyle.describe(name: name, arguments: arguments)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: step.symbol).foregroundStyle(.tint).frame(width: 18)
                Text(step.title).font(.callout.weight(.medium))
                Spacer(minLength: 4)
                if running {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: isError ? "xmark.circle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(isError ? .red : .green)
                }
            }
            if !summary.isEmpty {
                Text(summary).font(.caption).foregroundStyle(isError ? .red : .secondary).lineLimit(3).textSelection(.enabled)
                    .padding(.leading, 26)
            }
            if !images.isEmpty {
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(Array(images.enumerated()), id: \.offset) { _, img in
                            Image(nsImage: img).resizable().scaledToFit().frame(height: 110)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }
                .padding(.leading, 26)
            }
        }
        .padding(8)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

/// Cómo se presenta cada herramienta del asistente: icono y frase en castellano con lo que pidió.
enum AssistantStepStyle {
    static func describe(name: String, arguments: String?) -> (symbol: String, title: String) {
        let args = arguments.flatMap { try? JSONValue.parse(Data($0.utf8)) }
        switch name {
        case "get_diagnostics": return ("stethoscope", "Revisa el diagnóstico")
        case "get_session_context": return ("doc.text.magnifyingglass", "Repasa la captura, la escala y el proceso")
        case "render_view":
            let view = args?["view"]?.string.flatMap(ViewRenderer.View.init)?.displayName ?? args?["view"]?.string ?? ""
            let mode = args?["mode"]?.string ?? ""
            let detail = [view, mode].filter { !$0.isEmpty }.joined(separator: " · ")
            return ("cube.transparent", detail.isEmpty ? "Mira el modelo" : "Mira el modelo: \(detail)")
        case "list_photos": return ("photo.stack", "Repasa la lista de fotos")
        case "get_photos":
            let n = args?["indices"]?.array?.count ?? 0
            return ("photo.on.rectangle.angled", n > 0 ? "Mira \(n) foto\(n == 1 ? "" : "s") de la captura" : "Mira fotos de la captura")
        case "measure_features": return ("ruler", "Mide rasgos de la pieza")
        case "check_known_dimensions": return ("checklist", "Comprueba tus cotas")
        case "propose_dimension_match": return ("link", "Propone emparejar una cota")
        case "propose_action":
            return ("wand.and.stars", "Propone: " + (args?["title"]?.string ?? "una mejora"))
        case "report_findings": return ("list.bullet.clipboard", "Redacta el informe de hallazgos")
        default: return ("wrench.and.screwdriver", name)
        }
    }
}

// MARK: - Cotas conocidas (pestaña Modelo)

struct KnownDimensionsSection: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem
    let points: [SIMD3<Float>]
    @ViewState private var name = ""
    @ViewState private var kind: KnownDimension.Kind = .diameter
    @ViewState private var nominal = ""
    @ViewState private var tolerance = "0.2"
    @ViewState private var axis = "x"

    var needed: Int { kind == .overall ? 0 : kind == .diameter ? 1 : 2 }

    var body: some View {
        Section("Cotas conocidas") {
            ForEach(item.manifest.knownDimensions, id: \.id) { (d: KnownDimension) in
                KnownDimensionRow(dimension: d) { model.deleteKnownDimension(d.id) }
            }
            TextField("Nombre (p. ej. Agujero de montaje)", text: $name)
            Picker("Tipo", selection: $kind) {
                ForEach(KnownDimension.Kind.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            if kind == .overall {
                Picker("Eje", selection: $axis) { Text("X").tag("x"); Text("Y").tag("y"); Text("Z (alto)").tag("z") }
            } else {
                Text(kind == .diameter ? "Marca un punto sobre el agujero o resalte (punto A), o déjalo sin marcar y deja que el asistente proponga el rasgo."
                     : "Marca los puntos A y B en el visor (en cada cara, para un espesor).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                TextField("Nominal (mm)", text: $nominal)
                TextField("Tolerancia ± (mm)", text: $tolerance)
            }
            Button("Añadir cota") {
                let anchors = points.count >= needed ? Array(points.prefix(needed)) : []
                model.addKnownDimension(name: name.isEmpty ? kind.displayName : name, kind: kind, nominal: nominal, tolerance: tolerance,
                                        anchors: anchors, axis: kind == .overall ? axis : nil)
                name = ""
                nominal = ""
            }
            .disabled(Double(nominal.replacingOccurrences(of: ",", with: ".")) == nil)
        }
    }
}

struct KnownDimensionRow: View {
    let dimension: KnownDimension
    let onDelete: () -> Void

    var detail: String {
        let base = "\(dimension.kind.displayName) " + String(format: "%.2f ± %.2f mm", dimension.nominalMillimeters, dimension.toleranceMillimeters)
        return dimension.hasReferences ? base : base + " · sin referencia"
    }

    var body: some View {
        HStack {
            VStack(alignment: .leading) {
                Text("\(dimension.id) \(dimension.name)")
                Text(detail).font(.caption).foregroundStyle(dimension.hasReferences ? Color.secondary : Color.orange)
            }
            Spacer()
            Button(role: .destructive, action: onDelete) { Image(systemName: "trash") }
                .buttonStyle(.borderless)
        }
    }
}


/// Cambios que el asistente aplicó por su cuenta, con antes/después y «Deshacer».
struct AssistantEditsBox: View {
    let edits: [AssistantEdit]
    let undo: (AssistantEdit) -> Void

    var body: some View {
        GroupBox("Cambios del asistente") {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(edits.reversed()) { edit in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: edit.undone ? "arrow.uturn.backward.circle" : "wand.and.stars")
                            .foregroundStyle(edit.undone ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint)).frame(width: 18)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(edit.title).font(.callout.weight(.medium)).strikethrough(edit.undone)
                            if !edit.reason.isEmpty { Text(edit.reason).font(.caption).foregroundStyle(.secondary) }
                            if let before = edit.before, let after = edit.after {
                                Text(Self.change(before, after)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 8)
                        if edit.undone {
                            Text("Deshecho").font(.caption).foregroundStyle(.secondary)
                        } else {
                            Button("Deshacer") { undo(edit) }.controlSize(.small)
                        }
                    }
                }
                Text("Solo cambian cómo se prepara la pieza para imprimir; la reconstrucción no se toca.")
                    .font(.caption2).foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    static func change(_ a: PrintSnapshot, _ b: PrintSnapshot) -> String {
        func size(_ s: PrintSnapshot) -> String { s.sizeMillimeters.map { String(format: "%.1f", $0) }.joined(separator: " × ") }
        var text = "\(size(a)) → \(size(b)) mm"
        if a.watertight != b.watertight { text += b.watertight ? " · ahora cerrada" : " · ahora abierta" }
        return text
    }
}
