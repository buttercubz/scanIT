import AppKit
import ImageIO
import ReconEngine
import ScanCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - App

/// En el SDK de macOS 27, `@State` se resuelve como macro (SwiftUIMacros), que solo viene con Xcode.
/// El property wrapper `SwiftUI.State` sigue existiendo: este alias permite compilar ReconStudio también
/// con las Command Line Tools (`swift run reconstudio`) sin cambiar el comportamiento.
typealias ViewState<Value> = SwiftUI.State<Value>

public struct ReconStudioScene: SwiftUI.Scene {
    /// Uno para toda la app. `@State var model = StudioModel()` creaba otro cada vez que SwiftUI rehacía la escena, y aunque no se
    /// usaran seguían vivos: vigilaban la biblioteca y retomaban procesos por su cuenta.
    @ViewState private var model = StudioModel.main

    public init() {}

    public var body: some SwiftUI.Scene {
        WindowGroup("ReconStudio") {
            StudioRootView()
                .environment(model)
                // Las vistas se adaptan (En vivo, Fotos, Diagnóstico): la ventana puede ser más pequeña.
                .frame(minWidth: 980, minHeight: 640)
                .onAppear { model.autostartReceiver() }
        }
        .commands {
            CommandGroup(after: .newItem) {
                Button("Importar carpeta…") { StudioRootView.pickFolder(model) }
                    .keyboardShortcut("i")
                Divider()
                Button("Hoja de calibración…") { model.showSheetWizard = true }
                    .keyboardShortcut("k", modifiers: [.command, .shift])
                Button("Conectar una IA…") { model.showConnectAI = true }
                // Hace falta antes de la primera sesión: no puede depender de tener una abierta.
                ForEach(CalibrationSheet.Paper.allCases, id: \.self) { paper in
                    Button("Guardar hoja de calibración en \(paper.displayName)…") { model.saveSheetPDF(paper: paper) }
                }
                Button("Guardar pieza de referencia para imprimir…") { model.saveReferenceSTL() }
            }
            CommandMenu("Sesión") {
                Button("Procesar") { model.process() }
                    .keyboardShortcut("p", modifiers: [.command, .shift])
                    .disabled(model.selected == nil)
                Button("Exportar para imprimir…") { model.exportSTL() }
                    .keyboardShortcut("e")
                    .disabled(model.selected?.hasModel != true)
                Button("Grabar vídeo de demostración…") { model.showDemoVideo = true }
                    .keyboardShortcut("d", modifiers: [.command, .shift])
                    .disabled(model.selected?.hasModel != true || model.selectedIsReconstructing)
                Divider()
                Button("Mover a la Papelera") { model.trashSession() }
                    .keyboardShortcut(.delete, modifiers: .command)
                    .disabled(model.selected == nil || model.showLive)
                Divider()
                Button("Actualizar biblioteca") { model.reload() }
                    .keyboardShortcut("r")
                Button(model.showInspector ? "Ocultar inspector" : "Mostrar inspector") { model.showInspector.toggle() }
                    .keyboardShortcut("i", modifiers: [.command, .option])
            }
            GuideCommands()
        }

        Window("Guía de ReconStudio", id: StudioGuideView.windowID) {
            StudioGuideView()
        }
        .defaultSize(width: 860, height: 580)
    }
}

public enum ReconStudioMain {
    /// `ReconStudio mcp [carpeta]`: el mismo programa hace de servidor MCP, sin ventanas. Así conectar una IA es apuntar a la app, y
    /// el servidor se actualiza con ella. No vuelve si era eso.
    public static func serveMCPIfAsked() {
        let arguments = CommandLine.arguments
        guard arguments.count > 1, arguments[1] == "mcp" else { return }
        MemoryRelief.relaunchIfNeeded()
        let root = arguments.count > 2 && !arguments[2].hasPrefix("-") ? URL(fileURLWithPath: (arguments[2] as NSString).expandingTildeInPath, isDirectory: true) : MCPServer.defaultRoot
        Task.detached { await MCPServer.run(root: root); exit(0) }
        dispatchMain()
    }

    /// Punto de entrada del ejecutable de desarrollo (`swift run reconstudio`).
    @MainActor public static func main() {
        serveMCPIfAsked()
        MemoryRelief.relaunchIfNeeded() // sin Info.plist
        NSApplication.shared.setActivationPolicy(.regular)
        ReconStudioDevApp.main()
    }
}

