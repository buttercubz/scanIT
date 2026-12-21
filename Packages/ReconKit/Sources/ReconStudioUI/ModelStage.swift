import AppKit
import RealityKit
import ReconEngine
import ScanCore
import SwiftUI

/// Cómo se pinta la superficie del modelo.
enum SurfaceLayer: String, CaseIterable, Identifiable {
    case texture, shaded, coverage
    var id: String { rawValue }
    var title: String {
        switch self {
        case .texture: "Textura"
        case .shaded: "Forma"
        case .coverage: "Cobertura"
        }
    }
    var symbol: String {
        switch self {
        case .texture: "photo"
        case .shaded: "cube"
        case .coverage: "camera.metering.matrix"
        }
    }
}

/// Visor 3D de la sesión con capas: superficie (textura, forma, cobertura), pieza aislada, cámaras, trayectoria de
/// ARKit, volumen de recorte y cúpula de la captura guiada.
struct ModelStage: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem

    @AppStorage("layerSurface") private var surfaceRaw = SurfaceLayer.texture.rawValue
    /// La pieza aislada (sin la hoja ni la mesa) es lo que se ve siempre al abrir un escaneo; la malla entera se puede
    /// mirar un momento desactivándola, pero no se recuerda.
    @State private var isolated = true
    @AppStorage("layerCameras") private var showCameras = false
    @AppStorage("layerARKit") private var showARKit = false
    @AppStorage("layerCrop") private var showCrop = false
    @AppStorage("layerDome") private var showDome = false
    @AppStorage("layerBed") private var showBed = true
    @AppStorage("layerBox") private var showBox = false
    @AppStorage("layerThin") private var showThin = false
    @AppStorage("layerDepth") private var showDepth = false
    /// Puntos de la profundidad de las fotos (TrueDepth, LiDAR) sobre el modelo; se calculan al encender la capa.
    @ViewState private var depthCloud: DepthPointCloud?
    @ViewState private var depthCloudKey: LayersKey?
    @ViewState private var depthBusy = false
    /// Rejilla de la cama y caja de la pieza, en el mismo sistema que el STL.
    @ViewState private var guides: BedGuides?
    @ViewState private var preset: OrbitARView.Preset?
    @ViewState private var presetToken = 0

    @ViewState private var loaded: LoadedModel?
    @ViewState private var render: MeshEntityBuilder.RenderMesh?
    @ViewState private var stageWidth: CGFloat = 0
    @ViewState private var textured: ModelEntityBox?
    @ViewState private var shaded: ModelEntityBox?
    @ViewState private var coverage: ModelEntityBox?
    @ViewState private var coverageBusy = false
    @ViewState private var isolatedEntity: ModelEntityBox?
    /// La misma pieza con la textura de las fotos y la corrección de abolladuras aplicada.
    @ViewState private var isolatedTextured: ModelEntityBox?
    /// Eje de giro de la cámara (la vertical por el centro de la base) de la malla `orbitKey`. No se borra al recalcular
    /// las capas: un retoque no debe mover la vista.
    @ViewState private var orbit: OrbitFrame?
    @ViewState private var orbitKey: MeshKey?
    /// Para elegir puntos sobre la pieza aislada (la que se ve), no sobre la malla entera.
    @ViewState private var isolatedRays: RayMesh?
    /// Cobertura de la pieza aislada (se calcula al elegir «Cobertura»).
    @ViewState private var isolatedCoverage: ModelEntityBox?
    @ViewState private var layers: ViewerLayerData?
    @ViewState private var overlay: EntityBox?
    @ViewState private var loadError: String?
    @ViewState private var reframe = 0
    /// Lo que se enseña en lugar de la pieza actual: el borrador de la IA o la pieza en otro momento.
    @ViewState private var previewEntity: ModelEntityBox?
    @ViewState private var previewRays: RayMesh?
    @ViewState private var previewKey: PreviewKey?
    @ViewState private var previewChange: Evolution.Difference?
    /// Momentos ya preparados, para recorrerlos sin esperar (los últimos: cada uno son decenas de MB).
    @ViewState private var previewCache: [(key: PreviewKey, shown: Prepared)] = []

    struct Prepared {
        var entity: ModelEntityBox
        var rays: RayMesh
        var change: Evolution.Difference?
    }
    @ViewState private var mark: EntityBox?

    struct PreviewKey: Hashable {
        var session: URL
        var source: StudioModel.StagePreview.Source
        var stamp: Date?
    }
    var wantedPreview: PreviewKey? {
        model.stagePreview.map { PreviewKey(session: $0.session, source: $0.source, stamp: $0.source == .draft ? model.ai.draftStamp : nil) }
    }
    /// Se está viendo otra cosa que la pieza actual (mientras se prepara la siguiente versión del borrador sigue la anterior).
    var showingPreview: Bool {
        guard let wanted = wantedPreview, let shown = previewKey, previewEntity != nil else { return false }
        // En el recorrido, mientras llega el momento siguiente sigue el anterior: sin esto asomaba la pieza de ahora entre uno y otro.
        return shown.session == wanted.session && (shown.source == wanted.source || (model.evolution != nil && shown.source != .draft))
    }

    var surface: SurfaceLayer { SurfaceLayer(rawValue: surfaceRaw) ?? .texture }

    /// Mientras se reconstruye este escaneo no se ve: su malla y su textura se sueltan, y vuelven al acabar.
    struct LoadKey<K: Hashable>: Hashable {
        var key: K
        var paused: Bool
    }

    struct MeshKey: Hashable {
        var session: URL
        var stamp: Date?
    }

    struct LayersKey: Hashable {
        var mesh: MeshKey
        var crop: Int
        var report: Date?
        /// La pieza aislada es la que se imprime: cambia con la preparación (reparar, revolución, cotas…).
        var prep: PrintPrep?
    }

    struct OverlayKey: Hashable {
        var layers: LayersKey
        var cameras, arkit, crop, dome, bed, box, thin: Bool
        var thinCount: Int
        var depth: Bool
        var depthLoaded: Bool
        var loaded: Bool
        var guides: Bool
        /// La capa necesita también la malla: sin esto, si las capas llegaban antes que la malla, no se dibujaban.
        var mesh: Bool
    }

    var meshKey: MeshKey { MeshKey(session: item.id, stamp: item.meshStamp) }
    var layersKey: LayersKey {
        LayersKey(mesh: meshKey, crop: model.cropRevision, report: item.autoReport?.finishedAt, prep: item.manifest.printPrep)
    }

    var showingIsolated: Bool { isolated && isolatedEntity != nil }

    var shownEntity: ModelEntity? {
        if showingPreview { return previewEntity?.entity }
        // Pieza aislada: en las tres vistas la MISMA superficie, la que se imprime. Con textura, sus colores reales encima
        // (lo que no sale en ninguna foto, en gris); con cobertura, sus cámaras.
        if isolated, let isolatedEntity {
            switch surface {
            case .texture: return (isolatedTextured ?? isolatedEntity).entity
            case .shaded: return isolatedEntity.entity
            case .coverage: return (isolatedCoverage ?? isolatedEntity).entity
            }
        }
        switch surface {
        case .texture: return textured?.entity
        case .shaded: return (shaded ?? textured)?.entity
        case .coverage: return (coverage ?? shaded ?? textured)?.entity
        }
    }

    var body: some View {
        ZStack {
            if model.selectedIsReconstructing {
                ProcessingCard(item: item)
            } else if let loaded {
                ModelViewer(model: loaded, entity: shownEntity, markers: model.pickedPoints, overlay: mark?.entity ?? overlay?.entity,
                            reframeToken: reframe, orbit: orbitKey == meshKey ? orbit : nil,
                            pickRays: showingPreview ? previewRays : showingIsolated ? isolatedRays : nil, preset: preset, presetToken: presetToken) { p in
                    guard let p else { return }
                    model.pickedPoints = model.pickedPoints.count >= 2 ? [p] : model.pickedPoints + [p]
                }
                .ignoresSafeArea()
                .accessibilityElement()
                .accessibilityLabel("Modelo 3D de «\(item.manifest.name)»")
                .accessibilityHint("Arrastra para girar, Opción y arrastrar para desplazar, rueda para acercar, clic para marcar un punto. Con el teclado: flechas y más o menos.")
            } else if let loadError {
                ContentUnavailableView("No se pudo cargar el modelo", systemImage: "exclamationmark.triangle", description: Text(loadError))
            } else if !item.hasModel {
                EmptyModelView(item: item)
            } else {
                ProgressView("Cargando malla…")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: CGFloat.self) { ($0.size.width / 10).rounded() * 10 } action: { stageWidth = $0 }
        .overlay(alignment: .topLeading) {
            if loaded != nil, !model.selectedIsReconstructing { layerControls.padding(14) }
        }
        .overlay(alignment: .bottomLeading) {
            if loaded != nil, !model.selectedIsReconstructing, model.evolution == nil { InfoCapsule(item: item, points: model.pickedPoints, width: stageWidth).padding(14) }
        }
        .overlay(alignment: .bottomTrailing) {
            if loaded != nil, surface == .coverage, !model.selectedIsReconstructing { CoverageLegend(busy: coverageBusy).padding(14) }
        }
        .overlay(alignment: .bottom) {
            if loaded != nil, !model.selectedIsReconstructing, model.evolution != nil {
                EvolutionBar(ready: showingPreview && previewKey == wantedPreview, change: previewChange).padding(14)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.snappy, value: model.evolution == nil)
        .task(id: model.evolution?.playing) { await playEvolution() }
        .overlay(alignment: .top) {
            if loaded != nil, !model.selectedIsReconstructing, let preview = model.stagePreview, preview.source == .draft, showingPreview {
                HStack(spacing: 8) {
                    Image(systemName: "sparkles").symbolEffect(.pulse)
                    Text("\(preview.title), en vivo").lineLimit(1)
                    Button("Ver la actual") { model.followAI = false }
                    .controlSize(.small)
                }
                .font(.callout)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .glassEffect(in: .capsule)
                .padding(.top, 52)
                .accessibilityElement(children: .combine)
            }
        }
        .overlay(alignment: .top) {
            // Sin «Pieza aislada» se ve otra cosa que en el STL: que se sepa.
            if loaded != nil, !showingIsolated, !showingPreview, layers?.crop?.enabled == true, !model.selectedIsReconstructing {
                Label("Reconstrucción sin preparar", systemImage: "info.circle")
                    .font(.caption)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .glassEffect(in: .capsule)
                    .padding(.top, 52)
                    .help("Así salió de las fotos, con mesa y restos y sin las correcciones. Lo que se imprime es lo que se ve con «Pieza aislada» en cualquier vista.")
            }
        }
        .task(id: wantedPreview) { await loadPreview() }
        .task(id: MarkKey(point: model.stageMark, layers: layersKey, loaded: loaded != nil)) { await buildMark() }
        .task(id: LoadKey(key: meshKey, paused: model.selectedIsReconstructing)) { await loadMesh() }
        .task(id: LoadKey(key: layersKey, paused: model.selectedIsReconstructing)) { await loadLayers() }
        .onChange(of: guides?.orbit, initial: true) { _, new in
            if let new { orbit = new; orbitKey = meshKey }
        }
        .overlay(alignment: .topTrailing) {
            if loaded != nil, !model.selectedIsReconstructing { viewPresets.padding(14) }
        }
        .task(id: showThin ? item.id : nil) {
            if showThin, item.hasModel, model.printStatus[item.id] == nil { await model.refreshPrintStatus(item) }
        }
        .task(id: OverlayKey(layers: layersKey, cameras: showCameras, arkit: showARKit, crop: showCrop, dome: showDome, bed: showBed,
                             box: showBox, thin: showThin, thinCount: model.printStatus[item.id]?.thinPointsInModel.count ?? -1,
                             depth: showDepth, depthLoaded: depthCloud != nil && depthCloudKey == layersKey,
                             loaded: layers != nil, guides: guides != nil, mesh: loaded != nil)) {
            buildOverlay()
        }
        .task(id: showDepth ? layersKey : nil) { await loadDepthCloud() }
        .task(id: surface == .coverage ? meshKey : nil) { await loadCoverage() }
        .task(id: surface == .coverage && isolated ? layersKey : nil) { await loadIsolatedCoverage() }
        .task(id: surface == .shaded ? meshKey : nil) { await loadShaded() }
    }

    // MARK: Controles

    private var layerControls: some View {
        GlassEffectContainer(spacing: 8) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 4) {
                    ForEach(SurfaceLayer.allCases) { layer in
                        Button { surfaceRaw = layer.rawValue } label: {
                            Label(layer.title, systemImage: layer.symbol)
                                .labelStyle(.iconOnly)
                                .frame(width: 22, height: 18)
                        }
                        .buttonStyle(.glass)
                        .tint(surface == layer ? .accentColor : nil)
                        .help(layer.title)
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    layerToggle("Pieza aislada", "scissors", $isolated, enabled: layers?.crop?.enabled == true,
                                help: "La pieza tal como se imprime: sin mesa ni restos, con la base cerrada, reparada y con lo de «Precisión de la pieza» (abolladuras de revolución, caras enderezadas, cotas) y los cambios de la IA. Con «Textura», con sus colores reales y la misma corrección. Apagada: la reconstrucción tal como salió de las fotos")
                    layerToggle("Cámaras", "camera.viewfinder", $showCameras, enabled: layers.map { !$0.cameras.isEmpty } == true,
                                help: "Dónde estaba cada foto según la reconstrucción")
                    layerToggle("Trayectoria ARKit", "point.3.connected.trianglepath.dotted", $showARKit,
                                enabled: layers.map { !$0.arkitTrajectory.isEmpty } == true,
                                help: "Dónde dijo ARKit que estaba el iPhone: si coincide con las cámaras, la escala es fiable")
                    layerToggle("Volumen", "cylinder", $showCrop, enabled: layers?.crop != nil,
                                help: "El volumen de la pieza que midió el iPhone: lo de fuera se recorta")
                    layerToggle("Cúpula", "circle.hexagongrid", $showDome, enabled: layers.map { !$0.dome.isEmpty } == true,
                                help: "Los puntos de la captura guiada: verdes hechos, rojos pendientes")
                    layerToggle("Puntos de profundidad", "circle.dotted", $showDepth, enabled: item.hasModel && item.manifest.hasAnyDepthFile,
                                help: depthHelp)
                    if showDepth { depthLegend }
                    layerToggle("Cama (10 mm)", "squareshape.split.3x3", $showBed, enabled: guides != nil,
                                help: "La rejilla de la impresora bajo la pieza, cada 10 mm: así se apoyará en el STL")
                    layerToggle("Paredes finas", "exclamationmark.triangle", $showThin, enabled: item.hasModel,
                                help: model.printStatus[item.id].map { s in
                                    s.check.thinRegions.isEmpty ? String(format: "Ninguna pared por debajo de %.1f mm", s.check.minWallThickness)
                                        : String(format: "%d zona(s) por debajo de %.1f mm (puntos rojos)", s.check.thinRegions.count, s.check.minWallThickness)
                                } ?? "Dónde la pared es más fina que el mínimo de Exportar › Pared mínima")
                    layerToggle("Caja y medidas", "cube", $showBox, enabled: guides != nil,
                                help: guides.map { String(format: "La caja que envuelve la pieza: %.1f × %.1f × %.1f mm", $0.sizeMillimeters.x, $0.sizeMillimeters.y, $0.sizeMillimeters.z) }
                                    ?? "La caja que envuelve la pieza")
                }
                .padding(10)
                .glassEffect(.regular, in: .rect(cornerRadius: 14))
                HStack(spacing: 4) {
                    Button { reframe += 1 } label: { Label("Encuadrar", systemImage: "scope").labelStyle(.iconOnly).frame(width: 22, height: 18) }
                        .buttonStyle(.glass)
                        .help("Volver a encuadrar la pieza")
                    Button { model.showDemoVideo = true } label: { Label("Grabar vídeo", systemImage: "video").labelStyle(.iconOnly).frame(width: 22, height: 18) }
                        .buttonStyle(.glass)
                        .help("Grabar un vídeo de la pieza girando, de 10, 20 o 30 segundos")
                    if model.evolutionSteps.count > 1 {
                        Button { if model.evolution == nil { model.showEvolution() } else { model.evolution = nil } } label: {
                            Label("Evolución", systemImage: "clock.arrow.circlepath").frame(height: 18)
                        }
                        .buttonStyle(.glass)
                        .tint(model.evolution != nil ? .accentColor : nil)
                        .help("Ver cómo ha ido cambiando la pieza, del escaneo a la de ahora")
                    }
                }
            }
        }
    }

    private var depthHelp: String {
        guard item.manifest.hasAnyDepthFile else { return "Este escaneo no tiene fotos con profundidad (LiDAR o TrueDepth)" }
        return "Lo que midió el sensor de profundidad de cada foto (TrueDepth, LiDAR), puesto sobre el modelo con la posición "
            + "de la foto y a la escala de la propia profundidad. Verde: sobre la superficie (≤ 1 mm); amarillo 1–3 mm; "
            + "naranja 3–8 mm; gris: lo que no es la pieza (mesa, hoja) o ruido"
    }

    /// Leyenda con el reparto de los puntos por distancia a la malla.
    @ViewBuilder private var depthLegend: some View {
        if depthBusy {
            HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("Calculando puntos…") }.font(.caption2)
        } else if let c = depthCloud, depthCloudKey == layersKey {
            let n = Double(max(1, c.points.count))
            VStack(alignment: .leading, spacing: 2) {
                Text("\(c.points.count.formatted()) puntos · \(c.shots) fotos · \(c.sources.map(\.displayName).joined(separator: ", "))")
                HStack(spacing: 8) {
                    ForEach(DepthPointCloud.Band.allCases, id: \.self) { band in
                        HStack(spacing: 3) {
                            Circle().fill(Color(nsColor: LayerEntities.depthColor(band))).frame(width: 7, height: 7)
                            Text(String(format: "%.0f %%", Double(c.count(band)) / n * 100))
                        }
                    }
                }
                if let mm = c.medianDistanceMillimeters { Text(String(format: "Mediana sobre la pieza: %.2f mm", mm)) }
                if let d = c.differenceFromCurrentScale, abs(d) > 0.005 {
                    Text(String(format: "Su escala difiere %+.1f %% de la vigente", d * 100)).foregroundStyle(.orange)
                }
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
            .padding(.leading, 22)
        } else if depthCloudKey == layersKey {
            Text("Sin puntos: faltan las poses de esas fotos").font(.caption2).foregroundStyle(.secondary).padding(.leading, 22)
        }
    }

    private func loadDepthCloud() async {
        let key = layersKey
        guard depthCloudKey != key, item.hasModel else { return }
        depthBusy = true
        defer { depthBusy = false }
        let folder = item.folder
        let cloud: DepthPointCloud?
        if let hit = model.viewerCache.cloud(key) { cloud = hit } else {
            cloud = await offMain { DepthPoints.load(folder: folder) }
            if Task.isCancelled { return }
            if let cloud { model.viewerCache.store(key, cloud: cloud) }
        }
        depthCloud = cloud
        depthCloudKey = key
    }

    private func layerToggle(_ title: String, _ symbol: String, _ value: Binding<Bool>, enabled: Bool, help: String) -> some View {
        Toggle(isOn: value) { Label(title, systemImage: symbol).font(.callout) }
            .toggleStyle(.switch)
            .controlSize(.mini)
            .disabled(!enabled)
            .opacity(enabled ? 1 : 0.45)
            .help(help)
    }

    // MARK: Carga

    struct MarkKey: Hashable { var point: SIMD3<Double>?; var layers: LayersKey; var loaded: Bool }

    /// Punto señalado desde «Qué revisar» (mm del STL → modelo).
    private func buildMark() async {
        guard let p = model.stageMark, let loaded else { mark = nil; return }
        let folder = item.folder
        guard let q = await Task.detached(priority: .userInitiated, operation: { try? ModelWorkshop.stlFrame(folder).inverse(p) }).value, !Task.isCancelled else { return }
        let root = Entity()
        LayerEntities.points([SIMD3<Float>(q)], radius: max(loaded.radius, 1e-4) * 0.035, color: .systemOrange).forEach { root.addChild($0) }
        if let current = overlay?.entity { root.addChild(current.clone(recursive: true)) }
        mark = EntityBox(entity: root)
    }

    private func loadPreview() async {
        guard let key = wantedPreview else { previewEntity = nil; previewRays = nil; previewKey = nil; previewChange = nil; previewCache = []; return }
        guard key.session == item.id else { return }
        if let shown = await prepared(key), !Task.isCancelled {
            previewEntity = shown.entity
            previewRays = shown.rays
            previewChange = shown.change
            previewKey = key
        }
        // El siguiente, por adelantado.
        if model.evolution != nil, let next = nextPreview(after: key), !Task.isCancelled { _ = await prepared(next) }
    }

    private func nextPreview(after key: PreviewKey) -> PreviewKey? {
        let steps = model.evolutionSteps
        guard let e = model.evolution, let i = steps.firstIndex(where: { $0.id == e.step }), i + 1 < steps.count else { return nil }
        let to = steps[i + 1].id
        return PreviewKey(session: key.session, source: e.mode == .shape ? .history(to) : .change(from: steps[e.mode == .change ? i : 0].id, to: to), stamp: nil)
    }

    private func prepared(_ key: PreviewKey) async -> Prepared? {
        if let hit = previewCache.first(where: { $0.key == key })?.shown { return hit }
        let folder = item.folder, source = key.source
        let made = await Task.detached(priority: .userInitiated) { () -> (TriangleMesh, RayMesh, Evolution.Difference?)? in
            var change: Evolution.Difference?
            let m: TriangleMesh?
            switch source {
            case .draft: m = ViewerLayers.previewMesh(folder: folder, id: ExactModel.draftID, shelf: .exact)
            case .history(let id): m = ViewerLayers.previewMesh(folder: folder, id: id, shelf: .history)
            case .change(let from, let to):
                change = Evolution.difference(folder, from: from, to: to)
                m = change?.mesh
            }
            return m.map { ($0, RayMesh(mesh: $0), change) }
        }.value
        guard let (mesh, rays, change) = made, !Task.isCancelled else { return nil }
        let entity: ModelEntity? = if let change { try? await MeshEntityBuilder.change(change) } else { try? await MeshEntityBuilder.isolated(mesh) }
        guard let entity, !Task.isCancelled else { return nil }
        let shown = Prepared(entity: ModelEntityBox(entity: entity), rays: rays, change: change)
        // El borrador en vivo cambia cada segundo: no se guarda.
        if source != .draft {
            previewCache.append((key, shown))
            if previewCache.count > 8 { previewCache.removeFirst() }
        }
        return shown
    }

    /// Un momento cada segundo y pico, sin adelantarse a lo que ya se ve.
    private func playEvolution() async {
        while model.evolution?.playing == true, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(1300))
            while previewKey != wantedPreview, model.evolution?.playing == true, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(80)) }
            guard !Task.isCancelled, model.evolution?.playing == true else { return }
            model.moveEvolution(1)
        }
    }

    private func loadMesh() async {
        // La malla anterior, y los puntos marcados sobre ella, no valen para la nueva.
        loaded = nil; render = nil; textured = nil; shaded = nil; coverage = nil; isolatedEntity = nil; isolatedTextured = nil; isolatedRays = nil; loadError = nil
        model.pickedPoints = []
        guard !model.selectedIsReconstructing else { return }
        guard item.hasModel, let url = ReconOutputs.objURL(for: item.folder) else { return }
        // Volver a la pestaña Modelo (o a un escaneo recién visto) no vuelve a leer ni a construir la malla.
        let key = meshKey
        if let hit = model.viewerCache.mesh(key) {
            await setInitialOrbit(hit.loaded, key: key)
            loaded = hit.loaded
            render = hit.render
            textured = ModelEntityBox(entity: hit.textured.clone(recursive: true))
            return
        }
        do {
            let m = try await MeshEntityBuilder.load(url)
            let built = try await MeshEntityBuilder.entities(for: m)
            if Task.isCancelled { return }
            await setInitialOrbit(m, key: key)
            loaded = m
            render = built.render
            textured = ModelEntityBox(entity: built.textured.clone(recursive: true))
            model.viewerCache.store(key, mesh: .init(loaded: m, render: built.render, textured: built.textured))
        } catch {
            if !Task.isCancelled { loadError = error.localizedDescription }
        }
    }

    /// El modelo aparece ya de pie sobre su base; al preparar la pieza se afina (`guides.orbit`).
    private func setInitialOrbit(_ m: LoadedModel, key: MeshKey) async {
        guard orbitKey != key else { return }
        let manifest = item.manifest
        let initial = await Task.detached(priority: .userInitiated) { OrbitFrame(manifest: manifest, mesh: m.obj.mesh) }.value
        if !Task.isCancelled, orbitKey != key { orbit = initial; orbitKey = key }
    }

    private func loadLayers() async {
        guard !model.selectedIsReconstructing else {
            layers = nil; isolatedEntity = nil; isolatedTextured = nil; isolatedCoverage = nil; isolatedRays = nil; guides = nil; overlay = nil
            return
        }
        let folder = item.folder
        let key = layersKey
        if let hit = model.viewerCache.layers(key) {
            layers = hit.data
            isolatedEntity = hit.isolated.map { ModelEntityBox(entity: $0.clone(recursive: true)) }
            isolatedTextured = hit.isolatedTextured.map { ModelEntityBox(entity: $0.clone(recursive: true)) }
            isolatedRays = hit.isolatedRays
            guides = hit.guides
            return
        }
        let data = await offMain { ViewerLayers.load(folder: folder) }
        if Task.isCancelled { return }
        layers = data
        isolatedEntity = nil
        isolatedTextured = nil
        isolatedCoverage = nil
        isolatedRays = nil
        guides = nil
        var isolatedSource: ModelEntity?
        var texturedSource: ModelEntity?
        defer {
            if !Task.isCancelled {
                model.viewerCache.store(key, layers: .init(data: data, isolated: isolatedSource, isolatedTextured: texturedSource,
                                                           isolatedRays: isolatedRays, guides: guides))
            }
        }
        // Una sola preparación para todo lo de la pieza que se imprime: forma, textura, caja y cama.
        if data.crop?.enabled == true,
           let (views, rays) = await offMain(work: { ViewerLayers.printedViews(folder: folder).map { ($0, RayMesh(mesh: $0.mesh)) } }),
           let entity = try? await MeshEntityBuilder.isolated(views.mesh), !Task.isCancelled {
            let mesh = views.mesh
            let b = mesh.bounds
            isolatedRays = rays
            isolatedSource = entity
            isolatedEntity = ModelEntityBox(entity: entity.clone(recursive: true))
            guides = views.guides
            if let obj = views.textured {
                let model = LoadedModel(obj: obj, rays: rays, center: (b.min + b.max) / 2, radius: max(1e-4, simd_length(b.max - b.min) / 2))
                if let built = try? await MeshEntityBuilder.entities(for: model),
                   let underlay = try? await MeshEntityBuilder.isolated(views.underlay), !Task.isCancelled {
                    // Debajo de la textura, la pieza que se imprime en gris (tapa de la base, huecos cerrados).
                    built.textured.addChild(underlay)
                    texturedSource = built.textured
                    isolatedTextured = ModelEntityBox(entity: built.textured.clone(recursive: true))
                }
            }
            return
        }
        if Task.isCancelled { return }
        guides = await offMain(.utility) { ViewerLayers.bedGuides(folder: folder) }
    }

    private func loadIsolatedCoverage() async {
        guard surface == .coverage, isolated, isolatedCoverage == nil, layers?.crop?.enabled == true else { return }
        coverageBusy = true
        defer { coverageBusy = false }
        let folder = item.folder
        guard let (mesh, views) = try? await Task.detached(priority: .userInitiated, operation: { try ViewerLayers.printedCoverage(folder: folder) }).value,
              !Task.isCancelled,
              let entity = try? await MeshEntityBuilder.coverage(MeshEntityBuilder.renderMesh(mesh), views: views) else { return }
        isolatedCoverage = ModelEntityBox(entity: entity)
    }

    /// Vistas rápidas, como en un programa de CAD.
    private var viewPresets: some View {
        GlassEffectContainer(spacing: 4) {
            HStack(spacing: 4) {
                ForEach(OrbitARView.Preset.allCases, id: \.self) { p in
                    Button { preset = p; presetToken += 1 } label: {
                        Text(p.title).font(.caption.weight(.medium)).frame(minWidth: 34)
                    }
                    .buttonStyle(.glass)
                    .help("Vista \(p.title.lowercased())")
                }
            }
        }
    }

    private func loadShaded() async {
        guard surface == .shaded, shaded == nil, let render else { return }
        if let e = try? await MeshEntityBuilder.shaded(render), !Task.isCancelled { shaded = ModelEntityBox(entity: e) }
    }

    private func loadCoverage() async {
        guard surface == .coverage, coverage == nil, let render else { return }
        coverageBusy = true
        defer { coverageBusy = false }
        let folder = item.folder
        guard let views = try? await Task.detached(priority: .userInitiated, operation: { try ViewerLayers.coverage(folder: folder) }).value,
              !Task.isCancelled, let entity = try? await MeshEntityBuilder.coverage(render, views: views) else { return }
        coverage = ModelEntityBox(entity: entity)
    }

    private func buildOverlay() {
        guard let layers, let loaded else { overlay = nil; return }
        let root = Entity()
        let size = max(loaded.radius, 1e-4)
        if showCameras { LayerEntities.cameras(layers.cameras, size: size).forEach { root.addChild($0) } }
        if showARKit { LayerEntities.points(layers.arkitTrajectory, radius: size * 0.022, color: .systemOrange).forEach { root.addChild($0) } }
        if showCrop, let crop = layers.crop { root.addChild(LayerEntities.crop(crop)) }
        if showDome {
            LayerEntities.points(layers.dome.filter(\.captured).map(\.position), radius: size * 0.03, color: .systemGreen).forEach { root.addChild($0) }
            LayerEntities.points(layers.dome.filter { !$0.captured }.map(\.position), radius: size * 0.03, color: .systemRed).forEach { root.addChild($0) }
        }
        if showDepth, let cloud = depthCloud, depthCloudKey == layersKey {
            LayerEntities.depthCloud(cloud, size: size * 0.006).forEach { root.addChild($0) }
        }
        if showThin, let thin = model.printStatus[item.id]?.thinPointsInModel, !thin.isEmpty {
            LayerEntities.points(thin, radius: size * 0.035, color: .systemRed).forEach { root.addChild($0) }
        }
        if let guides {
            if showBed, let grid = LayerEntities.flat(guides.grid, color: NSColor.secondaryLabelColor.withAlphaComponent(0.45)) { root.addChild(grid) }
            if showBox, let box = LayerEntities.flat(guides.box, color: .controlAccentColor) { root.addChild(box) }
        }
        overlay = root.children.isEmpty ? nil : EntityBox(entity: root)
    }
}

