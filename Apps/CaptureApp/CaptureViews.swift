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
            // The tests (`CaptureAppTests`) run inside the app and make their own model: here nothing starts.
            if !Self.isTesting {
                RootView()
                    .environment(model)
                    .task { await model.start() }
                    .preferredColorScheme(.dark)
            }
        }
    }

    static let isTesting = ProcessInfo.processInfo.environment.keys.contains { $0.hasPrefix("XCTest") }
}

// MARK: - Root

enum AppSheet: String, Identifiable {
    case settings, sessions, mac, guide, macPreview, sheetWizard, photoRequest, points
    var id: String { rawValue }
}

struct RootView: View {
    @Environment(CaptureModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @State private var sheet: AppSheet?
    /// Last version of the guide that was shown: the first time (or if it changes a lot) it opens on its own.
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
        // With the app idle it is shown on arrival; in the middle of a scan it waits until it is over.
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
            case .points: PartPointsSheet(controller: model.guided)
            }
        }
        .alert("Camera", isPresented: Binding(get: { model.cameraError != nil }, set: { if !$0 { model.cameraError = nil } })) {
            Button("OK") {}
        } message: { Text(model.cameraError ?? "") }
        .onAppear { if guideVersionSeen < Guide.version { sheet = .guide } }
    }
}

// MARK: - Common pieces

struct CloseButton: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        Button(role: .close) { dismiss() }
    }
}

/// State of the link with the Mac in a glass capsule (tap to manage it).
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
        .accessibilityLabel("Link with the Mac: \(title)")
    }

    private var title: String {
        switch model.linkStatus {
        case .off: "No Mac"
        case .searching: "Searching…"
        case .connecting: "Connecting…"
        case .connected(let name): name.replacingOccurrences(of: "ReconStudio · ", with: "")
        case .failed: model.pairingCodeRejected ? "Wrong code" : model.needsNewCode ? "Type the code" : "Not connected"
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

/// Top bar: Mac on the left; layers, sessions, settings and help on the right.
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
                        .accessibilityLabel("Sessions")
                    Button { sheet = .settings } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("Settings")
                    Button { sheet = .guide } label: { Image(systemName: "questionmark") }
                        .accessibilityLabel("User guide")
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
            }
        }
        .font(.body.weight(.medium))
    }
}

/// What the Mac keeps reporting (coverage, warnings): tap to see its 3D preview.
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
            .accessibilityLabel("Mac preview")
        }
    }

    private var headline: String {
        guard let f = model.macFeedback else { return model.pendingUploads > 0 ? "Uploading to the Mac…" : "Mac live" }
        var parts = ["\(f.receivedShots) on the Mac"]
        if let c = f.coverageWellSeen { parts.append(String(format: "%.0f%% seen", c * 100)) }
        return parts.joined(separator: " · ")
    }

    private var detail: String? {
        if let hint = model.macFeedback?.hints.first { return hint }
        if let s = model.macFeedback?.sizeMillimeters, s.count == 3 { return String(format: "%.0f × %.0f × %.0f mm", s[0], s[1], s[2]) }
        return model.macFeedback?.status
    }
}

// MARK: - Guided capture

struct GuidedScreen: View {
    @Environment(CaptureModel.self) private var model
    @Binding var sheet: AppSheet?
    @State private var confirmCancel = false

    private var g: GuidedController { model.guided }

    var body: some View {
        ZStack {
            // Camera, outline and dome share the same frame (full screen): the projections match the image.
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
                        Reticle(overlay: g.overlay, active: g.phase == .scanning)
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
                // Pinching adjusts the dome (and the part size the Mac uses to isolate it).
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
                HintCapsule(symbol: g.hintSymbol, text: g.hintText, warning: g.trackingProblem != nil)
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
                        Button("Try again") { g.retry() }.buttonStyle(.glass).controlSize(.small)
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
                    Label(g.iso.map { "Low light (ISO \($0)): get close to a window or turn on a lamp; flash doesn't help" }
                          ?? "There's little light: get close to a window or turn on a lamp",
                          systemImage: "sun.min")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.yellow)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .glassEffect(in: .capsule)
                }
                Spacer()
                if g.phase == .aiming, let note = model.processingNote { ProcessingBanner(text: note, done: model.processingDone) }
                if g.canChooseReach { ReachPicker(controller: g) }
                let map = g.layers.radar && g.shutter != nil && [.scanning, .paused, .passComplete].contains(g.phase)
                let points = g.layers.points && g.cloud != nil && [.scanning, .paused, .passComplete].contains(g.phase)
                // With the two drawings side by side there is no room left for the Mac's card: it goes above.
                if map, points { HStack { Spacer(); MacFeedbackCard { sheet = .macPreview } } }
                HStack(alignment: .bottom) {
                    if map { DomeRadar(controller: g) }
                    if points { PartPoints(controller: g) { sheet = .points } }
                    Spacer()
                    if !(map && points) { MacFeedbackCard { sheet = .macPreview } }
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
        // With the screen facing the part, the volume buttons also shoot.
        .onCameraCaptureEvent(isEnabled: g.phase == .front, defaultSoundDisabled: true) { event in
            if event.phase == .ended { Task { await model.captureFromHardwareButton() } }
        }
        .confirmationDialog("Discard this scan?", isPresented: $confirmCancel, titleVisibility: .visible) {
            Button("Discard \(model.shotCount) photo\(model.shotCount == 1 ? "" : "s")", role: .destructive) { g.cancel() }
        } message: {
            Text("They're deleted from the iPhone and, if the Mac already has them, go to its Trash.")
        }
    }

