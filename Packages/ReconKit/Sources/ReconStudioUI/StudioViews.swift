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
    @ViewState private var model = StudioModel()

    public init() {}

    public var body: some SwiftUI.Scene {
        WindowGroup("ReconStudio") {
            StudioRootView()
                .environment(model)
                .frame(minWidth: 1100, minHeight: 700)
                .onAppear { model.autostartReceiver() }
        }
        .commands {
            CommandGroup(after: .newItem) {
                Button("Importar carpeta…") { StudioRootView.pickFolder(model) }
                    .keyboardShortcut("i")
            }
        }
    }
}

public enum ReconStudioMain {
    /// Punto de entrada del ejecutable de desarrollo (`swift run reconstudio`).
    @MainActor public static func main() {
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

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            SessionSidebar()
                .navigationSplitViewColumnWidth(min: 260, ideal: 300)
        } detail: {
            if model.showLive, model.live != nil {
                LiveCaptureView()
            } else if let item = model.selected {
                SessionDetailView(item: item)
                    .id(item.id)
            } else {
                ContentUnavailableView("Sin sesiones", systemImage: "camera.viewfinder",
                                       description: Text("Envía una sesión desde el iPhone o importa una carpeta de fotos (⌘I)."))
            }
        }
        .toolbar {
            ToolbarItem {
                Button { Self.pickFolder(model) } label: { Label("Importar", systemImage: "square.and.arrow.down") }
                    .disabled(model.isImporting)
            }
            ToolbarItem {
                Button { model.reload() } label: { Label("Actualizar biblioteca", systemImage: "arrow.clockwise") }
                    .keyboardShortcut("r")
                    .help("Vuelve a leer la carpeta de sesiones (⌘R)")
            }
        }
        .overlay(alignment: .bottom) {
            if let banner = model.banner {
                HStack(spacing: 10) {
                    Text(banner.text).lineLimit(3)
                    if let title = banner.actionTitle, let action = banner.action {
                        Button(title) { model.perform(action) }.buttonStyle(.borderedProminent).controlSize(.small)
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .padding(.bottom, 14)
                .onTapGesture { model.banner = nil }
                .task(id: banner) {
                    // Los avisos con acción duran más: hay que llegar a pulsarla.
                    try? await Task.sleep(for: .seconds(banner.action == nil ? 6 : 15))
                    if model.banner == banner { model.banner = nil }
                }
            }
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

// MARK: - Barra lateral

struct SessionSidebar: View {
    @Environment(StudioModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            List(selection: Binding(get: { model.showLive ? nil : model.selectedID }, set: { model.select($0) })) {
                if let live = model.live {
                    Section("En vivo") {
                        Button { model.showLive = true } label: {
                            HStack(spacing: 8) {
                                Image(systemName: live.isConnected ? "dot.radiowaves.left.and.right" : "pause.circle")
                                    .foregroundStyle(live.isConnected ? .red : .secondary)
                                    .symbolEffect(.pulse, isActive: live.isConnected)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(live.deviceName).font(.headline)
                                    Text(live.isConnected ? "\(live.state?.shotCount ?? 0) fotos · capturando" : "Captura terminada")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(model.showLive ? Color.accentColor.opacity(0.25) : nil)
                    }
                }
                Section("Sesiones") {
                    ForEach(model.sessions) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.manifest.name).font(.headline)
                            HStack(spacing: 6) {
                                Text("\(item.manifest.activeShots.count)/\(item.manifest.shots.count) fotos")
                                Text(item.manifest.captureMode.displayName)
                                if item.manifest.hasDepth { Image(systemName: "dot.radiowaves.left.and.right").help("Con profundidad LiDAR") }
                                if item.hasModel || item.hasUSDZ { Image(systemName: "cube.fill").help("Reconstruida") }
                                if model.runningSessionID == item.id { ProgressView().controlSize(.mini) }
                            }
                            .font(.caption).foregroundStyle(.secondary)
                        }
                        .tag(item.id)
                        .contextMenu { Button("Mostrar en Finder") { model.reveal(item.folder.root) } }
                    }
                }
            }
            Divider()
            ReceiverCard()
                .padding(12)
        }
    }
}

struct ReceiverCard: View {
    @Environment(StudioModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: model.isServerRunning ? "wifi" : "wifi.slash")
                    .foregroundStyle(model.isServerRunning ? .green : .secondary)
                Text("Recepción Wi‑Fi").font(.headline)
                Spacer()
                Toggle("", isOn: Binding(get: { model.isServerRunning },
                                         set: { $0 ? model.startServer() : model.stopServer() }))
                    .toggleStyle(.switch).labelsHidden().controlSize(.small)
            }
            Text(model.serverStatus).font(.caption).foregroundStyle(.secondary)
            HStack {
                Text("Código para el iPhone:").font(.caption)
                Text(model.pairingCode).font(.system(.title3, design: .monospaced)).bold().textSelection(.enabled)
                Button { model.regeneratePairingCode() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).help("Generar un código nuevo: los iPhone ya enlazados tendrán que teclearlo")
            }
            if model.receivedBytes > 0 {
                Text("Recibido: \(ByteCountFormatter.string(fromByteCount: model.receivedBytes, countStyle: .file))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(model.transferLog.prefix(3)) { line in
                Text(line.text).font(.caption2).lineLimit(1).help(line.text)
            }
            if !model.incompleteTransfers.isEmpty {
                let bytes = model.incompleteTransfers.reduce(Int64(0)) { $0 + $1.bytes }
                HStack {
                    Text("\(model.incompleteTransfers.count) envío(s) sin terminar · \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))")
                        .font(.caption2).foregroundStyle(.orange)
                    Spacer()
                    Button("Borrar") { model.deleteIncompleteTransfers() }.controlSize(.mini)
                        .help("Reenviar la sesión desde el iPhone la reanuda donde quedó; bórralas si ya no las quieres.")
                }
            }
        }
    }
}