/// Trabajo pesado fuera del hilo principal que se cancela con la tarea que lo espera. Con `Task.detached` a secas, al pasar por varios
/// escaneos seguidos todos seguían preparándose hasta el final para tirar el resultado.
func offMain<T: Sendable>(_ priority: TaskPriority = .userInitiated, work: @escaping @Sendable () -> T) async -> T {
    let task = Task.detached(priority: priority, operation: work)
    return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
}

/// Envoltorios para pasar entidades por `@State` sin exigir `Sendable`.
struct EntityBox { let entity: Entity }
struct ModelEntityBox { let entity: ModelEntity }

/// Lo que el visor ya cargó de los últimos escaneos: volver a la pestaña Modelo era leer el OBJ dos veces, recortarlo,
/// construir las entidades y la textura (en el hilo principal) cada vez. Se guardan los originales y se enseñan copias
/// (comparten malla y materiales).
@MainActor
final class ViewerCache {
    struct Mesh {
        let loaded: LoadedModel
        let render: MeshEntityBuilder.RenderMesh
        let textured: ModelEntity
    }

    struct Layers {
        let data: ViewerLayerData
        let isolated: ModelEntity?
        let isolatedTextured: ModelEntity?
        let isolatedRays: RayMesh?
        let guides: BedGuides?
    }