struct ReconStudioDevApp: App {
    var body: some SwiftUI.Scene { ReconStudioScene() }
}

// MARK: - Raíz

struct StudioRootView: View {
    @Environment(StudioModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    /// Última versión de la guía que se abrió sola: la primera vez (o si cambia mucho) aparece al arrancar.
    @AppStorage("guideVersionSeen") private var guideVersionSeen = 0
    /// Ancho de la ventana: por debajo de `compactToolbarWidth` el selector de vistas muestra solo iconos, para que
    /// la barra no esconda «Procesar» ni el botón del inspector tras «»».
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
                        Label("Sin escaneos", systemImage: "cube.transparent")
                    } description: {
                        Text("Escanea una pieza con el iPhone o importa una carpeta de fotos.")
                    } actions: {
                        Button("Importar carpeta…") { Self.pickFolder(model) }
                        Button("Cómo se usa") { openWindow(id: StudioGuideView.windowID) }
                    }
                }
            }
            // En vivo el inspector no tiene nada que mostrar: se oculta y la captura gana el espacio.
            // (al ocultarlo en vivo, el panel avisa de que se cerró: eso no debe borrar la preferencia del usuario)
            .inspector(isPresented: Binding(get: { model.showInspector && !model.showLive },
                                            set: { if !model.showLive { model.showInspector = $0 } })) {
                Group {
                    if let item = model.selected, !model.showLive {
                        SessionInspector(item: item)
                    } else {
                        ContentUnavailableView("Sin selección", systemImage: "sidebar.trailing")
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
                // Un segmento de macOS solo respeta los estilos de etiqueta del sistema: por eso dos ramas.
                if windowWidth < Self.compactToolbarWidth {
                    DetailPicker().labelStyle(.iconOnly).frame(width: 180)
                } else {
                    DetailPicker().labelStyle(.titleOnly).frame(width: 360)
                }
            }
            ToolbarItem(placement: .primaryAction) { PrimaryAction(item: item) }
        }
        ToolbarItemGroup(placement: .secondaryAction) {
            Button { Self.pickFolder(model) } label: { Label("Importar", systemImage: "square.and.arrow.down") }
                .disabled(model.isImporting)
                .help("Importar una carpeta de sesión o de fotos (⌘I)")
            Button { openWindow(id: StudioGuideView.windowID) } label: { Label("Guía", systemImage: "questionmark.circle") }
                .help("Cómo se usa ReconStudio y la app del iPhone (⌘?)")
        }
        ToolbarItem(placement: .automatic) {
            Button { model.showInspector.toggle() } label: { Label("Inspector", systemImage: "sidebar.trailing") }
                .disabled(model.showLive) // en vivo no hay inspector
                .help("Mostrar u ocultar el inspector (⌥⌘I)")
        }
    }

    @MainActor static func pickFolder(_ model: StudioModel) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Importar"
        panel.message = "Elige una carpeta de sesión (con session.json) o una carpeta de fotos"
        if panel.runModal() == .OK, let url = panel.url { model.importFolder(url) }
    }
}

/// Selector de Modelo, Fotos y Diagnóstico. Vista aparte: leer aquí la pestaña hace que solo él se rehaga al cambiarla, y no la
/// ventana entera (barra lateral, inspector y barra de herramientas).
struct DetailPicker: View {
    @Environment(StudioModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Picker("Vista", selection: $model.detailMode) {
            ForEach(StudioModel.DetailMode.allCases) { mode in
                Label(mode.title, systemImage: mode.symbol).tag(mode).help(mode.title)
            }
        }
        .pickerStyle(.segmented)
    }
}

