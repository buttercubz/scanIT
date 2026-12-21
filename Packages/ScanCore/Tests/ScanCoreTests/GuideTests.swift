import Foundation
import Testing
@testable import ScanCore
#if canImport(AppKit)
import AppKit
#endif

@Suite("Usage guides")
struct GuideTests {
    static var allGuides: [[GuideStep]] { [Guide.iPhone(hasLiDAR: true), Guide.iPhone(hasLiDAR: false), Guide.iPhone(hasLiDAR: nil), Guide.mac] }

    @Test func stepsAreCompleteAndUnique() throws {
        for steps in Self.allGuides {
            #expect(steps.count >= 6)
            #expect(Set(steps.map(\.id)).count == steps.count)
            for step in steps {
                #expect(!step.title.isEmpty && !step.text.isEmpty, "\(step.id)")
                for text in [step.text, step.note].compactMap({ $0 }) + step.points {
                    _ = try AttributedString(markdown: text)
                    #expect(!text.contains("**  ") && text.components(separatedBy: "**").count % 2 == 1, "unclosed bold: \(text)")
                }
            }
        }
    }

    @Test func scaleAdviceMatchesTheDevice() {
        func intro(_ hasLiDAR: Bool?) -> String { Guide.iPhone(hasLiDAR: hasLiDAR)[0].points.joined(separator: " ") }
        #expect(intro(false).contains("no LiDAR") && intro(false).contains("calibration sheet"))
        #expect(intro(true).contains("**LiDAR**") && !intro(true).contains("no LiDAR"))
        #expect(intro(nil).contains("ARKit") && intro(nil).contains("calibration sheet"))
    }

    @Test func markdownHasBothGuides() {
        let md = Guide.markdown()
        #expect(md.contains("## On the iPhone (scanIT)") && md.contains("## On the Mac (ReconStudio)"))
        for step in Guide.iPhone(hasLiDAR: nil) + Guide.mac { #expect(md.contains(step.title)) }
    }

    #if canImport(AppKit)
    /// A misspelled symbol name shows up as a blank space: all of them are checked.
    @Test func symbolsExist() {
        for step in Self.allGuides.joined() {
            #expect(NSImage(systemSymbolName: step.symbol, accessibilityDescription: nil) != nil, "symbol “\(step.symbol)”")
        }
    }
    #endif
}
