import AppKit
import ImageIO
import ReconEngine
import ScanCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - App

/// In the macOS 27 SDK, `@State` resolves as a macro (SwiftUIMacros), which only comes with Xcode. The `SwiftUI.State`
/// property wrapper still exists: this alias lets ReconStudio also compile with the Command Line Tools (`swift run
/// reconstudio`) without changing behavior.
typealias ViewState<Value> = SwiftUI.State<Value>

public struct ReconStudioScene: SwiftUI.Scene {
    /// One for the whole app. `@State var model = StudioModel()` created another one every time SwiftUI rebuilt the scene,
    /// and even though unused they stayed alive: they watched the library and resumed processing on their own.
    @ViewState private var model = StudioModel.main

    public init() {}

    public var body: some SwiftUI.Scene {
        WindowGroup("ReconStudio") {
            StudioRootView()
                .environment(model)
                // The views adapt (Live, Photos, Diagnosis): the window can be smaller.
                .frame(minWidth: 980, minHeight: 640)
                .onAppear { model.autostartReceiver() }
        }
        .commands {
            CommandGroup(after: .newItem) {
                Button("Import folder…") { StudioRootView.pickFolder(model) }
                    .keyboardShortcut("i")
                Divider()
                Button("Calibration sheet…") { model.showSheetWizard = true }
                    .keyboardShortcut("k", modifiers: [.command, .shift])
                Button("Connect an AI…") { model.showConnectAI = true }
                // Needed before the first session: it cannot depend on having one open.
                ForEach(CalibrationSheet.Paper.allCases, id: \.self) { paper in
                    Button("Save calibration sheet in \(paper.displayName)…") { model.saveSheetPDF(paper: paper) }
                }
                Button("Save reference part to print…") { model.saveReferenceSTL() }
                Button("Save risers to print…") { model.saveRisersSTL() }
            }
            CommandMenu("Session") {
                Button("Process") { model.process() }
                    .keyboardShortcut("p", modifiers: [.command, .shift])
                    .disabled(model.selected == nil)
                Button("Export for printing…") { model.exportSTL() }
                    .keyboardShortcut("e")
                    .disabled(model.selected?.hasModel != true)
                Button("Record demo video…") { model.showDemoVideo = true }
                    .keyboardShortcut("d", modifiers: [.command, .shift])
                    .disabled(model.selected?.hasModel != true || model.selectedIsReconstructing)
                Divider()
                Button("Move to Trash") { model.trashSession() }
                    .keyboardShortcut(.delete, modifiers: .command)
                    .disabled(model.selected == nil || model.showLive)
                Divider()
                Button("Refresh library") { model.reload() }
                    .keyboardShortcut("r")
                Button(model.showInspector ? "Hide inspector" : "Show inspector") { model.showInspector.toggle() }
                    .keyboardShortcut("i", modifiers: [.command, .option])
            }
            GuideCommands()
        }

        Window("ReconStudio Guide", id: StudioGuideView.windowID) {
            StudioGuideView()
        }
        .defaultSize(width: 860, height: 580)
    }
}

public enum ReconStudioMain {
    /// `ReconStudio mcp [folder]`: the same program acts as an MCP server, without windows. So connecting an AI is just
    /// pointing at the app, and the server is updated with it. It does not return if that was the case.
    public static func serveMCPIfAsked() {
        let arguments = CommandLine.arguments
        guard arguments.count > 1, arguments[1] == "mcp" else { return }
        MemoryRelief.relaunchIfNeeded()
        let root = arguments.count > 2 && !arguments[2].hasPrefix("-") ? URL(fileURLWithPath: (arguments[2] as NSString).expandingTildeInPath, isDirectory: true) : MCPServer.defaultRoot
        Task.detached { await MCPServer.run(root: root); exit(0) }
        dispatchMain()
    }

    /// Entry point of the development executable (`swift run reconstudio`).
    @MainActor public static func main() {
        serveMCPIfAsked()
        MemoryRelief.relaunchIfNeeded() // without Info.plist
        NSApplication.shared.setActivationPolicy(.regular)
        ReconStudioDevApp.main()
    }
}

struct ReconStudioDevApp: App {
    var body: some SwiftUI.Scene { ReconStudioScene() }
}

// MARK: - Root

