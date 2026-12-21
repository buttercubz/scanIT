import AppKit
import ReconEngine
import ScanCore
import SwiftUI

/// AI panel, next to the viewer: what it is doing, what needs checking, the part measurements and the timeline.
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
                        Toggle("Show the draft in the viewer", isOn: $model.followAI)
                            .help("While the AI draws or fits the model, the viewer shows it live")
                    }
                    AIStepsList(steps: activity.steps)
                } else {
                    Text("Connect your AI (Claude, Codex, Gemini or another) and ask it to improve this part: it looks at the photos, measures, corrects it or rebuilds it with exact shapes. Here you'll see what it does live.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Button { model.showConnectAI = true } label: { Label(ai.activity == nil ? "Connect an AI…" : "Connect another AI…", systemImage: "cable.connector") }
            } header: { Text("AI connected") }

            if let request = model.photoRequests[item.id], request.status != .cancelled { PhotoRequestSection(item: item, request: request) }
            if !ai.toReview.isEmpty || ai.notes != nil { AIReviewSection(notes: ai.notes, findings: ai.toReview) }
            if let exact = ai.exact { MeasuresSection(exact: exact) }
            AITimelineSection(item: item)

            Section {
                Toggle("Can change the part", isOn: $model.aiPermissions.edits)
                    .help("The reconstruction is never touched and every change can be undone. When off, the AI only looks and suggests.")
                Toggle("Can see the photos", isOn: $model.aiPermissions.photos)
                    .help("The photos it asks for are sent to the AI you have connected, with your account. When off, it works only with the mesh and its measurements.")
            } header: { Text("Permissions") } footer: {
                Text("The app stores no keys and connects to no service: the AI program you use does that.")
            }
        }
        .formStyle(.grouped)
        .onAppear { model.ai.load(folder: item.folder) }
        .onChange(of: item.id) { model.ai.load(folder: item.folder) }
    }
}

// MARK: - Live

/// What it is doing right now, with the image it is looking at.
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
                Text(live ? "\(activity.clientName) is working" : "\(activity.clientName) worked on this part").font(.callout.weight(.medium))
                if let last {
                    Text(live && last.finishedAt != nil ? "Thinking about the next step…" : last.title).font(.callout)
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
                .help("The last thing it looked at. Click to see it large")
                .accessibilityLabel("The last thing the AI looked at")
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
        DisclosureGroup("Steps (\(steps.count))", isExpanded: $open) {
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

// MARK: - What to check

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
                        Button(model.stageMark == p ? "Hide" : "Show") { model.stageMark = model.stageMark == p ? nil : p; model.detailMode = .model }
                            .controlSize(.small)
                            .help("Point out the spot in the viewer")
                    }
                }
            }
            if let plan = notes?.recapturePlan, !plan.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text("To photograph again").font(.callout.weight(.medium))
                    ForEach(Array(plan.enumerated()), id: \.offset) { _, step in Text("· \(step.zone): \(step.how)").font(.caption) }
                }
            }
        } header: { Text("What to check") } footer: {
            if let notes { Text("Left by \(notes.author) \(notes.date.formatted(.relative(presentation: .named))).") }
        }
    }
}

// MARK: - Measurements

/// The named dimensions of the exact part: they are corrected by typing a number.
struct MeasuresSection: View {
    @Environment(StudioModel.self) private var model
    let exact: ExactModel
    @ViewState private var draft: [String: Double] = [:]
    @ViewState private var error: String?

    @ViewState private var showAll = false
    /// The ones that fit without covering the timeline; the rest, on request (those being changed are always in view).
    static let few = 6

