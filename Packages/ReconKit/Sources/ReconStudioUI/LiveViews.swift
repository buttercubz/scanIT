import AppKit
import ReconEngine
import RealityKit
import ScanCore
import SwiftUI

/// Captura en vivo: lo que ve la cámara del iPhone, qué anillos lleva cubiertos y, cada pocas fotos, una vista previa
/// 3D reconstruida en el Mac con las zonas que aún han visto pocas cámaras.
struct LiveCaptureView: View {
    @Environment(StudioModel.self) private var model

    var body: some View {
        if let live = model.live {
            HSplitView {
                camera(live)
                    .frame(minWidth: 360, idealWidth: 460)
                preview(live)
                    .frame(minWidth: 420)
            }
            .navigationTitle("En vivo · \(live.deviceName)")
            .navigationSubtitle(live.state?.sessionName ?? (live.isConnected ? "Esperando la primera foto" : "Captura terminada"))
            .toolbar {
                ToolbarItem {
                    Button("Abrir sesión") { model.openLiveSession() }
                        .disabled(live.sessionRoot == nil)
                        .help("Abre la sesión capturada para revisarla y reconstruirla en calidad final")
                }
                ToolbarItem { Button("Cerrar") { model.dismissLive() } }
            }
        }
    }

    // MARK: Cámara

