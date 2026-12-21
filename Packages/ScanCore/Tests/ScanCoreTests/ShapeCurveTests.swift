import Foundation
import simd
import Testing
@testable import ScanCore

@Suite("Curved outlines")
struct ShapeCurveTests {
    private func solid(_ json: String) throws -> ShapeSolid { try ShapeSolid(ShapeModel.parse(Data(json.utf8))) }

    @Test("Points taken from a circle give back the circle, and corner–smooth–corner is the arc through the three")
    func arcs() throws {
        let ring = (0..<8).map { i in let t = Double(i) * .pi / 4; return "[\(20 * cos(t)),\(20 * sin(t))]" }.joined(separator: ",")
        let disc = try solid(#"{"parts":[{"shape":"prism","plane":"xy","range":[0,5],"profile":{"polygon":[\#(ring)],"smooth":true}}]}"#)
        for k in 0..<90 {
            let t = Double(k) * .pi / 45
            #expect(abs(disc.value([20 * cos(t), 20 * sin(t), 2.5])) < 0.02)
        }
        // Half a disc: straight side between the two corners, arc through (0, 10).
        let half = try solid(#"{"parts":[{"shape":"prism","plane":"xy","range":[0,30],"profile":{"polygon":[[10,0],[0,10],[-10,0]],"smooth":[1]}}]}"#)
        for k in 1..<18 {
            let t = Double(k) * .pi / 18
            #expect(abs(half.value([10 * cos(t), 10 * sin(t), 15])) < 0.03)
        }
        #expect(abs(half.value([4, 0, 15])) < 1e-6 && half.value([0, -1, 15]) > 0.99)
    }

    @Test("Each corner can have its own radius, also with parameters, and two that do not fit share the side")
    func cornerRadii() throws {
        let s = try solid(#"{"params":{"r":4},"parts":[{"shape":"prism","plane":"xy","range":[0,40],"profile":{"polygon":[[0,0],[30,0,"r"],[30,20],[0,20,2]]}}]}"#)
        #expect(abs(s.value([30, 20, 20])) < 1e-6)
        #expect(abs(s.value([30, 0, 20]) - 4 * (2.0.squareRoot() - 1)) < 0.01)
        #expect(abs(s.value([0, 20, 20]) - 2 * (2.0.squareRoot() - 1)) < 0.01)
        // A concave corner is rounded inward.
        let l = try solid(#"{"parts":[{"shape":"prism","plane":"xy","range":[0,40],"profile":{"polygon":[[0,0],[30,0],[30,10],[10,10,5],[10,30],[0,30]]}}]}"#)
        #expect(l.value([10.5, 10.5, 20]) < 0 && abs(l.value([15 - 5 * 0.5.squareRoot(), 15 - 5 * 0.5.squareRoot(), 20])) < 0.01)
        // Radii larger than the side: a slot, without crossing itself.
        let slot = try solid(#"{"parts":[{"shape":"prism","plane":"xy","range":[0,40],"profile":{"polygon":[[0,0,50],[30,0,50],[30,10,50],[0,10,50]]}}]}"#)
        #expect(abs(slot.value([15, 0, 20])) < 0.02 && abs(slot.value([0, 5, 20])) < 0.02 && slot.value([0.5, 0.5, 20]) > 0)
    }

    @Test("Curves in lines, turned parts and hulls; what makes no sense is explained")
    func everywhere() throws {
        let wire = try solid(#"{"parts":[{"shape":"prism","plane":"xy","range":[0,40],"profile":{"path":[[-10,0],[0,10],[10,0]],"smooth":true,"width":2}}]}"#)
        #expect(abs(wire.value([10 * cos(1), 10 * sin(1), 20]) + 1) < 0.03)
        // A ball turned from three points.
        let ball = try solid(#"{"parts":[{"shape":"revolve","outline":[[0,-10],[10,0],[0,10]],"smooth":[1]}]}"#)
        for d in [SIMD3(1.0, 0, 0), [0.6, 0, 0.8], [0.5, 0.5, -0.5.squareRoot()]] { #expect(abs(ball.value(simd_normalize(d) * 10)) < 0.03) }
        let mesh = try ShapeMesher.mesh(ball, options: .init(cell: 1)), report = MeshAnalyzer.analyze(mesh)
        #expect(report.isWatertight && abs(report.volume! - 4 / 3 * .pi * 1000) < 15)
        _ = try solid(#"{"parts":[{"shape":"hull","loops":[{"plane":"xy","at":0,"profile":{"polygon":[[10,0],[0,10],[-10,0],[0,-10]],"smooth":true}},{"plane":"xy","at":9,"profile":{"circle":[0,0,3]}}]}]}"#)

        func fails(_ profile: String, _ words: String) {
            let e = #expect(throws: ShapeError.self) { try solid(#"{"parts":[{"shape":"prism","plane":"xy","range":[0,5],"profile":\#(profile)}]}"#) }
            #expect(e?.message.contains(words) == true)
        }
        fails(#"{"polygon":[[0,0],[9,0],[9,9]],"smooth":[3]}"#, "no point 3")
        fails(#"{"polygon":[[0,0],[9,0],[9,9]],"smooth":true,"round":1}"#, "round")
        fails(#"{"polygon":[[0,0],[9,0,2],[9,9]],"smooth":[2]}"#, "straight sides")
        fails(#"{"path":[[0,0,2],[9,0],[9,9]],"width":1}"#, "open line")
        fails(#"{"paths":[[[0,0],[9,0],[9,9]],[[0,0],[9,0],[9,9]]],"smooth":[1],"width":1}"#, "several lines")
    }

    @Test("The JSON keeps smooth as it was written")
    func roundTrip() throws {
        let text = #"{"parts":[{"plane":"xy","profile":{"polygon":[[0,0],[9,0,"r"],[9,9]],"smooth":[0]},"range":[0,5],"shape":"prism"},{"outline":[[0,0],[5,5],[0,9]],"shape":"revolve","smooth":true}],"params":{}}"#
        let m = try ShapeModel.parse(Data(text.utf8)), again = try ShapeModel.parse(m.json())
        #expect(m == again && m.parts[0].profile?.smooth == .points([0]) && m.parts[1].smooth == .all)
    }

    @Test("A measured outline becomes a few points: free curve, with its corners sharp")
    func fromMeasuredOutline() throws {
        // A bean with scan noise, repeatable.
        var rng = SplitMix(seed: 7)
        let bean = (0..<400).map { i -> SIMD2<Double> in
            let t = Double(i) * .pi / 200, r = 20 + 5 * cos(2 * t) + 2 * sin(3 * t) + (rng.unit() - 0.5) * 0.1
            return SIMD2(r * cos(t), r * sin(t))
        }
        let fit = try #require(ShapeCurve.fit(bean, tolerance: 0.25))
        #expect(fit.smooth == .all && fit.points.count <= 20 && fit.error <= 0.375)
        // A "D": two corners and an arc.
        let d = (0...100).map { i -> SIMD2<Double> in let t = Double(i) * .pi / 100 - .pi / 2; return SIMD2(15 * cos(t), 15 * sin(t)) }
        let half = try #require(ShapeCurve.fit(d, tolerance: 0.2))
        guard case .points(let smooth) = half.smooth else { Issue.record("the corners were lost"); return }
        let sharp = half.points.indices.filter { !smooth.contains($0) }
        #expect(sharp.count == 2 && half.points.count <= 10)
        #expect(sharp.allSatisfy { abs(abs(half.points[$0].y) - 15) < 0.4 })
    }

    @Test("A curved outline is meshed and evaluated quickly")
    func speed() throws {
        let ring = (0..<24).map { i in let t = Double(i) * .pi / 12, r = 40 + 6 * cos(3 * t); return "[\(r * cos(t)),\(r * sin(t))]" }.joined(separator: ",")
        let s = try solid(#"{"parts":[{"shape":"prism","plane":"xy","range":[0,12],"round":1,"profile":{"polygon":[\#(ring)],"smooth":true}}]}"#)
        let start = Date(), mesh = try ShapeMesher.mesh(s, options: .init(cell: 1))
        print("curved mesh: \(mesh.triangleCount) triangles in \(Date().timeIntervalSince(start)) s")
        #expect(MeshAnalyzer.analyze(mesh).isWatertight)
    }
}
