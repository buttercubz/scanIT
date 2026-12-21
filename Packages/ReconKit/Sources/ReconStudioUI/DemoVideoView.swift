import AVKit
import ReconEngine
import SwiftUI
import UniformTypeIdentifiers

/// Elegir cómo es el vídeo de demostración, grabarlo, verlo en bucle y guardarlo.
struct DemoVideoView: View {
    @Environment(\.dismiss) private var dismiss
    let loader: DemoLoader

    @AppStorage("demoLength") private var length = DemoVideoOptions.Length.ten.rawValue
    @AppStorage("demoShape") private var shape = DemoVideoOptions.Shape.landscape.rawValue
    @AppStorage("demoBackdrop") private var backdrop = DemoVideoOptions.Backdrop.light.rawValue
    @AppStorage("demoTextured") private var textured = true
    @AppStorage("demoCaption") private var caption = true
    @ViewState private var content = DemoVideoOptions.Content.turn
    @ViewState private var title = ""

    @ViewState private var still: NSImage?
    @ViewState private var progress: Double?
    @ViewState private var job: Task<Void, Never>?
    @ViewState private var error: String?
    /// El vídeo recién grabado (en la carpeta temporal hasta que se guarda) y las opciones con que se hizo.
    @ViewState private var video: (url: URL, options: DemoVideoOptions)?
    @ViewState private var saved: URL?