    /// Mallas grandes (cientos de MB con la textura): solo las dos últimas.
    private let capacity = 2
    private var meshes: [(key: ModelStage.MeshKey, value: Mesh)] = []
    private var layerEntries: [(key: ModelStage.LayersKey, value: Layers)] = []

    private var clouds: [(key: ModelStage.LayersKey, value: DepthPointCloud)] = []

    func clear() { meshes = []; layerEntries = []; clouds = [] }

    /// Los puntos de profundidad de los últimos escaneos (unos 2 MB cada uno; calcularlos lee todos los mapas).
    func cloud(_ key: ModelStage.LayersKey) -> DepthPointCloud? { clouds.first { $0.key == key }?.value }
    func store(_ key: ModelStage.LayersKey, cloud: DepthPointCloud) {
        clouds.removeAll { $0.key.mesh.session == key.mesh.session }
        clouds.insert((key, cloud), at: 0)
        if clouds.count > capacity { clouds.removeLast(clouds.count - capacity) }
    }

    func mesh(_ key: ModelStage.MeshKey) -> Mesh? { meshes.first { $0.key == key }?.value }
    func layers(_ key: ModelStage.LayersKey) -> Layers? { layerEntries.first { $0.key == key }?.value }

    func store(_ key: ModelStage.MeshKey, mesh: Mesh) {
        meshes.removeAll { $0.key == key || $0.key.session == key.session }
        meshes.insert((key, mesh), at: 0)
        if meshes.count > capacity { meshes.removeLast(meshes.count - capacity) }
    }

