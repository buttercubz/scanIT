import AVFoundation
import Network
import ScanCore
import SwiftUI

@main
struct CaptureApp: App {
    @State private var model = CaptureModel()

    var body: some Scene {
        WindowGroup {
            CaptureView()
                .environment(model)
                .task { await model.start() }
                .preferredColorScheme(.dark)
        }
    }
}

// MARK: - Vista previa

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

// MARK: - Captura

struct CaptureView: View {
    @Environment(CaptureModel.self) private var model
    @State private var showSessions = false
    @State private var showMac = false
    @State private var showMacPreview = false

    var body: some View {
        @Bindable var model = model
        ZStack {
            Color.black.ignoresSafeArea()
            if let session = model.camera.captureSession {
                CameraPreview(session: session) { point in
                    if !model.isLocked { model.camera.focus(at: point) }
                }
                .ignoresSafeArea()
            } else if let image = model.simulatedPreview {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .scaledToFit()
                    .ignoresSafeArea()
            }

            VStack(spacing: 10) {
                topBar
                Spacer()
                if let message = model.message {
                    Text(message)
                        .font(.callout.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(model.messageIsWarning ? Color.red.opacity(0.85) : Color.black.opacity(0.6), in: Capsule())
                        .foregroundStyle(.white)
                }
                MacFeedbackStrip(showPreview: $showMacPreview)
                CoverageHUD()
                controls
            }
            .padding()
        }
        .sheet(isPresented: $showSessions) { SessionsView().environment(model) }
        .sheet(isPresented: $showMac) { MacLinkView().environment(model) }
        .sheet(isPresented: $showMacPreview) { MacPreviewView().environment(model) }
        .alert("Cámara", isPresented: Binding(get: { model.cameraError != nil }, set: { if !$0 { model.cameraError = nil } })) {
            Button("OK") {}
        } message: { Text(model.cameraError ?? "") }
    }

    private var linkTint: Color {
        switch model.linkStatus {
        case .connected: .green
        case .connecting, .searching: .yellow
        case .failed: .red
        case .off: .gray
        }
    }

    private var topBar: some View {
        @Bindable var model = model
        return VStack(spacing: 8) {
            HStack {
                Picker("Perfil", selection: $model.captureMode) {
                    Text("HEIF 48 MP").tag(CaptureMode.heif48)
                    if model.cameraConfig?.bayerRAWAvailable == true { Text("RAW 12 MP").tag(CaptureMode.bayerRaw12) }
                }
                .pickerStyle(.segmented)
                .disabled(model.shotCount > 0)
                Button { showMac = true } label: {
                    Image(systemName: model.linkStatus == .off ? "desktopcomputer" : "desktopcomputer.and.arrow.down")
                }
                .buttonStyle(.borderedProminent)
                .tint(linkTint)
                .accessibilityLabel("Enlace con el Mac")
                Button { showSessions = true } label: { Image(systemName: "tray.and.arrow.up.fill") }
                    .buttonStyle(.borderedProminent)
                    .accessibilityLabel("Sesiones")
            }
            HStack(spacing: 8) {
                Button {
                    if model.isLocked { model.unlockOptics() } else { Task { await model.lockOptics() } }
                } label: {
                    Label(model.isLocked ? "Óptica bloqueada" : "Toca la pieza y bloquea",
                          systemImage: model.isLocked ? "lock.fill" : "lock.open")
                }
                .buttonStyle(.bordered)
                .tint(model.isLocked ? .green : .yellow)
                .disabled(model.shotCount > 0 && model.isLocked)

                if model.hasLiDAR {
                    Toggle(isOn: Binding(get: { model.useLiDAR }, set: { v in
                        model.useLiDAR = v
                        Task { await model.reconfigureCamera() }
                    })) { Label("LiDAR", systemImage: "dot.radiowaves.left.and.right") }
                        .toggleStyle(.button)
                        .disabled(model.shotCount > 0 || model.isCapturing)
                }
                Toggle(isOn: $model.generateMasks) { Label("Máscaras", systemImage: "person.crop.rectangle") }
                    .toggleStyle(.button)
            }
            .font(.caption)
            if let s = model.depthStrategy {
                Text(s == .perPhoto ? "Modo combinado: cada foto lleva profundidad LiDAR"
                     : "Modo combinado alterno: 1 de cada \(model.alternatingEvery) tomas lleva LiDAR (a menor resolución)")
                    .font(.caption2).foregroundStyle(.white.opacity(0.85))
            }
        }
    }

    private var controls: some View {
        @Bindable var model = model
        return VStack(spacing: 10) {
            Picker("Anillo", selection: $model.ring) {
                ForEach(CaptureRing.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            .pickerStyle(.segmented)
            HStack {
                Button { model.undoLast() } label: { Image(systemName: "arrow.uturn.backward.circle.fill").font(.title) }
                    .disabled(model.shotCount == 0 || model.isCapturing)
                    .accessibilityLabel("Deshacer la última toma")
                Toggle(isOn: $model.autoShutterEnabled) { Text("AUTO").font(.caption.bold()) }
                    .toggleStyle(.button)
                    .tint(.green)
                    .accessibilityLabel("Disparo automático")
                Spacer()
                Button {
                    Task { await model.capture() }
                } label: {
                    ZStack {
                        Circle().fill(.white).frame(width: 74, height: 74)
                        Circle().stroke(.black.opacity(0.4), lineWidth: 2).frame(width: 64, height: 64)
                        if model.autoShutterEnabled {
                            Circle().trim(from: 0, to: model.autoShutterProgress)
                                .stroke(.green, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                                .frame(width: 84, height: 84)
                        }
                        if model.isCapturing { ProgressView().tint(.black) }
                        if model.nextShotNeedsDepth {
                            Image(systemName: "dot.radiowaves.left.and.right").foregroundStyle(.blue)
                        }
                    }
                }
                .disabled(model.isCapturing || model.cameraConfig == nil)
                .accessibilityLabel("Disparar")
                Spacer()
                VStack {
                    Text("\(model.shotCount)").font(.title2.monospacedDigit().bold())
                    Text("de \(CaptureModel.sessionTarget.lowerBound)–\(CaptureModel.sessionTarget.upperBound)").font(.caption2)
                }
                .foregroundStyle(.white)
                .frame(minWidth: 84)
            }
            if model.autoShutterEnabled, model.shotCount == 0 {
                Text("Haz la primera foto a mano; después dispara sola cuando estés quieto en una dirección sin foto")
                    .font(.caption2).foregroundStyle(.yellow).multilineTextAlignment(.center)
            }
        }
    }
}

/// Lo que el Mac va diciendo durante la captura: fotos recibidas, vista previa 3D y qué falta.
struct MacFeedbackStrip: View {
    @Environment(CaptureModel.self) private var model
    @Binding var showPreview: Bool

    var body: some View {
        if case .connected(let name) = model.linkStatus {
            HStack(spacing: 10) {
                if let image = model.macImage {
                    Button { showPreview = true } label: {
                        Image(uiImage: image).resizable().scaledToFill()
                            .frame(width: 54, height: 54).clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .accessibilityLabel("Ver la vista previa 3D del Mac")
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Image(systemName: "desktopcomputer")
                        Text(summary(name)).lineLimit(1)
                    }
                    .font(.caption.weight(.semibold))
                    if let progress = model.macFeedback?.previewProgress {
                        ProgressView(value: progress).tint(.green)
                    }
                    if let hint = model.macFeedback?.hints.first {
                        Text(hint).font(.caption2).foregroundStyle(.yellow).lineLimit(2)
                    } else if let status = model.macFeedback?.status {
                        Text(status).font(.caption2).foregroundStyle(.white.opacity(0.8)).lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
            }
            .foregroundStyle(.white)
            .padding(8)
            .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private func summary(_ name: String) -> String {
        guard let f = model.macFeedback else {
            return model.shotCount == 0 ? "\(name): en vivo" : "\(name): enviando…"
        }
        var parts = ["\(f.receivedShots)/\(model.shotCount) fotos en el Mac"]
        if let c = f.coverageWellSeen { parts.append(String(format: "cobertura %.0f %%", c * 100)) }
        if let s = f.sizeMillimeters, s.count == 3 { parts.append(String(format: "%.0f×%.0f×%.0f mm", s[0], s[1], s[2])) }
        if model.pendingUploads > 0 { parts.append("\(model.pendingUploads) por subir") }
        return parts.joined(separator: " · ")
    }
}

/// Render de la reconstrucción previa hecha en el Mac, con las zonas poco vistas marcadas.
struct MacPreviewView: View {
    @Environment(CaptureModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let image = model.macImage {
                        Image(uiImage: image).resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: 12))
                        Text("Verde: zona vista por 3 cámaras o más. Rojo: casi sin fotos.").font(.caption).foregroundStyle(.secondary)
                    }
                    if let f = model.macFeedback {
                        if let status = f.status { Text(status).font(.callout) }
                        ForEach(f.hints, id: \.self) { hint in
                            Label(hint, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                        }
                        if !f.flaggedShots.isEmpty {
                            Text("Fotos que el Mac no pudo usar: \(f.flaggedShots.map { "#\($0)" }.joined(separator: ", "))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .padding()
            }
            .navigationTitle("Vista previa en el Mac")
            .toolbar { Button("Cerrar") { dismiss() } }
        }
    }
}

/// Cobertura del anillo actual: 24 sectores de guiñada; verde = ya hay foto, blanco = dirección actual.
struct CoverageHUD: View {
    @Environment(CaptureModel.self) private var model

    var body: some View {
        let covered = model.coveredSectors(model.ring)
        let current = model.currentSector
        HStack(alignment: .center, spacing: 16) {
            ZStack {
                ForEach(0..<CaptureModel.sectorsPerRing, id: \.self) { i in
                    SectorShape(index: i, count: CaptureModel.sectorsPerRing)
                        .fill(i == current ? Color.white : covered.contains(i) ? Color.green : Color.white.opacity(0.15))
                }
                Text("\(model.count(model.ring))").font(.caption.bold()).foregroundStyle(.white)
            }
            .frame(width: 86, height: 86)

            VStack(alignment: .leading, spacing: 4) {
                ForEach([CaptureRing.low, .mid, .high, .flipped], id: \.self) { r in
                    HStack {
                        Text(r.displayName).frame(width: 70, alignment: .leading)
                        ProgressView(value: Double(min(model.count(r), CaptureModel.ringTargets[r] ?? 40)),
                                     total: Double(CaptureModel.ringTargets[r] ?? 40))
                            .tint(r == model.ring ? .green : .gray)
                        Text("\(model.count(r))").monospacedDigit().frame(width: 28, alignment: .trailing)
                    }
                }
                if let e = model.live?.elevationDegrees {
                    let hint = model.suggestedRing.flatMap { $0 != model.ring ? " → parece \($0.displayName)" : nil } ?? ""
                    Text(String(format: "Inclinación %.0f°%@", e, hint)).foregroundStyle(hint.isEmpty ? .white : .yellow)
                }
                Text("Solapamiento ≥ 70 % entre tomas · luz difusa · sin reflejos").foregroundStyle(.white.opacity(0.7))
                if model.ring == .flipped {
                    Text("Pasada volteada: retira la hoja de calibración (ya no está fija respecto a la pieza)")
                        .foregroundStyle(.yellow)
                } else if !model.hasLiDAR || !model.useLiDAR {
                    Text("Sin LiDAR: apoya la pieza en la hoja de calibración para tener escala en mm")
                        .foregroundStyle(.white.opacity(0.7))
                }
            }
            .font(.caption2)
            .foregroundStyle(.white)
        }
        .padding(10)
        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 14))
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

// MARK: - Mac

/// Lista de Macs con ReconStudio abierto.
struct MacList: View {
    @Environment(CaptureModel.self) private var model
    var disabled = false
    var action: (NWBrowser.Result) -> Void

    var body: some View {
        if model.browserResults.isEmpty {
            HStack { ProgressView(); Text("Buscando ReconStudio en la Wi‑Fi…") }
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
            .disabled(disabled || model.pairingCode.count != 6)
        }
    }
}

struct PairingCodeField: View {
    @Environment(CaptureModel.self) private var model

    var body: some View {
        @Bindable var model = model
        TextField("6 dígitos (se muestra en el Mac)", text: Binding(
            get: { model.pairingCode },
            set: { model.pairingCode = String($0.filter(\.isNumber).prefix(6)) }))
            .keyboardType(.numberPad)
            .font(.title3.monospacedDigit())
    }
}

/// Enlace en vivo: el Mac ve la cámara, recibe cada foto al momento y devuelve una vista previa 3D.
struct MacLinkView: View {
    @Environment(CaptureModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            Form {
                Section {
                    Toggle("Enlace en vivo con el Mac", isOn: $model.liveLinkEnabled)
                    Text(statusText).font(.caption).foregroundStyle(.secondary)
                } footer: {
                    Text("El Mac ve la cámara en directo, recibe cada foto en cuanto la haces y, cada pocas fotos, reconstruye una vista previa 3D para decirte qué zonas faltan. Todo viaja cifrado con el código y solo por tu red local.")
                }
                Section("Código de ReconStudio") { PairingCodeField() }
                Section("Macs en la red (Wi‑Fi)") {
                    MacList(disabled: !model.liveLinkEnabled) { model.connectLink(to: $0) }
                }
                if model.linkedMacName != nil {
                    Section {
                        Button("Olvidar este Mac", role: .destructive) { model.forgetMac() }
                    }
                }
            }
            .navigationTitle("Mac")
            .toolbar { Button("Cerrar") { dismiss() } }
            .onAppear { model.startBrowsing(forSheet: true) }
            .onDisappear { model.stopBrowsing(forSheet: true) }
        }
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
    @Environment(\.dismiss) private var dismiss
    @State private var sessions: [(SessionFolder, SessionManifest)] = []

    var body: some View {
        NavigationStack {
            List {
                if model.folder != nil {
                    Section {
                        Button("Terminar sesión actual", role: .destructive) {
                            model.closeSession()
                            sessions = model.savedSessions()
                        }
                    }
                }
                Section("Sesiones en el iPhone") {
                    if sessions.isEmpty { Text("Aún no hay sesiones").foregroundStyle(.secondary) }
                    ForEach(sessions, id: \.0.root) { folder, manifest in
                        NavigationLink {
                            SendView(folder: folder, manifest: manifest)
                        } label: {
                            VStack(alignment: .leading) {
                                Text(manifest.name).font(.headline)
                                Text("\(manifest.shots.count) fotos · \(manifest.captureMode.displayName)\(manifest.hasDepth ? " + LiDAR" : "")")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .swipeActions { Button("Borrar", role: .destructive) { model.delete(folder); sessions = model.savedSessions() } }
                    }
                }
            }
            .navigationTitle("Enviar al Mac")
            .toolbar { Button("Cerrar") { dismiss() } }
            .onAppear { sessions = model.savedSessions() }
        }
    }
}

struct SendView: View {
    @Environment(CaptureModel.self) private var model
    let folder: SessionFolder
    let manifest: SessionManifest

    var body: some View {
        Form {
            Section("Código de ReconStudio") { PairingCodeField() }
            Section("Macs en la red (Wi‑Fi)") {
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
            Section("Plan B") {
                ShareLink(item: folder.root) { Label("Compartir carpeta (AirDrop)", systemImage: "square.and.arrow.up") }
                Text("También está en Archivos › En mi iPhone › scanIT › Sessions.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .navigationTitle(manifest.name)
        .onAppear { model.startBrowsing(forSheet: true) }
        .onDisappear { model.stopBrowsing(forSheet: true) }
    }
}
