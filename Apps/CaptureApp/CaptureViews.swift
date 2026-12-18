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

    var body: some View {
        @Bindable var model = model
        ZStack {
            Color.black.ignoresSafeArea()
            CameraPreview(session: model.camera.session) { point in
                if !model.isLocked { model.camera.focus(at: point) }
            }
            .ignoresSafeArea()

            VStack(spacing: 10) {
                topBar
                Spacer()
                if let message = model.message {
                    Text(message)
                        .font(.callout.weight(.semibold))
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(model.messageIsWarning ? Color.red.opacity(0.85) : Color.black.opacity(0.6), in: Capsule())
                        .foregroundStyle(.white)
                }
                CoverageHUD()
                controls
            }
            .padding()
        }
        .sheet(isPresented: $showSessions) { SessionsView().environment(model) }
        .alert("Cámara", isPresented: Binding(get: { model.cameraError != nil }, set: { if !$0 { model.cameraError = nil } })) {
            Button("OK") {}
        } message: { Text(model.cameraError ?? "") }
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
                Button { showSessions = true } label: { Image(systemName: "tray.and.arrow.up.fill") }
                    .buttonStyle(.borderedProminent)
            }
            HStack(spacing: 8) {
                Button {
                    if model.isLocked {
                        model.camera.unlockOptics()
                        model.isLocked = false
                    } else {
                        Task { await model.lockOptics() }
                    }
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
                        .disabled(model.shotCount > 0)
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
                    .disabled(model.shotCount == 0)
                Spacer()
                Button {
                    Task { await model.capture() }
                } label: {
                    ZStack {
                        Circle().fill(.white).frame(width: 74, height: 74)
                        Circle().stroke(.black.opacity(0.4), lineWidth: 2).frame(width: 64, height: 64)
                        if model.isCapturing { ProgressView().tint(.black) }
                        if model.nextShotNeedsDepth {
                            Image(systemName: "dot.radiowaves.left.and.right").foregroundStyle(.blue)
                        }
                    }
                }
                .disabled(model.isCapturing)
                Spacer()
                VStack {
                    Text("\(model.shotCount)").font(.title2.monospacedDigit().bold())
                    Text("de \(CaptureModel.sessionTarget.lowerBound)–\(CaptureModel.sessionTarget.upperBound)").font(.caption2)
                }
                .foregroundStyle(.white)
            }
        }
    }
}

/// Cobertura del anillo actual: 24 sectores de guiñada; verde = ya hay foto, blanco = dirección actual.
struct CoverageHUD: View {
    @Environment(CaptureModel.self) private var model

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            ZStack {
                ForEach(0..<CaptureModel.sectorsPerRing, id: \.self) { i in
                    let covered = model.coveredSectors(model.ring).contains(i)
                    SectorShape(index: i, count: CaptureModel.sectorsPerRing)
                        .fill(i == model.currentSector ? Color.white : covered ? Color.green : Color.white.opacity(0.15))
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
        @Bindable var model = model
        Form {
            Section("Código de ReconStudio") {
                TextField("6 dígitos (se muestra en el Mac)", text: $model.pairingCode)
                    .keyboardType(.numberPad)
                    .font(.title3.monospacedDigit())
            }
            Section("Macs en la red (Wi‑Fi)") {
                if model.browserResults.isEmpty {
                    HStack { ProgressView(); Text("Buscando ReconStudio…") }
                }
                ForEach(model.browserResults, id: \.self) { result in
                    Button {
                        Task { await model.send(folder, to: result) }
                    } label: {
                        Label(CaptureModel.name(of: result), systemImage: "desktopcomputer")
                    }
                    .disabled(model.isSending || model.pairingCode.count != 6)
                }
            }
            if model.isSending || model.sendStatus != nil {
                Section("Transferencia") {
                    if let p = model.sendProgress {
                        ProgressView(value: p.fraction)
                        Text("\(ByteCountFormatter.string(fromByteCount: p.bytesSent, countStyle: .file)) de \(ByteCountFormatter.string(fromByteCount: p.totalBytes, countStyle: .file))")
                            .font(.caption)
                    }
                    if let s = model.sendStatus { Text(s) }
                }
            }
            Section("Plan B") {
                ShareLink(item: folder.root) { Label("Compartir carpeta (AirDrop)", systemImage: "square.and.arrow.up") }
                Text("También está en Archivos › En mi iPhone › scanIT › Sessions.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .navigationTitle(manifest.name)
        .onAppear { model.startBrowsing() }
        .onDisappear { model.stopBrowsing() }
    }
}
