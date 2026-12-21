import AVFoundation
import AVKit
import Network
import ScanCore
import SwiftUI
import simd

@main
struct CaptureApp: App {
    @State private var model = CaptureModel()

    var body: some SwiftUI.Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .task { await model.start() }
                .preferredColorScheme(.dark)
        }
    }
}

// MARK: - Raíz

enum AppSheet: String, Identifiable {
    case settings, sessions, mac, guide, macPreview, sheetWizard, photoRequest
    var id: String { rawValue }
}

struct RootView: View {
    @Environment(CaptureModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @State private var sheet: AppSheet?
    /// Última versión de la guía que se mostró: la primera vez (o si cambia mucho) se abre sola.
    @AppStorage("guideVersionSeen") private var guideVersionSeen = 0

    var body: some View {
        Group {
            if model.requestCapture != nil {
                RequestScreen()
            } else {
                switch model.captureStyle {
                case .guided: GuidedScreen(sheet: $sheet)
                case .manual: ManualScreen(sheet: $sheet)
                }
            }
        }
        .onChange(of: scenePhase) { if scenePhase == .active { model.linkMayBeBack() } }
        // Con la app libre se enseña al llegar; a mitad de un escaneo espera a que termine.
        .onChange(of: model.canTakeRequestedPhotos ? model.photoOffer?.request.id : nil) { _, id in if id != nil, sheet == nil { sheet = .photoRequest } }
        .sheet(item: $sheet, onDismiss: { if guideVersionSeen < Guide.version { guideVersionSeen = Guide.version } }) { sheet in
            switch sheet {
            case .settings: SettingsView(sheet: $sheet).environment(model)
            case .sessions: SessionsView().environment(model)
            case .mac: NavigationStack { MacLinkForm().toolbar { CloseButton() } }.environment(model)
            case .guide: GuideView(steps: Guide.iPhone(hasLiDAR: model.hasLiDAR))
            case .macPreview: MacPreviewView().environment(model)
            case .sheetWizard: SheetWizardView().environment(model)
            case .photoRequest: PhotoRequestSheet().environment(model)
            }
        }
        .alert("Cámara", isPresented: Binding(get: { model.cameraError != nil }, set: { if !$0 { model.cameraError = nil } })) {
            Button("OK") {}
        } message: { Text(model.cameraError ?? "") }
        .onAppear { if guideVersionSeen < Guide.version { sheet = .guide } }
    }
}

// MARK: - Piezas comunes

struct CloseButton: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        Button(role: .close) { dismiss() }
    }
}

/// Estado del enlace con el Mac en una cápsula de cristal (toca para gestionarlo).
struct MacPill: View {
    @Environment(CaptureModel.self) private var model
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Circle().fill(tint).frame(width: 8, height: 8)
                Image(systemName: "desktopcomputer")
                Text(title).lineLimit(1).minimumScaleFactor(0.75)
            }
            .font(.subheadline.weight(.medium))
        }
        .buttonStyle(.glass)
        .accessibilityLabel("Enlace con el Mac: \(title)")
    }

    private var title: String {
        switch model.linkStatus {
        case .off: "Sin Mac"
        case .searching: "Buscando…"
        case .connecting: "Conectando…"
        case .connected(let name): name.replacingOccurrences(of: "ReconStudio · ", with: "")
        case .failed: model.pairingCodeRejected ? "Código incorrecto" : model.needsNewCode ? "Teclea el código" : "Sin conexión"
        }
    }

    private var tint: Color {
        switch model.linkStatus {
        case .connected: .green
        case .connecting, .searching: .yellow
        case .failed: .red
        case .off: .gray
        }
    }
}

/// Barra superior: Mac a la izquierda; capas, sesiones, ajustes y ayuda a la derecha.
struct TopBar<Extra: View>: View {
    @Binding var sheet: AppSheet?
    @ViewBuilder var extra: Extra

    var body: some View {
        HStack(spacing: 10) {
            MacPill { sheet = .mac }
            Spacer(minLength: 8)
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    extra
                    Button { sheet = .sessions } label: { Image(systemName: "tray.full") }
                        .accessibilityLabel("Sesiones")
                    Button { sheet = .settings } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("Ajustes")
                    Button { sheet = .guide } label: { Image(systemName: "questionmark") }
                        .accessibilityLabel("Guía de uso")
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
            }
        }
        .font(.body.weight(.medium))
    }
}

/// Lo que el Mac va diciendo (cobertura, avisos): toca para ver su vista previa 3D.
struct MacFeedbackCard: View {
    @Environment(CaptureModel.self) private var model
    var action: () -> Void

