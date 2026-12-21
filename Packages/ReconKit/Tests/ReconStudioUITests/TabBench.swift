import AppKit
import SwiftUI
import Testing
@testable import ReconStudioUI

/// Cuánto ocupa el hilo principal un cambio de pestaña, con un escaneo de verdad: TABBENCH=<carpeta de escaneos> swift test --filter TabBench
@MainActor
@Suite("Banco de pestañas", .enabled(if: ProcessInfo.processInfo.environment["TABBENCH"] != nil))
struct TabBench {
    struct Old: View { // como era: se destruye una y se construye la otra
        @Environment(StudioModel.self) private var model
        let item: StudioModel.SessionItem
        var body: some View {
            switch model.detailMode {
            case .model: ModelStage(item: item)
            case .photos: PhotosView(item: item)
            case .diagnostics: DiagnosticsTab(item: item)
            }
        }
    }
    struct Host<C: View>: View {
        @Environment(StudioModel.self) private var model
        let content: (StudioModel.SessionItem) -> C
        var body: some View { VStack { DetailPicker(); if let item = model.selected { content(item).id(item.id) } } }
    }

    func turn() { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.001)); CATransaction.flush() }
    func spin(_ s: Double) { let end = Date().addingTimeInterval(s); while Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.004)) } }

    func measure<C: View>(_ name: String, _ model: StudioModel, @ViewBuilder _ content: @escaping (StudioModel.SessionItem) -> C) async throws {
        model.detailMode = .model
        let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 1100, height: 760), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: Host(content: content).environment(model))
        window.orderBack(nil)
        for _ in 0..<70 { spin(0.05); try await Task.sleep(for: .milliseconds(50)) } // carga y pestañas preparadas
        var out: [String: [Double]] = [:]
        for _ in 0..<4 { for mode in [StudioModel.DetailMode.photos, .model, .diagnostics, .model, .photos, .diagnostics] {
            // Lo más que se queda el hilo principal sin dar una vuelta durante el medio segundo siguiente.
            var worst = 0.0, total = 0.0, last = CACurrentMediaTime()
            model.detailMode = mode
            for _ in 0..<60 {
                turn()
                let now = CACurrentMediaTime(); worst = max(worst, now - last); if now - last > 0.004 { total += now - last }
                try await Task.sleep(for: .milliseconds(4)); last = CACurrentMediaTime()
            }
            out[mode.rawValue, default: []].append(worst * 1000)
            out[mode.rawValue + " total", default: []].append(total * 1000)
        } }
        for (k, v) in out.sorted(by: { $0.key < $1.key }) { print("BENCH \(name) \(k): mediana \(Int(v.sorted()[v.count / 2])) ms · peor \(Int(v.max()!)) ms") }
        window.orderOut(nil)
    }

    struct OldInspector: View {
        let item: StudioModel.SessionItem
        @AppStorage("inspectorPane") private var pane = SessionInspector.Pane.process.rawValue
        var body: some View {
            VStack(spacing: 0) {
                Picker("Panel", selection: $pane) { ForEach(SessionInspector.Pane.allCases) { Text($0.title).tag($0.rawValue) } }.pickerStyle(.segmented)
                switch SessionInspector.Pane(rawValue: pane) ?? .process {
                case .process: ProcessPane(item: item)
                case .scale: ScalePane(item: item)
                case .ai: AIPane(item: item)
                case .export: ExportPane(item: item)
                }
            }
        }
    }

    func timed(_ name: String, _ steps: [(String, () -> Void)], rounds: Int = 4) async throws {
        var out: [String: [Double]] = [:]
        for round in 0..<rounds { for (label, change) in steps {
            var worst = 0.0, last = CACurrentMediaTime()
            change()
            for _ in 0..<60 {
                turn()
                worst = max(worst, CACurrentMediaTime() - last)
                try await Task.sleep(for: .milliseconds(4)); last = CACurrentMediaTime()
            }
            if round > 0 { out[label, default: []].append(worst * 1000) }
        } }
        for (k, v) in out.sorted(by: { $0.key < $1.key }) { print("BENCH \(name) \(k): mediana \(Int(v.sorted()[v.count / 2])) ms · peor \(Int(v.max()!)) ms") }
    }

    @Test func inspectorAndWindow() async throws {
        let model = StudioModel(sessionsRoot: URL(fileURLWithPath: ProcessInfo.processInfo.environment["TABBENCH"]!))
        try await Task.sleep(for: .seconds(1))
        model.select(model.sessions.first { $0.manifest.shots.count > 50 }!.id)
        let item = model.selected!
        let panes: [(String, () -> Void)] = ["scale", "ai", "export", "process"].map { (p: String) in (p, { UserDefaults.standard.set(p, forKey: "inspectorPane") }) }
        for (name, view) in [("panel antes", AnyView(OldInspector(item: item))), ("panel ahora", AnyView(SessionInspector(item: item)))] {
            let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 340, height: 760), styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = NSHostingView(rootView: view.environment(model))
            window.orderBack(nil)
            for _ in 0..<12 { spin(0.05); try await Task.sleep(for: .milliseconds(30)) }
            try await timed(name, panes)
            window.orderOut(nil)
        }
        UserDefaults.standard.set(1000, forKey: "guideVersionSeen")
        let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 1500, height: 880), styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.contentViewController = NSHostingController(rootView: StudioRootView().environment(model))
        window.setContentSize(NSSize(width: 1500, height: 880))
        window.orderBack(nil)
        for _ in 0..<70 { spin(0.05); try await Task.sleep(for: .milliseconds(50)) }
        try await timed("ventana", [("fotos", { model.detailMode = .photos }), ("modelo", { model.detailMode = .model }), ("diagnóstico", { model.detailMode = .diagnostics }), ("modelo2", { model.detailMode = .model })])
        try await timed("ventana panel", panes)
        window.orderOut(nil)
    }

    @Test func compare() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TABBENCH"]!)
        let model = StudioModel(sessionsRoot: root)
        try await Task.sleep(for: .seconds(1))
        model.select(model.sessions.first { $0.manifest.shots.count > 50 }!.id)
        try await measure("antes", model) { Old(item: $0) }
        try await measure("ahora", model) { SessionDetailView(item: $0) }
    }
}
