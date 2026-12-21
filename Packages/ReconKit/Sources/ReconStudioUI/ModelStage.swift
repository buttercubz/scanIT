import AppKit
import RealityKit
import ReconEngine
import ScanCore
import SwiftUI

/// How the model surface is painted.
enum SurfaceLayer: String, CaseIterable, Identifiable {
    case texture, shaded, coverage
    var id: String { rawValue }
    var title: String {
        switch self {
        case .texture: "Texture"
        case .shaded: "Shape"
        case .coverage: "Coverage"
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

/// 3D viewer of the session with layers: surface (texture, shape, coverage), isolated part, cameras, ARKit path, crop
/// volume and guided capture dome.
struct ModelStage: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem

    @AppStorage("layerSurface") private var surfaceRaw = SurfaceLayer.texture.rawValue
    /// The isolated part (without the sheet or table) is what you always see when opening a scan; the whole mesh can be
    /// looked at for a moment by turning it off, but that is not remembered.
    @State private var isolated = true
    @AppStorage("layerCameras") private var showCameras = false
    @AppStorage("layerARKit") private var showARKit = false
    @AppStorage("layerCrop") private var showCrop = false
    @AppStorage("layerDome") private var showDome = false
    @AppStorage("layerBed") private var showBed = true
    @AppStorage("layerBox") private var showBox = false
    @AppStorage("layerThin") private var showThin = false
    @AppStorage("layerDepth") private var showDepth = false
    /// Points from the photos' depth (TrueDepth, LiDAR) over the model; they are computed when the layer is turned on.
    @ViewState private var depthCloud: DepthPointCloud?
    @ViewState private var depthCloudKey: LayersKey?
    @ViewState private var depthBusy = false
    /// Bed grid and bounding box of the part, in the same system as the STL.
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
    /// The same part with the texture from the photos and the dent correction applied.
    @ViewState private var isolatedTextured: ModelEntityBox?
    /// Camera rotation axis (the vertical through the center of the base) of the mesh `orbitKey`. It is not cleared when
    /// the layers are recalculated: a touch-up must not move the view.
    @ViewState private var orbit: OrbitFrame?
    @ViewState private var orbitKey: MeshKey?
    /// For picking points on the isolated part (the one you see), not on the whole mesh.
    @ViewState private var isolatedRays: RayMesh?
    /// Coverage of the isolated part (computed when “Coverage” is chosen).
    @ViewState private var isolatedCoverage: ModelEntityBox?
    @ViewState private var layers: ViewerLayerData?
    @ViewState private var overlay: EntityBox?
    @ViewState private var loadError: String?
    @ViewState private var reframe = 0
    /// What is shown instead of the current part: the AI's draft or the part at another moment.
    @ViewState private var previewEntity: ModelEntityBox?
    @ViewState private var previewRays: RayMesh?
    @ViewState private var previewKey: PreviewKey?
    @ViewState private var previewChange: Evolution.Difference?
    /// Moments already prepared, to go through them without waiting (the latest ones: each is tens of MB).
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
    /// Something other than the current part is being viewed (while the next version of the draft is prepared, the previous
    /// one stays).
    var showingPreview: Bool {
        guard let wanted = wantedPreview, let shown = previewKey, previewEntity != nil else { return false }
        // In the walkthrough, while the next moment arrives the previous one stays: without this the current part peeked
        // through between them.
        return shown.session == wanted.session && (shown.source == wanted.source || (model.evolution != nil && shown.source != .draft))
    }

    var surface: SurfaceLayer { SurfaceLayer(rawValue: surfaceRaw) ?? .texture }

    /// While this scan is being reconstructed it is not shown: its mesh and texture are released, and come back when it
    /// finishes.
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
        /// The isolated part is the one that gets printed: it changes with the preparation (repair, revolution,
        /// dimensions…).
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
        /// The layer also needs the mesh: without this, if the layers arrived before the mesh, they weren't drawn.
        var mesh: Bool
    }

    var meshKey: MeshKey { MeshKey(session: item.id, stamp: item.meshStamp) }
    var layersKey: LayersKey {
        LayersKey(mesh: meshKey, crop: model.cropRevision, report: item.autoReport?.finishedAt, prep: item.manifest.printPrep)
    }

    var showingIsolated: Bool { isolated && isolatedEntity != nil }

    var shownEntity: ModelEntity? {
        if showingPreview { return previewEntity?.entity }
        // Isolated part: the SAME surface in all three views, the one that gets printed. With texture, its real colors on
        // top (what appears in no photo, in gray); with coverage, its cameras.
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
                .accessibilityLabel("3D model of “\(item.manifest.name)”")
                .accessibilityHint("Drag to rotate, Option-drag to pan, scroll to zoom, click to mark a point. With the keyboard: arrows and plus or minus.")
            } else if let loadError {
                ContentUnavailableView("Couldn't load the model", systemImage: "exclamationmark.triangle", description: Text(loadError))
            } else if !item.hasModel {
                EmptyModelView(item: item)
            } else {
                ProgressView("Loading mesh…")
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
                    Text("\(preview.title), live").lineLimit(1)
                    Button("Show current") { model.followAI = false }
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
            // Without “Isolated part” you see something different from the STL: make that clear.
            if loaded != nil, !showingIsolated, !showingPreview, layers?.crop?.enabled == true, !model.selectedIsReconstructing {
                Label("Unprepared reconstruction", systemImage: "info.circle")
                    .font(.caption)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .glassEffect(in: .capsule)
                    .padding(.top, 52)
                    .help("This is how it came out of the photos, with table and remnants and without the corrections. What gets printed is what you see with “Isolated part” in any view.")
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

    // MARK: Controls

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
                    layerToggle("Isolated part", "scissors", $isolated, enabled: layers?.crop?.enabled == true,
                                help: "The part as it is printed: without table or remnants, with the base closed, repaired and with what's in “Part accuracy” (revolution dents, straightened faces, dimensions) and the AI's changes. With “Texture”, with its real colors and the same correction. Off: the reconstruction as it came out of the photos")
                    layerToggle("Cameras", "camera.viewfinder", $showCameras, enabled: layers.map { !$0.cameras.isEmpty } == true,
                                help: "Where each photo was according to the reconstruction")
                    layerToggle("ARKit path", "point.3.connected.trianglepath.dotted", $showARKit,
                                enabled: layers.map { !$0.arkitTrajectory.isEmpty } == true,
                                help: "Where ARKit said the iPhone was: if it matches the cameras, the scale is reliable")
                    layerToggle("Volume", "cylinder", $showCrop, enabled: layers?.crop != nil,
                                help: "The part volume the iPhone measured: what's outside is cropped")
                    layerToggle("Dome", "circle.hexagongrid", $showDome, enabled: layers.map { !$0.dome.isEmpty } == true,
                                help: "The guided capture points: green done, red pending")
                    layerToggle("Depth points", "circle.dotted", $showDepth, enabled: item.hasModel && item.manifest.hasAnyDepthFile,
                                help: depthHelp)
                    if showDepth { depthLegend }
                    layerToggle("Bed (10 mm)", "squareshape.split.3x3", $showBed, enabled: guides != nil,
                                help: "The printer grid under the part, every 10 mm: this is how it will rest in the STL")
                    layerToggle("Thin walls", "exclamationmark.triangle", $showThin, enabled: item.hasModel,
                                help: model.printStatus[item.id].map { s in
                                    s.check.thinRegions.isEmpty ? String(format: "No wall below %.1f mm", s.check.minWallThickness)
                                        : String(format: "%d area(s) below %.1f mm (red dots)", s.check.thinRegions.count, s.check.minWallThickness)
                                } ?? "Where the wall is thinner than the minimum in Export › Minimum wall")
                    layerToggle("Box and measurements", "cube", $showBox, enabled: guides != nil,
                                help: guides.map { String(format: "The box around the part: %.1f × %.1f × %.1f mm", $0.sizeMillimeters.x, $0.sizeMillimeters.y, $0.sizeMillimeters.z) }
                                    ?? "The box around the part")
                }
                .padding(10)
                .glassEffect(.regular, in: .rect(cornerRadius: 14))
                HStack(spacing: 4) {
                    Button { reframe += 1 } label: { Label("Frame", systemImage: "scope").labelStyle(.iconOnly).frame(width: 22, height: 18) }
                        .buttonStyle(.glass)
                        .help("Frame the part again")
                    Button { model.showDemoVideo = true } label: { Label("Record video", systemImage: "video").labelStyle(.iconOnly).frame(width: 22, height: 18) }
                        .buttonStyle(.glass)
                        .help("Record a video of the part turning, 10, 20 or 30 seconds long")
                    if model.evolutionSteps.count > 1 {
                        Button { if model.evolution == nil { model.showEvolution() } else { model.evolution = nil } } label: {
                            Label("Evolution", systemImage: "clock.arrow.circlepath").frame(height: 18)
                        }
                        .buttonStyle(.glass)
                        .tint(model.evolution != nil ? .accentColor : nil)
                        .help("See how the part has been changing, from the scan to the current one")
                    }
                }
            }
        }
    }

    private var depthHelp: String {
        guard item.manifest.hasAnyDepthFile else { return "This scan has no photos with depth (LiDAR or TrueDepth)" }
        return "What the depth sensor measured in each photo (TrueDepth, LiDAR), placed on the model using the photo's "
            + "position and at the scale of the depth itself. Green: on the surface (≤ 1 mm); yellow 1–3 mm; "
            + "orange 3–8 mm; gray: what isn't the part (table, sheet) or noise"
    }

    /// Legend with the distribution of points by distance to the mesh.
    @ViewBuilder private var depthLegend: some View {
        if depthBusy {
            HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("Computing points…") }.font(.caption2)
        } else if let c = depthCloud, depthCloudKey == layersKey {
            let n = Double(max(1, c.points.count))
            VStack(alignment: .leading, spacing: 2) {
                Text("\(c.points.count.formatted()) points · \(c.shots) photos · \(c.sources.map(\.displayName).joined(separator: ", "))")
                HStack(spacing: 8) {
                    ForEach(DepthPointCloud.Band.allCases, id: \.self) { band in
                        HStack(spacing: 3) {
                            Circle().fill(Color(nsColor: LayerEntities.depthColor(band))).frame(width: 7, height: 7)
                            Text(String(format: "%.0f%%", Double(c.count(band)) / n * 100))
                        }
                    }
                }
                if let mm = c.medianDistanceMillimeters { Text(String(format: "Median on the part: %.2f mm", mm)) }
                if let d = c.differenceFromCurrentScale, abs(d) > 0.005 {
                    Text(String(format: "Its scale differs %+.1f%% from the current one", d * 100)).foregroundStyle(.orange)
                }
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
            .padding(.leading, 22)
        } else if depthCloudKey == layersKey {
            Text("No points: the poses of those photos are missing").font(.caption2).foregroundStyle(.secondary).padding(.leading, 22)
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

    // MARK: Loading

    struct MarkKey: Hashable { var point: SIMD3<Double>?; var layers: LayersKey; var loaded: Bool }

    /// Point flagged from "What to check" (STL mm → model).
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
        // The next one, ahead of time.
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
        // The live draft changes every second: it is not saved.
        if source != .draft {
            previewCache.append((key, shown))
            if previewCache.count > 8 { previewCache.removeFirst() }
        }
        return shown
    }

    /// One moment every second or so, without getting ahead of what is already visible.
    private func playEvolution() async {
        while model.evolution?.playing == true, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(1300))
            while previewKey != wantedPreview, model.evolution?.playing == true, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(80)) }
            guard !Task.isCancelled, model.evolution?.playing == true else { return }
            model.moveEvolution(1)
        }
    }

    private func loadMesh() async {
        // The previous mesh, and the points marked on it, are not valid for the new one.
        loaded = nil; render = nil; textured = nil; shaded = nil; coverage = nil; isolatedEntity = nil; isolatedTextured = nil; isolatedRays = nil; loadError = nil
        model.pickedPoints = []
        guard !model.selectedIsReconstructing else { return }
        guard item.hasModel, let url = ReconOutputs.objURL(for: item.folder) else { return }
        // Returning to the Model tab (or to a recently seen scan) does not read or build the mesh again.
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

    /// The model appears already standing on its base; it is refined when the part is prepared (`guides.orbit`).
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
        // A single preparation for everything about the part that gets printed: shape, texture, box and bed.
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
                    // Under the texture, the part that gets printed in gray (base cap, closed holes).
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

    /// Quick views, as in a CAD program.
    private var viewPresets: some View {
        GlassEffectContainer(spacing: 4) {
            HStack(spacing: 4) {
                ForEach(OrbitARView.Preset.allCases, id: \.self) { p in
                    Button { preset = p; presetToken += 1 } label: {
                        Text(p.title).font(.caption.weight(.medium)).frame(minWidth: 34)
                    }
                    .buttonStyle(.glass)
                    .help("View: \(p.title.lowercased())")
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

/// Heavy work off the main thread that is cancelled along with the task awaiting it. With plain `Task.detached`, when going
/// through several scans in a row they all kept preparing to the end only to throw away the result.
func offMain<T: Sendable>(_ priority: TaskPriority = .userInitiated, work: @escaping @Sendable () -> T) async -> T {
    let task = Task.detached(priority: priority, operation: work)
    return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
}

/// Wrappers to pass entities through `@State` without requiring `Sendable`.
struct EntityBox { let entity: Entity }
struct ModelEntityBox { let entity: ModelEntity }

/// What the viewer already loaded from the latest scans: returning to the Model tab meant reading the OBJ twice, cropping
/// it and building the entities and the texture (on the main thread) every time. The originals are kept and copies are
/// shown (they share mesh and materials).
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

    /// Large meshes (hundreds of MB with the texture): only the last two.
    private let capacity = 2
    private var meshes: [(key: ModelStage.MeshKey, value: Mesh)] = []
    private var layerEntries: [(key: ModelStage.LayersKey, value: Layers)] = []

    private var clouds: [(key: ModelStage.LayersKey, value: DepthPointCloud)] = []

    func clear() { meshes = []; layerEntries = []; clouds = [] }

    /// The depth points of the latest scans (about 2 MB each; computing them reads all the maps).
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

// MARK: - Stage pieces

/// No model yet: what to do.
struct EmptyModelView: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem

    var body: some View {
        ContentUnavailableView {
            Label("No model yet", systemImage: "cube.transparent")
        } description: {
            Text(item.manifest.captureFinishedAt == nil && item.manifest.guided != nil
                 ? "The capture is still running on the iPhone. When you tap “Finish”, the Mac processes it on its own."
                 : "“Process” does everything: pruning, reconstruction, scale, part crop and STL.")
        } actions: {
            Button { model.process(item.id) } label: { Label("Process", systemImage: "wand.and.sparkles") }
                .buttonStyle(.glassProminent)
                .disabled(item.manifest.activeShots.count < 3 || model.isQueuedOrProcessing(item.id))
        }
    }
}

/// Progress while the session on screen is processed or reconstructed.
struct ProcessingCard: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "cube.transparent")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.tint)
            // No endless pulse: the progress bar already says it is working, and the animation cost main thread time during
            // processing (which is when the app most needs to respond).
            Text(model.autoRunningID == item.id ? "Processing" : "Reconstructing").font(.title2.weight(.semibold))
            ProgressView(value: model.progress).frame(width: 280)
            Text(model.stage ?? "Preparing…").font(.callout).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.center)
            if let r = model.remaining, model.autoRunningID == nil {
                Text("~\(Duration.seconds(r).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow))) left")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Button(role: .destructive) {
                if model.autoRunningID == item.id { model.cancelProcessing(item.id) } else { model.cancelRecon() }
            } label: { Label("Stop", systemImage: "stop.fill") }
            .buttonStyle(.glass)
        }
        .padding(28)
        .frame(maxWidth: 380)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
    }
}