    var body: some View {
        if case .connected = model.linkStatus, model.folder != nil {
            Button(action: action) {
                HStack(spacing: 10) {
                    if let image = model.macImage {
                        Image(uiImage: image).resizable().scaledToFill()
                            .frame(width: 44, height: 44).clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(headline).font(.footnote.weight(.semibold)).lineLimit(1)
                        if let progress = model.macFeedback?.previewProgress {
                            ProgressView(value: progress).tint(.green).frame(maxWidth: 140)
                        } else if let detail {
                            Text(detail).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                }
                .frame(maxWidth: 220, alignment: .leading)
                .padding(10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 18))
            .accessibilityLabel("Vista previa del Mac")
        }
    }

    private var headline: String {
        guard let f = model.macFeedback else { return model.pendingUploads > 0 ? "Subiendo al Mac…" : "Mac en vivo" }
        var parts = ["\(f.receivedShots) en el Mac"]
        if let c = f.coverageWellSeen { parts.append(String(format: "%.0f %% visto", c * 100)) }
        return parts.joined(separator: " · ")
    }

    private var detail: String? {
        if let hint = model.macFeedback?.hints.first { return hint }
        if let s = model.macFeedback?.sizeMillimeters, s.count == 3 { return String(format: "%.0f × %.0f × %.0f mm", s[0], s[1], s[2]) }
        return model.macFeedback?.status
    }
}

// MARK: - Captura guiada

struct GuidedScreen: View {
    @Environment(CaptureModel.self) private var model
    @Binding var sheet: AppSheet?
    @State private var confirmCancel = false

    private var g: GuidedController { model.guided }

    var body: some View {
        ZStack {
            // Cámara, contorno y cúpula comparten el mismo marco (pantalla completa): las proyecciones coinciden con la imagen.
            GeometryReader { geo in
                ZStack {
                    Group {
                        if model.frontPassActive { FrontCameraBackground() } else { CameraBackground(controller: g) }
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
                    if g.layers.outline, let image = g.maskImage, g.phase != .finished {
                        Image(decorative: image, scale: 1)
                            .resizable()
                            .interpolation(.medium)
                            .scaledToFill()
                            .frame(width: geo.size.width, height: geo.size.height)
                            .clipped()
                            .allowsHitTesting(false)
                    }
                    if g.layers.dome, g.shutter != nil, g.phase == .scanning || g.phase == .paused || g.phase == .passComplete {
                        DomeOverlay(controller: g).allowsHitTesting(false)
                    }
                    if g.phase == .aiming || g.phase == .scanning {
                        Reticle(progress: g.overlay.holdProgress, active: g.phase == .scanning)
                            .position(x: geo.size.width / 2, y: geo.size.height / 2)
                            .allowsHitTesting(false)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .contentShape(Rectangle())
                .onTapGesture { location in
                    guard g.phase == .aiming else { return }
                    g.focus = Self.normalized(location, in: geo.size, aspect: g.frameAspect)
                }
                // Pellizcar ajusta la cúpula (y el tamaño de la pieza que usa el Mac para aislarla).
                .simultaneousGesture(MagnifyGesture()
                    .onChanged { value in g.previewDomeScale(Double(value.magnification)) }
                    .onEnded { _ in g.commitDomeScale() })
                #if targetEnvironment(simulator)
                .gesture(DragGesture(minimumDistance: 12).onChanged { v in
                    (g.source as? SimulatedGuidedSource)?.drag(dx: v.velocity.width / 60, dy: v.velocity.height / 60)
                })
                #endif
            }
            .ignoresSafeArea()

            VStack(spacing: 12) {
                TopBar(sheet: $sheet) { LayersMenu(controller: g) }
                PhotoRequestPill(sheet: $sheet)
                HintCapsule(symbol: g.hintSymbol, text: g.hintText, progress: g.overlay.holdProgress,
                            warning: g.trackingProblem != nil)
                if let message = model.message, g.phase == .scanning || g.phase == .aiming || model.messageIsWarning && (g.phase == .turnPhone || g.phase == .front) {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(model.messageIsWarning ? AnyShapeStyle(.yellow) : AnyShapeStyle(.secondary))
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .padding(.horizontal, 24)
                }
                if let error = g.errorText {
                    HStack(spacing: 10) {
                        Label(error, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.yellow)
                        Button("Reintentar") { g.retry() }.buttonStyle(.glass).controlSize(.small)
                    }
                    .padding(.horizontal, 16)
                }
                if g.phase == .aiming {
                    SheetStatusChip(controller: g) { sheet = .sheetWizard }
                    if let advice = g.partAdvice {
                        Label(advice, systemImage: "wand.and.sparkles")
                            .font(.footnote.weight(.medium))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .glassEffect(in: .capsule)
                    }
                }
                if [.aiming, .scanning, .paused, .front].contains(g.phase) { LensWarning() }
                if g.lowLight, g.phase == .aiming || g.phase == .scanning {
                    Label(g.iso.map { "Poca luz (ISO \($0)): acércate a una ventana o enciende una lámpara; el flash no ayuda" }
                          ?? "Hay poca luz: acércate a una ventana o enciende una lámpara",
                          systemImage: "sun.min")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.yellow)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .glassEffect(in: .capsule)
                }
                Spacer()
                if g.phase == .aiming, let note = model.processingNote { ProcessingBanner(text: note, done: model.processingDone) }
                if g.canChooseReach { ReachPicker(controller: g) }
                HStack(alignment: .bottom) {
                    if g.layers.radar, g.shutter != nil, [.scanning, .paused, .passComplete].contains(g.phase) { DomeRadar(controller: g) }
                    Spacer()
                    MacFeedbackCard { sheet = .macPreview }
                }
                if g.shutter != nil, g.phase == .scanning || g.phase == .paused {
                    HStack(spacing: 8) {
                        if g.layers.dome { DomeSizeControl(controller: g) }
                        UnreachableMenu(controller: g)
                    }
                    BandProgress(controller: g)
                }
                controls
            }
            .padding(.horizontal, 16)
            .padding(.top, 4)
            .padding(.bottom, 8)
        }
        .background(.black)
        // Con la pantalla hacia la pieza, los botones de volumen también disparan.
        .onCameraCaptureEvent(isEnabled: g.phase == .front, defaultSoundDisabled: true) { event in
            if event.phase == .ended { Task { await model.captureFromHardwareButton() } }
        }
        .confirmationDialog("¿Descartar este escaneo?", isPresented: $confirmCancel, titleVisibility: .visible) {
            Button("Descartar \(model.shotCount) fotos", role: .destructive) { g.cancel() }
        } message: {
            Text("Se borran del iPhone y, si el Mac ya las tiene, van a su Papelera.")
        }
    }

    /// Punto de la vista → punto normalizado de la imagen vertical (ancho/alto = `aspect`) que la cámara muestra recortada.
    static func normalized(_ p: CGPoint, in size: CGSize, aspect: Double) -> CGPoint {
        let scale = max(size.width / aspect, size.height)
        let w = aspect * scale, h = scale
        return CGPoint(x: min(1, max(0, (p.x - (size.width - w) / 2) / w)), y: min(1, max(0, (p.y - (size.height - h) / 2) / h)))
    }

    @ViewBuilder private var controls: some View {
        switch g.phase {
        case .aiming:
            GlassEffectContainer(spacing: 16) {
                HStack(spacing: 16) {
                    if model.shotCount > 0 {
                        Button { confirmCancel = true } label: { Image(systemName: "xmark") }
                            .buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.large)
                            .accessibilityLabel("Cancelar escaneo")
                    }
                    Button {
                        Task { await g.begin() }
                    } label: {
                        Label(g.pass > 1 || model.shotCount > 0 ? "Seguir" : "Empezar", systemImage: "viewfinder")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.extraLarge)
                    .disabled(g.errorText != nil)
                    if model.shotCount > 0 {
                        Button { g.finish() } label: { Image(systemName: "checkmark") }
                            .buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.large)
                            .accessibilityLabel("Terminar")
                    }
                }
            }
        case .locating:
            ProgressView("Midiendo la pieza…")
                .padding()
                .glassEffect(in: .capsule)
        case .scanning, .paused:
            GlassEffectContainer(spacing: 16) {
                HStack(spacing: 16) {
                    Button { g.pause(); confirmCancel = true } label: { Image(systemName: "xmark") }
                        .buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.large)
                        .accessibilityLabel("Cancelar escaneo")
                    Spacer()
                    Button { g.phase == .paused ? g.resume() : g.pause() } label: {
                        Image(systemName: g.phase == .paused ? "play.fill" : "pause.fill").font(.title2)
                    }
                    .buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.extraLarge)
                    .accessibilityLabel(g.phase == .paused ? "Seguir" : "Pausa")
                    Spacer()
                    Button { g.finish() } label: { Label("Terminar", systemImage: "checkmark").lineLimit(1).fixedSize() }
                        .buttonStyle(.glassProminent).controlSize(.large)
                        .disabled(model.shotCount == 0)
                }
            }
        case .passComplete where g.canTurnPart:
            CompletionCard(
                title: "Giro \(g.turn + 1) de \(g.turnsTotal) listo",
                detail: "\(model.shotCount) fotos; faltan \(g.remainingInPart) puntos de la vuelta. Sin moverte de sitio, gira la pieza "
                    + (g.reach == .half ? "media vuelta" : "un tercio de vuelta") + " hacia tu derecha (si está sobre la hoja, gira la hoja con ella).",
                symbol: "arrow.trianglehead.clockwise.rotate.90",
                lead: {
                    Button { g.turnPart() } label: {
                        Label("Ya la he girado", systemImage: "arrow.trianglehead.clockwise.rotate.90").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                }
            ) {
                Button { g.finish() } label: { Label("Terminar así", systemImage: "checkmark").frame(maxWidth: .infinity) }
                    .buttonStyle(.glass)
            }
        case .passComplete:
            CompletionCard(
                title: g.flipped ? "Base completa" : g.canRotateForSkipped ? "Lado accesible completo" : "Cúpula completa",
                detail: !g.domeReview.isClean
                    ? g.domeReview.issues.map(\.text).joined(separator: ". ") + ". No muevas la pieza todavía."
                    : g.flipped ? "\(model.shotCount) fotos en total."
                    : g.canRotateForSkipped
                    ? "\(model.shotCount) fotos; saltaste \(g.skipped.count) puntos. Gira la pieza media vuelta sin moverla de sitio (si está sobre la hoja, gira la hoja con ella) y fotografíalos desde aquí."
                    : "\(model.shotCount) fotos, todas nítidas. "
                        + (g.frontReason.map { "\($0): sigue con TrueDepth sin mover la pieza." } ?? "Si la base importa, voltea la pieza y haz una pasada más."),
                symbol: g.domeReview.isClean ? "checkmark.seal.fill" : "exclamationmark.triangle.fill",
                lead: {
                    if !g.blurryTargets.isEmpty {
                        Button { g.repeatBlurry() } label: {
                            Label(g.blurryTargets.count == 1 ? "Repetir la foto movida" : "Repetir las \(g.blurryTargets.count) movidas",
                                  systemImage: "arrow.counterclockwise").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glassProminent)
                    }
                    if g.canUseFront, !g.flipped, !g.frontStarted {
                        FrontPassButton(recommended: g.frontReason != nil) { g.prepareFrontPass() }
                    }
                    if g.canRotateForSkipped {
                        Button { g.rotatePart() } label: {
                            Label("Girar la pieza y completar", systemImage: "arrow.trianglehead.clockwise.rotate.90").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glassProminent)
                    }
                }
            ) {
                if !g.flipped {
                    Button { g.flipPart() } label: { Label("Voltear", systemImage: "arrow.trianglehead.2.clockwise.rotate.90") }
                        .buttonStyle(.glass)
                }
                Button { g.finish() } label: { Label("Terminar", systemImage: "checkmark").frame(maxWidth: .infinity) }
                    .buttonStyle(.glassProminent)
            }
        case .turnPhone:
            CompletionCard(title: "Gira el teléfono",
                           detail: "La pantalla, mirando a la pieza, a un palmo (15–25 cm). Rodéala despacio y párate un momento en cada vista: te guío con la voz, y vibra en cada foto. No muevas la pieza.",
                           symbol: "arrow.trianglehead.2.clockwise.rotate.90.camera") {
                Button { g.endFrontPass() } label: { Text("Saltar") }.buttonStyle(.glass)
                Button { g.startFrontPass() } label: {
                    Label(g.frontReady ? "Empezar" : "Abriendo la cámara…", systemImage: "faceid").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .disabled(!g.frontReady)
            }
        case .front:
            VStack(spacing: 12) {
                FrontPassProgress(guide: g.frontGuide, distance: g.frontGuide.lastDistance)
                Button { g.endFrontPass() } label: { Label("Terminar TrueDepth", systemImage: "checkmark").frame(maxWidth: .infinity) }
                    .buttonStyle(.glassProminent).controlSize(.extraLarge)
            }
        case .review:
            CompletionCard(title: g.finalReview.isClean && g.frontError == nil ? "Todo listo" : "Antes de recoger la pieza",
                           detail: g.frontError.map { $0 + ". Puedes reintentarlo o terminar así: las \(model.shotCount) fotos de la cúpula están guardadas." } ?? (g.finalReview.isClean
                               ? "\(model.shotCount) fotos en un solo escaneo. Ya puedes recoger la pieza, o voltearla para fotografiar la base."
                               : g.finalReview.issues.map(\.text).joined(separator: "\n")),
                           symbol: g.frontError != nil ? "exclamationmark.triangle.fill" : g.finalReview.isClean ? "checkmark.seal.fill" : "checklist",
                           lead: {
                               if g.canUseFront, !g.frontGuide.isComplete {
                                   FrontPassButton(recommended: g.frontReason != nil, resuming: g.frontStarted) { g.prepareFrontPass() }
                               }
                           }) {
                if !g.flipped {
                    Button { g.flipPart() } label: { Label("Voltear", systemImage: "arrow.trianglehead.2.clockwise.rotate.90") }
                        .buttonStyle(.glass)
                }
                Button { g.finish() } label: { Label("Terminar", systemImage: "checkmark").frame(maxWidth: .infinity) }
                    .buttonStyle(.glassProminent)
            }
        case .finished:
            CompletionCard(title: "Escaneo terminado", detail: finishedDetail, symbol: "shippingbox.fill") {
                Button { model.startNewScan() } label: { Label("Nuevo escaneo", systemImage: "plus").frame(maxWidth: .infinity) }
                    .buttonStyle(.glassProminent)
            }
        }
    }

    private var finishedDetail: String {
        guard case .connected = model.linkStatus else {
            if model.liveLinkEnabled, let mac = model.linkedMacName {
                let short = mac.replacingOccurrences(of: "ReconStudio · ", with: "")
                return "\(model.shotCount) fotos guardadas en el iPhone. Se subirán a «\(short)» en cuanto esté a la vista y el Mac hará el STL solo."
            }
            return "\(model.shotCount) fotos guardadas en el iPhone. Envíalas al Mac desde Sesiones cuando lo tengas a mano."
        }
        if model.pendingUploads > 0 { return "Subiendo al Mac: faltan \(model.pendingUploads) archivos…" }
        return model.macFeedback?.status ?? "Todo en el Mac ✓. El Mac reconstruye la pieza y te deja el STL listo."
    }
}

/// Antes de empezar: si se puede rodear la pieza o hay que girarla en el sitio (escritorio contra la pared, mesa en una
/// esquina…).
struct ReachPicker: View {
    @Bindable var controller: GuidedController

    var body: some View {
        VStack(spacing: 6) {
            Picker("¿Puedes rodear la pieza?", selection: $controller.reach) {
                ForEach(CaptureDome.Reach.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            .pickerStyle(.segmented)
            Text(caption)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(10)
        .glassEffect(in: .rect(cornerRadius: 18))
        .accessibilityElement(children: .contain)
    }

    private var caption: String {
        switch controller.reach {
        case .full: "Rodearás la pieza entera"
        case .half: "Fotografías media vuelta, giras la pieza en el sitio y otra media"
        case .front: "Solo desde delante: tres giros de la pieza de 120°"
        }
    }
}

/// Estado de la hoja de calibración mientras se apunta: a la vista y medida, a la vista sin medir, o que hay que
/// retirarla (pieza volteada). Sin hoja no se muestra nada: la escala sale de ARKit.
struct SheetStatusChip: View {
    @Environment(CaptureModel.self) private var model
    let controller: GuidedController
    var openWizard: () -> Void

    var body: some View {
        if controller.sheetVisible {
            if controller.flipped {
                chip("Retira la hoja: con la pieza volteada ya no sirve", symbol: "exclamationmark.triangle", tint: .orange)
            } else if let size = controller.sheetSize {
                Button(action: openWizard) {
                    chip(String(format: "La hoja parece impresa al %.0f %%: mídela con regla", size * 100), symbol: "ruler", tint: .orange)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Abre el asistente para medir la hoja; sin esto todo el escaneo sale con otro tamaño")
            } else if model.sheetReady {
                chip("Hoja de calibración detectada · escala ±0,2 %", symbol: "checkmark.seal.fill", tint: .green)
            } else {
                Button(action: openWizard) {
                    chip("Hoja detectada sin medir · Medir ahora", symbol: "ruler", tint: .orange)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Abre el asistente para medir la hoja")
            }
        }
    }

    private func chip(_ text: String, symbol: String, tint: Color) -> some View {
        Label(text, systemImage: symbol)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 12).padding(.vertical, 7)
            .glassEffect(.regular.tint(tint.opacity(0.15)), in: .capsule)
            .transition(.opacity.combined(with: .scale))
    }
}

/// La lente de la cámara en uso parece sucia. Se quita solo al limpiarla.
struct LensWarning: View {
    @Environment(CaptureModel.self) private var model

    var body: some View {
        if let text = model.lensWarning {
            Label(text, systemImage: "bubbles.and.sparkles")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.yellow)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12).padding(.vertical, 7)
                .glassEffect(in: .capsule)
                .transition(.opacity)
        }
    }
}

/// Lo que el Mac va haciendo con el último escaneo terminado (procesando, STL listo).
struct ProcessingBanner: View {
    var text: String
    var done: Bool

    var body: some View {
        Label(text, systemImage: done ? "checkmark.circle.fill" : "gearshape.2")
            .font(.footnote.weight(.medium))
            .symbolEffect(.rotate, isActive: !done)
            .foregroundStyle(done ? AnyShapeStyle(.green) : AnyShapeStyle(.primary))
            .lineLimit(2)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .glassEffect(in: .capsule)
    }
}

/// Vista de la cámara frontal en la pasada TrueDepth.
struct FrontCameraBackground: View {
    @Environment(CaptureModel.self) private var model

    var body: some View {
        if let session = model.camera.captureSession {
            CameraPreview(session: session) { _ in }
        } else if let image = model.simulatedPreview {
            Image(decorative: image, scale: 1).resizable().scaledToFill()
        } else {
            Color.black
        }
    }
}

/// Entrada a la pasada TrueDepth: destacada si aporta a esta pieza, discreta si no.
struct FrontPassButton: View {
    var recommended: Bool
    var resuming = false
    var action: () -> Void

    var body: some View {
        let label = Label(resuming ? "Completar TrueDepth" : "Seguir con TrueDepth", systemImage: "faceid").frame(maxWidth: .infinity)
        if recommended {
            Button(action: action) { label }.buttonStyle(.glassProminent)
        } else {
            Button(action: action) { label }.buttonStyle(.glass)
        }
    }
}

/// Avance de la pasada TrueDepth, en grande: se mira de reojo o en el Mac.
struct FrontPassProgress: View {
    var guide: FrontPassGuide
    var distance: Double?

    var body: some View {
        VStack(spacing: 10) {
            Text("\(guide.completed) de \(guide.total)").font(.system(size: 54, weight: .bold, design: .rounded)).monospacedDigit()
            HStack(spacing: 16) {
                ForEach(DomeBand.allCases, id: \.self) { band in
                    VStack(spacing: 4) {
                        ProgressView(value: Double(guide.done(band)), total: Double(max(1, guide.goals[band] ?? 1)))
                            .tint(guide.currentBand == band ? .accentColor : .green)
                        Text("\(band.displayName) \(guide.done(band))/\(guide.goals[band] ?? 0)").font(.caption.monospacedDigit())
                    }
                }
            }
            if let distance {
                Text(String(format: "A %.0f cm", distance * 100)).font(.callout.weight(.semibold).monospacedDigit())
                    .foregroundStyle(FrontPassGuide.goodDistance.contains(distance) ? .green : .orange)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity)
        .glassEffect(in: RoundedRectangle(cornerRadius: 28))
        .accessibilityElement(children: .combine)
    }
}

/// Cámara a pantalla completa: ARKit en el iPhone, la escena sintética en el simulador.
struct CameraBackground: View {
    let controller: GuidedController

    var body: some View {
        #if targetEnvironment(simulator)
        if let image = controller.simulatedPreview {
            Image(decorative: image, scale: 1).resizable().scaledToFill()
        } else {
            Color.black.ignoresSafeArea()
        }
        #else
        if let session = controller.source?.arSession {
            ARCameraView(session: session)
        } else {
            Color.black.ignoresSafeArea()
        }
        #endif
    }
}

/// Mirilla central: se llena mientras el teléfono se queda quieto sobre un punto.
struct Reticle: View {
    var progress: Double
    var active: Bool

    var body: some View {
        ZStack {
            Circle().stroke(.white.opacity(0.85), lineWidth: 1.5).frame(width: 34, height: 34)
            Circle().fill(.white).frame(width: 4, height: 4)
            if active, progress > 0 {
                Circle().trim(from: 0, to: progress)
                    .stroke(.yellow, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .frame(width: 44, height: 44)
            }
        }
        .shadow(color: .black.opacity(0.4), radius: 2)
        .animation(.easeOut(duration: 0.15), value: progress)
    }
}

struct HintCapsule: View {
    var symbol: String
    var text: String
    var progress: Double
    var warning: Bool

    var body: some View {
        Label(text, systemImage: symbol)
            .font(.headline)
            .contentTransition(.symbolEffect(.replace))
            .foregroundStyle(warning ? AnyShapeStyle(.yellow) : AnyShapeStyle(.primary))
            .lineLimit(2)
            .padding(.horizontal, 18)
            .padding(.vertical, 11)
            .glassEffect(in: .capsule)
    }
}

struct LayersMenu: View {
    let controller: GuidedController

    var body: some View {
        @Bindable var c = controller
        Menu {
            Toggle(isOn: $c.layers.outline) { Label("Contorno de la pieza", systemImage: "lasso") }
            Toggle(isOn: $c.layers.dome) { Label("Cúpula de puntos", systemImage: "circle.dotted") }
            Toggle(isOn: $c.layers.radar) { Label("Mapa de la cúpula", systemImage: "scope") }
        } label: {
            Image(systemName: "square.3.layers.3d")
        }
        .accessibilityLabel("Capas")
    }
}

/// Progreso por anillo: bajo, medio y alto (o los de la pasada volteada).
struct BandProgress: View {
    let controller: GuidedController

    var body: some View {
        // Lo saltado cuenta como hecho en el anillo (no se pide).
        let dome = controller.dome, captured = controller.captured.union(controller.skipped)
        HStack(spacing: 8) {
            ForEach(dome.bands, id: \.self) { band in
                let p = dome.progress(of: band, captured: captured)
                let current = controller.nextTarget?.band == band
                HStack(spacing: 6) {
                    Image(systemName: p.done == p.total ? "checkmark.circle.fill" : "circle.dotted")
                        .foregroundStyle(p.done == p.total ? .green : current ? .yellow : .secondary)
                    Text(band.displayName).font(.caption.weight(.semibold))
                    Text("\(p.done)/\(p.total)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .glassEffect(current ? .regular.tint(.yellow.opacity(0.25)) : .regular, in: .capsule)
            }
        }
    }
}

struct CompletionCard<Actions: View, Lead: View>: View {
    var title: String
    var detail: String
    var symbol: String
    /// Acción principal en su propia fila, a todo lo ancho (si hay tres botones no caben en una).
    var lead: Lead
    @ViewBuilder var actions: Actions

    init(title: String, detail: String, symbol: String, @ViewBuilder lead: () -> Lead = { EmptyView() },
         @ViewBuilder actions: () -> Actions) {
        self.title = title
        self.detail = detail
        self.symbol = symbol
        self.lead = lead()
        self.actions = actions()
    }

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: symbol).font(.system(size: 34)).foregroundStyle(.green)
            Text(title).font(.title3.bold())
            Text(detail).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            GlassEffectContainer(spacing: 12) {
                VStack(spacing: 12) {
                    lead.controlSize(.large)
                    HStack(spacing: 12) { actions }.controlSize(.large)
                }
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity)
        .glassEffect(in: RoundedRectangle(cornerRadius: 28))
    }
}

// MARK: - Cúpula en realidad aumentada y mapa

/// «No llego»: saltar el punto que pide (o todo un lado). Lo saltado se puede completar al final girando la pieza.
struct UnreachableMenu: View {
    let controller: GuidedController

    var body: some View {
        Menu {
            Button("Saltar este punto", systemImage: "arrow.uturn.right") { controller.skipNext() }
            Button("No puedo rodear este lado", systemImage: "rectangle.lefthalf.inset.filled.arrow.left") { controller.skipSide() }
        } label: {
            Label("No llego", systemImage: "hand.raised")
                .font(.footnote.weight(.medium))
                .padding(.horizontal, 10).padding(.vertical, 6)
        }
        .glassEffect(in: .capsule)
        .disabled(controller.nextTarget == nil)
        .accessibilityHint("Deja de pedir este punto o este lado; al terminar puedes girar la pieza y completarlo desde aquí")
    }
}

/// − / + para ajustar la cúpula a la pieza (también se puede pellizcar sobre la cámara).
struct DomeSizeControl: View {
    let controller: GuidedController

    var body: some View {
        HStack(spacing: 4) {
            Button { controller.stepDomeScale(1 / 1.15) } label: { Image(systemName: "minus") }
                .accessibilityLabel("Cúpula más pequeña")
            Text("Cúpula · \(Int((controller.objectRadius * 200).rounded())) cm")
                .font(.footnote.weight(.medium))
                .monospacedDigit()
                .frame(minWidth: 96)
                .accessibilityLabel("Tamaño de la pieza: \(Int((controller.objectRadius * 200).rounded())) centímetros de ancho")
            Button { controller.stepDomeScale(1.15) } label: { Image(systemName: "plus") }
                .accessibilityLabel("Cúpula más grande")
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .controlSize(.small)
        .padding(.horizontal, 6).padding(.vertical, 4)
        .glassEffect(in: .capsule)
        .help("Pellizca sobre la cámara o usa − / + hasta que la cúpula rodee la pieza con un poco de margen")
    }
}

/// Puntos de la cúpula alrededor de la pieza, anclados en el espacio: verdes los hechos, blancos los pendientes,
/// amarillo el siguiente. Los del otro lado de la pieza se ven más pequeños y tenues.
struct DomeOverlay: View {
    let controller: GuidedController

    var body: some View {
        Canvas { context, size in
            guard let frame = controller.overlay.frame, let shutter = controller.shutter else { return }
            let center = shutter.center
            // La esfera que envuelve la pieza entera (no solo su ancho): en una pieza alta (un aerosol) la cúpula salía
            // más pequeña que ella y flotaba alrededor de su mitad de arriba.
            let enclosing = (controller.objectRadius * controller.objectRadius
                + controller.objectHeight * controller.objectHeight / 4).squareRoot()
            let radius = max(enclosing * 1.25, enclosing + 0.03)
            let toCamera = simd_normalize(frame.position - center)
            let captured = shutter.captured, next = controller.nextTarget?.id
            // Anillos: una línea tenue por banda.
            for band in shutter.dome.bands {
                let ring = shutter.dome.targets(in: band)
                var path = Path(), started = false
                for t in ring + [ring[0]] {
                    guard let p = frame.project(center + Self.direction(t) * radius, size) else { started = false; continue }
                    if started { path.addLine(to: p) } else { path.move(to: p); started = true }
                }
                context.stroke(path, with: .color(.white.opacity(0.18)), lineWidth: 1)
            }
            for t in shutter.dome.targets {
                let d = Self.direction(t)
                guard let p = frame.project(center + d * radius, size) else { continue }
                let front = simd_dot(d, toCamera) > -0.1
                let isNext = t.id == next
                let r: CGFloat = isNext ? 9 : front ? 6 : 3.5
                let rect = CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)
                if captured.contains(t.id) {
                    context.fill(Path(ellipseIn: rect), with: .color(.green.opacity(front ? 0.95 : 0.35)))
                } else if shutter.skipped.contains(t.id) {
                    // Saltado (no se llega): punto gris pequeño, no se pide.
                    let small = CGRect(x: p.x - 2.5, y: p.y - 2.5, width: 5, height: 5)
                    context.fill(Path(ellipseIn: small), with: .color(.gray.opacity(front ? 0.6 : 0.25)))
                } else if isNext {
                    context.fill(Path(ellipseIn: rect), with: .color(.yellow.opacity(0.35)))
                    context.stroke(Path(ellipseIn: rect), with: .color(.yellow), lineWidth: 2.5)
                } else {
                    context.stroke(Path(ellipseIn: rect), with: .color(.white.opacity(front ? 0.9 : 0.3)), lineWidth: front ? 1.5 : 1)
                }
            }
        }
    }

    static func direction(_ t: DomeTarget) -> SIMD3<Double> {
        let a = t.azimuthDegrees * .pi / 180, e = t.elevationDegrees * .pi / 180
        return SIMD3(sin(a) * cos(e), sin(e), cos(a) * cos(e))
    }
}

/// Mapa de la cúpula visto desde arriba, girado para que tú estés siempre abajo: el centro es la vista cenital y el
/// borde la altura de la mesa.
struct DomeRadar: View {
    let controller: GuidedController

    var body: some View {
        Canvas { context, size in
            guard let shutter = controller.shutter else { return }
            let c = CGPoint(x: size.width / 2, y: size.height / 2), R = min(size.width, size.height) / 2 - 8
            var camAz = 0.0, camEl = 20.0
            if let frame = controller.overlay.frame {
                let v = CaptureDome.direction(camera: frame.position, center: shutter.center)
                camAz = v.azimuthDegrees
                camEl = v.elevationDegrees
            }
            func point(az: Double, el: Double) -> CGPoint {
                let r = R * CGFloat(max(0, 90 - el) / 90)
                let angle = (90 - CaptureDome.signedAzimuthDelta(from: camAz, to: az)) * .pi / 180
                return CGPoint(x: c.x + r * CGFloat(cos(angle)), y: c.y + r * CGFloat(sin(angle)))
            }
            for band in shutter.dome.bands {
                let el = shutter.dome.targets(in: band)[0].elevationDegrees
                let r = R * CGFloat((90 - el) / 90)
                context.stroke(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)),
                               with: .color(.white.opacity(0.12)), lineWidth: 1)
            }
            for t in shutter.dome.targets {
                let p = point(az: t.azimuthDegrees, el: t.elevationDegrees)
                let done = shutter.captured.contains(t.id), isNext = t.id == controller.nextTarget?.id
                let skipped = !done && shutter.skipped.contains(t.id)
                let r: CGFloat = isNext ? 4.5 : skipped ? 2 : 3
                context.fill(Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)),
                             with: .color(done ? .green : isNext ? .yellow : skipped ? .gray.opacity(0.5) : .white.opacity(0.35)))
            }
            let me = point(az: camAz, el: camEl)
            let dot = CGRect(x: me.x - 6, y: me.y - 6, width: 12, height: 12)
            context.fill(Path(ellipseIn: dot), with: .color(.blue))
            context.stroke(Path(ellipseIn: dot), with: .color(.white), lineWidth: 2)
        }
        .frame(width: 118, height: 118)
        .padding(6)
        .glassEffect(in: .circle)
        .accessibilityLabel("Mapa de la cúpula: \(controller.captured.count) de \(controller.dome.targets.count)")
    }
}

#if !targetEnvironment(simulator)
import ARKit
import RealityKit

/// Vista de cámara de ARKit (RealityKit) con la sesión de la captura guiada.
struct ARCameraView: UIViewRepresentable {
    let session: ARSession

    func makeUIView(context: Context) -> ARView {
        let view = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)
        view.session = session
        view.renderOptions = [.disableMotionBlur, .disableDepthOfField, .disablePersonOcclusion, .disableGroundingShadows]
        return view
    }

    func updateUIView(_ view: ARView, context: Context) {
        if view.session !== session { view.session = session }
    }
}
#endif

// MARK: - Modo manual (avanzado)

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    var onTap: (CGPoint) -> Void

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
        var onTap: ((CGPoint) -> Void)?