struct StudioRootView: View {
    @Environment(StudioModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    /// Last version of the guide that opened on its own: it appears at launch the first time (or if it changes a lot).
    @AppStorage("guideVersionSeen") private var guideVersionSeen = 0
    /// Window width: below `compactToolbarWidth` the view picker shows only icons, so that the toolbar does not hide
    /// "Process" or the inspector button behind the overflow chevron.
    @ViewState private var windowWidth: CGFloat = 1200
    static let compactToolbarWidth: CGFloat = 1120

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            SessionSidebar()
                .navigationSplitViewColumnWidth(min: 250, ideal: 290, max: 380)
        } detail: {
            Group {
                if model.showLive, model.liveActive {
                    LiveCaptureView()
                } else if let item = model.selected {
                    SessionDetailView(item: item)
                        .id(item.id)
                } else {
                    ContentUnavailableView {
                        Label("No scans", systemImage: "cube.transparent")
                    } description: {
                        Text("Scan a part with the iPhone or import a folder of photos.")
                    } actions: {
                        Button("Import folder…") { Self.pickFolder(model) }
                        Button("How to use it") { openWindow(id: StudioGuideView.windowID) }
                    }
                }
            }
            // In live mode the inspector has nothing to show: it is hidden and the capture gains the space. (when it is
            // hidden in live mode, the panel reports that it closed: that must not erase the user's preference)
            .inspector(isPresented: Binding(get: { model.showInspector && !model.showLive },
                                            set: { if !model.showLive { model.showInspector = $0 } })) {
                Group {
                    if let item = model.selected, !model.showLive {
                        SessionInspector(item: item)
                    } else {
                        ContentUnavailableView("No selection", systemImage: "sidebar.trailing")
                    }
                }
                .inspectorColumnWidth(min: 300, ideal: 340, max: 480)
            }
        }
        .toolbar { toolbar }
        .sheet(isPresented: $model.showConnectAI) { ConnectAIView() }
        .sheet(isPresented: $model.showDemoVideo) {
            if let item = model.selected { DemoVideoView(loader: DemoLoader(item: item, steps: model.evolutionSteps)) }
        }
        .sheet(isPresented: Binding(get: { model.showSheetWizard }, set: { model.showSheetWizard = $0 })) {
            SheetWizardSheet().environment(model)
        }
        .onAppear {
            if guideVersionSeen < Guide.version {
                guideVersionSeen = Guide.version
                openWindow(id: StudioGuideView.windowID)
            }
        }
        .overlay(alignment: .bottom) { BannerView() }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { windowWidth = $0 }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if let item = model.selected, !model.showLive {
            ToolbarItem(placement: .principal) {
                // A macOS segment only respects the system label styles: hence two branches.
                if windowWidth < Self.compactToolbarWidth {
                    DetailPicker().labelStyle(.iconOnly).frame(width: 180)
                } else {
                    DetailPicker().labelStyle(.titleOnly).frame(width: 360)
                }
            }
            ToolbarItem(placement: .primaryAction) { PrimaryAction(item: item) }
        }
        ToolbarItemGroup(placement: .secondaryAction) {
            Button { Self.pickFolder(model) } label: { Label("Import", systemImage: "square.and.arrow.down") }
                .disabled(model.isImporting)
                .help("Import a session folder or a photo folder (⌘I)")
            Button { openWindow(id: StudioGuideView.windowID) } label: { Label("Guide", systemImage: "questionmark.circle") }
                .help("How to use ReconStudio and the iPhone app (⌘?)")
        }
        ToolbarItem(placement: .automatic) {
            Button { model.showInspector.toggle() } label: { Label("Inspector", systemImage: "sidebar.trailing") }
                .disabled(model.showLive) // no inspector in live mode
                .help("Show or hide the inspector (⌥⌘I)")
        }
    }

    @MainActor static func pickFolder(_ model: StudioModel) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Import"
        panel.message = "Choose a session folder (with session.json) or a photo folder"
        if panel.runModal() == .OK, let url = panel.url { model.importFolder(url) }
    }
}

/// Model, Photos and Diagnosis picker. A separate view: reading the tab here means only it is rebuilt when the tab changes,
/// and not the whole window (sidebar, inspector and toolbar).
struct DetailPicker: View {
    @Environment(StudioModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Picker("View", selection: $model.detailMode) {
            ForEach(StudioModel.DetailMode.allCases) { mode in
                Label(mode.title, systemImage: mode.symbol).tag(mode).help(mode.title)
            }
        }
        .pickerStyle(.segmented)
    }
}

