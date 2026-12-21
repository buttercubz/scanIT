import CoreGraphics
import Foundation
import ScanCore
import simd

/// Asking the iPhone for the missing photos of a part, and adding them when they arrive.
public enum PhotoRequests {
    /// From where a surface with that normal is seen head-on (degrees, part coordinate system, Z up).
    static func angles(facing n: SIMD3<Double>) -> (azimuth: Double, elevation: Double) {
        let u = simd_normalize(n)
        let az = abs(u.x) < 1e-6 && abs(u.y) < 1e-6 ? 0 : atan2(u.x, -u.y) * 180 / .pi
        return ((az + 360).truncatingRemainder(dividingBy: 360), asin(max(-1, min(1, u.z))) * 180 / .pi)
    }

    /// Below this it cannot be reached with the part resting: it has to be laid on its side.
    static let lowestElevation = -10.0

    static func howTo(_ given: String?, elevation: Double) -> String? {
        let tip = elevation < lowestElevation ? "Lay the part down so that face is visible" : nil
        let text = [given.flatMap { $0.isEmpty ? nil : $0 }, tip].compactMap(\.self)
        return text.isEmpty ? nil : text.joined(separator: ". ")
    }

    /// A spot on the part worth photographing, and from where it is seen head-on.
    public struct Spot: Sendable, Equatable {
        public var title: String
        public var center: SIMD3<Double>
        public var normal: SIMD3<Double>
    }

    /// Holes with a smaller perimeter are closed by the app on its own without it showing.
    static let holePerimeter = 40.0

    /// What the diagnosis finds missing: poorly seen zones (Z*) and large mesh holes (H*).
    public static func spots(_ report: DiagnosticsReport) -> [Spot] {
        var out = (report.coverage?.regions ?? []).map { spot($0) }
        let middle = (report.mesh.boundsMin.simd + report.mesh.boundsMax.simd) / 2, half = simd_max((report.mesh.boundsMax.simd - report.mesh.boundsMin.simd) / 2, SIMD3(repeating: 1e-6))
        for h in report.mesh.holes where h.perimeter >= holePerimeter {
            // Looks outward through the side of the box it is on: the bottom one is the base, even if the part is tall.
            let d = (h.centroid.simd - middle) / half
            let axis = [abs(d.x), abs(d.y), abs(d.z)], k = axis.firstIndex(of: axis.max()!)!
            var n = SIMD3<Double>(); n[k] = d[k] < 0 ? -1 : 1
            // The same face is already requested as a poorly seen zone.
            guard !out.contains(where: { simd_dot(simd_normalize($0.normal), n) > 0.8 }) else { continue }
            out.append(.init(title: "Hole " + (k == 2 ? (n.z < 0 ? "in the base" : "on top") : "on one side"), center: h.centroid.simd, normal: n))
        }
        return Array(out.prefix(PhotoRequest.maximumViews))
    }

    /// The face the part rested on.
    public static func underside(_ report: DiagnosticsReport) -> Spot {
        let lo = report.mesh.boundsMin.simd, hi = report.mesh.boundsMax.simd
        return Spot(title: "The bottom", center: SIMD3((lo.x + hi.x) / 2, (lo.y + hi.y) / 2, lo.z), normal: SIMD3(0, 0, -1))
    }

    static func spot(_ z: CoverageReport.Region) -> Spot { Spot(title: "Zone \(z.direction)", center: z.centroid.simd, normal: z.normal.simd) }

    public static func views(for spots: [Spot]) -> [PhotoRequest.View] {
        spots.prefix(PhotoRequest.maximumViews).enumerated().map { i, z in
            let a = angles(facing: z.normal)
            // A wall facing the floor head-on cannot be seen from the floor: slightly above.
            let elevation = a.elevation < lowestElevation ? a.elevation : max(a.elevation, 15)
            return .init(id: i + 1, title: z.title, how: howTo(nil, elevation: a.elevation), azimuthDegrees: a.azimuth.rounded(), elevationDegrees: elevation.rounded())
        }
    }