    private var options: DemoVideoOptions {
        DemoVideoOptions(length: .init(rawValue: length) ?? .ten, content: content, shape: .init(rawValue: shape) ?? .landscape,
                         backdrop: .init(rawValue: backdrop) ?? .light, textured: textured, caption: caption, title: title.trimmingCharacters(in: .whitespaces))
    }
    /// El vídeo que se ve corresponde a lo elegido.
    private var upToDate: Bool { video?.options == options }
    private var canEvolve: Bool { loader.steps.count > 1 }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 0) {
                preview
                    .frame(width: 420, height: 420)
                    .background(Color(nsColor: .underPageBackgroundColor))
                form.frame(width: 330, height: 420)
            }
            Divider()
            footer.padding(16)
        }
        .frame(width: 750)
        .task(id: options) { await refreshStill() }
        .onDisappear { job?.cancel() }
    }

    @ViewBuilder private var preview: some View {
        let size = options.shape.size
        ZStack {
            if upToDate, let url = video?.url {
                LoopingPlayer(url: url)
            } else if let still {
                Image(nsImage: still).resizable().overlay(alignment: .topLeading) {
                    if progress == nil { Text("Muestra").font(.caption2.weight(.medium)).padding(.horizontal, 7).padding(.vertical, 3).glassEffect(in: .capsule).padding(8) }
                }
            } else if error == nil {
                ProgressView("Preparando la pieza…").controlSize(.small)
            }
        }
        .aspectRatio(CGFloat(size.width) / CGFloat(size.height), contentMode: .fit)
        .clipShape(.rect(cornerRadius: 10))
        .padding(20)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(upToDate ? "Vídeo grabado" : "Muestra del vídeo")
    }

    private var form: some View {
        Form {
            Picker("Duración", selection: $length) { ForEach(DemoVideoOptions.Length.allCases, id: \.rawValue) { Text("\($0.rawValue) s").tag($0.rawValue) } }
                .pickerStyle(.segmented)
            Picker("Qué enseña", selection: $content) {
                Text("La pieza girando").tag(DemoVideoOptions.Content.turn)
                if canEvolve { Text("Cómo ha evolucionado").tag(DemoVideoOptions.Content.evolution) }
            }
            Picker("Formato", selection: $shape) { ForEach(DemoVideoOptions.Shape.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) } }
            Picker("Fondo", selection: $backdrop) {
                Text("Claro").tag(DemoVideoOptions.Backdrop.light.rawValue)
                Text("Oscuro").tag(DemoVideoOptions.Backdrop.dark.rawValue)
            }
            if content == .turn { Toggle("Con la textura de las fotos", isOn: $textured) }
            Toggle("Texto al pie", isOn: $caption)
            if caption, content == .turn { TextField("Título", text: $title, prompt: Text(loader.defaultTitle)) }
        }
        .formStyle(.grouped)
        .disabled(progress != nil)
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if let progress {
                ProgressView(value: progress).frame(width: 200)
                Text("Grabando… \(Int(progress * 100)) %").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            } else if let error {
                Label(error, systemImage: "xmark.octagon").font(.callout).foregroundStyle(.red).lineLimit(2)
            } else if let saved, upToDate {
                Label("Guardado", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                Button("Mostrar en el Finder") { NSWorkspace.shared.activateFileViewerSelecting([saved]) }.buttonStyle(.link)
            } else {
                Text(verbatim: "MP4 de \(options.shape.size.width) × \(options.shape.size.height) a \(DemoVideoOptions.framesPerSecond) fps, sin sonido. Empieza y acaba igual: se puede poner en bucle.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if progress != nil {
                Button("Parar", role: .cancel) { job?.cancel() }.keyboardShortcut(.cancelAction)
            } else {
                Button("Cerrar") { dismiss() }.keyboardShortcut(.cancelAction)
                if upToDate, let url = video?.url {
                    ShareLink(item: saved ?? url) { Label("Compartir", systemImage: "square.and.arrow.up") }
                    Button("Guardar…") { save(url) }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                } else {
                    Button { record() } label: { Label("Grabar", systemImage: "record.circle") }
                        .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(still == nil)
                }
            }
        }
    }

    private func refreshStill() async {
        guard !upToDate else { return }
        error = nil
        // Al escribir el título no se dibuja en cada letra.
        if still != nil { try? await Task.sleep(for: .milliseconds(200)) }
        guard !Task.isCancelled else { return }
        do {
            let scene = try await loader.scene(options)
            // En la evolución, el último momento: es a lo que se llega.
            let image = try await DemoRecorder(scene: scene, options: options, scale: 0.5).still(at: content == .evolution ? Double(length) - 0.05 : 0)
            guard !Task.isCancelled else { return }
            still = NSImage(cgImage: image, size: .zero)
        } catch is CancellationError {
        } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }

    private func record() {
        let chosen = options, url = FileManager.default.temporaryDirectory.appending(path: "scanIT-video-\(UUID().uuidString)", directoryHint: .isDirectory).appending(path: fileName(chosen))
        (error, saved, progress) = (nil, nil, 0)
        job = Task {
            defer { progress = nil }
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let recorder = try await DemoRecorder(scene: loader.scene(chosen), options: chosen)
                try await recorder.record(to: url) { progress = $0 }
                video = (url, chosen)
                Self.discard(except: url)
            } catch is CancellationError {
            } catch { self.error = error.localizedDescription }
        }
    }

    /// Los vídeos de pruebas anteriores. No al cerrar la ventana: se puede estar enviando uno desde «Compartir».
    private static func discard(except url: URL) {
        let folder = FileManager.default.temporaryDirectory, keep = url.deletingLastPathComponent().lastPathComponent
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix("scanIT-video-") && name != keep {
            try? FileManager.default.removeItem(at: folder.appending(path: name))
        }
    }

    private func fileName(_ o: DemoVideoOptions) -> String {
        let name = (o.title.isEmpty ? loader.defaultTitle : o.title).components(separatedBy: CharacterSet(charactersIn: "/:\\")).joined(separator: "-")
        return "\(name) – \(o.content == .evolution ? "evolución " : "")\(o.length.rawValue) s.mp4"
    }

    private func save(_ url: URL) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = url.lastPathComponent
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.directoryURL = saved?.deletingLastPathComponent() ?? FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
        guard panel.runModal() == .OK, let target = panel.url else { return }
        do {
            // El panel ya preguntó si se sustituye uno con el mismo nombre.
            if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
            try FileManager.default.copyItem(at: url, to: target)
            saved = target
        } catch { self.error = "No se pudo guardar: \(error.localizedDescription)" }
    }
}

/// El vídeo en bucle, sin controles.
private struct LoopingPlayer: NSViewRepresentable {
    let url: URL

    final class Coordinator { var looper: AVPlayerLooper?; var url: URL? }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.videoGravity = .resizeAspect
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        guard context.coordinator.url != url else { return }
        context.coordinator.url = url
        let player = AVQueuePlayer()
        player.isMuted = true
        context.coordinator.looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
        view.player = player
        player.play()
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: Coordinator) {
        view.player?.pause()
        coordinator.looper?.disableLooping()
        view.player = nil
    }
}