/// The session's main action: process, cancel or export the STL.
struct PrimaryAction: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem

    var body: some View {
        if model.isQueuedOrProcessing(item.id) {
            Button(role: .destructive) { model.cancelProcessing(item.id) } label: {
                Label(model.autoRunningID == item.id ? "Stop" : "Remove from queue", systemImage: "stop.fill")
            }
            .help("Stops processing; the previous model is kept")
        } else if item.autoUpToDate || (item.hasModel && item.manifest.effectiveScale.source != .none) {
            Button { model.exportSTL() } label: { Label("Export for printing", systemImage: "square.and.arrow.up") }
                .buttonStyle(.glassProminent)
                .disabled(model.exportBusy || model.selectedIsReconstructing)
                .help("Writes part_scaled_mm.stl in millimeters and shows it in the Finder (⌘E)")
        } else {
            Button { model.process(item.id) } label: { Label("Process", systemImage: "wand.and.sparkles") }
                .buttonStyle(.glassProminent)
                .disabled(item.manifest.activeShots.count < 3 || model.runningSessionID != nil && model.runningSessionID != item.id)
                .help("From photos to STL: pruning, reconstruction, scale, part crop and diagnosis (⇧⌘P)")
        }
    }
}

/// Floating bottom notice, with an optional action.
struct BannerView: View {
    @Environment(StudioModel.self) private var model

    var body: some View {
        if let banner = model.banner {
            HStack(spacing: 12) {
                Text(banner.text).lineLimit(3)
                if let title = banner.actionTitle, let action = banner.action {
                    Button(title) { model.perform(action) }
                        .buttonStyle(.glassProminent)
                        .controlSize(.small)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .glassEffect(.regular, in: .capsule)
            .padding(.bottom, 18)
            .onTapGesture { model.banner = nil }
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .task(id: banner) {
                // Notices with an action last longer: there has to be time to click it.
                try? await Task.sleep(for: .seconds(banner.action == nil ? 6 : 15))
                if model.banner == banner { withAnimation { model.banner = nil } }
            }
        }
    }
}

// MARK: - Sidebar

/// "Live" row: it reads `live` on its own, so that its changes do not redraw the whole sidebar.
struct LiveSidebarRow: View {
    @Environment(StudioModel.self) private var model

    var body: some View {
        if let live = model.live { LiveRow(live: live) }
    }
}

struct SessionSidebar: View {
    @Environment(StudioModel.self) private var model

    var body: some View {
        List(selection: Binding(get: { model.showLive ? nil : model.selectedID }, set: { model.select($0) })) {
            if model.liveActive {
                Section("Live") {
                    Button { model.showLive = true } label: { LiveSidebarRow() }
                        .buttonStyle(.plain)
                        .listRowBackground(model.showLive ? Color.accentColor.opacity(0.2) : nil)
                }
            }
            Section("Scans") {
                ForEach(model.visibleSessions) { item in
                    SessionRow(item: item)
                        .tag(item.id)
                        .contextMenu {
                            Button("Process") { model.process(item.id) }
                            Button("Show in Finder") { model.reveal(item.folder.root) }
                            if item.hasSTL { Button("Show the STL") { model.reveal(item.folder.scaledSTLURL) } }
                            Menu("Add the photos from another scan") {
                                // Same object, another pass: e.g. the TrueDepth scan (infrared depth).
                                ForEach(model.sessions.filter { $0.id != item.id }) { other in
                                    Button("“\(other.manifest.name)” · \(other.manifest.shots.count) photos"
                                           + (other.manifest.depthSourcesUsed.isEmpty ? "" : " · " + other.manifest.depthSourcesUsed.map(\.displayName).joined(separator: "/"))) {
                                        model.mergeSessions(into: item.id, from: other.id)
                                    }
                                }
                            }
                            Divider()
                            Button("Move to Trash", systemImage: "trash", role: .destructive) { model.trashSession(item.id) }
                        }
                }
            }
        }
        .listStyle(.sidebar)
        .searchable(text: Binding(get: { model.librarySearch }, set: { model.librarySearch = $0 }), placement: .sidebar,
                    prompt: "Search scans")
        .toolbar {
            ToolbarItem {
                Menu {
                    Picker("Sort by", selection: Binding(get: { model.librarySort }, set: { model.librarySort = $0 })) {
                        ForEach(StudioModel.LibrarySort.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.inline)
                } label: { Label("Sort", systemImage: "arrow.up.arrow.down") }
                .help("Sort the library")
            }
        }
        .overlay {
            if !model.sessions.isEmpty, model.visibleSessions.isEmpty {
                ContentUnavailableView.search(text: model.librarySearch)
            }
        }
        // ⌫ key (and Edit › Delete) on the selected scan, as in the Finder.
        .onDeleteCommand { if !model.showLive { model.trashSession() } }
        .safeAreaInset(edge: .bottom) {
            ReceiverCard()
                .padding(10)
        }
    }
}

struct LiveRow: View {
    let live: StudioModel.LiveCapture

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle().fill(live.isConnected ? Color.red.gradient : Color.gray.gradient).frame(width: 30, height: 30)
                Image(systemName: live.isConnected ? "dot.radiowaves.left.and.right" : "pause.fill")
                    .font(.caption.bold()).foregroundStyle(.white)
                    // Without `.symbolEffect(.pulse)`: it was an infinite animation while the iPhone is connected and, with
                    // Liquid Glass, every frame of the sidebar cost ~30% of the main thread (measured).
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(live.deviceName).font(.headline).lineLimit(1)
                Text(live.isConnected ? "\(live.state?.shotCount ?? 0) photos · capturing" : "Capture finished")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 3)
    }
}

struct SessionRow: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem
    @ViewState private var thumbnail: NSImage?

