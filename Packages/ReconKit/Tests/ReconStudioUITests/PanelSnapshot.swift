import AppKit
import ReconEngine
import ScanCore
import SwiftUI
import Testing
@testable import ReconStudioUI

/// Dibuja las vistas de la IA en un PNG para mirarlas (`SNAPSHOT_SESSIONS=<carpeta> SNAPSHOT_OUT=<carpeta>`). Sin esas variables no hace nada.
@MainActor
@Suite("Vistas del panel de la IA")
struct PanelSnapshot {
    static func write<V: View>(_ view: V, _ size: CGSize, _ name: String, _ out: String, dark: Bool = false) async throws {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height).background(Color(nsColor: .windowBackgroundColor)))
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        try await Task.sleep(for: .milliseconds(700))
        host.layoutSubtreeIfNeeded()
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        try #require(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: out).appending(path: name))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SNAPSHOT_SESSIONS"] != nil))
    func render() async throws {
        let env = ProcessInfo.processInfo.environment, out = try #require(env["SNAPSHOT_OUT"])
        NSApplication.shared.setActivationPolicy(.prohibited)
        let model = StudioModel(sessionsRoot: URL(fileURLWithPath: try #require(env["SNAPSHOT_SESSIONS"])))
        let item = try #require(model.sessions.first)
        model.select(item.id)
        model.ai.load(folder: item.folder)
        let tag = env["SNAPSHOT_TAG"] ?? "panel"
        try await Self.write(AIPane(item: item).environment(model), CGSize(width: 340, height: 1500), "\(tag).png", out)
        try await Self.write(AIPane(item: item).environment(model), CGSize(width: 340, height: 1500), "\(tag)-oscuro.png", out, dark: true)
        try await Self.write(ConnectAIView(), CGSize(width: 560, height: 480), "\(tag)-conectar.png", out)
        print("SNAP preview:", model.stagePreview.map { "\($0.source) \($0.title)" } ?? "ninguna", "live", model.ai.isLive)
    }
}