    /// View point → normalized point of the portrait image (width/height = `aspect`) that the camera shows cropped.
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
                            .accessibilityLabel("Cancel scan")
                    }
                    Button {
                        Task { await g.begin() }
                    } label: {
                        Label(g.pass > 1 || model.shotCount > 0 ? "Continue" : "Start", systemImage: "viewfinder")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.extraLarge)
                    .disabled(g.errorText != nil)
                    if model.shotCount > 0 {
                        Button { g.finish() } label: { Image(systemName: "checkmark") }
                            .buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.large)
                            .accessibilityLabel("Finish")
                    }
                }
            }
        case .locating:
            ProgressView("Measuring the part…")
                .padding()
                .glassEffect(in: .capsule)
        case .scanning, .paused:
            GlassEffectContainer(spacing: 16) {
                HStack(spacing: 16) {
                    Button { g.pause(); confirmCancel = true } label: { Image(systemName: "xmark") }
                        .buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.large)
                        .accessibilityLabel("Cancel scan")
                    Spacer()
                    Button { g.phase == .paused ? g.resume() : g.pause() } label: {
                        Image(systemName: g.phase == .paused ? "play.fill" : "pause.fill").font(.title2)
                    }
                    .buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.extraLarge)
                    .accessibilityLabel(g.phase == .paused ? "Continue" : "Pause")
                    Spacer()
                    Button { g.finish() } label: { Label("Finish", systemImage: "checkmark").lineLimit(1).fixedSize() }
                        .buttonStyle(.glassProminent).controlSize(.large)
                        .disabled(model.shotCount == 0)
                }
            }
        case .passComplete where g.canTurnPart:
            CompletionCard(
                title: "Turn \(g.turn + 1) of \(g.turnsTotal) done",
                detail: "\(model.shotCount) photos; \(g.remainingInPart) points of the full turn left. Without moving from your spot, turn the part "
                    + (g.reach == .half ? "half a turn" : "a third of a turn") + " to your right (if it's on the sheet, turn the sheet with it).",
                symbol: "arrow.trianglehead.clockwise.rotate.90",
                lead: {
                    Button { g.turnPart() } label: {
                        Label("I've turned it", systemImage: "arrow.trianglehead.clockwise.rotate.90").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                }
            ) {
                Button { g.finish() } label: { Label("Finish like this", systemImage: "checkmark").frame(maxWidth: .infinity) }
                    .buttonStyle(.glass)
            }
        case .passComplete:
            CompletionCard(
                title: g.flipped ? "Bottom complete" : g.canRotateForSkipped ? "Reachable side complete" : "Dome complete",
                detail: !g.domeReview.isClean
                    ? g.domeReview.issues.map(\.text).joined(separator: ". ") + ". Don't move the part yet."
                    : g.flipped ? "\(model.shotCount) photos in total."
                    : g.canRotateForSkipped
                    ? "\(model.shotCount) photos; you skipped \(g.skipped.count) points. Turn the part half a turn without moving it from its spot (if it's on the sheet, turn the sheet with it) and photograph them from here."
                    : "\(model.shotCount) photos, all sharp. "
                        + (g.frontReason.map { "\($0): continue with TrueDepth without moving the part." } ?? g.undersideAdvice),
                symbol: g.domeReview.isClean ? "checkmark.seal.fill" : "exclamationmark.triangle.fill",
                lead: {
                    if !g.blurryTargets.isEmpty {
                        Button { g.repeatBlurry() } label: {
                            Label(g.blurryTargets.count == 1 ? "Retake the blurry photo" : "Retake the \(g.blurryTargets.count) blurry ones",
                                  systemImage: "arrow.counterclockwise").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glassProminent)
                    }
                    if g.canUseFront, !g.flipped, !g.frontStarted {
                        FrontPassButton(recommended: g.frontReason != nil) { g.prepareFrontPass() }
                    }
                    if g.canRotateForSkipped {
                        Button { g.rotatePart() } label: {
                            Label("Turn the part and complete", systemImage: "arrow.trianglehead.clockwise.rotate.90").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glassProminent)
                    }
                }
            ) {
                if !g.flipped { CardButton(title: "Flip", symbol: "arrow.trianglehead.2.clockwise.rotate.90", prominent: g.flipIsNext) { g.flipPart() } }
                CardButton(title: "Finish", symbol: "checkmark", prominent: g.flipped) { g.finish() }
            }
        case .turnPhone:
            CompletionCard(title: "Turn the phone around",
                           detail: "Screen facing the part, a hand's width away (15–25 cm). Move around it slowly and pause at each view: I'll guide you by voice, and it vibrates on every photo. Don't move the part.",
                           symbol: "arrow.trianglehead.2.clockwise.rotate.90.camera") {
                Button { g.endFrontPass() } label: { Text("Skip") }.buttonStyle(.glass)
                Button { g.startFrontPass() } label: {
                    Label(g.frontReady ? "Start" : "Opening the camera…", systemImage: "faceid").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .disabled(!g.frontReady)
            }
        case .front:
            VStack(spacing: 12) {
                FrontPassProgress(guide: g.frontGuide, distance: g.frontGuide.lastDistance)
                Button { g.endFrontPass() } label: { Label("Finish TrueDepth", systemImage: "checkmark").frame(maxWidth: .infinity) }
                    .buttonStyle(.glassProminent).controlSize(.extraLarge)
            }
        case .review:
            CompletionCard(title: g.finalReview.isClean && g.frontError == nil ? "All set" : "Before you pick up the part",
                           detail: g.frontError.map { $0 + ". You can try again or finish like this: the \(model.shotCount) dome photos are saved." } ?? (g.finalReview.isClean
                               ? "\(model.shotCount) photos in a single scan. You can pick up the part now." + (g.flipped ? "" : " " + g.undersideAdvice)
                               : g.finalReview.issues.map(\.text).joined(separator: "\n")),
                           symbol: g.frontError != nil ? "exclamationmark.triangle.fill" : g.finalReview.isClean ? "checkmark.seal.fill" : "checklist",
                           lead: {
                               if g.canUseFront, !g.frontGuide.isComplete {
                                   FrontPassButton(recommended: g.frontReason != nil, resuming: g.frontStarted) { g.prepareFrontPass() }
                               }
                           }) {
                if !g.flipped { CardButton(title: "Flip", symbol: "arrow.trianglehead.2.clockwise.rotate.90", prominent: g.flipIsNext) { g.flipPart() } }
                CardButton(title: "Finish", symbol: "checkmark", prominent: g.flipped) { g.finish() }
            }
        case .finished:
            CompletionCard(title: "Scan finished", detail: finishedDetail, symbol: "shippingbox.fill") {
                Button { model.startNewScan() } label: { Label("New scan", systemImage: "plus").frame(maxWidth: .infinity) }
                    .buttonStyle(.glassProminent)
            }
        }
    }

    private var finishedDetail: String {
        guard case .connected = model.linkStatus else {
            if model.liveLinkEnabled, let mac = model.linkedMacName {
                let short = mac.replacingOccurrences(of: "ReconStudio · ", with: "")
                return "\(model.shotCount) photos saved on the iPhone. They'll upload to “\(short)” as soon as it's in sight and the Mac will make the STL on its own."
            }
            return "\(model.shotCount) photos saved on the iPhone. Send them to the Mac from Sessions when you have it at hand."
        }
        if model.pendingUploads > 0 { return "Uploading to the Mac: \(model.pendingUploads) files left…" }
        return model.macFeedback?.status ?? "Everything is on the Mac ✓. The Mac reconstructs the part and gets the STL ready for you."
    }
}