    func store(_ key: ModelStage.LayersKey, layers: Layers) {
        layerEntries.removeAll { $0.key == key || $0.key.mesh.session == key.mesh.session }
        layerEntries.insert((key, layers), at: 0)
        if layerEntries.count > capacity { layerEntries.removeLast(layerEntries.count - capacity) }
    }
}

// MARK: - Piezas del escenario

/// Sin modelo todavía: qué hacer.
struct EmptyModelView: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem

    var body: some View {
        ContentUnavailableView {
            Label("Aún no hay modelo", systemImage: "cube.transparent")
        } description: {
            Text(item.manifest.captureFinishedAt == nil && item.manifest.guided != nil
                 ? "La captura sigue en marcha en el iPhone. Al pulsar «Terminar», el Mac la procesa sola."
                 : "«Procesar» hace todo: poda, reconstrucción, escala, recorte de la pieza y STL.")
        } actions: {
            Button { model.process(item.id) } label: { Label("Procesar", systemImage: "wand.and.sparkles") }
                .buttonStyle(.glassProminent)
                .disabled(item.manifest.activeShots.count < 3 || model.isQueuedOrProcessing(item.id))
        }
    }
}

/// Progreso mientras se procesa o reconstruye la sesión que se está viendo.
struct ProcessingCard: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "cube.transparent")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.tint)
            // Sin pulso infinito: la barra de progreso ya dice que trabaja y la animación costaba hilo principal mientras
            // se procesa (que es cuando más falta hace que la app responda).
            Text(model.autoRunningID == item.id ? "Procesando" : "Reconstruyendo").font(.title2.weight(.semibold))
            ProgressView(value: model.progress).frame(width: 280)
            Text(model.stage ?? "Preparando…").font(.callout).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.center)
            if let r = model.remaining, model.autoRunningID == nil {
                Text("quedan ~\(Duration.seconds(r).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow)))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Button(role: .destructive) {
                if model.autoRunningID == item.id { model.cancelProcessing(item.id) } else { model.cancelRecon() }
            } label: { Label("Detener", systemImage: "stop.fill") }
            .buttonStyle(.glass)
        }
        .padding(28)
        .frame(maxWidth: 380)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
    }
}

