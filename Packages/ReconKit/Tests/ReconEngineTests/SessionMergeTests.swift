import Foundation
import Testing
@testable import ReconEngine
@testable import ScanCore

@Suite("Merging scans")
struct SessionMergeTests {
    static func session(at root: URL, name: String, shots: Int, depth: DepthSource?) throws -> SessionFolder {
        var m = SessionManifest(name: name, captureMode: .heif48, depthSource: depth ?? .none)
        let folder = try SessionFolder.create(at: root.appending(path: name), manifest: m)
        for dir in [folder.framesDirectory, folder.masksDirectory, folder.depthDirectory] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        for i in 1...shots {
            let frame = "frames/\(SessionFolder.padded(i)).heic"
            try Data("photo \(name) \(i)".utf8).write(to: try folder.resolve(frame))
            var s = ShotRecord(index: i, frameFile: frame, sha256: "\(name)\(i)", byteCount: 8, ring: .low)
            let mask = SessionFolder.partMaskFileName(index: i)
            try Data("mask".utf8).write(to: try folder.resolve(mask))
            s.maskFile = mask
            if depth != nil {
                let d = SessionFolder.depthFileName(index: i)
                try Data("depth \(i)".utf8).write(to: try folder.resolve(d))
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
        let guided = try Self.session(at: root, name: "guided", shots: 3, depth: nil)
        let front = try Self.session(at: root, name: "front", shots: 2, depth: .truedepth)
        let report = try SessionMerge.merge(into: guided, from: front)
        #expect(report.added == 2 && report.withDepth == 2 && report.withMask == 2 && report.depthSources == [.truedepth])
        let m = try guided.readManifest()
        #expect(m.shots.map(\.index) == [1, 2, 3, 1001, 1002])
        let added = m.shots.filter { $0.index > 3 }
        // Files copied with their new number, the source of each depth and without the pose from another ARKit world.
        #expect(added.allSatisfy { $0.depthSource == .truedepth && $0.arkit == nil && $0.hasPartMask })
        #expect(try String(contentsOf: guided.resolve(added[0].frameFile), encoding: .utf8) == "photo front 1")
        #expect(try String(contentsOf: guided.resolve(added[1].depthFile!), encoding: .utf8) == "depth 2")
        #expect(m.hasDepth && m.shots.filter { m.hasMetricDepth($0) }.map(\.index) == [1001, 1002])
        // The original does not change; merging the same thing twice, or with itself, is not possible.
        #expect(try front.readManifest().shots.count == 2)
        #expect(throws: SessionMerge.MergeError.alreadyMerged) { try SessionMerge.merge(into: guided, from: front) }
        #expect(throws: SessionMerge.MergeError.sameSession) { try SessionMerge.merge(into: guided, from: guided) }
    }
}
