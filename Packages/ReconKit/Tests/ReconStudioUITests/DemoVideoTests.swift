import AppKit
import AVFoundation
import RealityKit
import ReconEngine
import ScanCore
import Testing
@testable import ReconStudioUI

@MainActor
@Suite("Demo video")
struct DemoVideoTests {
    @Test("The movement makes full turns and ends where it starts", arguments: [10.0, 20, 30])
    func loops(seconds: Double) {
        let m = DemoMotion(seconds: seconds), a = m.pose(at: 0), b = m.pose(at: seconds)
        #expect(abs(b.yaw - a.yaw - seconds / 10 * 2 * .pi) < 1e-9)
        #expect(abs(a.pitch - b.pitch) < 1e-9 && abs(a.zoom - b.zoom) < 1e-9)
        var last = a
        for i in 1...Int(seconds * 60) {
            let p = m.pose(at: Double(i) / 60)
            #expect(abs(p.pitch - last.pitch) < 0.01 && abs(p.zoom - last.zoom) < 0.02) // without jerks
            #expect(p.pitch <= m.steepest + 1e-6 && p.pitch > 0.1 && p.zoom >= 1)
            last = p
        }
        #expect((0...100).contains { m.pose(at: seconds * Double($0) / 100).zoom > 1.5 } == (seconds == 30))
    }

    @Test("With many moments the important ones fit, in order, and the last one lasts longer")
    func schedule() {
        let day = Date(timeIntervalSince1970: 1_800_000_000)
        func step(_ id: String, _ i: Int) -> EvolutionStep { EvolutionStep(id: id, date: day.addingTimeInterval(Double(i)), title: id, author: nil, tool: "x") }
        let steps = [step("E0", 0)] + (1...20).map { step("D\($0)", $0) } + [step("E1", 21)] + (21...40).map { step("D\($0)", $0 + 1) } + [step("E2", 50)]
        for seconds in [10.0, 20, 30] {
            let s = DemoMotion.schedule(steps, seconds: seconds), ids = s.map(\.step.id)
            #expect(ids.first == "E0" && ids.last == "E2" && ids.contains("E1") && s[0].start == 0)
            #expect(s.map(\.step.date) == s.map(\.step.date).sorted() && Set(ids).count == ids.count)
            let gaps = zip(s, s.dropFirst()).map { $1.start - $0.start }
            #expect(gaps.allSatisfy { $0 > 0.7 } && seconds - s.last!.start > gaps.max()! * 1.5, "\(gaps)")
        }
        #expect(DemoMotion.schedule(Array(steps.prefix(2)), seconds: 10).map(\.step.id) == ["E0", "D1"])
        #expect(DemoMotion.schedule([], seconds: 10).isEmpty)
    }

    @Test("The part fits whole in any format, and the text does not overlap it")
    func fits() async throws {
        let mesh = try ShapeModel.parse(Data(#"{"parts":[{"shape":"box","center":[30,0,40],"size":[90,20,80]}]}"#.utf8)).printMesh(finest: 2)
        let entity = try await MeshEntityBuilder.isolated(mesh)
        for shape in DemoVideoOptions.Shape.allCases {
            var o = DemoVideoOptions()
            (o.shape, o.length, o.backdrop) = (shape, .twenty, .light)
            let scene = DemoScene(parts: [.init(entity: entity, start: 0, title: "Box", subtitle: "90 × 20 × 80 mm")], points: mesh.positions, up: [0, 0, 1])
            #expect(abs(abs(scene.heading) - 0.55) < 0.02 || abs(abs(scene.heading + 0.55) - .pi / 2) < 0.02) // its long side, almost head-on
            #expect(simd_distance(scene.center, [30, 0, 40]) < 0.1 && abs(scene.halfHeight - 40) < 0.1)
            let recorder = try await DemoRecorder(scene: scene, options: o, scale: 0.25)
            for t in [0.0, 5, 10] {
                let image = NSBitmapImageRep(cgImage: try await recorder.still(at: t)), w = image.pixelsWide, h = image.pixelsHigh
                func ink(_ x: Int, _ y: Int) -> Bool { (image.colorAt(x: x, y: y)?.brightnessComponent ?? 1) < 0.9 }
                // Nothing touches the top and side edges, and there is breathing room between the part and the text.
                #expect(!(0..<w).contains { ink($0, h / 40) } && !(0..<h).contains { ink(w / 60, $0) || ink(w - w / 60, $0) }, "\(shape) \(t)")
                #expect((0..<w).contains { ink($0, h / 2) })
            }
        }
    }

    /// `SNAPSHOT_SESSIONS`, `SNAPSHOT_OUT`: real videos of a scan.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SNAPSHOT_SESSIONS"] != nil))
    func record() async throws {
        let env = ProcessInfo.processInfo.environment, out = URL(fileURLWithPath: try #require(env["SNAPSHOT_OUT"]))
        let studio = StudioModel(sessionsRoot: URL(fileURLWithPath: try #require(env["SNAPSHOT_SESSIONS"]))), item = try #require(studio.sessions.first)
        studio.select(item.id)
        studio.ai.reload()
        let loader = DemoLoader(item: item, steps: studio.evolutionSteps)
        for (content, shape, length, backdrop) in [(DemoVideoOptions.Content.turn, DemoVideoOptions.Shape.landscape, DemoVideoOptions.Length.ten, DemoVideoOptions.Backdrop.dark),
                                                   (.evolution, .portrait, .twenty, .light), (.turn, .square, .thirty, .light)] {
            var o = DemoVideoOptions()
            (o.content, o.shape, o.length, o.backdrop, o.title) = (content, shape, length, backdrop, "Hand blower")
            let url = out.appending(path: "\(content.rawValue)-\(shape.rawValue)-\(length.rawValue)-b.mp4"), start = Date()
            let recorder = try await DemoRecorder(scene: loader.scene(o), options: o), ready = Date()
            try await recorder.record(to: url) { _ in }
            let asset = AVURLAsset(url: url), seconds = try await asset.load(.duration).seconds, size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as! Int
            print("VID", url.lastPathComponent, String(format: "%.2f s of video · preparing %.1f s · recording %.1f s · %.1f MB", seconds, ready.timeIntervalSince(start), Date().timeIntervalSince(ready), Double(size) / 1e6))
            #expect(abs(seconds - Double(length.rawValue)) < 0.02)
        }
    }
}