/// Before starting: whether you can move all the way around the part or it has to be turned in place (desk against the
/// wall, table in a corner…).
struct ReachPicker: View {
    @Bindable var controller: GuidedController

    var body: some View {
        VStack(spacing: 6) {
            Picker("Can you move around the part?", selection: $controller.reach) {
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
        case .full: "You'll move all the way around the part"
        case .half: "You photograph half a turn, turn the part in place and then the other half"
        case .front: "From the front only: three 120° turns of the part"
        }
    }
}

/// State of the calibration sheet while aiming: in sight and measured, in sight but not measured, or it has to be removed
/// (flipped part). Without a sheet nothing is shown: the scale comes from ARKit.
struct SheetStatusChip: View {
    @Environment(CaptureModel.self) private var model
    let controller: GuidedController
    var openWizard: () -> Void

    var body: some View {
        if controller.sheetVisible {
            if controller.flipped {
                chip("Remove the sheet: with the part flipped it's no longer useful", symbol: "exclamationmark.triangle", tint: .orange)
            } else if let size = controller.sheetSize {
                Button(action: openWizard) {
                    chip(model.calculatedSheet.map { "A–B on the sheet measures about \(SheetSizeEvidence.describe($0)), not \(SheetSizeEvidence.describe(model.sheetProfile ?? CalibrationSheetInfo())): measure it" }
                         ?? String(format: "The sheet seems to be printed at %.0f%%: measure it with a ruler", size * 100), symbol: "ruler", tint: .orange)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Open the assistant to measure the sheet; without this the whole scan comes out at a different size")
            } else if model.sheetReady {
                chip("Calibration sheet detected · scale ±\(ScalePrecision.percent(model.sheetProfile?.relativeUncertainty ?? 0.012))"
                     + (model.usesRisers ? String(format: " · on %.0f mm risers", model.riserHeight) : ""), symbol: "checkmark.seal.fill", tint: .green)
            } else {
                Button(action: openWizard) {
                    chip("Unmeasured sheet detected · Measure now", symbol: "ruler", tint: .orange)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Open the assistant to measure the sheet")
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

/// The lens of the camera in use looks dirty. This goes away once you wipe it.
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

/// What the Mac is doing with the last finished scan (processing, STL ready).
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

/// Front camera view in the TrueDepth pass.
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

/// Entry to the TrueDepth pass: prominent if it helps with this part, discreet if not.
struct FrontPassButton: View {
    var recommended: Bool
    var resuming = false
    var action: () -> Void

    var body: some View {
        let label = Label(resuming ? "Complete TrueDepth" : "Continue with TrueDepth", systemImage: "faceid").frame(maxWidth: .infinity)
        if recommended {
            Button(action: action) { label }.buttonStyle(.glassProminent)
        } else {
            Button(action: action) { label }.buttonStyle(.glass)
        }
    }
}

/// TrueDepth pass progress, in large type: you watch it out of the corner of your eye or on the Mac.
struct FrontPassProgress: View {
    var guide: FrontPassGuide
    var distance: Double?

    var body: some View {
        VStack(spacing: 10) {
            Text("\(guide.completed) of \(guide.total)").font(.system(size: 54, weight: .bold, design: .rounded)).monospacedDigit()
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

/// Full-screen camera: ARKit on the iPhone, the synthetic scene in the simulator.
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

/// Central reticle: it fills up while the phone stays still on a point.
struct Reticle: View {
    /// It is read here and not in the screen: it changes 30 times per second and redrew everything.
    var overlay: GuidedOverlay
    var active: Bool

    var body: some View {
        let progress = overlay.holdProgress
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
            Toggle(isOn: $c.layers.outline) { Label("Part outline", systemImage: "lasso") }
            Toggle(isOn: $c.layers.dome) { Label("Dome of points", systemImage: "circle.dotted") }
            Toggle(isOn: $c.layers.radar) { Label("Dome map", systemImage: "scope") }
            Toggle(isOn: $c.layers.points) { Label("Part in points", systemImage: "cube.transparent") }
        } label: {
            Image(systemName: "square.3.layers.3d")
        }
        .accessibilityLabel("Layers")
    }
}

/// Progress per ring: low, middle and high (or those of the flipped pass).
struct BandProgress: View {
    let controller: GuidedController

    var body: some View {
        // Skipped points count as done in the ring (they are not asked for).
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

/// A button of the card, as its main action (only one at a time) or as a second one.
struct CardButton: View {
    var title: LocalizedStringKey
    var symbol: String
    var prominent: Bool
    var action: () -> Void

    var body: some View {
        let button = Button(action: action) { Label(title, systemImage: symbol).frame(maxWidth: .infinity) }
        if prominent { button.buttonStyle(.glassProminent) } else { button.buttonStyle(.glass) }
    }
}

struct CompletionCard<Actions: View, Lead: View>: View {
    var title: String
    var detail: String
    var symbol: String
    /// Main action in its own row, full width (with three buttons they do not fit in one).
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

// MARK: - Augmented reality dome and map

/// "Can't reach": skip the point being asked for (or a whole side). What was skipped can be completed at the end by turning
/// the part.
struct UnreachableMenu: View {
    let controller: GuidedController

    var body: some View {
        Menu {
            Button("Skip this point", systemImage: "arrow.uturn.right") { controller.skipNext() }
            Button("I can't get around this side", systemImage: "rectangle.lefthalf.inset.filled.arrow.left") { controller.skipSide() }
        } label: {
            Label("Can't reach", systemImage: "hand.raised")
                .font(.footnote.weight(.medium))
                .padding(.horizontal, 10).padding(.vertical, 6)
        }
        .glassEffect(in: .capsule)
        .disabled(controller.nextTarget == nil)
        .accessibilityHint("Stop asking for this point or this side; when you finish you can turn the part and complete it from here")
    }
}

/// − / + to fit the dome to the part (you can also pinch over the camera).
struct DomeSizeControl: View {
    let controller: GuidedController

    var body: some View {
        HStack(spacing: 4) {
            Button { controller.stepDomeScale(1 / 1.15) } label: { Image(systemName: "minus") }
                .accessibilityLabel("Smaller dome")
            Text("Dome · \(Int((controller.objectRadius * 200).rounded())) cm")
                .font(.footnote.weight(.medium))
                .monospacedDigit()
                .frame(minWidth: 96)
                .accessibilityLabel("Part size: \(Int((controller.objectRadius * 200).rounded())) centimeters wide")
            Button { controller.stepDomeScale(1.15) } label: { Image(systemName: "plus") }
                .accessibilityLabel("Larger dome")
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .controlSize(.small)
        .padding(.horizontal, 6).padding(.vertical, 4)
        .glassEffect(in: .capsule)
        .help("Pinch over the camera or use − / + until the dome surrounds the part with a little margin")
    }
}

/// Dome points around the part, anchored in space: green for done, white for pending, yellow for the next one. Those on the
/// far side of the part look smaller and fainter.
struct DomeOverlay: View {
    let controller: GuidedController

    var body: some View {
        Canvas { context, size in
            guard let frame = controller.overlay.frame, let shutter = controller.shutter else { return }
            let center = shutter.center
            // The sphere that encloses the whole part (not just its width): on a tall part (a spray can) the dome came out
            // smaller than it and floated around its upper half.
            let enclosing = (controller.objectRadius * controller.objectRadius
                + controller.objectHeight * controller.objectHeight / 4).squareRoot()
            let radius = max(enclosing * 1.25, enclosing + 0.03)
            let toCamera = simd_normalize(frame.position - center)
            let captured = shutter.captured, next = controller.nextTarget?.id
            // Rings: one faint line per band.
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
                    // Skipped (cannot be reached): small gray dot, not asked for.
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

/// Dome map seen from above, rotated so you are always at the bottom: the center is the overhead view and the edge is table
/// height.
struct DomeRadar: View {
    let controller: GuidedController

    var body: some View {
        Canvas { context, size in
            guard let shutter = controller.shutter else { return }
            let c = CGPoint(x: size.width / 2, y: size.height / 2), R = min(size.width, size.height) / 2 - 8
            var camAz = 0.0, camEl = 20.0
            if let position = controller.overlay.mapPosition {
                let v = CaptureDome.direction(camera: position, center: shutter.center)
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
        .accessibilityLabel("Dome map: \(controller.captured.count) of \(controller.dome.targets.count)")
    }
}

/// The part appearing in colored points with each photo, seen from where the iPhone is. Tapping it shows it large.
struct PartPoints: View {
    let controller: GuidedController
    var action: () -> Void
    @Environment(\.displayScale) private var scale

    var body: some View {
        Button(action: action) {
            Group {
                if let image = controller.cloud?.image(from: controller.cloudDirection, pixels: Int(118 * scale)) {
                    Image(decorative: image, scale: scale)
                } else {
                    Color.clear
                }
            }
            .frame(width: 118, height: 118)
            .padding(6)
            // Dark behind: a white part would not be seen against a white table.
            .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 28))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 28))
        .accessibilityLabel("The part so far, in points")
        .accessibilityHint("Shows it large, to look at it from any side")
    }
}

/// The points large: dragging turns them.
struct PartPointsSheet: View {
    let controller: GuidedController
    @Environment(\.displayScale) private var scale
    @State private var heading = 0.6
    @State private var height = 0.45
    @State private var start: (heading: Double, height: Double)?

    private var direction: SIMD3<Float> {
        SIMD3(Float(sin(heading) * cos(height)), Float(sin(height)), Float(cos(heading) * cos(height)))
    }

    var body: some View {
        NavigationStack {
            GeometryReader { space in
                let side = min(space.size.width, space.size.height)
                VStack {
                    if let image = controller.cloud?.image(from: direction, pixels: Int(side * min(scale, 2))) {
                        Image(decorative: image, scale: min(scale, 2))
                    } else {
                        ContentUnavailableView("No points yet", systemImage: "cube.transparent", description: Text("They appear with the first photos."))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 1).onChanged { g in
                    let from = start ?? (heading, height)
                    start = from
                    heading = from.heading - g.translation.width * 0.01
                    height = min(1.4, max(-0.2, from.height + g.translation.height * 0.01))
                }.onEnded { _ in start = nil })
            }
            .safeAreaInset(edge: .bottom) {
                Text("This is what the photos have seen so far: where there are no points, none has seen it yet. The Mac makes the real model, much finer.")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center).padding()
            }
            .background(.black)
            .navigationTitle("The part so far")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { CloseButton() }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            // Starts as the iPhone sees it.
            let d = simd_normalize(controller.cloudDirection)
            (heading, height) = (Double(atan2(d.x, d.z)), min(1.4, max(-0.2, Double(asin(d.y)))))
        }
    }
}

#if !targetEnvironment(simulator)
import ARKit
import RealityKit

/// ARKit camera view (RealityKit) with the guided capture session.
struct ARCameraView: UIViewRepresentable {
    let session: ARSession

    func makeUIView(context: Context) -> ARView {
        let view = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)
        view.session = session
        // It only shows the camera: no effect of a 3D scene is needed.
        view.renderOptions = [.disableMotionBlur, .disableDepthOfField, .disablePersonOcclusion, .disableGroundingShadows, .disableHDR,
                              .disableCameraGrain, .disableAREnvironmentLighting, .disableFaceMesh]
        // The video is 1920 pixels tall and the screen of a Plus, 2796: at 3× the GPU painted more than twice the pixels
        // without adding any detail.
        view.contentScaleFactor = min(view.contentScaleFactor, 2)
        return view
    }

    func updateUIView(_ view: ARView, context: Context) {
        if view.session !== session { view.session = session }
        if view.contentScaleFactor > 2 { view.contentScaleFactor = 2 }
    }
}
#endif

// MARK: - Manual mode (advanced)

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

/// Photo by photo, at 48 MP or RAW, choosing the ring by hand: for difficult parts.
struct ManualScreen: View {
    @Environment(CaptureModel.self) private var model
    @Binding var sheet: AppSheet?
    @State private var confirmCancel = false
    @State private var missingUnderside = false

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
        .confirmationDialog("Discard this scan?", isPresented: $confirmCancel, titleVisibility: .visible) {
            Button("Discard \(model.shotCount) photo\(model.shotCount == 1 ? "" : "s")", role: .destructive) { model.cancelScan() }
        } message: {
            Text("They're deleted from the iPhone and, if the Mac already has them, go to its Trash.")
        }
        .confirmationDialog("The bottom isn't in any photo", isPresented: $missingUnderside, titleVisibility: .visible) {
            Button("Photograph the bottom") {
                model.ring = .flipped
                model.say("Flip the part, without the sheet, and photograph the bottom")
            }
            Button("Finish: it will be flat") { model.finishScan() }
        } message: {
            Text("With 3 or 4 photos the AI sees what it's like. With a dozen, on a part with texture, it also comes out in 3D.")
        }
        // Volume up or down (or Camera Control) shoots, as in the Camera app: without touching the screen, which with
        // TrueDepth you cannot even see. The photo is taken when the button is released and with the phone already still;
        // the sound is the photo's.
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
                    Label(model.isLocked ? "Optics locked" : "Tap the part and lock", systemImage: model.isLocked ? "lock.fill" : "lock.open")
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
                    })) { Label("Stereo", systemImage: "camera.metering.multispot") }
                        .toggleStyle(.button)
                        .disabled(model.shotCount > 0 || model.isCapturing)
                        .accessibilityHint("Depth from the two rear cameras, to check the scale on the Mac")
                }
                if model.hasTrueDepth {
                    Toggle(isOn: Binding(get: { model.useTrueDepth }, set: { v in
                        model.useTrueDepth = v
                        if v { model.useStereo = false }
                        Task { await model.reconfigureCamera() }
                    })) { Label("TrueDepth", systemImage: "faceid") }
                        .toggleStyle(.button)
                        .disabled(model.shotCount > 0 || model.isCapturing)
                        .accessibilityHint("Front camera with Face ID's infrared depth: real scale and shape. Point the screen at the part")
                }
            }
            .buttonStyle(.glass)
            .font(.footnote.weight(.medium))
        }
    }

    private var controls: some View {
        @Bindable var model = model
        return VStack(spacing: 12) {
            Picker("Ring", selection: $model.ring) {
                ForEach(CaptureRing.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            .pickerStyle(.segmented)
            GlassEffectContainer(spacing: 14) {
                HStack(spacing: 14) {
                    VStack(spacing: 10) {
                        Button { model.undoLast() } label: { Image(systemName: "arrow.uturn.backward") }
                            .buttonStyle(.glass).buttonBorderShape(.circle)
                            .disabled(model.shotCount == 0 || model.isCapturing)
                            .accessibilityLabel("Undo the last shot")
                        Toggle(isOn: $model.autoShutterEnabled) { Text("AUTO").font(.caption.bold()) }
                            .toggleStyle(.button).buttonStyle(.glass)
                            .tint(.green)
                            .accessibilityLabel("Automatic shooting")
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
                    .accessibilityLabel("Take photo")
                    .accessibilityHint("The volume buttons also shoot")
                    Spacer()
                    VStack(spacing: 10) {
                        if model.shotCount > 0 {
                            Button { confirmCancel = true } label: { Image(systemName: "xmark") }
                                .buttonStyle(.glass).buttonBorderShape(.circle)
                                .accessibilityLabel("Cancel scan")
                            Button { if model.count(.flipped) == 0 { missingUnderside = true } else { model.finishScan() } } label: { Image(systemName: "checkmark") }
                                .buttonStyle(.glassProminent).buttonBorderShape(.circle)
                                .disabled(model.scanFinished)
                                .accessibilityLabel("Finish")
                        } else {
                            VStack(spacing: 0) {
                                Text("0").font(.title2.monospacedDigit().bold())
                                Text("of \(CaptureModel.sessionTarget.lowerBound)–\(CaptureModel.sessionTarget.upperBound)").font(.caption2)
                            }
                        }
                    }
                    .frame(minWidth: 64)
                }
                .controlSize(.large)
            }
            if model.freeCapture {
                Text(model.autoShutterEnabled
                     ? (model.shotCount == 0 ? "Turn the screen toward the part: the first photo is taken after \(Int(CaptureModel.freeStartDelay)) s, as soon as you're still. "
                        : "") + "Free: move the phone around the part and pause at each view; it shoots on its own (and vibrates) when the view is more than 20° from the others"
                     : "Turn on AUTO and move the phone around the part: with TrueDepth no rings are needed")
                    .font(.caption2).foregroundStyle(.yellow).multilineTextAlignment(.center)
            } else if model.autoShutterEnabled, model.shotCount == 0 {
                Text("Take the first photo by hand; after that it shoots on its own when you're still in a direction without a photo")
                    .font(.caption2).foregroundStyle(.yellow).multilineTextAlignment(.center)
            }
            if model.scanFinished {
                Button { model.startNewScan() } label: { Label("New scan", systemImage: "plus").frame(maxWidth: .infinity) }
                    .buttonStyle(.glassProminent).controlSize(.large)
            }
        }
    }
}

/// Render of the preliminary reconstruction made on the Mac, with the poorly seen areas marked.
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
                            .accessibilityLabel(showCoverage ? "Coverage map of the part" : "The part from the current photos")
                        if coverage != nil {
                            Picker("What to show", selection: $showCoverage) { Text("Part").tag(false); Text("What's missing").tag(true) }.pickerStyle(.segmented)
                        }
                    } footer: {
                        Text(showCoverage || coverage == nil ? "Green: area seen by 3 or more cameras. Red: almost no photos."
                             : "It's a quick draft to see whether something is missing. The good one comes out on the Mac at the end, with all photos at full size.")
                    }
                }
                if let f = model.macFeedback {
                    Section("Status") {
                        if let status = f.status { Text(status) }
                        if let c = f.coverageWellSeen { LabeledContent("Coverage", value: String(format: "%.0f%%", c * 100)) }
                        if let s = f.sizeMillimeters, s.count == 3 {
                            LabeledContent("Size", value: String(format: "%.1f × %.1f × %.1f mm", s[0], s[1], s[2]))
                        }
                    }
                    if !f.hints.isEmpty {
                        Section("What's missing") {
                            ForEach(f.hints, id: \.self) { Label($0, systemImage: "exclamationmark.triangle").foregroundStyle(.yellow) }
                        }
                    }
                    if !f.flaggedShots.isEmpty {
                        Section("Photos the Mac couldn't use") { Text(f.flaggedShots.map { "#\($0)" }.joined(separator: ", ")) }
                    }
                } else {
                    ContentUnavailableView("No preview", systemImage: "cube.transparent",
                                           description: Text("The Mac makes it from 12 photos and repeats it every few more."))
                }
            }
            .navigationTitle("Preview on the Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { CloseButton() }
        }
    }
}

/// Coverage of the current ring (manual mode): 24 yaw sectors; green = already has a photo, white = current direction.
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
                    let hint = model.suggestedRing.flatMap { $0 != model.ring ? " → looks like \($0.displayName)" : nil } ?? ""
                    Text(String(format: "Tilt %.0f°%@", e, hint)).foregroundStyle(hint.isEmpty ? AnyShapeStyle(.secondary) : AnyShapeStyle(.yellow))
                }
                if model.ring == .flipped {
                    Text("Flipped pass: remove the calibration sheet").foregroundStyle(.yellow)
                } else if model.hasTrueDepth, model.useTrueDepth {
                    Text("TrueDepth: the screen faces the part (20–50 cm) and the ring follows the tilt on its own; follow the image on the Mac (Live). Then, on the Mac, add these photos to the part's normal scan").foregroundStyle(.secondary)
                } else if model.hasStereo, model.useStereo {
                    Text("Stereo: the Mac checks the scale with the depth from the two cameras; with the sheet, it measures how accurate it is").foregroundStyle(.secondary)
                } else if !model.hasLiDAR || !model.useLiDAR {
                    Text("No LiDAR: rest the part on the sheet to get the scale").foregroundStyle(.secondary)
                }
            }
            .font(.caption2)
        }
        .padding(12)
        .glassEffect(in: RoundedRectangle(cornerRadius: 22))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(model.ring.displayName) ring: \(model.count(model.ring)) photos, \(covered.count) of \(CaptureModel.sectorsPerRing) directions covered")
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

// MARK: - Settings

struct SettingsView: View {
    @Environment(CaptureModel.self) private var model
    @Binding var sheet: AppSheet?