        @objc func tapped(_ g: UITapGestureRecognizer) {
            onTap?(previewLayer.captureDevicePointConverted(fromLayerPoint: g.location(in: self)))
        }
    }

    func makeUIView(context: Context) -> PreviewView {
        let v = PreviewView()
        v.previewLayer.session = session
        v.previewLayer.videoGravity = .resizeAspect
        v.addGestureRecognizer(UITapGestureRecognizer(target: v, action: #selector(PreviewView.tapped(_:))))
        return v
    }

    func updateUIView(_ view: PreviewView, context: Context) { view.onTap = onTap }
}

/// Foto a foto, a 48 MP o RAW, eligiendo el anillo a mano: para piezas difíciles.
struct ManualScreen: View {
    @Environment(CaptureModel.self) private var model
    @Binding var sheet: AppSheet?
    @State private var confirmCancel = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let session = model.camera.captureSession {
                CameraPreview(session: session) { point in
                    if !model.isLocked { model.camera.focus(at: point) }
                }
                .ignoresSafeArea()
            } else if let image = model.simulatedPreview {
                Image(decorative: image, scale: 1).resizable().scaledToFit().ignoresSafeArea()
            }

            VStack(spacing: 10) {
                TopBar(sheet: $sheet) { EmptyView() }
                PhotoRequestPill(sheet: $sheet)
                cameraOptions
                if let message = model.message {
                    Text(message)
                        .font(.footnote.weight(.medium))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(model.messageIsWarning ? AnyShapeStyle(.yellow) : AnyShapeStyle(.primary))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .glassEffect(in: .capsule)
                }
                LensWarning()
                Spacer()
                if model.folder == nil, let note = model.processingNote { ProcessingBanner(text: note, done: model.processingDone) }
                HStack { Spacer(); MacFeedbackCard { sheet = .macPreview } }
                CoverageHUD()
                controls
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .confirmationDialog("¿Descartar este escaneo?", isPresented: $confirmCancel, titleVisibility: .visible) {
            Button("Descartar \(model.shotCount) fotos", role: .destructive) { model.cancelScan() }
        } message: {
            Text("Se borran del iPhone y, si el Mac ya las tiene, van a su Papelera.")
        }
        // Subir o bajar volumen (o el Control de Cámara) dispara, como en la app Cámara: sin tocar la pantalla, que con
        // TrueDepth ni se ve. La foto se hace al soltar el botón y con el teléfono ya quieto; el sonido es el de la foto.
        .onCameraCaptureEvent(isEnabled: model.cameraConfig != nil && !model.scanFinished, defaultSoundDisabled: true) { event in
            if event.phase == .ended { Task { await model.captureFromHardwareButton() } }
        }
    }

    private var cameraOptions: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    if model.isLocked { model.unlockOptics() } else { Task { await model.lockOptics() } }
                } label: {
                    Label(model.isLocked ? "Óptica bloqueada" : "Toca la pieza y bloquea", systemImage: model.isLocked ? "lock.fill" : "lock.open")
                }
                .tint(model.isLocked ? .green : .yellow)
                .disabled(model.shotCount > 0 && model.isLocked)
                if model.hasLiDAR {
                    Toggle(isOn: Binding(get: { model.useLiDAR }, set: { v in
                        model.useLiDAR = v
                        Task { await model.reconfigureCamera() }
                    })) { Label("LiDAR", systemImage: "dot.radiowaves.left.and.right") }
                        .toggleStyle(.button)
                        .disabled(model.shotCount > 0 || model.isCapturing)
                } else if model.hasStereo {
                    Toggle(isOn: Binding(get: { model.useStereo && !model.useTrueDepth }, set: { v in
                        model.useStereo = v
                        if v { model.useTrueDepth = false }
                        Task { await model.reconfigureCamera() }
                    })) { Label("Estéreo", systemImage: "camera.metering.multispot") }
                        .toggleStyle(.button)
                        .disabled(model.shotCount > 0 || model.isCapturing)
                        .accessibilityHint("Profundidad de las dos cámaras traseras, para comprobar la escala en el Mac")
                }
                if model.hasTrueDepth {
                    Toggle(isOn: Binding(get: { model.useTrueDepth }, set: { v in
                        model.useTrueDepth = v
                        if v { model.useStereo = false }
                        Task { await model.reconfigureCamera() }
                    })) { Label("TrueDepth", systemImage: "faceid") }
                        .toggleStyle(.button)
                        .disabled(model.shotCount > 0 || model.isCapturing)
                        .accessibilityHint("Cámara frontal con la profundidad infrarroja de Face ID: escala real y forma. Apunta la pantalla a la pieza")
                }
            }
            .buttonStyle(.glass)
            .font(.footnote.weight(.medium))
        }
    }

    private var controls: some View {
        @Bindable var model = model
        return VStack(spacing: 12) {
            Picker("Anillo", selection: $model.ring) {
                ForEach(CaptureRing.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            .pickerStyle(.segmented)
            GlassEffectContainer(spacing: 14) {
                HStack(spacing: 14) {
                    VStack(spacing: 10) {
                        Button { model.undoLast() } label: { Image(systemName: "arrow.uturn.backward") }
                            .buttonStyle(.glass).buttonBorderShape(.circle)
                            .disabled(model.shotCount == 0 || model.isCapturing)
                            .accessibilityLabel("Deshacer la última toma")
                        Toggle(isOn: $model.autoShutterEnabled) { Text("AUTO").font(.caption.bold()) }
                            .toggleStyle(.button).buttonStyle(.glass)
                            .tint(.green)
                            .accessibilityLabel("Disparo automático")
                    }
                    Spacer()
                    Button { Task { await model.capture() } } label: {
                        ZStack {
                            Circle().fill(.white).frame(width: 72, height: 72)
                            Circle().stroke(.black.opacity(0.35), lineWidth: 2).frame(width: 62, height: 62)
                            if model.autoShutterEnabled {
                                Circle().trim(from: 0, to: model.autoShutterProgress)
                                    .stroke(.green, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                                    .rotationEffect(.degrees(-90))
                                    .frame(width: 84, height: 84)
                            }
                            if model.isCapturing { ProgressView().tint(.black) }
                            if model.nextShotNeedsDepth { Image(systemName: "dot.radiowaves.left.and.right").foregroundStyle(.blue) }
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(model.isCapturing || model.cameraConfig == nil)
                    .accessibilityLabel("Disparar")
                    .accessibilityHint("También disparan los botones de volumen")
                    Spacer()
                    VStack(spacing: 10) {
                        if model.shotCount > 0 {
                            Button { confirmCancel = true } label: { Image(systemName: "xmark") }
                                .buttonStyle(.glass).buttonBorderShape(.circle)
                                .accessibilityLabel("Cancelar escaneo")
                            Button { model.finishScan() } label: { Image(systemName: "checkmark") }
                                .buttonStyle(.glassProminent).buttonBorderShape(.circle)
                                .disabled(model.scanFinished)
                                .accessibilityLabel("Terminar")
                        } else {
                            VStack(spacing: 0) {
                                Text("0").font(.title2.monospacedDigit().bold())
                                Text("de \(CaptureModel.sessionTarget.lowerBound)–\(CaptureModel.sessionTarget.upperBound)").font(.caption2)
                            }
                        }
                    }
                    .frame(minWidth: 64)
                }
                .controlSize(.large)
            }
            if model.freeCapture {
                Text(model.autoShutterEnabled
                     ? (model.shotCount == 0 ? "Gira la pantalla hacia la pieza: la primera foto se hace a los \(Int(CaptureModel.freeStartDelay)) s, en cuanto estés quieto. "
                        : "") + "Libre: pasa el teléfono alrededor de la pieza y párate un momento en cada vista; dispara sola (y vibra) cuando la vista está a más de 20° de las otras"
                     : "Activa AUTO y pasa el teléfono alrededor de la pieza: con TrueDepth no hacen falta anillos")
                    .font(.caption2).foregroundStyle(.yellow).multilineTextAlignment(.center)
            } else if model.autoShutterEnabled, model.shotCount == 0 {
                Text("Haz la primera foto a mano; después dispara sola cuando estés quieto en una dirección sin foto")
                    .font(.caption2).foregroundStyle(.yellow).multilineTextAlignment(.center)
            }
            if model.scanFinished {
                Button { model.startNewScan() } label: { Label("Nuevo escaneo", systemImage: "plus").frame(maxWidth: .infinity) }
                    .buttonStyle(.glassProminent).controlSize(.large)
            }
        }
    }
}

/// Render de la reconstrucción previa hecha en el Mac, con las zonas poco vistas marcadas.
struct MacPreviewView: View {
    @Environment(CaptureModel.self) private var model
    @State private var showCoverage = false

    var body: some View {
        NavigationStack {
            List {
                if let image = model.macImage {
                    let coverage = model.macCoverageImage
                    Section {
                        Image(uiImage: showCoverage ? coverage ?? image : image).resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: 14))
                            .listRowInsets(EdgeInsets())
                            .accessibilityLabel(showCoverage ? "Mapa de cobertura de la pieza" : "La pieza según las fotos de ahora")
                        if coverage != nil {
                            Picker("Qué se ve", selection: $showCoverage) { Text("Pieza").tag(false); Text("Qué falta").tag(true) }.pickerStyle(.segmented)
                        }
                    } footer: {
                        Text(showCoverage || coverage == nil ? "Verde: zona vista por 3 cámaras o más. Rojo: casi sin fotos."
                             : "Es un borrador rápido para ver si falta algo. La buena sale en el Mac al terminar, con todas las fotos a tamaño completo.")
                    }
                }
                if let f = model.macFeedback {
                    Section("Estado") {
                        if let status = f.status { Text(status) }
                        if let c = f.coverageWellSeen { LabeledContent("Cobertura", value: String(format: "%.0f %%", c * 100)) }
                        if let s = f.sizeMillimeters, s.count == 3 {
                            LabeledContent("Tamaño", value: String(format: "%.1f × %.1f × %.1f mm", s[0], s[1], s[2]))
                        }
                    }
                    if !f.hints.isEmpty {
                        Section("Qué falta") {
                            ForEach(f.hints, id: \.self) { Label($0, systemImage: "exclamationmark.triangle").foregroundStyle(.yellow) }
                        }
                    }
                    if !f.flaggedShots.isEmpty {
                        Section("Fotos que el Mac no pudo usar") { Text(f.flaggedShots.map { "#\($0)" }.joined(separator: ", ")) }
                    }
                } else {
                    ContentUnavailableView("Sin vista previa", systemImage: "cube.transparent",
                                           description: Text("El Mac la hace con 12 fotos y la repite cada pocas."))
                }
            }
            .navigationTitle("Vista previa en el Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { CloseButton() }
        }
    }
}

/// Cobertura del anillo actual (modo manual): 24 sectores de guiñada; verde = ya hay foto, blanco = dirección actual.
struct CoverageHUD: View {
    @Environment(CaptureModel.self) private var model

    var body: some View {
        let covered = model.coveredSectors(model.ring)
        let current = model.currentSector
        HStack(alignment: .center, spacing: 14) {
            ZStack {
                ForEach(0..<CaptureModel.sectorsPerRing, id: \.self) { i in
                    SectorShape(index: i, count: CaptureModel.sectorsPerRing)
                        .fill(i == current ? Color.white : covered.contains(i) ? Color.green : Color.white.opacity(0.15))
                }
                Text("\(model.count(model.ring))").font(.caption.bold())
            }
            .frame(width: 78, height: 78)

            VStack(alignment: .leading, spacing: 4) {
                ForEach([CaptureRing.low, .mid, .high, .flipped], id: \.self) { r in
                    HStack {
                        Text(r.displayName).frame(width: 66, alignment: .leading)
                        ProgressView(value: Double(min(model.count(r), CaptureModel.ringTargets[r] ?? 40)),
                                     total: Double(CaptureModel.ringTargets[r] ?? 40))
                            .tint(r == model.ring ? .green : .gray)
                        Text("\(model.count(r))").monospacedDigit().frame(width: 26, alignment: .trailing)
                    }
                }
                if let e = model.live?.elevationDegrees {
                    let hint = model.suggestedRing.flatMap { $0 != model.ring ? " → parece \($0.displayName)" : nil } ?? ""
                    Text(String(format: "Inclinación %.0f°%@", e, hint)).foregroundStyle(hint.isEmpty ? AnyShapeStyle(.secondary) : AnyShapeStyle(.yellow))
                }
                if model.ring == .flipped {
                    Text("Pasada volteada: retira la hoja de calibración").foregroundStyle(.yellow)
                } else if model.hasTrueDepth, model.useTrueDepth {
                    Text("TrueDepth: la pantalla mira a la pieza (20–50 cm) y el anillo sigue la inclinación solo; sigue la imagen en el Mac (En vivo). Luego, en el Mac, añade estas fotos al escaneo normal de la pieza").foregroundStyle(.secondary)
                } else if model.hasStereo, model.useStereo {
                    Text("Estéreo: el Mac comprueba la escala con la profundidad de las dos cámaras; con la hoja, mide cuánto acierta").foregroundStyle(.secondary)
                } else if !model.hasLiDAR || !model.useLiDAR {
                    Text("Sin LiDAR: apoya la pieza en la hoja para tener escala").foregroundStyle(.secondary)
                }
            }
            .font(.caption2)
        }
        .padding(12)
        .glassEffect(in: RoundedRectangle(cornerRadius: 22))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Anillo \(model.ring.displayName): \(model.count(model.ring)) fotos, \(covered.count) de \(CaptureModel.sectorsPerRing) direcciones cubiertas")
    }
}

struct SectorShape: Shape {
    let index: Int
    let count: Int

    func path(in rect: CGRect) -> Path {
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let r = min(rect.width, rect.height) / 2
        let step = 2 * Double.pi / Double(count)
        let a0 = Double(index) * step - .pi / 2 + 0.03, a1 = a0 + step - 0.06
        var p = Path()
        p.addArc(center: c, radius: r, startAngle: .radians(a0), endAngle: .radians(a1), clockwise: false)
        p.addArc(center: c, radius: r * 0.62, startAngle: .radians(a1), endAngle: .radians(a0), clockwise: true)
        p.closeSubpath()
        return p
    }
}

// MARK: - Ajustes

struct SettingsView: View {
    @Environment(CaptureModel.self) private var model
    @Binding var sheet: AppSheet?

    var body: some View {
        @Bindable var model = model
        @Bindable var guided = model.guided
        NavigationStack {
            Form {
                Section {
                    Picker("Modo", selection: $model.captureStyle) {
                        Label("Guiado", systemImage: "circle.dotted.and.circle").tag(CaptureModel.CaptureStyle.guided)
                        Label("Manual", systemImage: "camera.aperture").tag(CaptureModel.CaptureStyle.manual)
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                    .disabled(model.shotCount > 0)
                } header: {
                    Text("Modo de captura")
                } footer: {
                    Text(model.shotCount > 0
                         ? "Termina o cancela el escaneo en curso para cambiar de modo."
                         : "Guiado (recomendado): apuntas a la pieza, la rodeas y la app hace las fotos sola en cada punto de la cúpula; con ARKit también mide la escala. Manual: foto a foto a 48 MP o RAW, para piezas difíciles.")
                }

                if model.captureStyle == .guided {
                    Section {
                        Toggle(isOn: $guided.voiceEnabled) { Label("Guía por voz", systemImage: "speaker.wave.2") }
                    } footer: {
                        Text("En la pasada TrueDepth la pantalla mira a la pieza: la voz dice si acercarte, subir o seguir rodeando.")
                    }
                    Section("Capas") {
                        Toggle(isOn: $guided.layers.outline) { Label("Contorno de la pieza", systemImage: "lasso") }
                        Toggle(isOn: $guided.layers.dome) { Label("Cúpula de puntos", systemImage: "circle.dotted") }
                        Toggle(isOn: $guided.layers.radar) { Label("Mapa de la cúpula", systemImage: "scope") }
                    }
                    #if targetEnvironment(simulator)
                    if let sim = guided.source as? SimulatedGuidedSource {
                        Section {
                            Toggle("Usuario virtual", isOn: Binding(get: { sim.autopilot }, set: { sim.autopilot = $0 }))
                        } footer: {
                            Text("En el simulador, un usuario virtual sigue las indicaciones. Desactívalo para moverte arrastrando el dedo.")
                        }
                    }
                    #endif
                } else {
                    Section("Cámara") {
                        Picker("Perfil", selection: $model.captureMode) {
                            Text("HEIF 48 MP").tag(CaptureMode.heif48)
                            if model.cameraConfig?.bayerRAWAvailable == true { Text("RAW 12 MP").tag(CaptureMode.bayerRaw12) }
                        }
                        .disabled(model.shotCount > 0)
                        Toggle("Anillo según la inclinación", isOn: $model.ringFollowsTilt)
                        if model.hasLiDAR {
                            Toggle("Profundidad LiDAR", isOn: Binding(get: { model.useLiDAR }, set: { v in
                                model.useLiDAR = v
                                Task { await model.reconfigureCamera() }
                            }))
                            .disabled(model.shotCount > 0)
                        }
                    }
                }

                Section {
                    Toggle(isOn: $model.generateMasks) { Label("Recortar la pieza del fondo", systemImage: "person.crop.rectangle") }
                } footer: {
                    Text("Vision separa la pieza del fondo en cada foto; el Mac usa esas máscaras para ignorar la mesa y lo que haya alrededor.")
                }

                Section {
                    Button { sheet = .sheetWizard } label: {
                        LabeledContent {
                            Text(sheetStatus).foregroundStyle(model.sheetReady ? .green : .secondary)
                        } label: {
                            Label("Hoja de calibración", systemImage: "qrcode.viewfinder")
                        }
                    }
                    .foregroundStyle(.primary)
                } footer: {
                    Text("Imprime la hoja, mide A–B y C–D una vez y pon la pieza encima al escanear: escala con ±0,2 %, en cualquier iPhone.")
                }

                Section("Mac") {
                    NavigationLink { MacLinkForm() } label: {
                        LabeledContent("Enlace") { Text(macStatus).foregroundStyle(.secondary) }
                    }
                }

                Section {
                    Button { sheet = .guide } label: { Label("Guía de uso", systemImage: "book") }
                } footer: {
                    Text(model.hasLiDAR ? "Tu iPhone tiene LiDAR: la escala sale sola." : "Tu iPhone no tiene LiDAR: la escala sale de ARKit (±1–2 %) y, más precisa, de la hoja de calibración.")
                }
            }
            .navigationTitle("Ajustes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { CloseButton() }
        }
    }

    private var sheetStatus: String {
        guard let p = model.sheetProfile, model.sheetReady else { return "Sin medir" }
        let d = (p.maxDeviation ?? 0) * 100
        return String(format: "%@ · %.1f %%", model.sheetPaper.displayName, d).replacingOccurrences(of: ".", with: ",")
    }

    private var macStatus: String {
        switch model.linkStatus {
        case .off: "Sin enlazar"
        case .searching: "Buscando…"
        case .connecting(let n), .connected(let n): n
        case .failed: "Sin conexión"
        }
    }
}

// MARK: - Mac

/// Lista de Macs con ReconStudio abierto.
struct MacList: View {
    @Environment(CaptureModel.self) private var model
    var disabled = false
    var action: (NWBrowser.Result) -> Void

    var body: some View {
        if model.browserResults.isEmpty {
            HStack(spacing: 10) { ProgressView(); Text("Buscando ReconStudio en la Wi‑Fi…").foregroundStyle(.secondary) }
        }
        ForEach(model.browserResults, id: \.self) { result in
            Button { action(result) } label: {
                HStack {
                    Label(CaptureModel.name(of: result), systemImage: "desktopcomputer")
                    Spacer()
                    if CaptureModel.name(of: result) == model.linkedMacName, case .connected = model.linkStatus {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    }
                }
            }
            .disabled(disabled || model.linkKey(for: CaptureModel.name(of: result)) == nil)
        }
    }
}

struct PairingCodeField: View {
    @Environment(CaptureModel.self) private var model

    var body: some View {
        TextField("6 dígitos (se muestra en el Mac)", text: Binding(
            get: { model.pairingCode },
            set: { model.pairingCode = String($0.filter(\.isNumber).prefix(6)) }))
            .keyboardType(.numberPad)
            .font(.title3.monospacedDigit())
    }
}

/// Enlace en vivo: el Mac ve la cámara, recibe cada foto al momento y devuelve una vista previa 3D.
struct MacLinkForm: View {
    @Environment(CaptureModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                Toggle("Enlace en vivo con el Mac", isOn: $model.liveLinkEnabled)
                Text(statusText).font(.footnote).foregroundStyle(.secondary)
            } footer: {
                Text("El Mac ve la cámara en directo, recibe cada foto en cuanto la haces y, al terminar, deja el STL listo. Todo viaja cifrado con el código y solo por tu red local.")
            }
            Section {
                PairingCodeField()
            } header: { Text("Código de ReconStudio") } footer: {
                Text(model.isPaired(with: model.linkedMacName) ? "Ya están emparejados: el código no hace falta." : "Solo la primera vez: después, el iPhone y el Mac usan una clave propia.")
            }
            Section("Macs en la red") {
                MacList(disabled: !model.liveLinkEnabled) { model.connectLink(to: $0) }
            }
            if model.linkedMacName != nil {
                Section { Button("Olvidar este Mac", role: .destructive) { model.forgetMac() } }
            }
        }
        .navigationTitle("Mac")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { model.startBrowsing(forSheet: true) }
        .onDisappear { model.stopBrowsing(forSheet: true) }
    }

    private var statusText: String {
        switch model.linkStatus {
        case .off: "Sin enlazar. Elige un Mac de la lista."
        case .searching: "Buscando «\(model.linkedMacName ?? "")»…"
        case .connecting(let name): "Conectando con \(name)…"
        case .connected(let name): "Enlazado con \(name)"
        case .failed(let reason): reason
        }
    }
}

// MARK: - Sesiones y envío

struct SessionsView: View {
    @Environment(CaptureModel.self) private var model
    @State private var sessions: [(SessionFolder, SessionManifest)] = []
    /// Hasta leer el disco no se dice «Aún no hay escaneos» (si no, parpadea al abrir).
    @State private var loaded = false
    @State private var selection = Set<URL>()
    @State private var editMode = EditMode.inactive
    /// Escaneos a borrar, pendientes de confirmar.
    @State private var toDelete: [SessionFolder] = []

    var body: some View {
        NavigationStack {
            List(selection: $selection) {
                if !loaded {
                    ProgressView()
                } else if sessions.isEmpty {
                    ContentUnavailableView("Aún no hay escaneos", systemImage: "cube.transparent",
                                           description: Text("Los escaneos aparecen aquí para enviarlos al Mac o compartirlos."))
                }
                ForEach(sessions, id: \.0.root) { folder, manifest in
                    NavigationLink {
                        SendView(folder: folder, manifest: manifest) { reload() }
                    } label: {
                        SessionRow(manifest: manifest, isCurrent: folder == model.folder)
                    }
                    .swipeActions {
                        Button("Borrar", systemImage: "trash", role: .destructive) { toDelete = [folder] }
                    }
                    .contextMenu {
                        Button("Borrar", systemImage: "trash", role: .destructive) { toDelete = [folder] }
                    }
                }
            }
            .environment(\.editMode, $editMode)
            .navigationTitle("Escaneos")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !sessions.isEmpty {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(editMode.isEditing ? "OK" : "Seleccionar") {
                            withAnimation { editMode = editMode.isEditing ? .inactive : .active }
                            selection = []
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) { CloseButton() }
                if editMode.isEditing {
                    ToolbarItem(placement: .bottomBar) {
                        Button(role: .destructive) {
                            toDelete = sessions.map(\.0).filter { selection.contains($0.root) }
                        } label: {
                            // Con texto: en la barra inferior un icono solo no dice cuántos se van a borrar.
                            Text(selection.isEmpty ? "Borrar" : "Borrar \(selection.count)")
                        }
                        .disabled(selection.isEmpty)
                    }
                }
            }
            .confirmationDialog(deleteTitle, isPresented: Binding(get: { !toDelete.isEmpty }, set: { if !$0 { toDelete = [] } }),
                                titleVisibility: .visible) {
                Button(toDelete.count == 1 ? "Borrar escaneo" : "Borrar \(toDelete.count) escaneos", role: .destructive) {
                    model.delete(toDelete)
                    toDelete = []
                    selection = []
                    editMode = .inactive
                    reload()
                }
            } message: {
                Text(deleteMessage)
            }
            .onAppear { reload() }
        }
    }

    private func reload() {
        Task {
            sessions = await model.savedSessionsAsync()
            loaded = true
        }
    }

    private var deleteTitle: String {
        guard toDelete.count == 1, let name = sessions.first(where: { $0.0 == toDelete[0] })?.1.name else {
            return "¿Borrar \(toDelete.count) escaneos del iPhone?"
        }
        return "¿Borrar «\(name)» del iPhone?"
    }

    private var deleteMessage: String {
        var text = "Las fotos se borran del iPhone para siempre. La copia que haya en el Mac no se toca."
        if toDelete.contains(where: model.isPendingUpload) {
            text += " Ojo: aún no ha terminado de subirse al Mac; lo que falte se perderá."
        }
        if toDelete.contains(where: { $0 == model.folder }) {
            text += " Incluye el escaneo abierto: se cerrará."
        }
        return text
    }
}

struct SessionRow: View {
    let manifest: SessionManifest
    var isCurrent: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: manifest.guided != nil ? "circle.dotted.and.circle" : "camera.aperture")
                .font(.title2)
                .foregroundStyle(.tint)
                .frame(width: 36)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(manifest.name).font(.headline)
                    if isCurrent {
                        Text("En curso").font(.caption2.bold())
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(.tint.opacity(0.2), in: .capsule)
                    }
                }
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var detail: String {
        var parts = ["\(manifest.shots.count) fotos"]
        if manifest.guided != nil { parts.append("guiado") }
        if manifest.hasDepth { parts.append("LiDAR") }
        if manifest.captureFinishedAt != nil { parts.append("terminado") }
        return parts.joined(separator: " · ")
    }
}

struct SendView: View {
    @Environment(CaptureModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let folder: SessionFolder
    let manifest: SessionManifest
    var onDeleted: () -> Void = {}
    @State private var confirmDelete = false
    @State private var closed = false

    var body: some View {
        Form {
            if manifest.captureFinishedAt == nil, !manifest.shots.isEmpty, model.manifest?.sessionID != manifest.sessionID, !closed {
                Section {
                    Button("Dar el escaneo por terminado", systemImage: "checkmark.circle") { closed = model.finishOrphan(folder) }
                } footer: {
                    Text("La app se cerró antes de tocar «Terminar». Sus \(manifest.shots.count) fotos están bien: al darlo por terminado, el Mac lo procesa en cuanto lo tenga.")
                }
            }
            Section("Código de ReconStudio") { PairingCodeField() }
            Section("Enviar a") {
                MacList(disabled: model.isSending) { model.send(folder, to: $0) }
            }
            if model.isSending || model.sendStatus != nil {
                Section("Transferencia") {
                    if let p = model.sendProgress {
                        ProgressView(value: p.fraction)
                        Text("\(ByteCountFormatter.string(fromByteCount: p.bytesSent, countStyle: .file)) de \(ByteCountFormatter.string(fromByteCount: p.totalBytes, countStyle: .file))")
                            .font(.caption)
                    }
                    if let s = model.sendStatus { Text(s) }
                    if model.isSending { Button("Cancelar envío", role: .destructive) { model.cancelSend() } }
                }
            }
            Section {
                ShareLink(item: folder.root) { Label("Compartir carpeta (AirDrop)", systemImage: "square.and.arrow.up") }
            } footer: {
                Text("También está en Archivos › En mi iPhone › scanIT › Sessions.")
            }
            Section {
                Button("Borrar escaneo", systemImage: "trash", role: .destructive) { confirmDelete = true }
            }
        }
        .confirmationDialog("¿Borrar «\(manifest.name)» del iPhone?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Borrar escaneo", role: .destructive) {
                model.delete(folder)
                onDeleted()
                dismiss()
            }
        } message: {
            Text("Las fotos se borran del iPhone para siempre. La copia que haya en el Mac no se toca."
                 + (model.isPendingUpload(folder) ? " Ojo: aún no ha terminado de subirse al Mac; lo que falte se perderá." : ""))
        }
        .navigationTitle(manifest.name)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { model.startBrowsing(forSheet: true) }
        .onDisappear { model.stopBrowsing(forSheet: true) }
    }
}
