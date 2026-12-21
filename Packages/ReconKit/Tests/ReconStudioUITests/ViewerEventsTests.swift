import AppKit
import Testing
@testable import ReconStudioUI

/// The viewer returns to its container the events it does not use: a right click (and before, any key) exhausted the stack
/// and closed the app.
@MainActor
@Suite("Viewer events")
struct ViewerEventsTests {
    @Test func noEventLoopsForever() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
        let container = ViewerContainer(frame: NSRect(x: 0, y: 0, width: 300, height: 300))
        window.contentView?.addSubview(container)
        func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: 150, y: 150), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                            context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        let scroll = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 3, wheel2: 0, wheel3: 0).flatMap(NSEvent.init(cgEvent:)))
        for target in [container, container.arView] as [NSView] {
            for _ in 0..<2 {
                target.rightMouseDown(with: try mouse(.rightMouseDown))
                target.rightMouseDragged(with: try mouse(.rightMouseDragged))
                target.otherMouseDragged(with: try mouse(.otherMouseDragged))
                target.mouseDown(with: try mouse(.leftMouseDown))
                target.mouseDragged(with: try mouse(.leftMouseDragged))
                target.mouseUp(with: try mouse(.leftMouseUp))
                target.scrollWheel(with: scroll)
                for key in ["x", " ", "\u{F700}", "\r"] {
                    target.keyDown(with: try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                                       context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 7)))
                }
            }
        }
        container.stop()
    }
}