    var body: some View {
        @Bindable var model = model
        @Bindable var guided = model.guided
        NavigationStack {
            Form {
                Section {
                    Picker("Mode", selection: $model.captureStyle) {
                        Label("Guided", systemImage: "circle.dotted.and.circle").tag(CaptureModel.CaptureStyle.guided)
                        Label("Manual", systemImage: "camera.aperture").tag(CaptureModel.CaptureStyle.manual)
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                    .disabled(model.shotCount > 0)
                } header: {
                    Text("Capture mode")
                } footer: {
                    Text(model.shotCount > 0
                         ? "Finish or cancel the current scan to change modes."
                         : "Guided (recommended): you point at the part, move around it and the app takes the photos on its own at each point of the dome; with ARKit it also measures the scale. Manual: photo by photo at 48 MP or RAW, for difficult parts.")
                }

                if model.captureStyle == .guided {
                    Section {
                        Toggle(isOn: $guided.voiceEnabled) { Label("Voice guide", systemImage: "speaker.wave.2") }
                    } footer: {
                        Text("In the TrueDepth pass the screen faces the part: the voice says whether to move closer, move up or keep going around.")
                    }
                    Section("Layers") {
                        Toggle(isOn: $guided.layers.outline) { Label("Part outline", systemImage: "lasso") }
                        Toggle(isOn: $guided.layers.dome) { Label("Dome of points", systemImage: "circle.dotted") }
                        Toggle(isOn: $guided.layers.radar) { Label("Dome map", systemImage: "scope") }
                        Toggle(isOn: $guided.layers.points) { Label("Part in points", systemImage: "cube.transparent") }
                    }
                    #if targetEnvironment(simulator)
                    if let sim = guided.source as? SimulatedGuidedSource {
                        Section {
                            Toggle("Virtual user", isOn: Binding(get: { sim.autopilot }, set: { sim.autopilot = $0 }))
                        } footer: {
                            Text("In the simulator, a virtual user follows the instructions. Turn it off to move by dragging your finger.")
                        }
                    }
                    #endif
                } else {
                    Section("Camera") {
                        Picker("Profile", selection: $model.captureMode) {
                            Text("HEIF 48 MP").tag(CaptureMode.heif48)
                            if model.cameraConfig?.bayerRAWAvailable == true { Text("RAW 12 MP").tag(CaptureMode.bayerRaw12) }
                        }
                        .disabled(model.shotCount > 0)
                        Toggle("Ring according to tilt", isOn: $model.ringFollowsTilt)
                        if model.hasLiDAR {
                            Toggle("LiDAR depth", isOn: Binding(get: { model.useLiDAR }, set: { v in
                                model.useLiDAR = v
                                Task { await model.reconfigureCamera() }
                            }))
                            .disabled(model.shotCount > 0)
                        }
                    }
                }

                Section {
                    Toggle(isOn: $model.generateMasks) { Label("Cut the part out of the background", systemImage: "person.crop.rectangle") }
                } footer: {
                    Text("Vision separates the part from the background in each photo; the Mac uses those masks to ignore the table and whatever is around.")
                }

                Section {
                    Button { sheet = .sheetWizard } label: {
                        LabeledContent {
                            Text(sheetStatus).foregroundStyle(model.sheetReady ? .green : .secondary)
                        } label: {
                            Label("Calibration sheet", systemImage: "qrcode.viewfinder")
                        }
                    }
                    .foregroundStyle(.primary)
                } footer: {
                    Text("Print the sheet, measure A–B and C–D once and put the part on it when scanning: scale within ±0.2%, on any iPhone.")
                }

                Section { RisersControl() }

                Section("Mac") {
                    NavigationLink { MacLinkForm() } label: {
                        LabeledContent("Link") { Text(macStatus).foregroundStyle(.secondary) }
                    }
                }

                Section {
                    Button { sheet = .guide } label: { Label("User guide", systemImage: "book") }
                } footer: {
                    Text(model.hasLiDAR ? "Your iPhone has LiDAR: the scale comes automatically." : "Your iPhone has no LiDAR: the scale comes from ARKit (±1–2%) and, more precisely, from the calibration sheet.")
                }

                Section {
                    LabeledContent("Version") { Text(AppVersion.current?.text ?? "–").textSelection(.enabled) }
                } footer: {
                    if let notice = model.versionNotice { Label(notice, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { CloseButton() }
        }
    }

    private var sheetStatus: String {
        guard let p = model.sheetProfile, model.sheetReady else { return "Not measured" }
        let d = (p.maxDeviation ?? 0) * 100
        return String(format: "%@ · %.1f%%", model.sheetPaper.displayName, d) + (p.isMeasuredByHand ? "" : " · calculated")
    }

    private var macStatus: String {
        switch model.linkStatus {
        case .off: "Not linked"
        case .searching: "Searching…"
        case .connecting(let n), .connected(let n): n
        case .failed: "Not connected"
        }
    }
}

// MARK: - Mac

/// List of Macs with ReconStudio open.
struct MacList: View {
    @Environment(CaptureModel.self) private var model
    var disabled = false
    var action: (NWBrowser.Result) -> Void

    var body: some View {
        if model.browserResults.isEmpty {
            HStack(spacing: 10) { ProgressView(); Text("Looking for ReconStudio on Wi‑Fi…").foregroundStyle(.secondary) }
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
        TextField("6 digits (shown on the Mac)", text: Binding(
            get: { model.pairingCode },
            set: { model.pairingCode = String($0.filter(\.isNumber).prefix(6)) }))
            .keyboardType(.numberPad)
            .font(.title3.monospacedDigit())
    }
}

/// Live link: the Mac sees the camera, receives each photo instantly and sends back a 3D preview.
struct MacLinkForm: View {
    @Environment(CaptureModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                Toggle("Live link with the Mac", isOn: $model.liveLinkEnabled)
                Text(statusText).font(.footnote).foregroundStyle(.secondary)
            } footer: {
                Text("The Mac sees the camera live, receives each photo as soon as you take it and, at the end, leaves the STL ready. Everything travels encrypted with the code and only over your local network.")
            }
            Section {
                PairingCodeField()
            } header: { Text("ReconStudio code") } footer: {
                Text(model.isPaired(with: model.linkedMacName) ? "They're already paired: the code isn't needed." : "Only the first time: after that, the iPhone and the Mac use their own key.")
            }
            Section("Macs on the network") {
                MacList(disabled: !model.liveLinkEnabled) { model.connectLink(to: $0) }
            }
            if model.linkedMacName != nil {
                Section { Button("Forget this Mac", role: .destructive) { model.forgetMac() } }
            }
        }
        .navigationTitle("Mac")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { model.startBrowsing(forSheet: true) }
        .onDisappear { model.stopBrowsing(forSheet: true) }
    }

    private var statusText: String {
        switch model.linkStatus {
        case .off: "Not linked. Choose a Mac from the list."
        case .searching: "Looking for “\(model.linkedMacName ?? "")”…"
        case .connecting(let name): "Connecting to \(name)…"
        case .connected(let name): "Linked to \(name)"
        case .failed(let reason): reason
        }
    }
}

// MARK: - Sessions and upload

struct SessionsView: View {
    @Environment(CaptureModel.self) private var model
    @State private var sessions: [(SessionFolder, SessionManifest)] = []
    /// "No scans yet" is not shown until the disk has been read (otherwise it flickers on opening).
    @State private var loaded = false
    @State private var selection = Set<URL>()
    @State private var editMode = EditMode.inactive
    /// Scans to delete, waiting for confirmation.
    @State private var toDelete: [SessionFolder] = []

    var body: some View {
        NavigationStack {
            List(selection: $selection) {
                if !loaded {
                    ProgressView()
                } else if sessions.isEmpty {
                    ContentUnavailableView("No scans yet", systemImage: "cube.transparent",
                                           description: Text("Scans appear here so you can send them to the Mac or share them."))
                }
                ForEach(sessions, id: \.0.root) { folder, manifest in
                    NavigationLink {
                        SendView(folder: folder, manifest: manifest) { reload() }
                    } label: {
                        SessionRow(manifest: manifest, isCurrent: folder == model.folder)
                    }
                    .swipeActions {
                        Button("Delete", systemImage: "trash", role: .destructive) { toDelete = [folder] }
                    }
                    .contextMenu {
                        Button("Delete", systemImage: "trash", role: .destructive) { toDelete = [folder] }
                    }
                }
            }
            .environment(\.editMode, $editMode)
            .navigationTitle("Scans")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !sessions.isEmpty {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(editMode.isEditing ? "OK" : "Select") {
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
                            // With text: in the bottom bar an icon alone does not say how many are going to be deleted.
                            Text(selection.isEmpty ? "Delete" : "Delete \(selection.count)")
                        }
                        .disabled(selection.isEmpty)
                    }
                }
            }
            .confirmationDialog(deleteTitle, isPresented: Binding(get: { !toDelete.isEmpty }, set: { if !$0 { toDelete = [] } }),
                                titleVisibility: .visible) {
                Button(toDelete.count == 1 ? "Delete scan" : "Delete \(toDelete.count) scans", role: .destructive) {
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
            return "Delete \(toDelete.count) scans from the iPhone?"
        }
        return "Delete “\(name)” from the iPhone?"
    }

    private var deleteMessage: String {
        var text = "The photos are deleted from the iPhone for good. The copy on the Mac, if any, isn't touched."
        if toDelete.contains(where: model.isPendingUpload) {
            text += " Careful: it hasn't finished uploading to the Mac yet; whatever is missing will be lost."
        }
        if toDelete.contains(where: { $0 == model.folder }) {
            text += " Includes the open scan: it will be closed."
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
                        Text("In progress").font(.caption2.bold())
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(.tint.opacity(0.2), in: .capsule)
                    }
                }
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var detail: String {
        var parts = ["\(manifest.shots.count) photos"]
        if manifest.guided != nil { parts.append("guided") }
        if manifest.hasDepth { parts.append("LiDAR") }
        if manifest.captureFinishedAt != nil { parts.append("finished") }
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
                    Button("Mark the scan as finished", systemImage: "checkmark.circle") { closed = model.finishOrphan(folder) }
                } footer: {
                    Text("The app was closed before you tapped “Finish”. Its \(manifest.shots.count) photos are fine: once you mark it as finished, the Mac processes it as soon as it has it.")
                }
            }
            Section("ReconStudio code") { PairingCodeField() }
            Section("Send to") {
                MacList(disabled: model.isSending) { model.send(folder, to: $0) }
            }
            if model.isSending || model.sendStatus != nil {
                Section("Transfer") {
                    if let p = model.sendProgress {
                        ProgressView(value: p.fraction)
                        Text("\(ByteCountFormatter.string(fromByteCount: p.bytesSent, countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: p.totalBytes, countStyle: .file))")
                            .font(.caption)
                    }
                    if let s = model.sendStatus { Text(s) }
                    if model.isSending { Button("Cancel upload", role: .destructive) { model.cancelSend() } }
                }
            }
            Section {
                ShareLink(item: folder.root) { Label("Share folder (AirDrop)", systemImage: "square.and.arrow.up") }
            } footer: {
                Text("It's also in Files › On My iPhone › scanIT › Sessions.")
            }
            Section {
                Button("Delete scan", systemImage: "trash", role: .destructive) { confirmDelete = true }
            }
        }
        .confirmationDialog("Delete “\(manifest.name)” from the iPhone?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete scan", role: .destructive) {
                model.delete(folder)
                onDeleted()
                dismiss()
            }
        } message: {
            Text("The photos are deleted from the iPhone for good. The copy on the Mac, if any, isn't touched."
                 + (model.isPendingUpload(folder) ? " Careful: it hasn't finished uploading to the Mac yet; whatever is missing will be lost." : ""))
        }
        .navigationTitle(manifest.name)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { model.startBrowsing(forSheet: true) }
        .onDisappear { model.stopBrowsing(forSheet: true) }
    }
}