// MARK: - Detalle

struct SessionDetailView: View {
    let item: StudioModel.SessionItem

    var body: some View {
        TabView {
            PhotosTab(item: item).tabItem { Label("Fotos y QA", systemImage: "photo.on.rectangle") }
            ReconTab(item: item).tabItem { Label("Reconstrucción", systemImage: "cube.transparent") }
            ModelTab(item: item).tabItem { Label("Modelo, escala y STL", systemImage: "ruler") }
            DiagnosticsTab(item: item).tabItem { Label("Diagnóstico", systemImage: "stethoscope") }
            AssistantTab(item: item).tabItem { Label("Asistente", systemImage: "sparkles") }
        }
        .padding(.top, 4)
        .navigationTitle(item.manifest.name)
        .navigationSubtitle("\(item.manifest.captureMode.displayName)\(item.manifest.hasDepth ? " + LiDAR" : "") · \(item.manifest.shots.count) tomas")
    }
}

// MARK: - Fotos y QA

struct PhotosTab: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem
    private let columns = [GridItem(.adaptive(minimum: 150), spacing: 10)]

    var median: Double {
        let v = model.quality.values.map(\.laplacianVariance).sorted()
        return v.isEmpty ? 0 : v[v.count / 2]
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button("Analizar nitidez (MPS)") { model.runQA(prune: false) }.disabled(model.qaProgress != nil)
                Button("Analizar y podar automáticamente") { model.runQA(prune: true) }.disabled(model.qaProgress != nil)
                    .help("Descarta fotos movidas, quemadas o repetidas por doble toque. Lo que excluyas a mano se respeta.")
                Button("Incluir todas") { model.includeAll() }.disabled(model.qaProgress != nil)
                if let p = model.qaProgress { ProgressView(value: p).frame(width: 160) }
                Spacer()
                Text("\(item.manifest.activeShots.count) activas · \(item.manifest.shots.filter(\.excluded).count) excluidas")
                    .foregroundStyle(.secondary)
            }
            .padding(10)
            Divider()
            ScrollView {
                LazyVGrid(columns: columns, spacing: 10) {
                    ForEach(item.manifest.shots) { shot in
                        ShotCell(folder: item.folder, shot: shot, quality: model.quality[shot.index], median: median)
                            .onTapGesture { model.toggleExcluded(shot.index) }
                    }
                }
                .padding(10)
            }
        }
    }
}

