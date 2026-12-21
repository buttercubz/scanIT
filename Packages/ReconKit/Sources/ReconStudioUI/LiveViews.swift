import AppKit
import ReconEngine
import RealityKit
import ScanCore
import SwiftUI

/// Live capture: what the iPhone camera sees, how much of the dome (or of the rings) is covered and, every few photos, a 3D
/// preview reconstructed on the Mac with the areas that few cameras have seen so far.
struct LiveCaptureView: View {
    @Environment(StudioModel.self) private var model
    @ViewState private var pane = Pane.camera

    enum Pane: String, CaseIterable { case camera = "Camera", preview = "3D preview" }

    /// Below this width, camera and preview don't fit together: one is shown with a picker at the top.
    static let twoColumnWidth: CGFloat = 660

    var body: some View {
        if let live = model.live {
            GeometryReader { geo in
                if geo.size.width >= Self.twoColumnWidth {
                    HStack(spacing: 16) {
                        camera(live)
                            .frame(minWidth: 270, idealWidth: 440, maxWidth: 560)
                        preview(live)
                            .frame(minWidth: 330, maxWidth: .infinity)
                    }
                    .padding(16)
                } else {
                    VStack(spacing: 12) {
                        Picker("View", selection: $pane) {
                            ForEach(Pane.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        switch pane {
                        case .camera: camera(live)
                        case .preview: preview(live)
                        }
                    }
                    .padding(16)
                }
            }
            .navigationTitle(live.deviceName)
            .navigationSubtitle(live.state?.sessionName ?? (live.isConnected ? "Waiting for the first photo" : "Capture finished"))
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button { model.openLiveSession() } label: { Label("Open scan", systemImage: "arrow.up.forward.square") }
                        .buttonStyle(.glassProminent)
                        .disabled(live.sessionRoot == nil)
                        .help("Opens the scan to review it in final quality")
                }
                ToolbarItem { Button { model.dismissLive() } label: { Label("Close", systemImage: "xmark") } }
            }
        }
    }

    // MARK: Camera

