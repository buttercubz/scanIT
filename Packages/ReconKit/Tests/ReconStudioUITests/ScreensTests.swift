import AppKit
import ReconEngine
import ScanCore
import SwiftUI
import Testing
@testable import ReconStudioUI

/// Every screen of the Mac app is drawn with an empty library, a scan just received and a finished part: that none of them
/// closes the app or comes out blank.
@MainActor
@Suite("Mac screens", .serialized)
struct ScreensTests {
    /// Different colors in the drawing: a blank screen has one or two.
    static func colors<V: View>(_ view: V, _ size: CGSize = CGSize(width: 340, height: 900)) async throws -> Int {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height).background(Color(nsColor: .windowBackgroundColor)))
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        for _ in 0..<4 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(40))
        }
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        var seen = Set<UInt32>()
        for y in stride(from: 0, to: rep.pixelsHigh, by: 3) { for x in stride(from: 0, to: rep.pixelsWide, by: 3) {
            guard let c = rep.colorAt(x: x, y: y) else { continue }
            seen.insert(UInt32(c.redComponent * 31) << 10 | UInt32(c.greenComponent * 31) << 5 | UInt32(c.blueComponent * 31))
        } }
        return seen.count
    }

    @Test(arguments: [false, true]) func theInspectorAndTheTabs(processed: Bool) async throws {
        let root = TestLibrary.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try TestLibrary.add("Box", to: root, processed: processed)
        try folder.updateManifest { $0.knownDimensions = [KnownDimension(id: "D1", name: "Length", kind: .distance, nominalMillimeters: 40, toleranceMillimeters: 0.2)] }
        let model = StudioModel(sessionsRoot: root), item = try #require(model.selected)
        if processed { await model.refreshPrintStatus(item) }
        #expect((model.printStatus[item.id] != nil) == processed)
        #expect(try await Self.colors(ProcessPane(item: item).environment(model)) > 5)
        #expect(try await Self.colors(ScalePane(item: item).environment(model)) > 5)
        #expect(try await Self.colors(AIPane(item: item).environment(model)) > 5)
        #expect(try await Self.colors(ExportPane(item: item).environment(model)) > 5)
        for mode in StudioModel.DetailMode.allCases {
            model.detailMode = mode
            #expect(try await Self.colors(SessionDetailView(item: item).environment(model), CGSize(width: 900, height: 700)) > 5, "\(mode)")
        }
    }

    @Test func theWindowWithAndWithoutScans() async throws {
        let root = TestLibrary.root()
        defer { try? FileManager.default.removeItem(at: root) }
        UserDefaults.standard.set(1000, forKey: "guideVersionSeen") // the guide does not open on its own
        let empty = StudioModel(sessionsRoot: root)
        #expect(empty.selected == nil)
        #expect(try await Self.colors(StudioRootView().environment(empty), CGSize(width: 1200, height: 700)) > 5)
        for i in 0..<3 { _ = try TestLibrary.add("Part \(i)", to: root, age: Double(i) * 60, processed: i == 0) }
        empty.reload()
        #expect(empty.sessions.count == 3)
        #expect(try await Self.colors(StudioRootView().environment(empty), CGSize(width: 1200, height: 700)) > 5)
    }

    @Test("The live view, with an iPhone capturing and after it hangs up") func live() async throws {
        let root = TestLibrary.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try TestLibrary.add("Box", to: root), model = StudioModel(sessionsRoot: root)
        var state = LiveCaptureState(sessionID: UUID(), sessionName: "Box", shotCount: 12, ring: .mid)
        state.domeCaptured = [0, 1, 2]
        model.live = .init(deviceName: "iPhone", state: state, sessionRoot: folder.root,
                           feedback: LiveFeedback(sessionID: UUID(), receivedShots: 11, status: "Receiving", hints: ["More light"]))
        model.showLive = true
        #expect(model.liveActive)
        #expect(try await Self.colors(LiveCaptureView().environment(model), CGSize(width: 900, height: 700)) > 5)
        // Deleting it while it arrives would leave half a scan.
        model.trashSession(folder.root)
        #expect(FileManager.default.fileExists(atPath: folder.root.path) && model.banner?.text.contains("arriving from the iPhone") == true)
        model.dismissLive()
        #expect(!model.showLive)
    }

    @Test func theHelpAndTheAssistants() async throws {
        let root = TestLibrary.root()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try TestLibrary.add("Box", to: root)
        let model = StudioModel(sessionsRoot: root)
        #expect(try await Self.colors(ConnectAIView(), CGSize(width: 560, height: 480)) > 5)
        #expect(try await Self.colors(StudioGuideView().environment(model), CGSize(width: 760, height: 600)) > 5)
        #expect(try await Self.colors(SheetWizardSheet().environment(model), CGSize(width: 640, height: 560)) > 5)
    }
}