/// La acción principal de la sesión: procesar, cancelar o exportar el STL.
struct PrimaryAction: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem

    var body: some View {
        if model.isQueuedOrProcessing(item.id) {
            Button(role: .destructive) { model.cancelProcessing(item.id) } label: {
                Label(model.autoRunningID == item.id ? "Detener" : "Quitar de la cola", systemImage: "stop.fill")
            }
            .help("Detiene el proceso; se conserva el modelo anterior")
        } else if item.autoUpToDate || (item.hasModel && item.manifest.effectiveScale.source != .none) {
            Button { model.exportSTL() } label: { Label("Exportar para imprimir", systemImage: "square.and.arrow.up") }
                .buttonStyle(.glassProminent)
                .disabled(model.exportBusy || model.selectedIsReconstructing)
                .help("Escribe part_scaled_mm.stl en milímetros y lo muestra en el Finder (⌘E)")
        } else {
            Button { model.process(item.id) } label: { Label("Procesar", systemImage: "wand.and.sparkles") }
                .buttonStyle(.glassProminent)
                .disabled(item.manifest.activeShots.count < 3 || model.runningSessionID != nil && model.runningSessionID != item.id)
                .help("De las fotos al STL: poda, reconstrucción, escala, recorte de la pieza y diagnóstico (⇧⌘P)")
        }
    }
}

/// Aviso inferior flotante, con una acción opcional.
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
                // Los avisos con acción duran más: hay que llegar a pulsarla.
                try? await Task.sleep(for: .seconds(banner.action == nil ? 6 : 15))
                if model.banner == banner { withAnimation { model.banner = nil } }
            }
        }
    }
}

// MARK: - Barra lateral

/// Fila «En vivo»: lee `live` ella sola, para que sus cambios no redibujen toda la barra lateral.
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
                Section("En vivo") {
                    Button { model.showLive = true } label: { LiveSidebarRow() }
                        .buttonStyle(.plain)
                        .listRowBackground(model.showLive ? Color.accentColor.opacity(0.2) : nil)
                }
            }
            Section("Escaneos") {
                ForEach(model.visibleSessions) { item in
                    SessionRow(item: item)
                        .tag(item.id)
                        .contextMenu {
                            Button("Procesar") { model.process(item.id) }
                            Button("Mostrar en el Finder") { model.reveal(item.folder.root) }
                            if item.hasSTL { Button("Mostrar el STL") { model.reveal(item.folder.scaledSTLURL) } }
                            Menu("Añadir las fotos de otro escaneo") {
                                // Mismo objeto, otra pasada: p. ej. el escaneo con el TrueDepth (profundidad infrarroja).
                                ForEach(model.sessions.filter { $0.id != item.id }) { other in
                                    Button("«\(other.manifest.name)» · \(other.manifest.shots.count) fotos"
                                           + (other.manifest.depthSourcesUsed.isEmpty ? "" : " · " + other.manifest.depthSourcesUsed.map(\.displayName).joined(separator: "/"))) {
                                        model.mergeSessions(into: item.id, from: other.id)
                                    }
                                }
                            }
                            Divider()
                            Button("Mover a la Papelera", systemImage: "trash", role: .destructive) { model.trashSession(item.id) }
                        }
                }
            }
        }
        .listStyle(.sidebar)
        .searchable(text: Binding(get: { model.librarySearch }, set: { model.librarySearch = $0 }), placement: .sidebar,
                    prompt: "Buscar escaneos")
        .toolbar {
            ToolbarItem {
                Menu {
                    Picker("Ordenar por", selection: Binding(get: { model.librarySort }, set: { model.librarySort = $0 })) {
                        ForEach(StudioModel.LibrarySort.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.inline)
                } label: { Label("Ordenar", systemImage: "arrow.up.arrow.down") }
                .help("Ordenar la biblioteca")
            }
        }
        .overlay {
            if !model.sessions.isEmpty, model.visibleSessions.isEmpty {
                ContentUnavailableView.search(text: model.librarySearch)
            }
        }
        // Tecla ⌫ (y Edición › Eliminar) sobre el escaneo elegido, como en el Finder.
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
                    // Sin `.symbolEffect(.pulse)`: era una animación infinita mientras el iPhone está conectado y, con Liquid
                    // Glass, cada fotograma de la barra lateral costaba ~30 % del hilo principal (medido).
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(live.deviceName).font(.headline).lineLimit(1)
                Text(live.isConnected ? "\(live.state?.shotCount ?? 0) fotos · capturando" : "Captura terminada")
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

    /// Cambia cuando hay un render nuevo de la pieza (fin del proceso) o cambia la primera foto.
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
                    Text("\(item.manifest.activeShots.count) fotos")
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
            // Con la pieza ya reconstruida, su render (sin fondo) dice más que la primera foto.
            let render = Diagnostics.imagesDirectory(item.folder).appending(path: "iso-texture.png")
            if FileManager.default.fileExists(atPath: render.path) {
                thumbnail = await ThumbnailLoader.shared.thumbnail(for: render, key: thumbnailKey)
            } else if let shot = item.thumbnailShot {
                thumbnail = await ThumbnailLoader.shared.thumbnail(for: try? item.folder.resolve(shot.frameFile), key: shot.sha256)
            }
        }
    }
}

