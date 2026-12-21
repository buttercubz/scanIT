import Foundation
import Testing
@testable import ScanCore

@Suite("What the iPhone uses up")
struct CaptureUsageTests {
    @Test func measuresThisProcessAndSurvivesTheTrip() throws {
        var meter = UsageMeter(), x = 0.0
        let end = Date().addingTimeInterval(0.15)
        while Date() < end { x += sin(x + 1) }
        let r = meter.read()
        #expect(r.megabytes > 0 && r.cpu > 0.3 && x.isFinite)

        var usage = CaptureUsage()
        for i in 0..<1000 { usage.add(.init(time: Double(i) * 10, megabytes: 300 + i, cpu: 0.6, thermal: 1, battery: 0.8, shots: i)) }
        #expect(usage.samples.count <= CaptureUsage.limit && usage.samples.first?.time == 0 && usage.samples.last!.time > 9000)
        #expect(usage.peakMegabytes > 1250)
        var m = SessionManifest(name: "P", captureMode: .heif48)
        m.usage = usage
        let back = try ScanJSON.decoder().decode(SessionManifest.self, from: ScanJSON.encoder().encode(m))
        #expect(back.usage == usage)
        // What the Mac already had does not cover it: the iPhone sends it.
        #expect(SessionManifest(sessionID: m.sessionID, name: "P", captureMode: .heif48).mergingCapture(from: m).usage == usage)
    }
}