struct ShotCell: View {
    let folder: SessionFolder
    let shot: ShotRecord
    let quality: FrameQuality?
    let median: Double
    @ViewState private var image: NSImage?

    var relative: Double? {
        guard let q = quality, median > 0 else { return nil }
        return q.laplacianVariance / median
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ZStack(alignment: .topTrailing) {
                Rectangle().fill(.quaternary)
                    .aspectRatio(3 / 4, contentMode: .fit)
                    .overlay { if let image { Image(nsImage: image).resizable().scaledToFill() } }
                    .clipped()
                    .opacity(shot.excluded ? 0.35 : 1)
                HStack(spacing: 3) {
                    if shot.depthFile != nil { Image(systemName: "dot.radiowaves.left.and.right") }
                    if shot.maskFile != nil { Image(systemName: "person.crop.rectangle") }
                }
                .font(.caption2).padding(4).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 4)).padding(4)
            }
            HStack {
                Text("#\(shot.index)").bold()
                Text(shot.ring.displayName).foregroundStyle(.secondary)
                Spacer()
                if let r = relative {
                    Text(String(format: "%.0f %%", r * 100))
                        .foregroundStyle(r < 0.35 ? .red : r < 0.7 ? .orange : .green)
                        .help("Nitidez relativa a la mediana de la sesión")
                }
            }
            .font(.caption)
            if let reason = shot.exclusionReason, shot.excluded {
                Text(reason).font(.caption2).foregroundStyle(.red).lineLimit(2)
            }
        }
        .task(id: shot.sha256) { image = await ThumbnailLoader.shared.thumbnail(for: try? folder.resolve(shot.frameFile), key: shot.sha256) }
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

    init() { cache.countLimit = 600 }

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
                kCGImageSourceThumbnailMaxPixelSize: 320,
                kCGImageSourceCreateThumbnailWithTransform: true,
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) else { return nil }
            return NSImage(cgImage: cg, size: .zero)
        }.value
        if let image { cache.setObject(image, forKey: key as NSString) }
        return image
    }
}

// MARK: - Reconstrucción

struct ReconTab: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem

    var body: some View {
        @Bindable var model = model
        HSplitView {
            Form {
                Section("Detalle") {
                    Picker("Nivel", selection: $model.settings.detail) {
                        ForEach(ReconSettings.Detail.allCases, id: \.self) { Text($0.displayName).tag($0) }
                    }
                    if model.settings.detail == .custom {
                        Stepper("Polígonos máx.: \(model.settings.customMaxPolygons.formatted())",
                                value: $model.settings.customMaxPolygons, in: 10_000...30_000_000, step: 50_000)
                        Picker("Textura", selection: $model.settings.customTextureDimension) {
                            ForEach(ReconSettings.TextureDimension.allCases, id: \.self) { Text("\($0.rawValue) px").tag($0) }
                        }
                        Picker("Formato", selection: $model.settings.customTextureFormat) {
                            Text("PNG (sin pérdida)").tag(ReconSettings.TextureFormat.png)
                            Text("JPEG").tag(ReconSettings.TextureFormat.jpeg)
                        }
                        ForEach(ReconSettings.TextureMap.allCases, id: \.self) { map in
                            Toggle(map.rawValue, isOn: Binding(
                                get: { model.settings.customTextureMaps.contains(map) },
                                set: { on in
                                    model.settings.customTextureMaps.removeAll { $0 == map }
                                    if on { model.settings.customTextureMaps.append(map) }
                                }))
                        }
                    }
                    Picker("Primitiva", selection: $model.settings.meshPrimitive) {
                        Text("Triángulos").tag(ReconSettings.Primitive.triangle)
                        Text("Quads").tag(ReconSettings.Primitive.quad)
                    }
                }
                Section("Entrada") {
                    Toggle("Reducir antes de reconstruir (MPS Lanczos)", isOn: Binding(
                        get: { model.settings.maxInputLongSide != nil },
                        set: { model.settings.maxInputLongSide = $0 ? 6048 : nil }))
                    if let side = model.settings.maxInputLongSide {
                        Picker("Lado largo", selection: Binding(get: { side }, set: { model.settings.maxInputLongSide = $0 })) {
                            ForEach([3024, 4032, 6048, 8064], id: \.self) { Text("\($0) px").tag($0) }
                        }
                    }
                    Picker("Sensibilidad de rasgos", selection: $model.settings.featureSensitivity) {
                        Text("Normal").tag(ReconSettings.Sensitivity.normal)
                        Text("Alta (plásticos, poco contraste)").tag(ReconSettings.Sensitivity.high)
                    }
                    Picker("Orden de fotos", selection: $model.settings.sampleOrdering) {
                        Text("Libre").tag(ReconSettings.Ordering.unordered)
                        Text("Secuencial (anillos)").tag(ReconSettings.Ordering.sequential)
                    }
                    Toggle("Recorte automático de RealityKit", isOn: $model.settings.objectMasking)
                    Toggle("Usar máscaras de Vision del iPhone", isOn: $model.settings.useCaptureMasks)
                        .disabled(!item.manifest.shots.contains { $0.maskFile != nil })
                    Toggle("Usar gravedad", isOn: $model.settings.useGravity)
                    Toggle("Usar profundidad LiDAR", isOn: $model.settings.useLiDARDepth)
                        .disabled(!item.manifest.hasDepth)
                    Toggle("Ignorar caja delimitadora", isOn: $model.settings.ignoreBoundingBox)
                }
                Section("Salidas") {
                    Toggle("USDZ", isOn: $model.settings.outputs.usdz)
                    Toggle("OBJ + texturas (necesario para STL y escala)", isOn: $model.settings.outputs.obj)
                    Toggle("Nube de puntos (PLY)", isOn: $model.settings.outputs.pointCloud)
                    Toggle("Poses de cámara", isOn: $model.settings.outputs.poses)
                }
                Section {
                    Text("Equipo: \(String(format: "%.0f GB", model.memoryTier.physicalMemoryGB)) · \(model.memoryTier.label)")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Restaurar valores por defecto para este Mac") { model.settings = .defaults() }
                }
            }
            .formStyle(.grouped)
            .frame(minWidth: 360, idealWidth: 420)

            ReconMonitor(item: item)
                .frame(minWidth: 420)
        }
    }
}