/// Estado de una sesión en una píldora: procesando, en cola, STL listo, error…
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
            return ("\(model.autoProgress?.stage.displayName ?? "Procesando") \(Int((model.autoProgress?.fraction ?? 0) * 100)) %", "", .accentColor)
        }
        if model.runningSessionID == item.id { return ("Reconstruyendo \(Int(model.progress * 100)) %", "", .accentColor) }
        if model.autoQueue.contains(item.id) || model.queue.contains(item.id) { return ("En cola", "clock", .secondary) }
        if model.liveCaptureRoot == item.id, item.manifest.captureFinishedAt == nil {
            return ("Capturando", "dot.radiowaves.left.and.right", .red)
        }
        if item.autoUpToDate { return ("STL listo", "checkmark.seal.fill", .green) }
        if let r = item.autoReport, !r.succeeded, r.fingerprint == AutoPipeline.fingerprint(item.manifest) {
            return (r.error == "Cancelado" ? "Cancelado" : "Error", "exclamationmark.triangle.fill", r.error == "Cancelado" ? Color.secondary : Color.orange)
        }
        if item.hasSTL { return ("STL", "cube.fill", .green) }
        if item.hasModel { return ("Reconstruida", "cube", .blue) }
        return ("Sin procesar", "circle.dashed", .secondary)
    }
}

