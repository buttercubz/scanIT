import Foundation
import Testing
@testable import ReconEngine
@testable import ScanCore

@Suite("Combinar escaneos")
struct SessionMergeTests {
    static func session(at root: URL, name: String, shots: Int, depth: DepthSource?) throws -> SessionFolder {
        var m = SessionManifest(name: name, captureMode: .heif48, depthSource: depth ?? .none)
        let folder = try SessionFolder.create(at: root.appending(path: name), manifest: m)
        for dir in [folder.framesDirectory, folder.masksDirectory, folder.depthDirectory] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        for i in 1...shots {
            let frame = "frames/\(SessionFolder.padded(i)).heic"
            try Data("foto \(name) \(i)".utf8).write(to: try folder.resolve(frame))
            var s = ShotRecord(index: i, frameFile: frame, sha256: "\(name)\(i)", byteCount: 8, ring: .low)
            let mask = SessionFolder.partMaskFileName(index: i)
            try Data("máscara".utf8).write(to: try folder.resolve(mask))
            s.maskFile = mask
            if depth != nil {
                let d = SessionFolder.depthFileName(index: i)
                try Data("profundidad \(i)".utf8).write(to: try folder.resolve(d))
                s.depthFile = d
                s.depthAccuracy = "absolute"
            }
            s.arkit = ARKitShotPose(pass: 1, position: Vector3(x: 0, y: 0, z: 0), forward: Vector3(x: 0, y: 0, z: -1), transform: [])
            m.shots.append(s)
        }
        try folder.writeManifest(m)
        return folder
    }

    @Test func addsTheOtherScanPhotosWithTheirDepth() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "merge-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let guided = try Self.session(at: root, name: "guiada", shots: 3, depth: nil)
        let front = try Self.session(at: root, name: "frontal", shots: 2, depth: .truedepth)
        let report = try SessionMerge.merge(into: guided, from: front)
        #expect(report.added == 2 && report.withDepth == 2 && report.withMask == 2 && report.depthSources == [.truedepth])
        let m = try guided.readManifest()
        #expect(m.shots.map(\.index) == [1, 2, 3, 1001, 1002])
        let added = m.shots.filter { $0.index > 3 }
        // Archivos copiados con su número nuevo, la fuente de cada profundidad y sin la pose de otro mundo de ARKit.
        #expect(added.allSatisfy { $0.depthSource == .truedepth && $0.arkit == nil && $0.hasPartMask })
        #expect(try String(contentsOf: guided.resolve(added[0].frameFile), encoding: .utf8) == "foto frontal 1")
        #expect(try String(contentsOf: guided.resolve(added[1].depthFile!), encoding: .utf8) == "profundidad 2")
        #expect(m.hasDepth && m.shots.filter { m.hasMetricDepth($0) }.map(\.index) == [1001, 1002])
        // La original no cambia; combinar dos veces lo mismo, o consigo mismo, no se puede.
        #expect(try front.readManifest().shots.count == 2)
        #expect(throws: SessionMerge.MergeError.alreadyMerged) { try SessionMerge.merge(into: guided, from: front) }
        #expect(throws: SessionMerge.MergeError.sameSession) { try SessionMerge.merge(into: guided, from: guided) }
    }
}