struct ReconMonitor: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button {
                    model.enqueueRecon()
                } label: {
                    Label("Reconstruir", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(item.manifest.activeShots.count < 3)
                if model.isReconstructing {
                    Button("Cancelar", role: .destructive) { model.cancelRecon() }
                }
                if !model.queue.isEmpty {
                    Text("En cola: \(model.queue.count)").foregroundStyle(.secondary)
                    if model.queue.contains(item.id) {
                        Button("Quitar de la cola") { model.removeFromQueue(item.id) }.controlSize(.small)
                    }
                }
                Spacer()
                let limits = PhotogrammetrySessionInfo.limits
                Text("Límites: \(limits.0) px · \(limits.1) fotos").font(.caption).foregroundStyle(.secondary)
            }

            if model.downsamplingAlert {
                Label("RealityKit redujo las fotos por presión de memoria (.automaticDownsampling): se pierde la ventaja de los 48 MP. Activa la reducción controlada a 6048 o 4032 px.",
                      systemImage: "exclamationmark.octagon.fill")
                    .foregroundStyle(.white)
                    .padding(10)
                    .background(.red, in: RoundedRectangle(cornerRadius: 8))
            }

            switch model.phase {
            case .idle:
                Text("Listo. Ajustes: \(model.settings.summary)").foregroundStyle(.secondary)
            case .running(let label):
                VStack(alignment: .leading) {
                    Text("Reconstruyendo «\(label)»").font(.headline)
                    ProgressView(value: model.progress)
                    HStack {
                        Text(model.stage ?? "Preparando…")
                        Spacer()
                        if let r = model.remaining { Text("quedan ~\(Duration.seconds(r).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow)))") }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }
            case .finished:
                Label("Terminado", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            case .finishedWithWarnings(let m):
                Label("Terminado con avisos: \(m)", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            case .cancelled:
                Label("Cancelado: se conserva el modelo anterior", systemImage: "stop.circle.fill").foregroundStyle(.secondary)
            case .failed(let m):
                Label(m, systemImage: "xmark.octagon.fill").foregroundStyle(.red).textSelection(.enabled)
            }

            if let b = model.lastBench {
                GroupBox("Última ejecución") {
                    Grid(alignment: .leading) {
                        GridRow { Text("Tiempo"); Text(String(format: "%.0f s", b.wallSeconds)) }
                        GridRow { Text("Memoria pico"); Text(String(format: "%.1f GB", Double(b.peakMemoryBytes) / 1_073_741_824)) }
                        GridRow { Text("No válidas / omitidas"); Text("\(b.invalidSamples) / \(b.skippedSamples)") }
                        GridRow { Text("Downsampling automático"); Text(b.automaticDownsampling ? "SÍ" : "no") }
                        GridRow { Text("Salida en disco"); Text(ByteCountFormatter.string(fromByteCount: b.outputBytes, countStyle: .file)) }
                    }
                    .font(.caption)
                }
            }

            List(model.log.reversed()) { line in
                HStack(alignment: .top) {
                    Image(systemName: icon(line.kind)).foregroundStyle(color(line.kind))
                    Text(line.text).textSelection(.enabled)
                }
                .font(.caption)
            }
            .listStyle(.bordered)

            HStack {
                Button("Abrir exports en Finder") { model.reveal(item.folder.exportsDirectory) }
                Spacer()
            }
        }
        .padding()
    }

    func icon(_ k: StudioModel.LogLine.Kind) -> String {
        switch k {
        case .info: "info.circle"
        case .warning: "exclamationmark.triangle"
        case .error: "xmark.octagon"
        case .output: "doc"
        }
    }

    func color(_ k: StudioModel.LogLine.Kind) -> Color {
        switch k {
        case .info: .secondary
        case .warning: .orange
        case .error: .red
        case .output: .blue
        }
    }
}

// MARK: - Modelo, escala y STL

struct ModelTab: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem
    @ViewState private var loaded: LoadedModel?
    @ViewState private var entity: ModelEntityBox?
    @ViewState private var loadError: String?
    @ViewState private var points: [SIMD3<Float>] = []
    @ViewState private var millimeters = ""

    /// Clave de carga: cambia la malla (nueva reconstrucción) aunque la ruta del OBJ sea la misma.
    struct MeshKey: Hashable {
        var session: URL
        var stamp: Date?
    }

    var body: some View {
        HSplitView {
            ZStack {
                if model.selectedIsReconstructing {
                    ContentUnavailableView("Reconstruyendo…", systemImage: "cube.transparent",
                                           description: Text("El modelo, la escala y el STL estarán disponibles al terminar."))
                } else if let loaded {
                    ModelViewer(model: loaded, entity: entity?.entity, markers: points) { p in
                        guard let p else { return }
                        points = points.count >= 2 ? [p] : points + [p]
                    }
                } else if let loadError {
                    ContentUnavailableView("No se pudo cargar el modelo", systemImage: "exclamationmark.triangle", description: Text(loadError))
                } else if !item.hasModel {
                    ContentUnavailableView("Sin modelo", systemImage: "cube.transparent",
                                           description: Text("Reconstruye con la salida OBJ activada para ver, calibrar y exportar STL."))
                } else {
                    ProgressView("Cargando malla…")
                }
            }
            .frame(minWidth: 480, maxWidth: .infinity, maxHeight: .infinity)
            .task(id: MeshKey(session: item.id, stamp: item.meshStamp)) { await load() }

            ScalePanel(item: item, points: $points, millimeters: $millimeters)
                .frame(minWidth: 320, idealWidth: 360)
                .disabled(model.selectedIsReconstructing)
        }
    }

    func load() async {
        // La malla anterior, y los puntos marcados sobre ella, no valen para la nueva.
        loaded = nil
        entity = nil
        loadError = nil
        points = []
        guard item.hasModel, let url = ReconOutputs.objURL(for: item.folder) else { return }
        do {
            let m = try await MeshEntityBuilder.load(url)
            let built = try await MeshEntityBuilder.entity(for: m)
            if Task.isCancelled { return }
            loaded = m
            entity = ModelEntityBox(entity: built)
        } catch {
            if !Task.isCancelled { loadError = error.localizedDescription }
        }
    }
}