    private func camera(_ live: StudioModel.LiveCapture) -> some View {
        VStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 20, style: .continuous).fill(.black)
                if let preview = model.livePreviewImage {
                    Image(decorative: preview, scale: 1).resizable().scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: live.isConnected ? "iphone.radiowaves.left.and.right" : "iphone.slash").font(.system(size: 40))
                        Text(live.isConnected ? "Waiting for the iPhone camera…" : "The iPhone closed the link")
                    }
                    .foregroundStyle(.white.opacity(0.7))
                }
            }
            .overlay(alignment: .bottom) {
                if let message = live.state?.message {
                    Text(message)
                        .font(.callout.weight(.semibold))
                        .padding(.horizontal, 14).padding(.vertical, 7)
                        .glassEffect(live.state?.messageIsWarning == true ? .regular.tint(.red) : .regular, in: .capsule)
                        .padding(12)
                }
            }
            .frame(maxHeight: .infinity)

            if let state = live.state {
                HStack(alignment: .center, spacing: 18) {
                    if let captured = state.domeCaptured {
                        DomeRadarView(flipped: state.domeFlipped == true, captured: Set(captured), shots: state.shotCount)
                            .frame(width: 128, height: 128)
                    } else {
                        LiveRingsView(state: state).frame(width: 128, height: 128)
                    }
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 5) {
                        GridRow { Text("Photos").foregroundStyle(.secondary); Text("\(state.shotCount)").fontWeight(.semibold) }
                        if let captured = state.domeCaptured {
                            let total = CaptureDome.standard(flipped: state.domeFlipped == true).targets.count
                            GridRow { Text("Dome").foregroundStyle(.secondary); Text("\(captured.count) of \(total)\(state.domeFlipped == true ? " · flipped" : "")") }
                        } else {
                            GridRow { Text("Ring").foregroundStyle(.secondary); Text(state.ring.displayName) }
                        }
                        GridRow {
                            Text("Optics").foregroundStyle(.secondary)
                            Text(state.opticsLocked ? "locked" : "unlocked").foregroundStyle(state.opticsLocked ? .green : .orange)
                        }
                        if let e = state.elevationDegrees { GridRow { Text("Tilt").foregroundStyle(.secondary); Text(String(format: "%.0f°", e)) } }
                        if state.pendingUploads > 0 {
                            GridRow { Text("To upload").foregroundStyle(.secondary); Text("\(state.pendingUploads) files").foregroundStyle(.orange) }
                        }
                    }
                    .font(.callout.monospacedDigit())
                    Spacer(minLength: 0)
                }
                .padding(14)
                .glassEffect(.regular, in: .rect(cornerRadius: 20))
            }
        }
    }

    // MARK: 3D preview

    private func preview(_ live: StudioModel.LiveCapture) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Label("3D preview", systemImage: "cube.transparent").font(.title3.weight(.semibold))
                    Spacer()
                    if live.previewRunning { ProgressView().controlSize(.small) }
                    Button { model.refreshLivePreview() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                        .buttonStyle(.glass)
                        .disabled(live.previewRunning || !live.isConnected || live.sessionRoot == nil)
                }
                if let root = live.sessionRoot, model.autoRunningID == root, let p = model.autoProgress {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("Processing the finished scan: \(p.stage.displayName)", systemImage: "wand.and.sparkles")
                        ProgressView(value: p.fraction)
                    }
                    .padding(12)
                    .glassEffect(.regular.tint(.accentColor), in: .rect(cornerRadius: 14))
                }
                if let feedback = live.feedback {
                    if let progress = feedback.previewProgress { ProgressView(value: progress) }
                    if let status = feedback.status { Text(status).foregroundStyle(.secondary) }
                    HStack(spacing: 22) {
                        metric("On the Mac", "\(feedback.receivedShots) photos")
                        if let c = feedback.coverageWellSeen { metric("Coverage", String(format: "%.0f%%", c * 100)) }
                        if let s = feedback.sizeMillimeters, s.count == 3 {
                            metric("Approx. size", String(format: "%.0f × %.0f × %.0f mm", s[0], s[1], s[2]))
                        }
                        if let t = live.previewTriangles { metric("Mesh", "\(t / 1000)k triangles") }
                    }
                } else {
                    Text("With 12 photos the Mac reconstructs a quick model and marks the missing areas; it redoes it on its own every few photos.")
                        .foregroundStyle(.secondary)
                }

                if let root = live.sessionRoot, live.previewModelStamp != nil {
                    LivePreviewModel(root: root, stamp: live.previewModelStamp)
                        .frame(height: 320)
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                }
                if let coverage = live.coverage {
                    Image(decorative: coverage, scale: 1).resizable().scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .frame(maxHeight: 320)
                    Text("Green: area seen by 3 cameras or more · orange: few · red: none. The iPhone receives this same image.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                if let hints = live.feedback?.hints, !hints.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("What's missing").font(.headline)
                        ForEach(hints, id: \.self) { hint in
                            Label(hint, systemImage: "exclamationmark.triangle.fill")
                                .symbolRenderingMode(.multicolor)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .glassEffect(.regular, in: .rect(cornerRadius: 16))
                }
                if let flagged = live.feedback?.flaggedShots, !flagged.isEmpty {
                    Text("Unaligned photos: " + flagged.prefix(20).map { "#\($0)" }.joined(separator: ", "))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(4)
        }
    }

    private func metric(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.callout.weight(.semibold)).monospacedDigit()
        }
    }
}

/// The guided capture dome seen from above: outer ring = low points, center = from above. Green = photo taken, gray =
/// pending.
struct DomeRadarView: View {
    let flipped: Bool
    let captured: Set<Int>
    let shots: Int

    var body: some View {
        let dome = CaptureDome.standard(flipped: flipped)
        Canvas { context, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let outer = min(size.width, size.height) / 2 - 6
            for ring in [0.25, 0.55, 0.85] {
                let r = outer * ring
                context.stroke(Path(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: 2 * r, height: 2 * r)),
                               with: .color(.secondary.opacity(0.25)), lineWidth: 1)
            }
            for t in dome.targets {
                let r = outer * (1 - t.elevationDegrees / 90) * 1.05
                let a = t.azimuthDegrees * .pi / 180 - .pi / 2
                let p = CGPoint(x: center.x + r * cos(a), y: center.y + r * sin(a))
                let dot = captured.contains(t.id) ? 7.0 : 5.0
                context.fill(Path(ellipseIn: CGRect(x: p.x - dot / 2, y: p.y - dot / 2, width: dot, height: dot)),
                             with: .color(captured.contains(t.id) ? .green : .gray.opacity(0.5)))
            }
        }
        .overlay {
            VStack(spacing: 0) {
                Text("\(Int((dome.progress(captured: captured) * 100).rounded()))%").font(.headline.monospacedDigit())
                Text("\(shots) photos").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .help("Guided capture dome seen from above: low points on the outside, high ones in the center")
    }
}

/// Capture rings (manual mode) seen from above: low (inner), 45° and top (outer). Green = sector with a photo; white =
/// where the iPhone is pointing now.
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
        .help("Low (inner), 45° and top (outer) rings")
    }
}

/// Preview model in the orbit viewer (reloaded every time the Mac finishes a pass).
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