/// Medidas de la pieza y distancia entre los puntos marcados.
struct InfoCapsule: View {
    let item: StudioModel.SessionItem
    let points: [SIMD3<Float>]
    /// Ancho del visor.
    let width: CGFloat

    var body: some View {
        // En una ventana estrecha, primero sobra la fuente de la escala (está en el inspector): las medidas, nunca.
        let showSource = width >= (points.isEmpty ? 440 : 590)
        let scale = item.manifest.effectiveScale
        return HStack(spacing: 14) {
            if let stl = item.autoReport?.stl, item.autoUpToDate {
                Label(String(format: "%.1f × %.1f × %.1f mm", stl.sizeMillimeters[0], stl.sizeMillimeters[1], stl.sizeMillimeters[2]),
                      systemImage: "ruler")
            }
            if showSource || scale.source == .none {
                Label(scale.source == .none ? "Sin escala" : StudioModel.scaleName(scale.source),
                      systemImage: scale.source == .none ? "exclamationmark.triangle" : "checkmark.seal")
                    .foregroundStyle(scale.source == .none ? .orange : .secondary)
            }
            if points.count == 2 {
                Label(String(format: "A–B %.2f mm", Calibration.millimeters(between: points[0], and: points[1], factor: scale.factor)),
                      systemImage: "arrow.left.and.right")
            } else if points.count == 1 {
                Text("Marca el punto B").foregroundStyle(.secondary)
            }
        }
        .font(.callout.monospacedDigit())
        .padding(.horizontal, 14).padding(.vertical, 8)
        .glassEffect(.regular, in: .capsule)
    }
}