    /// Changes when there is a new render of the part (end of processing) or the first photo changes.
    private var thumbnailKey: String {
        (item.autoReport?.finishedAt?.timeIntervalSince1970).map { "render-\($0)" } ?? (item.thumbnailShot?.sha256 ?? "")
    }

    var body: some View {
        HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(.quaternary)
                .frame(width: 46, height: 46)
                .overlay { if let thumbnail { Image(nsImage: thumbnail).resizable().scaledToFill() } }
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(item.manifest.name).font(.headline).lineLimit(1)
                HStack(spacing: 4) {
                    Text("\(item.manifest.activeShots.count) photos")
                    Text("·")
                    Text(item.manifest.createdAt, format: .relative(presentation: .named))
                }
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                StatusBadge(item: item)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 3)
        .task(id: thumbnailKey) {
            // With the part already reconstructed, its render (without background) says more than the first photo.
            let render = Diagnostics.imagesDirectory(item.folder).appending(path: "iso-texture.png")
            if FileManager.default.fileExists(atPath: render.path) {
                thumbnail = await ThumbnailLoader.shared.thumbnail(for: render, key: thumbnailKey)
            } else if let shot = item.thumbnailShot {
                thumbnail = await ThumbnailLoader.shared.thumbnail(for: try? item.folder.resolve(shot.frameFile), key: shot.sha256)
            }
        }
    }
}

/// A session's status in a pill: processing, queued, STL ready, error…
struct StatusBadge: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem

    var body: some View {
        let (text, symbol, color) = status
        HStack(spacing: 4) {
            if model.autoRunningID == item.id || (model.runningSessionID == item.id && model.autoRunningID == nil) {
                ProgressView(value: model.progress).progressViewStyle(.circular).controlSize(.mini)
            } else {
                Image(systemName: symbol)
            }
            Text(text)
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(color)
        .padding(.horizontal, 7).padding(.vertical, 2)
        .background(color.opacity(0.14), in: Capsule())
    }

    var status: (String, String, Color) {
        if model.autoRunningID == item.id {
            return ("\(model.autoProgress?.stage.displayName ?? "Processing") \(Int((model.autoProgress?.fraction ?? 0) * 100))%", "", .accentColor)
        }
        if model.runningSessionID == item.id { return ("Reconstructing \(Int(model.progress * 100))%", "", .accentColor) }
        if model.autoQueue.contains(item.id) || model.queue.contains(item.id) { return ("Queued", "clock", .secondary) }
        if model.liveCaptureRoot == item.id, item.manifest.captureFinishedAt == nil {
            return ("Capturing", "dot.radiowaves.left.and.right", .red)
        }
        if item.autoUpToDate { return ("STL ready", "checkmark.seal.fill", .green) }
        if let r = item.autoReport, !r.succeeded, r.fingerprint == AutoPipeline.fingerprint(item.manifest) {
            return (r.error == "Cancelled" ? "Cancelled" : "Error", "exclamationmark.triangle.fill", r.error == "Cancelled" ? Color.secondary : Color.orange)
        }
        if item.hasSTL { return ("STL", "cube.fill", .green) }
        if item.hasModel { return ("Reconstructed", "cube", .blue) }
        return ("Not processed", "circle.dashed", .secondary)
    }
}

