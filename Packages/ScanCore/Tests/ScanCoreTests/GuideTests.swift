import Foundation
import Testing
@testable import ScanCore
#if canImport(AppKit)
import AppKit
#endif

@Suite("Guías de uso")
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
                    #expect(!text.contains("**  ") && text.components(separatedBy: "**").count % 2 == 1, "negrita sin cerrar: \(text)")
                }
            }
        }
    }

    @Test func scaleAdviceMatchesTheDevice() {
        func intro(_ hasLiDAR: Bool?) -> String { Guide.iPhone(hasLiDAR: hasLiDAR)[0].points.joined(separator: " ") }
        #expect(intro(false).contains("sin LiDAR") && intro(false).contains("hoja de calibración"))
        #expect(intro(true).contains("**LiDAR**") && !intro(true).contains("sin LiDAR"))
        #expect(intro(nil).contains("ARKit") && intro(nil).contains("hoja de calibración"))
    }

    @Test func markdownHasBothGuides() {
        let md = Guide.markdown()
        #expect(md.contains("## En el iPhone (scanIT)") && md.contains("## En el Mac (ReconStudio)"))
        for step in Guide.iPhone(hasLiDAR: nil) + Guide.mac { #expect(md.contains(step.title)) }
    }

    #if canImport(AppKit)
    /// Un nombre de símbolo mal escrito se ve como un hueco en blanco: se comprueban todos.
    @Test func symbolsExist() {
        for step in Self.allGuides.joined() {
            #expect(NSImage(systemSymbolName: step.symbol, accessibilityDescription: nil) != nil, "símbolo «\(step.symbol)»")
        }
    }
    #endif
}