struct CoverageLegend: View {
    let busy: Bool

    var body: some View {
        HStack(spacing: 12) {
            if busy { ProgressView().controlSize(.small); Text("Calculando…") }
            legend(.red, "Sin fotos")
            legend(.orange, "1–2 cámaras")
            legend(.green, "3 o más")
        }
        .font(.caption)
        .padding(.horizontal, 12).padding(.vertical, 7)
        .glassEffect(.regular, in: .capsule)
    }

    func legend(_ color: Color, _ text: String) -> some View {
        HStack(spacing: 4) { Circle().fill(color).frame(width: 8, height: 8); Text(text) }
    }
}

// MARK: - Entidades de las capas

@MainActor
enum LayerEntities {
    /// Pirámides de visión de las cámaras (abiertas, por las dos caras).
    /// Malla de un color, sin luz (guías del visor).
    static func flat(_ mesh: TriangleMesh, color: NSColor) -> ModelEntity? {
        guard !mesh.indices.isEmpty else { return nil }
        var d = MeshDescriptor(name: "guide")
        d.positions = MeshBuffers.Positions(mesh.positions)
        d.primitives = .triangles(mesh.indices)
        guard let resource = try? MeshResource.generate(from: [d]) else { return nil }
        var material = UnlitMaterial(color: color)
        if color.alphaComponent < 1 { material.blending = .transparent(opacity: .init(floatLiteral: Float(color.alphaComponent))) }
        return ModelEntity(mesh: resource, materials: [material])
    }

