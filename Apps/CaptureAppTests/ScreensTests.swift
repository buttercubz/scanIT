import ScanCore
import SwiftUI
import Testing
import UIKit
@testable import CaptureApp

/// Every screen of the iPhone app is drawn, with normal and with the largest text: that none of them closes the app or comes
/// out blank.
@MainActor
@Suite("iPhone screens", .serialized)
struct ScreensTests {
    let model = CaptureModel(), source = FakeSource()

    init() {
        model.generateMasks = false
        model.guided.voiceEnabled = false
        model.guided.source = source
        model.guided.activate()
        UserDefaults.standard.set(Guide.version, forKey: "guideVersionSeen") // the guide does not open on its own
    }

    /// Different colors in the drawing: a blank screen has one or two.
    func colors<V: View>(_ view: V, largeText: Bool = false) async throws -> Int {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: view.environment(model).environment(\.dynamicTypeSize, largeText ? .accessibility3 : .large)
            .preferredColorScheme(.dark))
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        try await Task.sleep(for: .milliseconds(150))
        window.layoutIfNeeded()
        let size = CGSize(width: 100, height: 200)
        let image = UIGraphicsImageRenderer(size: size).image { _ in window.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true) }
        let data = try #require(image.cgImage?.dataProvider?.data as Data?)
        var seen = Set<UInt32>()
        for i in stride(from: 0, to: data.count - 3, by: 4) { seen.insert(UInt32(data[i] >> 3) << 10 | UInt32(data[i + 1] >> 3) << 5 | UInt32(data[i + 2] >> 3)) }
        return seen.count
    }

    @Test(arguments: [false, true]) func theStepsOfTheGuidedCapture(largeText: Bool) async throws {
        let guided = model.guided
        for phase in [GuidedController.Phase.aiming, .locating, .paused, .passComplete, .turnPhone, .front, .review, .finished] {
            guided.phase = phase
            #expect(try await colors(GuidedScreen(sheet: .constant(nil)), largeText: largeText) > 8, "\(phase)")
        }
        guided.phase = .aiming
        let end = Date().addingTimeInterval(10)
        while guided.mask == nil, Date() < end { try await Task.sleep(for: .milliseconds(10)) }
        await guided.begin()
        #expect(guided.phase == .scanning)
        #expect(try await colors(PartPointsSheet(controller: guided), largeText: largeText) > 2, "without points it says so")
        while guided.cloud == nil, Date() < end.addingTimeInterval(20) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(guided.cloud != nil)
        #expect(try await colors(PartPointsSheet(controller: guided), largeText: largeText) > 8)
        #expect(try await colors(GuidedScreen(sheet: .constant(nil)), largeText: largeText) > 8)
        guided.cancel()
    }

    @Test(arguments: [false, true]) func theOtherScreens(largeText: Bool) async throws {
        #expect(try await colors(RootView(), largeText: largeText) > 8)
        #expect(try await colors(SettingsView(sheet: .constant(nil)), largeText: largeText) > 8)
        #expect(try await colors(SessionsView(), largeText: largeText) > 3)
        #expect(try await colors(NavigationStack { MacLinkForm() }, largeText: largeText) > 8)
        #expect(try await colors(GuideView(steps: Guide.iPhone(hasLiDAR: false)), largeText: largeText) > 8)
        #expect(try await colors(SheetWizardView(), largeText: largeText) > 8)
        #expect(try await colors(ManualScreen(sheet: .constant(nil)), largeText: largeText) > 8)
    }
}
