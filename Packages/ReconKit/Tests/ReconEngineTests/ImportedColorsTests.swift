import CoreGraphics
import Foundation
import ImageIO
import simd
import Testing
import UniformTypeIdentifiers
@testable import ReconEngine
@testable import ScanCore

@Suite("Meshes made elsewhere, with their colors")
struct ImportedColorsTests {
    /// A box like the scanned one, in mm and in its place; `corner` adds what each face needs (UV, material, color).
    static func box(_ folder: SessionFolder, vertex: (SIMD3<Float>) -> String = { _ in "" }, head: String = "", top: String = "", rest: String = "") throws -> String {
        let b = try PrintPart.prepare(folder: folder).part.mesh.bounds, lo = b.min, hi = b.max
        var text = head
        for i in 0..<8 {
            let p = SIMD3(i & 1 == 0 ? lo.x : hi.x, i & 2 == 0 ? lo.y : hi.y, i & 4 == 0 ? lo.z : hi.z)
            text += "v \(p.x) \(p.y) \(p.z)\(vertex(p))\n"
        }
        text += "vt 0 0\nvt 1 0\nvt 1 1\nvt 0 1\n"
        text += top + "f 5/1 6/2 8/3 7/4\n" + rest
        for f in [[1, 3, 4, 2], [1, 2, 6, 5], [3, 7, 8, 4], [1, 5, 7, 3], [2, 4, 8, 6]] { text += "f " + f.map(String.init).joined(separator: " ") + "\n" }
        return text
    }

    /// Color with which the viewer shows the triangle closest to a point (0…1 of the part's box).
    static func color(_ views: ViewerLayers.PrintedViews, at where_: SIMD3<Double>) throws -> SIMD3<Int> {
        let obj = try #require(views.textured), frame = views.frame
        let p = obj.mesh.positions.map { frame.apply(SIMD3<Double>($0)) }
        let lo = p.reduce(SIMD3(repeating: Double.infinity), simd_min), hi = p.reduce(SIMD3(repeating: -Double.infinity), simd_max), wanted = lo + (hi - lo) * where_
        func center(_ t: Int) -> SIMD3<Double> { (0..<3).reduce(.zero) { $0 + p[Int(obj.mesh.indices[3 * t + $1])] } / 3 }
        let t = try #require((0..<obj.mesh.triangleCount).min { simd_distance(center($0), wanted) < simd_distance(center($1), wanted) })
        let uv = (0..<3).reduce(SIMD2<Float>.zero) { $0 + obj.uvs[Int(obj.cornerUVIndices[3 * t + $1])] } / 3
        let url = try #require(obj.materials[Int(obj.triangleMaterials[t])].diffuseTexture)
        let image = try #require(CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        var pixel = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let c = try #require(CGContext(data: &pixel, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                       space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        c.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let i = 4 * (min(image.height - 1, Int((1 - uv.y) * Float(image.height))) * image.width + min(image.width - 1, Int(uv.x * Float(image.width))))
        return SIMD3(Int(pixel[i]), Int(pixel[i + 1]), Int(pixel[i + 2]))
    }

    static func near(_ a: SIMD3<Int>, _ b: SIMD3<Int>) -> Bool { (0..<3).allSatisfy { abs(a[$0] - b[$0]) < 12 } }