    static func cameras(_ cameras: [ViewerLayerData.Camera], size: Float) -> [Entity] {
        var out: [Entity] = []
        for (excluded, color) in [(false, NSColor.systemTeal), (true, NSColor.systemGray)] {
            let set = cameras.filter { $0.excluded == excluded }
            guard !set.isEmpty else { continue }
            var positions: [SIMD3<Float>] = []
            var indices: [UInt32] = []
            let depth = size * 0.35
            for c in set {
                let f = simd_normalize(c.forward), u = simd_normalize(c.up), r = simd_normalize(simd_cross(f, u))
                let h = tan(c.fovY / 2) * depth, w = h * c.aspect
                let base = UInt32(positions.count)
                positions.append(c.center)
                for (sx, sy) in [(-1, -1), (1, -1), (1, 1), (-1, 1)] as [(Float, Float)] {
                    positions.append(c.center + f * depth + r * (w * sx) + u * (h * sy))
                }
                for k in 0..<4 {
                    let a = base + 1 + UInt32(k), b = base + 1 + UInt32((k + 1) % 4)
                    indices += [base, a, b, base, b, a]
                }
            }
            var d = MeshDescriptor(name: "cameras")
            d.positions = MeshBuffers.Positions(positions)
            d.primitives = .triangles(indices)
            guard let mesh = try? MeshResource.generate(from: [d]) else { continue }
            var material = UnlitMaterial(color: color)
            material.blending = .transparent(opacity: .init(floatLiteral: excluded ? 0.25 : 0.55))
            out.append(ModelEntity(mesh: mesh, materials: [material]))
        }
        return out
    }

