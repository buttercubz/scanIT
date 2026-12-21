import CoreGraphics
import Foundation
import ScanCore
import simd
import Testing
@testable import ReconEngine

@Suite struct BoxSegmenterTests {
    static func mask(_ rects: [CGRect], width: Int = 100, height: Int = 100) -> LiveObjectMask {
        var v = [UInt8](repeating: 0, count: width * height)
        for y in 0..<height { for x in 0..<width where rects.contains(where: { $0.contains(CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)) }) { v[y * width + x] = 255 } }
        return LiveObjectMask(width: width, height: height, values: v)
    }

    /// A fan behind it sticks out of the box only in some photos; a piece missing from the mesh, in almost all of them.
    @Test func tellsAMissingPieceFromTheBackground() {
        let box = CGRect(x: 0.3, y: 0.3, width: 0.3, height: 0.4)
        let part = CGRect(x: 30, y: 30, width: 30, height: 40), behind = CGRect(x: 60, y: 10, width: 25, height: 40)
        #expect(PartMasks.outsideFraction(Self.mask([part]), of: box) < 0.01)
        let out = PartMasks.outsideFraction(Self.mask([part, behind]), of: box)
        #expect(out > 0.3)
        #expect(PartMasks.holdsPart([0, 0, out, 0, 0, out, 0, 0, out, 0]), "one in three: it is the background")
        #expect(!PartMasks.holdsPart([out, out, out, 0, out, out, out, out]), "almost all: the mesh is missing something")
        #expect(PartMasks.holdsPart([out, out]), "with two photos there is no telling")
    }

    @Test func rejectsWhatDoesNotFillTheBox() {
        let box = CGRect(x: 0.2, y: 0.2, width: 0.4, height: 0.6)
        #expect(BoxSegmenter.fills(CGRect(x: 0.21, y: 0.22, width: 0.38, height: 0.55), box))
        #expect(!BoxSegmenter.fills(CGRect(x: 0.2, y: 0.2, width: 0.4, height: 0.2), box), "just a piece")
        #expect(!BoxSegmenter.fills(CGRect(x: 0.7, y: 0.2, width: 0.2, height: 0.6), box), "something else")
    }

    /// A silhouette that fills the box but does not contain the part (the sheet around it) is not valid.
    @Test func theSilhouetteMustContainTheMesh() {
        let box = CGRect(x: 0.2, y: 0.2, width: 0.6, height: 0.6)
        let points = stride(from: 0.32, through: 0.68, by: 0.04).flatMap { x in stride(from: 0.32, through: 0.68, by: 0.04).map { CGPoint(x: x, y: $0) } }
        let view = PartMasks.MeshView(box: box, points: points)
        #expect(view.inside(Self.mask([CGRect(x: 30, y: 30, width: 40, height: 40)])) == 1)
        let ring = Self.mask([CGRect(x: 20, y: 20, width: 60, height: 10), CGRect(x: 20, y: 70, width: 60, height: 10), CGRect(x: 20, y: 20, width: 10, height: 60), CGRect(x: 70, y: 20, width: 10, height: 60)])
        #expect(BoxSegmenter.fills(ring.boundingBox!, box))
        #expect(view.inside(ring) < 0.1)
    }

    /// Masks made with the previous segmenter are redone once, and only if the new one is available.
    @Test func redoesOldMasksOnce() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var m = SessionManifest(name: "t", captureMode: .heif48)
        let folder = try SessionFolder.create(at: root, manifest: m)
        try FileManager.default.createDirectory(at: folder.exportsDirectory, withIntermediateDirectories: true)
        m.guided = GuidedCaptureInfo()
        for i in 1...3 { m.shots.append(ShotRecord(index: i, frameFile: "frames/\(i).heic", sha256: "x", byteCount: 1, ring: .low)) }
        #expect(!PartMasks.shouldRedoWithMesh(folder: folder, manifest: m, boxReady: true), "without part masks")
        for i in m.shots.indices { m.shots[i].maskFile = PartMasks.path(index: i + 1) }
        #expect(PartMasks.shouldRedoWithMesh(folder: folder, manifest: m, boxReady: true), "the iPhone ones")
        #expect(!PartMasks.shouldRedoWithMesh(folder: folder, manifest: m, boxReady: false), "guided and without the new one: they are valid")
        func save(fromBox: Bool?, shots: [Int]) throws {
            let r = PartMasks.Report(generatedAt: Date(), regionSource: "mesh", shots: shots.map { .init(index: $0, method: "box", coverage: 0.1) },
                                     failed: [], seconds: 1, fromBox: fromBox)
            try ScanJSON.encoder().encode(r).write(to: PartMasks.reportURL(folder))
        }
        try save(fromBox: nil, shots: [1, 2, 3])
        #expect(PartMasks.shouldRedoWithMesh(folder: folder, manifest: m, boxReady: true), "report from an earlier version")
        try save(fromBox: true, shots: [1, 2, 3])
        #expect(!PartMasks.shouldRedoWithMesh(folder: folder, manifest: m, boxReady: true))
        try save(fromBox: true, shots: [1, 2])
        #expect(PartMasks.shouldRedoWithMesh(folder: folder, manifest: m, boxReady: true), "one more photo has arrived")
    }

    /// Two programs that use the model for the first time at once do it one after the other.
    @Test func firstUseGoesOneAtATime() async {
        actor Seen { var inside = 0, most = 0; func enter() { inside += 1; most = max(most, inside) }; func leave() { inside -= 1 } }
        let seen = Seen(), lock = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: lock) }
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<4 { group.addTask { await FirstUse.alone(lock: lock) { await seen.enter(); usleep(20_000); await seen.leave() } } }
        }
        #expect(await seen.most == 1)
    }

    /// Dark part against something dark behind it: with the box only the part comes out.
    @Test func leavesOutWhatIsBehind() async throws {
        guard await BoxSegmenter.isReady(patience: 0) else { return } // macOS 26 or model not downloaded
        let w = 900, h = 1200
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(red: 0.85, green: 0.82, blue: 0.76, alpha: 1); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setFillColor(red: 0.05, green: 0.12, blue: 0.3, alpha: 1); ctx.fillEllipse(in: CGRect(x: 480, y: 620, width: 380, height: 380))
        let part = CGRect(x: 250, y: 300, width: 260, height: 480)
        ctx.setFillColor(gray: 0.13, alpha: 1); ctx.fill(part)
        let box = CGRect(x: part.minX / Double(w), y: 1 - part.maxY / Double(h), width: part.width / Double(w), height: part.height / Double(h))
        let mask = try #require(try await BoxSegmenter.mask(ctx.makeImage()!, box: box))
        var both = 0, any = 0
        for y in 0..<h { for x in 0..<w {
            let a = mask.contains(x: x, y: y), b = box.contains(CGPoint(x: (Double(x) + 0.5) / Double(w), y: (Double(y) + 0.5) / Double(h)))
            if a && b { both += 1 }; if a || b { any += 1 }
        } }
        #expect(Double(both) / Double(any) > 0.9)
    }

    /// RealityKit fails with the masks and the run is repeated without them, bounded to the part. On a real aerosol can the
    /// box came from the sparse points, the shiny cap had none, and the part ended up 166 mm out of 207. The silhouettes
    /// see it whole.
    @Test func theFallbackBoxCoversWhatHasNoPoints() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var m = SessionManifest(name: "lata", captureMode: .heif48)
        let folder = try SessionFolder.create(at: root, manifest: m)
        let k = CameraIntrinsics(fx: 600, fy: 600, cx: 240, cy: 320, referenceSize: PixelSize(width: 480, height: 640))
        // Can of 1 × 1 and 3 high (model system, Y up) seen from 16 sides and two heights.
        var entries: [PoseFile.Entry] = []
        for i in 0..<16 {
            let a = Float(i) / 16 * 2 * .pi, eye = SIMD3<Float>(cos(a) * 6, i % 2 == 0 ? 2.5 : 4.5, sin(a) * 6)
            let z = simd_normalize(eye - [0, 1.5, 0]), x = simd_normalize(simd_cross([0, 1, 0], z)), y = simd_cross(z, x)
            entries.append(.init(id: i + 1, pose: CameraPose(translation: eye, rotation: simd_quatf(simd_float3x3(x, y, z)))))
            var s = ShotRecord(index: i + 1, frameFile: "frames/\(i + 1).heic", sha256: "\(i)", byteCount: 1, imageSize: k.referenceSize, ring: .mid)
            s.intrinsics = k
            s.maskFile = PartMasks.path(index: i + 1)
            m.shots.append(s)
        }
        try folder.writeManifest(m)
        let poses = PoseFile(entries: entries)
        try ScanJSON.encoder().encode(poses).write(to: folder.posesURL)
        let mesh = TriangleMesh(positions: [[-0.5, 0, -0.5], [0.5, 3, 0.5]], indices: [])
        let (cameras, _) = Diagnostics.cameras(folder: folder, manifest: m, poses: poses, frame: PartFrame.make(manifest: m, mesh: mesh, tableUp: nil))
        let frame = PartFrame.make(manifest: m, mesh: mesh, tableUp: nil)
        for c in cameras {
            var v = [UInt8](repeating: 0, count: 120 * 160)
            for i in 0...40 { for j in 0...120 { for l in 0...40 where [i, l].contains(0) || [i, l].contains(40) || j == 120 || j == 0 {
                let p = SIMD3<Float>(-0.5 + Float(i) / 40, Float(j) / 40, -0.5 + Float(l) / 40)
                guard let q = c.pixel(frame.apply(p)) else { continue }
                let x = Int(q.x / c.width * 120), y = Int(q.y / c.height * 160)
                if x >= 0, y >= 0, x < 120, y < 160 { v[y * 120 + x] = 255 }
            } } }
            // One in four also takes some of the background with it.
            if c.shotIndex % 4 == 0 { for y in 0..<60 { for x in 80..<120 { v[y * 120 + x] = 255 } } }
            try AuxiliaryImageIO.writeMaskTIFF(values: v, width: 120, height: 160, to: folder.resolve(PartMasks.path(index: c.shotIndex)))
        }
        // Points only in the lower two thirds.
        var points: [SIMD3<Float>] = []
        for n in 0..<400 {
            let x: Float = n % 2 == 0 ? -0.45 : 0.45, y = Float(n % 100) / 50, z = Float(n % 9) / 10 - 0.4
            points.append(SIMD3(x, y, z))
        }
        let box = try #require(AutoPipeline.maskVolume(folder: folder, manifest: m, posesURL: folder.posesURL, points: points))
        let lo = box.corners.reduce(box.corners[0], simd_min), hi = box.corners.reduce(box.corners[0], simd_max)
        #expect(hi.y > 2.95 && hi.y < 3.6, "it reaches all the way up")
        #expect(lo.y < 0.05 && lo.y > -0.6)
        #expect(hi.x < 1.1 && lo.x > -1.1 && hi.z < 1.1 && lo.z > -1.1, "the background stuff does not enlarge it")
    }
}