    private func camera(_ live: StudioModel.LiveCapture) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 10).fill(.black)
                if let preview = live.preview {
                    Image(decorative: preview, scale: 1).resizable().scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: live.isConnected ? "iphone.radiowaves.left.and.right" : "iphone.slash").font(.largeTitle)
                        Text(live.isConnected ? "Esperando la cámara del iPhone…" : "El iPhone cerró el enlace")
                    }
                    .foregroundStyle(.white.opacity(0.7))
                }
            }
            .overlay(alignment: .bottomLeading) {
                if let message = live.state?.message {
                    Text(message)
                        .font(.callout.weight(.semibold))
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(live.state?.messageIsWarning == true ? Color.red.opacity(0.85) : Color.black.opacity(0.6), in: Capsule())
                        .foregroundStyle(.white)
                        .padding(10)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if let state = live.state {
                HStack(alignment: .center, spacing: 16) {
                    LiveRingsView(state: state)
                        .frame(width: 130, height: 130)
                    Grid(alignment: .leading, verticalSpacing: 4) {
                        GridRow { Text("Fotos"); Text("\(state.shotCount)").bold() }
                        GridRow { Text("Anillo"); Text(state.ring.displayName) }
                        GridRow { Text("Óptica"); Text(state.opticsLocked ? "bloqueada" : "sin bloquear").foregroundStyle(state.opticsLocked ? .green : .orange) }
                        GridRow {
                            Text("Perfil")
                            Text(state.captureMode.displayName + (state.depthStrategy.map { $0 == .perPhoto ? " + LiDAR" : " + LiDAR alterno" } ?? ""))
                        }
                        if state.autoShutter { GridRow { Text("Disparo"); Text("automático") } }
                        if let e = state.elevationDegrees { GridRow { Text("Inclinación"); Text(String(format: "%.0f°", e)) } }
                        if state.pendingUploads > 0 { GridRow { Text("Por subir"); Text("\(state.pendingUploads) archivos").foregroundStyle(.orange) } }
                    }
                    .font(.callout)
                    Spacer(minLength: 0)
                }
            }
        }
        .padding()
    }

    // MARK: Vista previa 3D

    private func preview(_ live: StudioModel.LiveCapture) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Vista previa 3D").font(.title3.bold())
                    Spacer()
                    if live.previewRunning { ProgressView().controlSize(.small) }
                    Button("Actualizar ahora") { model.refreshLivePreview() }
                        .disabled(live.previewRunning || !live.isConnected || live.sessionRoot == nil)
                }
                if let feedback = live.feedback {
                    if let progress = feedback.previewProgress { ProgressView(value: progress) }
                    if let status = feedback.status { Text(status).foregroundStyle(.secondary) }
                    HStack(spacing: 18) {
                        metric("En el Mac", "\(feedback.receivedShots) fotos")
                        if let c = feedback.coverageWellSeen { metric("Cobertura", String(format: "%.0f %%", c * 100)) }
                        if let s = feedback.sizeMillimeters, s.count == 3 {
                            metric("Tamaño aprox.", String(format: "%.0f × %.0f × %.0f mm", s[0], s[1], s[2]))
                        }
                        if let t = live.previewTriangles { metric("Malla", "\(t / 1000)k triángulos") }
                    }
                } else {
                    Text("En cuanto lleguen 12 fotos, el Mac reconstruye un modelo rápido y marca las zonas que faltan. Se rehace solo cada pocas fotos.")
                        .foregroundStyle(.secondary)
                }

                if let root = live.sessionRoot, live.previewModelStamp != nil {
                    LivePreviewModel(root: root, stamp: live.previewModelStamp)
                        .frame(height: 300)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                if let coverage = live.coverage {
                    Image(decorative: coverage, scale: 1).resizable().scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .frame(maxHeight: 320)
                    Text("Verde: zona vista por 3 cámaras o más · naranja: pocas · rojo: ninguna. El iPhone recibe esta misma imagen.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                if let hints = live.feedback?.hints, !hints.isEmpty {
                    GroupBox("Qué falta") {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(hints, id: \.self) { hint in
                                Label(hint, systemImage: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                    .symbolRenderingMode(.multicolor)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                if let flagged = live.feedback?.flaggedShots, !flagged.isEmpty {
                    Text("Fotos sin alinear: " + flagged.prefix(20).map { "#\($0)" }.joined(separator: ", "))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding()
        }
    }

    private func metric(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.callout.weight(.semibold)).monospacedDigit()
        }
    }
}

/// Anillos de captura vistos desde arriba: bajo (interior), 45° y superior (exterior). Verde = sector con foto;
/// blanco = hacia dónde apunta ahora el iPhone.
struct LiveRingsView: View {
    let state: LiveCaptureState
    private let rings: [CaptureRing] = [.low, .mid, .high]

    var body: some View {
        Canvas { context, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let outer = min(size.width, size.height) / 2
            let count = max(1, state.sectorsPerRing)
            let step = 2 * Double.pi / Double(count)
            for (level, ring) in rings.enumerated() {
                let r1 = outer * (0.34 + 0.22 * Double(level)), r0 = r1 - outer * 0.18
                let covered = Set(state.coveredSectors[ring.rawValue] ?? [])
                for i in 0..<count {
                    let a0 = Double(i) * step - .pi / 2 + 0.03, a1 = a0 + step - 0.06
                    var path = Path()
                    path.addArc(center: center, radius: r1, startAngle: .radians(a0), endAngle: .radians(a1), clockwise: false)
                    path.addArc(center: center, radius: r0, startAngle: .radians(a1), endAngle: .radians(a0), clockwise: true)
                    path.closeSubpath()
                    let isCurrent = ring == state.ring && i == state.currentSector
                    context.fill(path, with: .color(isCurrent ? .white : covered.contains(i) ? .green : .gray.opacity(ring == state.ring ? 0.35 : 0.18)))
                }
            }
        }
        .overlay { Text("\(state.shotCount)").font(.title3.monospacedDigit().bold()) }
        .help("Anillos bajo (interior), 45° y superior (exterior)")
    }
}

/// Modelo de la vista previa en el visor orbital (se recarga cada vez que el Mac termina una pasada).
struct LivePreviewModel: View {
    let root: URL
    let stamp: Date?
    @ViewState private var loaded: LoadedModel?
    @ViewState private var entity: ModelEntityBox?

    var body: some View {
        ZStack {
            if let loaded {
                ModelViewer(model: loaded, entity: entity?.entity, markers: []) { _ in }
            } else {
                Rectangle().fill(.quaternary)
                ProgressView()
            }
        }
        .task(id: stamp) {
            let folder = SessionFolder(root: root)
            guard let url = ReconOutputs.objURL(in: LivePreview.outputDirectory(folder)),
                  let model = try? await MeshEntityBuilder.load(url),
                  let built = try? await MeshEntityBuilder.entity(for: model), !Task.isCancelled else { return }
            loaded = model
            entity = ModelEntityBox(entity: built)
        }
    }
}