    /// Saves the request with an image of how each view should look.
    @discardableResult
    public static func create(context: Diagnostics.Context, views: [PhotoRequest.View], marks: [Int: SIMD3<Double>] = [:], author: String, reason: String) throws -> PhotoRequest {
        let folder = context.folder, manifest = try folder.readManifest()
        guard !views.isEmpty else { throw ShapeError("say which views are needed") }
        let request = PhotoRequest(sessionID: manifest.sessionID, sessionName: manifest.name, author: author, reason: reason, views: Array(views.prefix(PhotoRequest.maximumViews)))
        let images = PhotoRequest.imagesDirectory(folder)
        try? FileManager.default.removeItem(at: images)
        try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
        // With its true colors, what you are holding is easier to recognize.
        var scene = context.scene
        let b = scene.mesh.bounds, lo = SIMD3<Double>(b.min), hi = SIMD3<Double>(b.max)
        for v in request.views {
            scene.markers = marks[v.id].map { [.init(label: "here", position: $0)] } ?? []
            let az = v.azimuthDegrees * .pi / 180, el = max(-89.9, min(89.9, v.elevationDegrees)) * .pi / 180
            let focus = ViewRenderer.Focus(center: (lo + hi) / 2, radius: max(simd_length(hi - lo) / 2, 1), direction: SIMD3(sin(az) * cos(el), -cos(az) * cos(el), sin(el)))
            let image = try ViewRenderer.render(scene, view: .iso, mode: .texture, size: CGSize(width: 1280, height: 1280), focus: focus)
            try AssistantToolbox.jpeg(framed(image, side: 640)).write(to: images.appending(path: "\(v.id).jpg"), options: .atomic)
        }
        try request.save(folder)
        return request
    }

    /// The part filling the frame: on the iPhone the image looks small, and with the background around it nothing could be
    /// made out.
    static func framed(_ image: CGImage, side: Int) -> CGImage {
        let w = image.width, h = image.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return image }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var x0 = w, x1 = -1, y0 = h, y1 = -1
        for y in 0..<h { for x in 0..<w {
            let i = (y * w + x) * 4
            // The background is plain: whatever differs from the corner color is the part.
            guard abs(Int(px[i]) - Int(px[0])) + abs(Int(px[i + 1]) - Int(px[1])) + abs(Int(px[i + 2]) - Int(px[2])) > 24 else { continue }
            (x0, x1, y0, y1) = (min(x0, x), max(x1, x), min(y0, y), max(y1, y))
        } }
        guard x1 > x0, y1 > y0 else { return image }
        let half = Double(max(x1 - x0, y1 - y0)) * 0.56, cx = Double(x0 + x1) / 2, cy = Double(y0 + y1) / 2
        guard let out = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return image }
        out.setFillColor(red: Double(px[0]) / 255, green: Double(px[1]) / 255, blue: Double(px[2]) / 255, alpha: 1)
        out.fill(CGRect(x: 0, y: 0, width: side, height: side))
        out.interpolationQuality = .high
        let k = Double(side) / (half * 2)
        // Rows are counted from the top; the canvas, from the bottom.
        out.draw(image, in: CGRect(x: (half - cx) * k, y: (half - (Double(h) - cy)) * k, width: Double(w) * k, height: Double(h) * k))
        return out.makeImage() ?? image
    }

    public struct Received: Sendable, Equatable {
        public var destination: SessionFolder
        public var added: Int
    }

    /// The requested photos have arrived: they are added to their scan. `nil` if that scan is gone or they had already been
    /// added.
    public static func receive(_ source: SessionFolder, root: URL) throws -> Received? {
        let m = try source.readManifest()
        guard let target = m.complements, m.captureFinishedAt != nil else { return nil }
        let destination = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).lazy
            .map { SessionFolder(root: $0) }.first { (try? $0.readManifest())?.sessionID == target }
        guard let destination else { return nil }
        do {
            let report = try SessionMerge.merge(into: destination, from: source)
            if var r = PhotoRequest.load(destination), r.id == m.photoRequest {
                (r.status, r.receivedAt, r.added) = (.received, Date(), report.added)
                try r.save(destination)
            }
            return Received(destination: destination, added: report.added)
        } catch SessionMerge.MergeError.alreadyMerged {
            return nil
        }
    }

    /// That scan is photos for another one that have already been added: no need to show it separately (if the other is
    /// deleted, it shows up again).
    public static func isAbsorbed(_ m: SessionManifest, among all: [SessionManifest]) -> Bool {
        guard let target = m.complements else { return false }
        return all.contains { $0.sessionID == target && ($0.notes ?? "").contains(m.sessionID.uuidString) }
    }

    /// How many of the added photos RealityKit managed to place.
    static func alignedAdditions(_ folder: SessionFolder) -> (aligned: Int, added: Int)? {
        guard let m = try? folder.readManifest() else { return nil }
        let added = Set(m.activeShots.filter { $0.requested == true }.map(\.index))
        guard !added.isEmpty, let data = try? Data(contentsOf: folder.posesURL), let poses = try? ScanJSON.decoder().decode(PoseFile.self, from: data) else { return nil }
        return (poses.entries.filter { added.contains($0.id) }.count, added.count)
    }
}