    /// Left half green, right half blue.
    static func writeTexture(_ url: URL) throws {
        let c = try #require(CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                       bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        c.setFillColor(CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: 32, height: 64))
        c.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1)); c.fill(CGRect(x: 32, y: 0, width: 32, height: 64))
        let out = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(out, try #require(c.makeImage()), nil)
        #expect(CGImageDestinationFinalize(out))
    }

    @Test("Textures and material colors come along, and they follow the part to another scale and another reconstruction")
    func texturesAndMaterials() async throws {
        let folder = try ExactModelTests.session(), outside = folder.root.appending(path: "blender", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder.root) }
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Self.writeTexture(outside.appending(path: "my top.png"))
        try "newmtl top\nKd 1 1 1\nmap_Kd my top.png\nnewmtl body\nKd 0.9 0.1 0.1\n".write(to: outside.appending(path: "p.mtl"), atomically: true, encoding: .utf8)
        try Self.box(folder, head: "mtllib p.mtl\n", top: "usemtl top\n", rest: "usemtl body\n").write(to: outside.appending(path: "p.obj"), atomically: true, encoding: .utf8)

        let box = AssistantToolbox(context: try Diagnostics.run(folder: folder, renderImages: false), photosAllowed: true)
        func call(_ name: String, _ json: String) async -> (text: String, images: Int) {
            let out = await box.execute(ToolCall(id: "1", name: name, argumentsJSON: Data(json.utf8)))
            return (out.parts.compactMap { if case .text(let t) = $0 { t } else { nil } }.joined(separator: "\n"), out.parts.filter { if case .image = $0 { true } else { false } }.count)
        }
        let done = await call("import_model", #"{"path":"\#(outside.appending(path: "p.obj").path)","title":"From Blender","reason":"test"}"#)
        #expect(done.text.contains("1 texture and 1 plain color"), "\(done.text)")
        // What was brought is in the scan: the original folder is no longer needed.
        try FileManager.default.removeItem(at: outside)

        func check() throws {
            let views = try #require(ViewerLayers.printedViews(folder: folder))
            #expect(try Self.near(Self.color(views, at: [0.25, 0.5, 1]), [0, 255, 0]))
            #expect(try Self.near(Self.color(views, at: [0.75, 0.5, 1]), [0, 0, 255]))
            #expect(try Self.near(Self.color(views, at: [0, 0.5, 0.5]), [230, 26, 26]))
            #expect(try Self.near(Self.color(views, at: [0.5, 0, 0.3]), [230, 26, 26]))
        }
        try check()
        let seen = await call("view_part", #"{"mesh":"print","mode":"texture","direction":"iso","azimuth_deg":0,"elevation_deg":0,"markers":"none"}"#)
        #expect(seen.images == 1 && !seen.text.contains("only exists"), "\(seen.text)")

        _ = await call("set_scale", #"{"mode":"reference","real_mm":44,"measured_mm":40,"reason":"test"}"#)
        try check()
        let q = simd_quatf(angle: 0.7, axis: simd_normalize([0.2, 1, 0.1]))
        var poses = try ScanJSON.decoder().decode(PoseFile.self, from: Data(contentsOf: folder.posesURL))
        poses.entries = poses.entries.map { e in .init(id: e.id, pose: CameraPose(translation: 1.25 * q.act(e.pose.translation) + [0.3, -0.1, 0.2], rotation: q * e.pose.quaternion)) }
        try ScanJSON.encoder().encode(poses).write(to: folder.posesURL)
        try check()
    }

    @Test("Vertex colors also count; a lone gray does not, and a missing texture is reported")
    func vertexColorsAndNothing() throws {
        let folder = try ExactModelTests.session(), file = folder.root.appending(path: "p.obj")
        defer { try? FileManager.default.removeItem(at: folder.root) }
        let middle = try PrintPart.prepare(folder: folder).part.mesh.bounds
        // Yellow on the left, purple on the right.
        try Self.box(folder, vertex: { $0.x < (middle.min.x + middle.max.x) / 2 ? " 1 1 0" : " 0.5 0 0.5" }).write(to: file, atomically: true, encoding: .utf8)
        let painted = try ModelWorkshop.importMesh(file, folder: folder)
        #expect(painted.colors.contains("plain colors") && painted.exact.colors == "exact/\(painted.exact.id).colors")
        try folder.updateManifest { $0.printPrep = PrintPrep(); $0.printPrep?.exactModel = painted.exact.id }
        let views = try #require(ViewerLayers.printedViews(folder: folder))
        #expect(try Self.near(Self.color(views, at: [0, 0.5, 0.5]), [255, 255, 0]))
        #expect(try Self.near(Self.color(views, at: [1, 0.5, 0.5]), [128, 0, 128]))
        #expect(try ModelWorkshop.importMesh(file, folder: folder, ownColors: false).exact.colors == nil)

        try "newmtl a\nKd 0.8 0.8 0.8\nmap_Kd lost.png\n".write(to: folder.root.appending(path: "p.mtl"), atomically: true, encoding: .utf8)
        try Self.box(folder, head: "mtllib p.mtl\nusemtl a\n").write(to: file, atomically: true, encoding: .utf8)
        let gray = try ModelWorkshop.importMesh(file, folder: folder)
        #expect(gray.exact.colors == nil && gray.colors.contains("brings no colors") && gray.colors.contains("lost.png"), "\(gray.colors)")
    }

    @Test("A curved section comes with a few points ready to copy into the model")
    func sectionCurve() throws {
        let json = #"{"parts":[{"shape":"prism","plane":"xy","range":[0,10],"profile":{"polygon":[[30,0],[20,18],[0,12],[-24,16],[-30,0],[-16,-14],[4,-10],[22,-16]],"smooth":true}}]}"#
        let mesh = try ShapeModel.parse(Data(json.utf8)).printMesh(finest: 0.6)
        let loop = try #require(try PhotoTools.section(mesh, place: ShapePlacement(nil), plane: .xy, at: 5).first), curve = try #require(loop.curve)
        #expect(curve.smooth == .all && curve.points.count <= 20 && curve.points.count < loop.points.count, "\(curve.points.count) of \(loop.points.count)")
        let again = try ShapeModel(parts: [{ var n = ShapeModel.Node(.prism); (n.plane, n.range) = (.xy, [0, 10])
            n.profile = .init(polygon: curve.points.map { [.value($0.x), .value($0.y)] }, smooth: curve.smooth); return n }()]).printMesh(finest: 0.6)
        let field = try #require(MeshDistanceField(mesh))
        #expect(again.positions.allSatisfy { abs(field.value(SIMD3<Double>($0))) < 0.45 })
    }
}