/// Wi‑Fi receiver: switch, code for the iPhone and recent activity.
struct ReceiverCard: View {
    @Environment(StudioModel.self) private var model
    @ViewState private var showActivity = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: model.isServerRunning ? "wifi" : "wifi.slash")
                    .foregroundStyle(model.isServerRunning ? .green : .secondary)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 0) {
                    Text("Wi‑Fi receiver").font(.subheadline.weight(.semibold))
                    Text(model.serverStatus).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Toggle("Wi‑Fi receiver", isOn: Binding(get: { model.isServerRunning },
                                                       set: { $0 ? model.startServer() : model.stopServer() }))
                    .toggleStyle(.switch).labelsHidden().controlSize(.mini)
            }
            if model.isServerRunning {
                HStack(alignment: .firstTextBaseline) {
                    Text(model.pairingCode.chunked)
                        .font(.system(size: 24, weight: .semibold, design: .rounded).monospacedDigit())
                        .textSelection(.enabled)
                        .help("Code for the iPhone")
                    Spacer()
                    Button { model.regeneratePairingCode() } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless)
                        .help("Generate a new code: already paired iPhones will have to type it")
                }
                Text("Code for the iPhone").font(.caption2).foregroundStyle(.secondary)
            }
            if !model.transferLog.isEmpty || !model.incompleteTransfers.isEmpty {
                DisclosureGroup("Activity", isExpanded: $showActivity) {
                    VStack(alignment: .leading, spacing: 3) {
                        if model.receivedBytes > 0 {
                            Text("Received: \(ByteCountFormatter.string(fromByteCount: model.receivedBytes, countStyle: .file))")
                        }
                        ForEach(model.transferLog.prefix(8)) { line in
                            Text(line.text).lineLimit(1).help(line.text)
                        }
                        if !model.incompleteTransfers.isEmpty {
                            let bytes = model.incompleteTransfers.reduce(Int64(0)) { $0 + $1.bytes }
                            HStack {
                                Text("\(model.incompleteTransfers.count) unfinished transfer(s) · \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))")
                                    .foregroundStyle(.orange)
                                Spacer()
                                Button("Delete") { model.deleteIncompleteTransfers() }.controlSize(.mini)
                                    .help("Sending the session again from the iPhone resumes it where it left off; delete them if you no longer want them.")
                            }
                        }
                    }
                    .font(.caption2).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.caption)
            }
        }
        .padding(12)
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
    }
}

extension String {
    /// "123456" → "123 456" (easier to read and type).
    var chunked: String {
        guard count == 6 else { return self }
        return String(prefix(3)) + " " + String(suffix(3))
    }
}

// MARK: - Detail