    static func depthColor(_ band: DepthPointCloud.Band) -> NSColor {
        switch band {
        case .onSurface: .systemGreen
        case .near: .systemYellow
        case .off: .systemOrange
        case .background: .systemGray
        }
    }

    /// Nube de puntos de profundidad: un tetraedro diminuto por punto, una malla por color (miles de esferas sueltas
    /// serían demasiadas entidades).
    static func depthCloud(_ cloud: DepthPointCloud, size: Float) -> [Entity] {
        var out: [Entity] = []
        let corners: [SIMD3<Float>] = [[1, 1, 1], [1, -1, -1], [-1, 1, -1], [-1, -1, 1]].map { $0 * size }
        let faces: [UInt32] = [0, 1, 2, 0, 3, 1, 0, 2, 3, 1, 3, 2]
        for band in DepthPointCloud.Band.allCases {
            let points = zip(cloud.points, cloud.bands).filter { $0.1 == band }.map(\.0)
            guard !points.isEmpty else { continue }
            var positions: [SIMD3<Float>] = []
            var indices: [UInt32] = []
            positions.reserveCapacity(points.count * 4)
            indices.reserveCapacity(points.count * 12)
            for p in points {
                let base = UInt32(positions.count)
                positions += corners.map { p + $0 }
                indices += faces.map { base + $0 }
            }
            var d = MeshDescriptor(name: "depth")
            d.positions = MeshBuffers.Positions(positions)
            d.primitives = .triangles(indices)
            guard let mesh = try? MeshResource.generate(from: [d]) else { continue }
            var material = UnlitMaterial(color: depthColor(band))
            if band == .background { material.blending = .transparent(opacity: .init(floatLiteral: 0.35)) }
            out.append(ModelEntity(mesh: mesh, materials: [material]))
        }
        return out
    }

    static func points(_ points: [SIMD3<Float>], radius: Float, color: NSColor) -> [Entity] {
        guard !points.isEmpty else { return [] }
        let mesh = MeshResource.generateSphere(radius: radius)
        let material = UnlitMaterial(color: color)
        return points.map { p in
            let e = ModelEntity(mesh: mesh, materials: [material])
            e.position = p
            return e
        }
    }

    /// Cilindro translúcido del volumen de la pieza, con aros en la base y arriba.
    static func crop(_ crop: CropVolume) -> Entity {
        let root = Entity()
        let axis = SIMD3<Float>(crop.axisD), base = SIMD3<Float>(crop.axisP)
        let height = Float(crop.top - crop.bottom), radius = Float(crop.radius)
        let center = base + axis * Float((crop.top + crop.bottom) / 2)
        let orientation = simd_quatf(from: SIMD3(0, 1, 0), to: simd_normalize(axis))
        var glass = UnlitMaterial(color: .controlAccentColor)
        glass.blending = .transparent(opacity: .init(floatLiteral: 0.12))
        let body = ModelEntity(mesh: .generateCylinder(height: height, radius: radius), materials: [glass])
        body.position = center
        body.orientation = orientation
        root.addChild(body)
        let ring = UnlitMaterial(color: .controlAccentColor)
        for h in [Float(crop.bottom), Float(crop.top)] {
            let r = ModelEntity(mesh: .generateCylinder(height: height * 0.006, radius: radius * 1.002), materials: [ring])
            r.position = base + axis * h
            r.orientation = orientation
            root.addChild(r)
        }
        return root
    }
}