/// Recepción Wi‑Fi: interruptor, código para el iPhone y actividad reciente.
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
                    Text("Recepción Wi‑Fi").font(.subheadline.weight(.semibold))
                    Text(model.serverStatus).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Toggle("Recepción Wi‑Fi", isOn: Binding(get: { model.isServerRunning },
                                                       set: { $0 ? model.startServer() : model.stopServer() }))
                    .toggleStyle(.switch).labelsHidden().controlSize(.mini)
            }
            if model.isServerRunning {
                HStack(alignment: .firstTextBaseline) {
                    Text(model.pairingCode.chunked)
                        .font(.system(size: 24, weight: .semibold, design: .rounded).monospacedDigit())
                        .textSelection(.enabled)
                        .help("Código para el iPhone")
                    Spacer()
                    Button { model.regeneratePairingCode() } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless)
                        .help("Generar un código nuevo: los iPhone ya enlazados tendrán que teclearlo")
                }
                Text("Código para el iPhone").font(.caption2).foregroundStyle(.secondary)
            }
            if !model.transferLog.isEmpty || !model.incompleteTransfers.isEmpty {
                DisclosureGroup("Actividad", isExpanded: $showActivity) {
                    VStack(alignment: .leading, spacing: 3) {
                        if model.receivedBytes > 0 {
                            Text("Recibido: \(ByteCountFormatter.string(fromByteCount: model.receivedBytes, countStyle: .file))")
                        }
                        ForEach(model.transferLog.prefix(8)) { line in
                            Text(line.text).lineLimit(1).help(line.text)
                        }
                        if !model.incompleteTransfers.isEmpty {
                            let bytes = model.incompleteTransfers.reduce(Int64(0)) { $0 + $1.bytes }
                            HStack {
                                Text("\(model.incompleteTransfers.count) envío(s) sin terminar · \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))")
                                    .foregroundStyle(.orange)
                                Spacer()
                                Button("Borrar") { model.deleteIncompleteTransfers() }.controlSize(.mini)
                                    .help("Reenviar la sesión desde el iPhone la reanuda donde quedó; bórralas si ya no las quieres.")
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
    /// "123456" → "123 456" (se lee y se teclea mejor).
    var chunked: String {
        guard count == 6 else { return self }
        return String(prefix(3)) + " " + String(suffix(3))
    }
}

// MARK: - Detalle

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
        var parts = ["\(item.manifest.activeShots.count) de \(item.manifest.shots.count) fotos"]
        if item.manifest.guided != nil { parts.append("captura guiada") }
        if item.manifest.hasDepth { parts.append(item.manifest.depthSourcesUsed.filter(\.isMetric).map(\.displayName).joined(separator: " + ")) }
        let scale = item.manifest.effectiveScale
        if scale.source != .none { parts.append("escala: \(StudioModel.scaleName(scale.source).lowercased())") }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Fotos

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
                        .help(shot.excluded ? "Excluida: clic para volver a incluirla" : "Clic para excluirla de la reconstrucción")
                }
            }
            .padding(16)
        }
        .safeAreaInset(edge: .top) {
            GlassEffectContainer {
                // Con títulos si caben; si no, solo iconos (con su ayuda al pasar el ratón), nunca cortados.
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
                        Button { model.runQA(prune: true) } label: { Label("Analizar y podar", systemImage: "wand.and.rays") }
                            .help("Analizar y podar: descarta fotos movidas, quemadas o repetidas. Lo que excluyas a mano se respeta.")
                        Button { model.runQA(prune: false) } label: { Label("Solo analizar", systemImage: "chart.bar") }
                            .help("Solo analizar: mide la nitidez y la exposición sin excluir nada")
                        Button { model.includeAll() } label: { Label("Incluir todas", systemImage: "checkmark.circle") }
                            .help("Incluir todas: vuelve a usar las fotos excluidas")
                        Button { model.regeneratePartMasks() } label: { Label("Aislar la pieza", systemImage: "person.crop.rectangle.badge.plus") }
                            .help("Aislar la pieza: recalcula en cada foto la máscara de la pieza sola (sin la hoja ni la mesa) y quita de la malla los trozos de hoja pegados a la base. Al volver a procesar se usan también para reconstruir: igual de precisa y más rápido")
                            .disabled(model.partMasksProgress != nil)
                    }
                    .labelStyle(AdaptiveLabelStyle(compact: compact))
                    if let p = model.qaProgress ?? model.partMasksProgress { ProgressView(value: p).frame(width: compact ? 60 : 120) }
                    Spacer()
                    if hasMasks {
                        Toggle(isOn: $showMasks) { Label("Máscaras", systemImage: "person.crop.rectangle") }
                            .toggleStyle(.button)
                            .help("Resalta lo que la máscara considera la pieza (en las capturas antiguas, la hoja entera: pulsa «Aislar la pieza»)")
                    }
                    Slider(value: $size, in: 100...260).frame(width: 100).help("Tamaño de las miniaturas")
                    let active = item.manifest.activeShots.count, excluded = item.manifest.shots.filter(\.excluded).count
                    Text(compact ? "\(active)/\(active + excluded)" : "\(active) activas · \(excluded) excluidas")
                        .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                        .lineLimit(1)
                        .help("\(active) fotos activas · \(excluded) excluidas")
                }
    }
}


/// Título e icono, o solo el icono cuando no hay sitio (la ayuda del botón dice qué hace).
struct AdaptiveLabelStyle: LabelStyle {
    var compact: Bool
    func makeBody(configuration: Configuration) -> some View {
        // Los estilos del sistema conservan el nombre para VoiceOver aunque solo se vea el icono.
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
                                // Fondo atenuado y la pieza a todo color, recortada con la máscara.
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
                    Text(String(format: "%.0f %%", r * 100))
                        .foregroundStyle(r < 0.35 ? .red : r < 0.7 ? .orange : .green)
                        .help("Nitidez relativa a la mediana de la sesión")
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

/// Miniaturas de la rejilla de fotos: caché por contenido, pocas decodificaciones a la vez y ninguna para celdas
/// que ya salieron de pantalla. Antes cada celda decodificaba su foto de 48 MP entera, sin límite ni caché.
actor ThumbnailLoader {
    static let shared = ThumbnailLoader()
    private let cache = NSCache<NSString, NSImage>()
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private static let maxConcurrent = 4

    /// Por memoria, no por número: 800 miniaturas eran unos 300 MB. Con 64 caben unas 160, varias pantallas de la rejilla.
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
        // La celda pudo salir de pantalla mientras esperaba turno.
        if Task.isCancelled { return nil }
        if let hit = cache.object(forKey: key as NSString) { return hit }
        let image = await Task.detached(priority: .utility) { () -> NSImage? in
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            // Las fotos del iPhone llevan una vista previa incrustada: si existe y basta, no se decodifica la foto entera.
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
