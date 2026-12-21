import Foundation
import ScanCore
import Testing
import simd
@testable import ReconEngine

/// The face the part rests on: risers, and photos of the flipped part that fit (or not) with the rest.
@Suite struct UndersideTests {
    /// Sheet in the plane y = 0 of the model, in meters.
    static func sheet() throws -> MarkerScaleEstimate {
        let q = simd_quatd(angle: .pi / 2, axis: [1, 0, 0])
        return try ScanJSON.decoder().decode(MarkerScaleEstimate.self, from: Data("""
        {"factor":1,"relativeMAD":0.001,"markersUsed":8,"sightingsUsed":100,"shotsUsed":30,"reprojectionRMSPixels":1,
         "residualRMSMillimeters":0.4,"residualMaxMillimeters":0.6,"focalNormalized":0.8,"focalSource":"estimated",
         "convention":"openGL","sheet":{"layoutVersion":1},
         "sheetRotation":[\(q.imag.x),\(q.imag.y),\(q.imag.z),\(q.real)],"sheetTranslationMillimeters":[0,0,0],
         "estimatedAt":"2026-12-18T15:28:14Z"}
        """.utf8))
    }

    /// Box of 40 × 40 × 30 mm with its base at `base` mm, on three posts if it is lifted, over a sheet of paper.
    static func scan(base: Double) -> TriangleMesh {
        let b = Float(base / 1000)
        var (positions, indices) = GuidedProcessingTests.box(min: [-0.02, b, -0.02], max: [0.02, b + 0.03, 0.02], offset: 0)
        func add(_ m: TriangleMesh) {
            let n = UInt32(positions.count)
            positions += m.positions
            indices += m.indices.map { $0 + n }
        }
        if base > 0 {
            for (x, y) in [(-9.0, -9.0), (9.0, -9.0), (0.0, 9.0)] {
                var post = Risers.post(height: base, center: [x, y])
                post.positions = post.positions.map { SIMD3($0.x / 1000, $0.z / 1000, -$0.y / 1000) }
                add(post)
            }
        }
        // More than the 100 vertices the crop asks for.
        let n = 16
        for i in 0..<n { for j in 0..<n {
            let x = Float(i) / Float(n - 1) * 0.038 - 0.019, z = Float(j) / Float(n - 1) * 0.038 - 0.019, y = b + 0.0299
            add(TriangleMesh(positions: [[x, y, z], [x + 0.0005, y, z], [x, y, z + 0.0005]], indices: [0, 2, 1]))
        } }
        add(TriangleMesh(positions: [[-0.1, 0, -0.1], [0.1, 0, -0.1], [0.1, 0, 0.1], [-0.1, 0, 0.1]], indices: [0, 2, 1, 0, 3, 2]))
        return TriangleMesh(positions: positions, indices: indices)
    }

    @Test("Three printable risers, closed and of the requested height") func risers() {
        let m = Risers.printable(height: 12), a = MeshAnalyzer.analyze(m)
        #expect(a.boundaryEdges == 0 && a.nonManifoldEdges == 0 && a.components.count == 3 && (a.volume ?? 0) > 0)
        #expect(m.bounds.min.z == 0 && m.bounds.max.z == 12)
    }