extension MCPServer {
    /// The tool already saved the request: what remains is waiting for someone to take the photos.
    func photosTask(_ id: MCPTask.ID, _ folder: SessionFolder) -> MCPTask {
        func now(_ s: MCPTask.Status) -> MCPTask { MCPTask(id: id, status: s, updatedAt: Date()) }
        guard let r = PhotoRequest.load(folder), id.matches(r.date) else { return now(.cancelled("Other photos were requested afterwards")) }
        switch r.status {
        case .cancelled: return now(.cancelled("Cancelled"))
        case .declined: return now(.finished(text: statusText(folder), isError: true))
        case .waiting:
            guard Self.reconStudioRunning || Date().timeIntervalSince(r.date) < 30 else {
                return now(.finished(text: "ReconStudio is closed and it is the one that requests the photos from the iPhone: the request is saved. Ask the user to open it.", isError: true))
            }
            return now(.working(Self.waitingText(r)))
        case .received:
            let report = AutoPipeline.loadReport(folder), since = r.receivedAt ?? r.date
            if let finished = report?.finishedAt, finished > since { return now(.finished(text: statusText(folder), isError: report?.succeeded != true)) }
            guard Self.reconStudioRunning || Date().timeIntervalSince(since) < 30 else {
                return now(.finished(text: "The photos arrived, but ReconStudio was closed before processing them: it will continue when opened.", isError: true))
            }
            return now(.working("Photos received. " + Self.stage(report, since: since)))
        }
    }

    static func waitingText(_ r: PhotoRequest) -> String {
        if let n = r.shotsDone, n > 0 { return "Taking the photos: \(n) of \(r.shotsWanted)" }
        return r.sentAt == nil ? "Waiting for scanIT to be opened on the iPhone" : "Requested from the iPhone: waiting for the user to take them"
    }

    func cancelPhotos(_ id: MCPTask.ID, _ folder: SessionFolder) throws {
        guard let r = PhotoRequest.load(folder), id.matches(r.date) else { return }
        PhotoRequest.update(folder, id: r.id) { $0.status = .cancelled }
    }

    func photoText(_ r: PhotoRequest, _ folder: SessionFolder) -> String {
        let head = "Photos requested at \(Self.time.string(from: r.date)) (\(r.views.map(\.title).joined(separator: ", "))): "
        switch r.status {
        case .waiting: return head + Self.waitingText(r) + "."
        case .declined: return head + "the user said not now. Continue with what there is and note what is not visible in report_findings."
        case .cancelled: return head + "cancelled."
        case .received:
            let placed = PhotoRequests.alignedAdditions(folder)
            let done = AutoPipeline.loadReport(folder)?.finishedAt.map { $0 > (r.receivedAt ?? r.date) } ?? false
            guard done else { return head + "\(r.added ?? 0) have arrived and are being processed." }
            return head + "\(r.added ?? 0) added and processed" + (placed.map { ", \($0.aligned) of \($0.added) placed" } ?? "") + "."
                + (placed.map { $0.aligned * 2 < $0.added } == true ? " Many did not fit with the earlier ones: do not trust those zones." : "")
        }
    }
}