/// Envoltorio para pasar la entidad por `@State` sin exigir `Sendable`.
struct ModelEntityBox { let entity: ModelEntity }

struct ScalePanel: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem
    @Binding var points: [SIMD3<Float>]
    @Binding var millimeters: String

    var manifest: SessionManifest { item.manifest }

    var body: some View {
        Form {
            Section("Escala vigente") {
                let s = manifest.effectiveScale
                LabeledContent("Factor", value: String(format: "×%.5f", s.factor))
                LabeledContent("Fuente", value: sourceName(s.source))
                if s.source == .none {
                    Text("Sin escala métrica, el STL no tendrá medidas reales. Usa la hoja, el LiDAR o el calibre.")
                        .font(.caption).foregroundStyle(.red)
                }
                let available = manifest.availableScales
                if available.count > 1 {
                    Picker("Preferir", selection: Binding(get: { s.source }, set: { model.setPreferredScale($0) })) {
                        ForEach(available.map(\.source), id: \.self) { Text(sourceName($0)).tag($0) }
                    }
                    ForEach(available.filter { $0.source != s.source }, id: \.source) { other in
                        let d = manifest.scaleDifference(other.source, s.source) ?? 0
                        LabeledContent("Verificación con \(sourceName(other.source).lowercased())",
                                       value: String(format: "×%.5f · %.2f %%", other.factor, d * 100))
                            .foregroundStyle(d < 0.005 ? .green : d < 0.02 ? .orange : .red)
                    }
                }
            }

            SheetSection(item: item)

            Section("LiDAR (automática)") {
                if let d = manifest.depthScale {
                    LabeledContent("Factor", value: String(format: "×%.5f ± %.2f %%", d.factor, d.relativeMAD * 100))
                    LabeledContent("Residuo LiDAR↔malla", value: String(format: "RMS %.2f mm · P90 %.2f mm", d.residualRMSMillimeters, d.residualP90Millimeters))
                    LabeledContent("Datos", value: "\(d.samplesUsed) rayos · \(d.shotsUsed) tomas")
                } else if manifest.hasDepth {
                    Text("Sesión con profundidad: calcula la escala tras reconstruir con OBJ y poses.").font(.caption)
                } else {
                    Text("Esta sesión no tiene LiDAR (p. ej. iPhone 15 Plus): usa la hoja de calibración o el calibre.").font(.caption)
                }
                HStack {
                    Button("Calcular escala LiDAR") { Task { await model.estimateLiDARScale() } }
                        .disabled(!manifest.hasDepth || !item.hasModel || model.lidarBusy)
                    if model.lidarBusy { ProgressView().controlSize(.small) }
                }
            }

            Section("Calibre (2 puntos)") {
                Text("Haz clic en dos puntos claros de la superficie (dos aristas, los extremos de la pieza) y escribe la medida real entre ellos.")
                    .font(.caption).foregroundStyle(.secondary)
                LabeledContent("Punto A", value: points.first.map(format) ?? "—")
                LabeledContent("Punto B", value: points.count > 1 ? format(points[1]) : "—")
                if points.count == 2 {
                    LabeledContent("Distancia con la escala vigente",
                                   value: String(format: "%.2f mm", Calibration.millimeters(between: points[0], and: points[1], factor: manifest.effectiveScale.factor)))
                }
                TextField("Medida real (mm)", text: $millimeters)
                Button("Calibrar") {
                    if points.count == 2, let mm = Double(millimeters.replacingOccurrences(of: ",", with: ".")) {
                        model.calibrate(a: points[0], b: points[1], millimeters: mm)
                    }
                }
                .disabled(points.count != 2 || Double(millimeters.replacingOccurrences(of: ",", with: ".")) == nil)
                if let c = manifest.calibration {
                    LabeledContent("Calibre guardado", value: String(format: "×%.5f (%.2f mm)", c.factor, c.measuredMillimeters))
                }
                if let d = manifest.scaleDiscrepancy {
                    let against = manifest.effectiveScale.source == .caliper
                        ? (manifest.availableScales.first { $0.source != .caliper }?.source ?? .none) : manifest.effectiveScale.source
                    LabeledContent("Diferencia \(sourceName(against).lowercased()) vs calibre", value: String(format: "%.2f %%", d * 100))
                        .foregroundStyle(d < 0.01 ? .green : d < 0.03 ? .orange : .red)
                }
                Button("Borrar puntos") { points = [] }
            }

            KnownDimensionsSection(item: item, points: points)

            Section("Exportar") {
                if manifest.markerScale != nil {
                    Toggle("Apoyar la pieza como estaba sobre la hoja", isOn: Binding(get: { manifest.alignToSheet ?? true },
                                                                                      set: { model.setAlignToSheet($0) }))
                }
                HStack {
                    Button("Exportar STL en milímetros") { model.exportSTL() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!item.hasModel || model.exportBusy)
                    if model.exportBusy { ProgressView().controlSize(.small) }
                }
                Text("Z arriba, apoyado en la cama, escala ×\(String(format: "%.5f", manifest.effectiveScale.factor)) → part_scaled_mm.stl")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    func format(_ p: SIMD3<Float>) -> String { String(format: "%.4f, %.4f, %.4f", p.x, p.y, p.z) }

    func sourceName(_ s: ScaleSource) -> String { StudioModel.scaleName(s) }
}

/// Hoja de calibración con marcadores: medidas de la hoja impresa, detección y resultado.
struct SheetSection: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem
    @ViewState private var paper: CalibrationSheet.Paper = .a4

    var body: some View {
        @Bindable var model = model
        Section("Hoja de calibración (marcadores)") {
            Text("Imprime la hoja al 100 %, mide A–B y C–D con el calibre (nominal 140 mm) y coloca la pieza en el recuadro. Funciona con cualquier iPhone.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Picker("Papel", selection: $paper) {
                    ForEach(CalibrationSheet.Paper.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }
                .labelsHidden()
                .frame(width: 140)
                Button("Guardar PDF de la hoja…") { model.saveSheetPDF(paper: paper) }
            }
            TextField("A–B medido (mm)", text: $model.sheetMeasuredHorizontal)
            TextField("C–D medido (mm)", text: $model.sheetMeasuredVertical)
            if let warning = model.sheetWarning {
                Text(warning).font(.caption).foregroundStyle(.red)
            } else if model.sheetInfo.isMeasured == false {
                Text("Sin medir la hoja se asume que la impresora imprimió al 100 % (suelen desviarse 0,5–1,5 %).")
                    .font(.caption).foregroundStyle(.orange)
            }
            HStack {
                Button("Detectar hoja y calcular escala") { Task { await model.estimateMarkerScale() } }
                    .disabled(model.markerProgress != nil || !item.hasModel)
                if let p = model.markerProgress { ProgressView(value: p).frame(width: 120) }
            }
            if let e = item.manifest.markerScale {
                LabeledContent("Factor", value: String(format: "×%.5f ± %.2f %%", e.factor, e.relativeMAD * 100))
                LabeledContent("Residuo de la hoja", value: String(format: "RMS %.2f mm · máx %.2f mm", e.residualRMSMillimeters, e.residualMaxMillimeters))
                    .foregroundStyle(e.residualRMSMillimeters < 0.5 ? .green : e.residualRMSMillimeters < 1.5 ? .orange : .red)
                LabeledContent("Datos", value: "\(e.markersUsed) marcadores · \(e.sightingsUsed) avistamientos · \(e.shotsUsed) fotos")
                LabeledContent("Reproyección", value: String(format: "%.2f px · focal %.3f (%@)", e.reprojectionRMSPixels, e.focalNormalized,
                                                             e.focalSource == "known" ? "conocida" : "estimada"))
                if let a = e.anisotropy {
                    LabeledContent("Deformación H/V", value: String(format: "%+.2f %%", a * 100))
                        .foregroundStyle(abs(a) < 0.003 ? .green : .orange)
                }
                if !e.sheet.isMeasured {
                    Text("Escala calculada con la hoja sin medir.").font(.caption).foregroundStyle(.orange)
                }
            }
        }
    }
}

import RealityKit

enum PhotogrammetrySessionInfo {
    static var limits: (Int, Int) {
        let l = PhotogrammetrySession.limits
        return (l.maximumInputImageDimension, l.maximumNumberOfInputImages)
    }
}