    static func label(_ name: String, _ note: String?) -> String {
        let text = note ?? name.replacingOccurrences(of: "_", with: " ")
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    /// Only what shows in the field: passing through it rounds to two decimals, and that is not a change.
    var changed: [String: Double] { draft.filter { k, v in exact.model?.params[k].map { abs($0.value - v) >= 0.0051 } ?? false } }

    var body: some View {
        if let shape = exact.model {
            Section {
                if shape.params.isEmpty { Text("This model has no named dimensions.").foregroundStyle(.secondary) }
                let names = shape.params.keys.sorted()
                ForEach(names.enumerated().filter { showAll || $0.offset < Self.few || changed[$0.element] != nil }.map(\.element), id: \.self) { name in
                    let p = shape.params[name]!
                    LabeledContent {
                        HStack(spacing: 6) {
                            if let s = exact.sigmas[name] {
                                Text("±" + s.formatted(.number.precision(.fractionLength(s < 0.095 ? 2 : 1)))).font(.caption).foregroundStyle(s > 0.6 ? .orange : .secondary)
                                    .help(s > 0.6 ? "The photos don't determine it well: check it" : "What may be wrong according to the photos")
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
                    Button(showAll ? "Show less" : "Show all \(names.count) measurements") { withAnimation { showAll.toggle() } }.buttonStyle(.link)
                }
                if model.ai.measuresBusy {
                    HStack { ProgressView().controlSize(.small); Text("Rebuilding the part…").foregroundStyle(.secondary) }
                } else if !changed.isEmpty {
                    HStack {
                        Button("Apply \(changed.count == 1 ? "the change" : "the \(changed.count) changes")") {
                            let changes = changed
                            Task { error = await model.ai.setMeasures(changes); if error == nil { draft = [:] } }
                        }
                        .buttonStyle(.borderedProminent)
                        Button("Discard") { draft = [:]; error = nil }
                    }
                }
                if let error { Label(error, systemImage: "xmark.octagon").font(.caption).foregroundStyle(.red) }
            } header: { Text("Part measurements (\(exact.id))") } footer: {
                VStack(alignment: .leading, spacing: 2) {
                    if let b = shape.base, abs(b.scale - 1) > 1e-6 {
                        Text(String(format: "The scale changed after the model was made: each mm written here is %.4f real mm.", b.scale)).foregroundStyle(.orange)
                    }
                    Text("In millimeters (and degrees). Each change produces a new version and can be undone in the timeline.")
                    if let e = exact.medianError { Text(String(format: "Typical error against the photos: %.2f mm.", e)) }
                }
            }
            .onChange(of: exact.id) { draft = [:] }
        } else {
            Section("Part being printed") {
                Text("\(exact.id): \(exact.kept == true ? "the part from before processing again" : "mesh made elsewhere" + (exact.importedFrom.map { " (\($0))" } ?? "")). It has no measurements to change here.").font(.callout)
            }
        }
    }
}

// MARK: - Timeline

/// Each change to the part, in order: what, who, why and how it turned out. You can view it at any point and return to it.
struct AITimelineSection: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem
    @ViewState private var confirmBack: String?

    var body: some View {
        let edits = model.ai.edits, now = edits.last { !$0.undone }?.id ?? "E0", steps = model.evolutionSteps
        Section {
            if edits.isEmpty, steps.isEmpty {
                Text("No changes yet. Every step by the AI (and every measurement you correct) will stay here, and you'll be able to see in the viewer how the part evolves.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                if steps.count > 1 {
                    Button { model.showEvolution() } label: {
                        Label("See how it evolved", systemImage: "play.fill").frame(maxWidth: .infinity)
                    }
                    .controlSize(.large)
                    .help("Go through the \(steps.count) moments of the part in the viewer, from the scan to the current one")
                } else {
                    Text("Only the text was saved for these changes. From the next change on you'll be able to see in the viewer how the part evolves.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                DraftsRow(title: "Draft in progress", steps: drafts(steps, after: edits.last?.date, until: nil), viewing: model.evolution?.step) { model.showEvolution(at: $0) }
                ForEach(Array(edits.enumerated().reversed()), id: \.element.id) { i, edit in
                    TimelineRow(title: edit.title, subtitle: "\(edit.author ?? "The AI") · \(edit.date.formatted(date: .abbreviated, time: .shortened))", reason: edit.reason,
                                changes: Self.changes(edit), symbol: Self.symbol(edit.tool), isNow: edit.id == now, undone: edit.undone,
                                viewing: viewing(edit.id), canView: steps.contains { $0.id == edit.id }, canGoBack: !edit.undone && edit.id != now,
                                newScan: edit.id == now && edit.tool == AssistantEditLog.reprocessed ? { model.useNewScan(item.id) } : nil,
                                view: { toggle(edit.id) }, back: { confirmBack = edit.id })
                    DraftsRow(title: "Model steps", steps: drafts(steps, after: i > 0 ? edits[i - 1].date : nil, until: edit.date), viewing: model.evolution?.step) {
                        model.showEvolution(at: $0)
                    }
                }
                TimelineRow(title: "Original scan", subtitle: "Before the changes", reason: "", changes: edits.first?.before.map { Self.size($0) } ?? "",
                            symbol: "camera.viewfinder", isNow: now == "E0", undone: false, viewing: viewing("E0"), canView: steps.first?.id == "E0", canGoBack: now != "E0",
                            view: { toggle("E0") }, back: { confirmBack = "E0" })
            }
        } header: { Text("Timeline") }
        .confirmationDialog(backTitle, isPresented: Binding(get: { confirmBack != nil }, set: { if !$0 { confirmBack = nil } }), presenting: confirmBack) { id in
            Button("Return here", role: .destructive) { model.evolution = nil; model.ai.goBack(to: id) }
            Button("Cancel", role: .cancel) {}
        } message: { id in
            Text("Will be undone: " + model.ai.editsAfter(id).map { "“\($0.title)”" }.joined(separator: ", ") + ". The scanned mesh is not touched.")
        }
    }

    private var backTitle: String {
        let n = confirmBack.map { model.ai.editsAfter($0).count } ?? 0
        return n == 1 ? "Undo the last change?" : "Return to this point and undo \(n) changes?"
    }

    private func viewing(_ id: String) -> Bool { model.evolution?.step == id }
    private func toggle(_ id: String) { if viewing(id) { model.evolution = nil } else { model.showEvolution(at: id) } }

    /// The drafts there were between two changes.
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

    /// What actually changed, in one line.
    static func changes(_ e: AssistantEdit) -> String {
        guard let a = e.after else { return "" }
        var parts = [size(a)]
        if let b = e.before {
            if b.holes != a.holes { parts.append("holes \(b.holes) → \(a.holes)") }
            if b.watertight != a.watertight { parts.append(a.watertight ? "now closed" : "left open") }
        }
        if let error = e.photoError { parts.append(String(format: "photo error %.2f mm", error)) }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

/// The drafts the model went through before a change, folded: they are many and small.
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
                    .help("See it in the viewer")
                }
            } label: { Text("\(title) (\(steps.count))").font(.caption).foregroundStyle(.secondary) }
        }
    }
}

struct TimelineRow: View {
    let title: String, subtitle: String, reason: String, changes: String, symbol: String
    let isNow: Bool, undone: Bool, viewing: Bool, canView: Bool, canGoBack: Bool
    /// Only on a reprocess that kept the part: print the new reconstruction.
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
                    if isNow { Text("Current").font(.caption2.weight(.semibold)).foregroundStyle(.tint) }
                    if undone { Text("Undone").font(.caption2).foregroundStyle(.secondary) }
                }
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
                if !changes.isEmpty { Text(changes).font(.caption.monospacedDigit()) }
                if !reason.isEmpty { Text(reason).font(.caption).foregroundStyle(.secondary).lineLimit(3).help(reason) }
                if canView || canGoBack || newScan != nil {
                    HStack(spacing: 10) {
                        if canView { Button(viewing ? "Stop viewing it" : "View like this", action: view) }
                        if canGoBack { Button("Return here…", action: back) }
                        if let newScan { Button("Use the new scan", action: newScan).help("Print the new reconstruction. The previous part stays in the timeline.") }
                    }
                    .buttonStyle(.link).font(.caption)
                }
            }
        }
        .opacity(undone ? 0.55 : 1)
    }
}