struct SessionDetailView: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem

    var body: some View {
        KeptTabs(tabs: StudioModel.DetailMode.allCases, selected: model.detailMode, data: item, prepared: [.photos, .diagnostics]) { mode in
            switch mode {
            case .model: ModelStage(item: item)
            case .photos: PhotosView(item: item)
            case .diagnostics: DiagnosticsTab(item: item)
            }
        }
        .navigationTitle(item.manifest.name)
        .navigationSubtitle(subtitle)
    }

    var subtitle: String {
        var parts = ["\(item.manifest.activeShots.count) of \(item.manifest.shots.count) photos"]
        if item.manifest.guided != nil { parts.append("guided capture") }
        if item.manifest.hasDepth { parts.append(item.manifest.depthSourcesUsed.filter(\.isMetric).map(\.displayName).joined(separator: " + ")) }
        let scale = item.manifest.effectiveScale
        if scale.source != .none { parts.append("scale: \(StudioModel.scaleName(scale.source).lowercased())") }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Photos

struct PhotosView: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem
    @AppStorage("photosShowMasks") private var showMasks = true
    @AppStorage("photosThumbSize") private var size = 150.0

    var median: Double {
        let v = model.quality.values.map(\.laplacianVariance).sorted()
        return v.isEmpty ? 0 : v[v.count / 2]
    }

    var hasMasks: Bool { item.manifest.shots.contains { $0.maskFile != nil } }

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: size), spacing: 12)], spacing: 12) {
                ForEach(item.manifest.shots) { shot in
                    ShotCell(folder: item.folder, shot: shot, quality: model.quality[shot.index], median: median,
                             showMask: showMasks && hasMasks)
                        .onTapGesture { model.toggleExcluded(shot.index) }
                        .help(shot.excluded ? "Excluded: click to include it again" : "Click to exclude it from reconstruction")
                }
            }
            .padding(16)
        }
        .safeAreaInset(edge: .top) {
            GlassEffectContainer {
                // With titles if they fit; if not, only icons (with their help tag on hover), never truncated.
                ByWidth(from: 1040) { photoActions(item, compact: false) } narrow: { photoActions(item, compact: true) }
                .buttonStyle(.glass)
                .disabled(model.qaProgress != nil)
                .padding(.horizontal, 14).padding(.vertical, 8)
            }
            .padding(.horizontal, 12).padding(.top, 8)
        }
    }

    private func photoActions(_ item: StudioModel.SessionItem, compact: Bool) -> some View {
                HStack(spacing: 10) {
                    Group {
                        Button { model.runQA(prune: true) } label: { Label("Analyze and prune", systemImage: "wand.and.rays") }
                            .help("Analyze and prune: discards blurry, blown-out or repeated photos. What you exclude by hand is respected.")
                        Button { model.runQA(prune: false) } label: { Label("Analyze only", systemImage: "chart.bar") }
                            .help("Analyze only: measures sharpness and exposure without excluding anything")
                        Button { model.includeAll() } label: { Label("Include all", systemImage: "checkmark.circle") }
                            .help("Include all: uses the excluded photos again")
                        Button { model.regeneratePartMasks() } label: { Label("Isolate the part", systemImage: "person.crop.rectangle.badge.plus") }
                            .help("Isolate the part: recomputes in each photo the mask of the part alone (without the sheet or the table) and removes from the mesh the bits of sheet stuck to the base. When processing again they are also used to reconstruct: just as accurate and faster")
                            .disabled(model.partMasksProgress != nil)
                    }
                    .labelStyle(AdaptiveLabelStyle(compact: compact))
                    if let p = model.qaProgress ?? model.partMasksProgress { ProgressView(value: p).frame(width: compact ? 60 : 120) }
                    Spacer()
                    if hasMasks {
                        Toggle(isOn: $showMasks) { Label("Masks", systemImage: "person.crop.rectangle") }
                            .toggleStyle(.button)
                            .help("Highlights what the mask considers the part (in old captures, the whole sheet: click “Isolate the part”)")
                    }
                    Slider(value: $size, in: 100...260).frame(width: 100).help("Thumbnail size")
                    let active = item.manifest.activeShots.count, excluded = item.manifest.shots.filter(\.excluded).count
                    Text(compact ? "\(active)/\(active + excluded)" : "\(active) active · \(excluded) excluded")
                        .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                        .lineLimit(1)
                        .help("\(active) active photos · \(excluded) excluded")
                }
    }
}


/// Title and icon, or only the icon when there is no room (the button's help tag says what it does).
struct AdaptiveLabelStyle: LabelStyle {
    var compact: Bool
    func makeBody(configuration: Configuration) -> some View {
        // The system styles keep the name for VoiceOver even if only the icon is visible.
        if compact {
            Label(configuration).labelStyle(.iconOnly)
        } else {
            Label(configuration).labelStyle(.titleAndIcon)
        }
    }
}

struct ShotCell: View {
    let folder: SessionFolder
    let shot: ShotRecord
    let quality: FrameQuality?
    let median: Double
    var showMask = false
    @ViewState private var image: NSImage?
    @ViewState private var mask: NSImage?

