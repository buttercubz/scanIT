import Foundation
import ScanCore

/// Combining two scans of the same part: the photos (with their mask and depth) of one move to the other and everything is
/// reconstructed together. Intended for the normal scan with the rear camera (guided dome, good photos) plus a scan with
/// the front camera's TrueDepth (infrared depth in meters): RealityKit joins the photos from both cameras because they see
/// the same part, and the depth provides the scale and helps with the shape.
///
/// The incoming shots do not bring their ARKit pose (it is from another ARKit world): the scale and the ARKit crop still
/// come from those of the destination scan.
public enum SessionMerge {
    public struct Report: Sendable, Equatable {
        public var added: Int
        public var withDepth: Int
        public var withMask: Int
        public var depthSources: [DepthSource]
        public var text: String {
            "\(added) photos added" + (withDepth > 0 ? " · \(withDepth) with depth " + depthSources.map(\.displayName).joined(separator: "/") : "")
                + (withMask > 0 ? " · \(withMask) with mask" : "")
        }
    }

    public enum MergeError: Error, LocalizedError, Equatable {
        case sameSession
        case nothingToAdd
        case alreadyMerged

        public var errorDescription: String? {
            switch self {
            case .sameSession: "A scan cannot be combined with itself."
            case .nothingToAdd: "The other scan has no photos."
            case .alreadyMerged: "That scan is already combined with this one."
            }
        }
    }

    static let firstMergedIndex = 1001

    /// Copies the active photos from `source` into `destination` (does not touch `source`). The destination is left pending
    /// processing.
    @discardableResult
    public static func merge(into destination: SessionFolder, from source: SessionFolder) throws -> Report {
        guard destination.root != source.root else { throw MergeError.sameSession }
        let src = try source.readManifest()
        let shots = src.activeShots
        guard !shots.isEmpty else { throw MergeError.nothingToAdd }
        let fm = FileManager.default
        let dest = try destination.readManifest()
        let marker = "Combined with “\(src.name)” (\(src.sessionID.uuidString))"
        guard !(dest.notes ?? "").contains(src.sessionID.uuidString) else { throw MergeError.alreadyMerged }
        for dir in [destination.framesDirectory, destination.masksDirectory, destination.depthDirectory, destination.metaDirectory] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        // Numbered separately: if the iPhone keeps adding photos to this scan, its numbers do not overwrite these.
        var next = max(dest.nextShotIndex, firstMergedIndex)
        var added: [ShotRecord] = []
        var copied: [URL] = []
        do {
            for shot in shots {
                let index = next
                next += 1
                func copy(_ path: String?, as newPath: (Int) -> String) throws -> String? {
                    guard let path, let from = try? source.resolve(path), fm.fileExists(atPath: from.path) else { return nil }
                    let relative = newPath(index)
                    let to = try destination.resolve(relative)
                    try? fm.removeItem(at: to)
                    try fm.copyItem(at: from, to: to)
                    copied.append(to)
                    return relative
                }
                let ext = (shot.frameFile as NSString).pathExtension
                guard let frame = try copy(shot.frameFile, as: { "frames/\(SessionFolder.padded($0)).\(ext)" }) else { continue }
                var record = shot
                record.index = index
                record.frameFile = frame
                record.maskFile = try copy(shot.maskFile, as: { shot.hasPartMask ? SessionFolder.partMaskFileName(index: $0) : SessionFolder.maskFileName(index: $0) })
                if record.maskFile == nil { record.maskSHA256 = nil }
                record.depthFile = try copy(shot.depthFile, as: SessionFolder.depthFileName(index:))
                if record.depthFile == nil {
                    record.depthSHA256 = nil
                    record.depthAccuracy = nil
                    record.depthSource = nil
                } else {
                    // The destination has photos from other sources: each one says its own.
                    record.depthSource = src.depthSource(of: shot)
                }
                record.metaFile = try copy(shot.metaFile, as: SessionFolder.metaFileName(index:))
                // Its ARKit pose is from another world, and its dome point from another dome.
                record.arkit = nil
                record.domeTarget = nil
                record.mergedFrom = src.sessionID
                if src.complements != nil { record.requested = true }
                added.append(record)
            }
        } catch {
            for url in copied { try? fm.removeItem(at: url) }
            throw error
        }
        guard !added.isEmpty else { throw MergeError.nothingToAdd }
        try destination.updateManifest { m in
            m.shots += added
            m.notes = [m.notes, marker].compactMap { $0 }.joined(separator: "\n")
            // The session now has depth even if it did not before (each shot says where it comes from).
            if m.depthSource == .none, let first = added.compactMap({ $0.depthSource }).first { m.depthSource = first }
        }
        let depth = added.filter { $0.depthFile != nil }
        return Report(added: added.count, withDepth: depth.count, withMask: added.filter { $0.maskFile != nil }.count,
                      depthSources: DepthSource.allCases.filter { s in depth.contains { $0.depthSource == s } })
    }
}
