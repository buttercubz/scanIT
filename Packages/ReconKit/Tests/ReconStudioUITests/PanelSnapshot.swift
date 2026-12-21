import AppKit
import ReconEngine
import ScanCore
import SwiftUI
import Testing
@testable import ReconStudioUI

/// Draws the AI views into a PNG to look at them (`SNAPSHOT_SESSIONS=<folder> SNAPSHOT_OUT=<folder>`). Without those
/// variables it does nothing.
@MainActor
@Suite("AI panel views")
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
        try await Self.write(AIPane(item: item).environment(model), CGSize(width: 340, height: 1500), "\(tag)-dark.png", out, dark: true)
        try await Self.write(ConnectAIView(), CGSize(width: 560, height: 480), "\(tag)-connect.png", out)
        print("SNAP preview:", model.stagePreview.map { "\($0.source) \($0.title)" } ?? "none", "live", model.ai.isLive)
    }

    /// The inspector and the window tabs, to check that the texts fit.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SNAPSHOT_SESSIONS"] != nil))
    func inspectorAndTabs() async throws {
        let env = ProcessInfo.processInfo.environment, out = try #require(env["SNAPSHOT_OUT"])
        NSApplication.shared.setActivationPolicy(.prohibited)
        let model = StudioModel(sessionsRoot: URL(fileURLWithPath: try #require(env["SNAPSHOT_SESSIONS"])))
        let item = try #require(model.sessions.first)
        model.select(item.id)
        model.ai.load(folder: item.folder)
        let tag = env["SNAPSHOT_TAG"] ?? "panel", size = CGSize(width: 340, height: 1500)
        try await Self.write(ProcessPane(item: item).environment(model), size, "\(tag)-process.png", out)
        try await Self.write(ScalePane(item: item).environment(model), size, "\(tag)-scale.png", out)
        try await Self.write(ExportPane(item: item).environment(model), size, "\(tag)-export.png", out)
        for (mode, name) in [(StudioModel.DetailMode.photos, "photos"), (.diagnostics, "diagnosis")] {
            model.detailMode = mode
            try await Self.write(SessionDetailView(item: item).environment(model), CGSize(width: 900, height: 1500), "\(tag)-\(name).png", out)
        }
    }
}