    var relative: Double? {
        guard let q = quality, median > 0 else { return nil }
        return q.laplacianVariance / median
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ZStack(alignment: .topTrailing) {
                Rectangle().fill(.quaternary)
                    .aspectRatio(3 / 4, contentMode: .fit)
                    .overlay {
                        if let image {
                            if showMask, let mask {
                                // Dimmed background and the part in full color, cut out with the mask.
                                ZStack {
                                    Image(nsImage: image).resizable().scaledToFill().opacity(0.25).saturation(0)
                                    Image(nsImage: image).resizable().scaledToFill()
                                        .mask { Image(nsImage: mask).resizable().scaledToFill().luminanceToAlpha() }
                                }
                            } else {
                                Image(nsImage: image).resizable().scaledToFill()
                            }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .opacity(shot.excluded ? 0.35 : 1)
                    .overlay {
                        if shot.excluded {
                            Image(systemName: "eye.slash.fill").font(.title2).foregroundStyle(.white).shadow(radius: 4)
                        }
                    }
                HStack(spacing: 3) {
                    if shot.arkit != nil { Image(systemName: "arkit") }
                    if shot.depthFile != nil { Image(systemName: "dot.radiowaves.left.and.right") }
                    if shot.maskFile != nil { Image(systemName: "person.crop.rectangle") }
                }
                .font(.caption2).padding(.horizontal, 5).padding(.vertical, 3)
                .glassEffect(.regular, in: .capsule)
                .padding(5)
            }
            HStack(spacing: 4) {
                Text("#\(shot.index)").fontWeight(.semibold)
                Text(shot.ring.displayName).foregroundStyle(.secondary)
                Spacer()
                if let r = relative {
                    Text(String(format: "%.0f%%", r * 100))
                        .foregroundStyle(r < 0.35 ? .red : r < 0.7 ? .orange : .green)
                        .help("Sharpness relative to the session median")
                }
            }
            .font(.caption).monospacedDigit()
            if let reason = shot.exclusionReason, shot.excluded {
                Text(reason).font(.caption2).foregroundStyle(.red).lineLimit(2)
            }
        }
        .task(id: shot.sha256) { image = await ThumbnailLoader.shared.thumbnail(for: try? folder.resolve(shot.frameFile), key: shot.sha256) }
        .task(id: showMask ? shot.maskSHA256 : nil) {
            guard showMask, let path = shot.maskFile, let sha = shot.maskSHA256 else { return }
            mask = await ThumbnailLoader.shared.thumbnail(for: try? folder.resolve(path), key: "mask-" + sha)
        }
    }
}

/// Thumbnails of the photo grid: cache by content, few decodes at a time and none for cells that have already left the
/// screen. Before, each cell decoded its whole 48 MP photo, with no limit or cache.
actor ThumbnailLoader {
    static let shared = ThumbnailLoader()
    private let cache = NSCache<NSString, NSImage>()
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private static let maxConcurrent = 4

    /// By memory, not by count: 800 thumbnails were about 300 MB. With 64, about 160 fit, several screens of the grid.
    init() { cache.totalCostLimit = 64 << 20 }

    func thumbnail(for url: URL?, key: String) async -> NSImage? {
        guard let url else { return nil }
        if let hit = cache.object(forKey: key as NSString) { return hit }
        if running >= Self.maxConcurrent {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            running += 1
        }
        defer {
            if waiters.isEmpty { running -= 1 } else { waiters.removeFirst().resume() }
        }
        // The cell may have left the screen while waiting its turn.
        if Task.isCancelled { return nil }
        if let hit = cache.object(forKey: key as NSString) { return hit }
        let image = await Task.detached(priority: .utility) { () -> NSImage? in
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            // iPhone photos carry an embedded preview: if it exists and is enough, the whole photo is not decoded.
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
                kCGImageSourceThumbnailMaxPixelSize: 360,
                kCGImageSourceCreateThumbnailWithTransform: true,
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) else { return nil }
            return NSImage(cgImage: cg, size: .zero)
        }.value
        if let image { cache.setObject(image, forKey: key as NSString, cost: Int(image.size.width * image.size.height) * 4) }
        return image
    }
}

import RealityKit

enum PhotogrammetrySessionInfo {
    static var limits: (Int, Int) {
        let l = PhotogrammetrySession.limits
        return (l.maximumInputImageDimension, l.maximumNumberOfInputImages)
    }
}