// MARK: - Connect

/// How to connect each AI program: the app is the MCP server, so it's a matter of copying one line.
struct ConnectAIView: View {
    @Environment(\.dismiss) private var dismiss
    @ViewState private var client = Client.claudeCode
    @ViewState private var copied = false

    enum Client: String, CaseIterable, Identifiable {
        case claudeCode = "Claude Code", claudeDesktop = "Claude (app)", codex = "Codex", gemini = "Gemini CLI", other = "Other"
        var id: String { rawValue }
    }

    /// This same program, started as a server.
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
        case .claudeCode: "Paste this line into Terminal and open a new Claude Code conversation."
        case .claudeDesktop: "In Claude: Settings › Developer › Edit Config. Add this to the file (if there are other servers already, just the scanit part) and reopen the app."
        case .codex: "Paste this line into Terminal and open a new Codex conversation."
        case .gemini: "Paste this line into Terminal and open Gemini CLI."
        case .other: "Any program that supports local MCP servers (stdio) works. Most of them use this format."
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Connect an AI").font(.title2.weight(.semibold))
            Text("The AI you already use, with your account, can see your scans, measure them in the photos and improve the part. ReconStudio is the server: there is nothing else to install and no key to hand over.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Picker("Program", selection: $client) { ForEach(Client.allCases) { Text($0.rawValue).tag($0) } }
                .pickerStyle(.segmented).labelsHidden()
            Text(how).fixedSize(horizontal: false, vertical: true)
            Text(text)
                .font(.callout.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(.background.secondary, in: .rect(cornerRadius: 8))
            HStack {
                Button(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    copied = true
                }
                .buttonStyle(.borderedProminent)
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Divider()
            Text("Then ask it something like:").font(.callout)
            Text("“With scanit, look at my latest scan and rebuild the part with exact shapes; when you're done, tell me what I need to check.”")
                .italic().textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
        .frame(width: 560)
        .onChange(of: client) { copied = false }
    }
}