/// Part measurements and distance between the marked points.
struct InfoCapsule: View {
    let item: StudioModel.SessionItem
    let points: [SIMD3<Float>]
    /// Viewer width.
    let width: CGFloat

    var body: some View {
        // In a narrow window, the first thing to go is the scale source (it's in the inspector): the measurements, never.
        let showSource = width >= (points.isEmpty ? 440 : 590)
        let scale = item.manifest.effectiveScale
        return HStack(spacing: 14) {
            if let stl = item.autoReport?.stl, item.autoUpToDate {
                Label(String(format: "%.1f × %.1f × %.1f mm", stl.sizeMillimeters[0], stl.sizeMillimeters[1], stl.sizeMillimeters[2]),
                      systemImage: "ruler")
            }
            if showSource || scale.source == .none {
                Label(scale.source == .none ? "No scale" : StudioModel.scaleName(scale.source),
                      systemImage: scale.source == .none ? "exclamationmark.triangle" : "checkmark.seal")
                    .foregroundStyle(scale.source == .none ? .orange : .secondary)
            }
            if points.count == 2 {
                Label(String(format: "A–B %.2f mm", Calibration.millimeters(between: points[0], and: points[1], factor: scale.factor)),
                      systemImage: "arrow.left.and.right")
            } else if points.count == 1 {
                Text("Mark point B").foregroundStyle(.secondary)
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
            if busy { ProgressView().controlSize(.small); Text("Computing…") }
            legend(.red, "No photos")
            legend(.orange, "1–2 cameras")
            legend(.green, "3 or more")
        }
        .font(.caption)
        .padding(.horizontal, 12).padding(.vertical, 7)
        .glassEffect(.regular, in: .capsule)
    }

    func legend(_ color: Color, _ text: String) -> some View {
        HStack(spacing: 4) { Circle().fill(color).frame(width: 8, height: 8); Text(text) }
    }
}

// MARK: - Layer entities

@MainActor
enum LayerEntities {
    /// Camera view pyramids (open, seen from both sides).
    /// Single-color, unlit mesh (viewer guides).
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

    /// Depth point cloud: a tiny tetrahedron per point, one mesh per color (thousands of separate spheres would be too many
    /// entities).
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

    /// Translucent cylinder of the part volume, with hoops at the base and top.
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