    @Test("On risers the cut is made at their height: no posts, no paper, and the part keeps its size") func cutsAtTheRisers() throws {
        let mesh = Self.scan(base: 12), sheet = try Self.sheet()
        let guided = GuidedCaptureInfo(passes: [.init(id: 1, flipped: false, center: Vector3(x: 0, y: 0.025, z: 0), radius: 0.03, height: 0.045, tableHeight: 0, targetsTotal: 60)])
        let align = GuidedProcessingTests.identityAlignment()
        for crop in [try #require(CropVolume.make(sheet: sheet, mesh: mesh, paper: nil, multiPass: false, raised: 12)),
                     try #require(CropVolume.make(guided: guided, alignments: align, sheet: sheet, raised: 12)),
                     try #require(CropVolume.make(guided: guided, alignments: align, raised: 12))] {
            let out = MeshCrop.apply(crop, to: mesh).0, y = out.positions.map(\.y)
            #expect(abs(y.max()! - 0.042) < 1e-5 && y.min()! > 0.0119 && y.min()! < 0.0127, "\(y.min()!)")
            #expect(out.positions.allSatisfy { abs($0.x) < 0.0201 && abs($0.z) < 0.0201 })
        }
        // As before, the posts and the paper under it stayed on the part.
        let before = MeshCrop.apply(try #require(CropVolume.make(sheet: sheet, mesh: mesh, paper: nil, multiPass: false)), to: mesh).0
        #expect(before.positions.contains { $0.y < 0.002 })
    }

    @Test("Risers that were not there are noticed") func missingRisers() throws {
        let (n, offset, k) = try #require(CropVolume.sheetPlane(try Self.sheet()))
        func gap(_ base: Double) throws -> Double { try #require(RiserCheck.gap(mesh: Self.scan(base: base), normal: n, offset: offset / k, millimetersPerUnit: k, raised: 12)) }
        #expect(try gap(12) > 0.6)
        #expect(try gap(0) < RiserCheck.minimumGap)
    }

    @Test("The bottom counts as seen only if its photos fit with the rest") func evidence() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "underside-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        var m = SessionManifest(name: "x", captureMode: .heif48)
        m.markerScale = try Self.sheet()
        m.shots = (1...40).map { i in
            var s = ShotRecord(index: i, frameFile: "frames/\(i).jpg", sha256: "", byteCount: 0, ring: i > 30 ? .flipped : .mid, capturedAt: Date())
            s.requested = i == 30 ? true : nil
            return s
        }
        let folder = try SessionFolder.create(at: root, manifest: m)
        try FileManager.default.createDirectory(at: folder.exportsDirectory, withIntermediateDirectories: true)
        func locate(_ below: ClosedRange<Int>?) throws {
            let entries = (1...29).map { PoseFile.Entry(id: $0, pose: CameraPose(translation: [0.2, 0.2, 0], rotation: simd_quatf(ix: 0, iy: 0, iz: 0, r: 1))) }
                + (below.map(Array.init) ?? []).map { PoseFile.Entry(id: $0, pose: CameraPose(translation: [0.1, -0.2, 0], rotation: simd_quatf(ix: 0, iy: 0, iz: 0, r: 1))) }
            try ScanJSON.encoder().encode(PoseFile(entries: entries)).write(to: folder.posesURL)
        }
        func evidence(_ m: SessionManifest) -> Underside { Underside.evidence(folder: folder, manifest: m, alignment: nil) }
        // Ten photos of the bottom, but none located: before, the base was left open and with paper.
        try locate(nil)
        #expect(evidence(m) == .apart(photos: 10))
        let mesh = Self.scan(base: 0)
        #expect(try #require(PartGeometry.currentCrop(folder: folder, manifest: m, alignment: nil, rawMesh: mesh)).planes.allSatisfy(\.capsBase))
        try locate(31...32)
        #expect(!evidence(m).isSeen, "with two there is not enough")
        try locate(31...38)
        #expect(evidence(m) == .seen(photos: 8))
        #expect(try #require(PartGeometry.currentCrop(folder: folder, manifest: m, alignment: nil, rawMesh: mesh)).planes.allSatisfy { !$0.capsBase })
        // Those that depend on the sheet and the table: neither the flipped ones nor the requested one.
        #expect(Underside.fixedShots(m) == Set(1...29))
        m.shots.removeLast(11)
        #expect(evidence(m) == .unseen && Underside.fixedShots(m) == nil)
    }

    @Test("The riser height travels in session.json, and an absurd one is ignored") func manifest() throws {
        var m = SessionManifest(name: "x", captureMode: .heif48)
        m.raisedMillimeters = 12.5
        let data = try ScanJSON.encoder().encode(m)
        #expect(try ScanJSON.decoder().decode(SessionManifest.self, from: data).raisedMillimeters == 12.5)
        let absurd = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "12.5", with: "900")
        #expect(try ScanJSON.decoder().decode(SessionManifest.self, from: Data(absurd.utf8)).raisedMillimeters == nil)
        // While scanning the iPhone rules; once finished, what was corrected on the Mac, also if it was removing them.
        var mac = m
        mac.raisedMillimeters = nil
        #expect(mac.mergingCapture(from: m).raisedMillimeters == 12.5)
        mac.captureFinishedAt = Date()
        #expect(mac.mergingCapture(from: m).raisedMillimeters == nil)
    }
}
