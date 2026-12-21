import Foundation
import ScanCore
import simd

/// What is known about the face the part rested on.
///
/// Photographing it is not enough: those photos were taken with the part in another position, and they only count if
/// RealityKit fitted them with the rest. A smooth or dark part gives nothing to match, so they are left out. The base used
/// to be considered seen just because they existed, and it was cut below the paper without capping it.
public enum Underside: Sendable, Equatable {
    /// Photos that look at it from below, located with all the others.
    case seen(photos: Int)
    /// It was photographed, but those photos did not fit with the rest: they only serve to look at it.
    case apart(photos: Int)
    case unseen

    public var isSeen: Bool { if case .seen = self { true } else { false } }

    /// With fewer, the surface that comes out is worse than a flat base.
    static let minimumPhotos = 3
    /// The camera has to be at least this far below the support plane.
    static let minimumDepthMillimeters = 20.0

    public static func evidence(folder: SessionFolder, manifest: SessionManifest, alignment: ARKitAlignmentFile?) -> Underside {
        let flipped = manifest.activeShots.filter { $0.ring == .flipped }
        // The missing photos the Mac requested can also be of the base, with the part lying down.
        let candidates = Set(manifest.activeShots.filter { $0.ring == .flipped || $0.requested == true }.map(\.index))
        guard !candidates.isEmpty else { return .unseen }
        var seen = 0
        if let (n, offset, k) = support(manifest: manifest, alignment: alignment),
           let poses = (try? Data(contentsOf: folder.posesURL)).flatMap({ try? ScanJSON.decoder().decode(PoseFile.self, from: $0) }) {
            seen = poses.entries.filter { candidates.contains($0.id) && isBelow(SIMD3<Double>($0.pose.translation), normal: n, offset: offset, millimetersPerUnit: k) }.count
        }
        return seen >= minimumPhotos ? .seen(photos: seen) : flipped.isEmpty ? .unseen : .apart(photos: flipped.count)
    }

    static func isBelow(_ camera: SIMD3<Double>, normal: SIMD3<Double>, offset: Double, millimetersPerUnit k: Double) -> Bool {
        (simd_dot(normal, camera) - offset) * k < -minimumDepthMillimeters
    }

    /// Plane of the sheet or, without it, that of the table the iPhone measured: normal, offset and mm per model unit.
    static func support(manifest: SessionManifest, alignment: ARKitAlignmentFile?) -> (SIMD3<Double>, Double, Double)? {
        if let sheet = manifest.markerScale, let (n, offset, k) = CropVolume.sheetPlane(sheet) { return (n, offset / k, k) }
        guard let pass = manifest.guided?.passes.first(where: { !$0.flipped }), let a = alignment?.alignment(pass: pass.id), a.scale > 0 else { return nil }
        let table = pass.tableHeight ?? pass.center.y - pass.height / 2
        return (a.upInModel, simd_dot(a.upInModel, a.toModel(SIMD3(pass.center.x, table, pass.center.z))), 1000 / a.scale)
    }

    /// Photos in which the part was in the same position over the sheet and the table. When the surroundings are what
    /// places the photos, the others would put the part in two positions at once.
    static func fixedShots(_ manifest: SessionManifest) -> Set<Int>? {
        let moved = Set((manifest.guided?.passes ?? []).filter { $0.flipped || $0.rotationDegrees != nil && $0.sheetTurned != true }.map(\.id))
        let active = manifest.activeShots
        let fixed = active.filter { $0.ring != .flipped && $0.requested != true && !($0.arkit.map { moved.contains($0.pass) } ?? false) }
        return fixed.count == active.count || fixed.count < 12 ? nil : Set(fixed.map(\.index))
    }
}

/// Checks that the risers the user said were there can be seen in the mesh. If the setting was left on for a part that
/// rested on the sheet, cutting at their height would slice off its base.
enum RiserCheck {
    /// Share of the outline of the part, just above the risers, under which there is a gap halfway up them (the surface goes
    /// in by more than 2 mm). `nil` if there is not enough mesh to tell.
    static func gap(mesh: TriangleMesh, normal n: SIMD3<Double>, offset: Double, millimetersPerUnit k: Double, raised: Double,
                    keep: (SIMD3<Double>) -> Bool = { _ in true }) -> Double? {
        let x = simd_normalize(abs(n.x) < 0.9 ? simd_cross(n, [1, 0, 0]) : simd_cross(n, [0, 1, 0])), y = simd_cross(n, x)
        /// Points of the section at that height, every half millimeter (mm, in the plane).
        func section(_ height: Double, all: Bool) -> [SIMD2<Double>] {
            var out: [SIMD2<Double>] = []
            let level = offset + height / k
            for t in stride(from: 0, to: mesh.indices.count - 2, by: 3) {
                let p = (0..<3).map { SIMD3<Double>(mesh.positions[Int(mesh.indices[t + $0])]) }, d = p.map { simd_dot(n, $0) - level }
                guard d.min()! < 0, d.max()! >= 0 else { continue }
                var cut: [SIMD3<Double>] = []
                for (a, b) in [(0, 1), (1, 2), (2, 0)] where (d[a] < 0) != (d[b] < 0) { cut.append(p[a] + (p[b] - p[a]) * (d[a] / (d[a] - d[b]))) }
                guard cut.count == 2, all || keep(cut[0]) && keep(cut[1]) else { continue }
                let steps = max(1, Int((simd_distance(cut[0], cut[1]) * k / 0.5).rounded(.up)))
                for i in 0...steps {
                    let q = cut[0] + (cut[1] - cut[0]) * (Double(i) / Double(steps))
                    out.append(SIMD2(simd_dot(q, x), simd_dot(q, y)) * k)
                }
            }
            return out
        }
        // Below, whatever there is: a wide base under a narrow top is not a gap.
        let above = section(raised + 2, all: false), below = section(raised / 2, all: true)
        guard above.count >= 40 else { return nil }
        let lo = above.reduce(SIMD2(repeating: Double.infinity)) { simd_min($0, $1) }, hi = above.reduce(SIMD2(repeating: -Double.infinity)) { simd_max($0, $1) }
        let center = (lo + hi) / 2, bins = 72
        func outline(_ points: [SIMD2<Double>]) -> [Double] {
            points.reduce(into: [Double](repeating: 0, count: bins)) { r, p in
                let v = p - center, i = min(bins - 1, Int((atan2(v.y, v.x) + .pi) / (2 * .pi) * Double(bins)))
                r[i] = max(r[i], simd_length(v))
            }
        }
        let top = outline(above), low = outline(below)
        let used = (0..<bins).filter { top[$0] > 0 }
        guard used.count >= bins / 3 else { return nil }
        return Double(used.filter { low[$0] < top[$0] - 2 }.count) / Double(used.count)
    }

    /// Below this there were no risers. In a synthetic scene on 12 mm risers it is 0.64, and 0 when resting on the sheet, as
    /// in the real blower and can. An arched part (the lever: 0.7 without risers) cannot be told apart: there the user is
    /// believed.
    static let minimumGap = 0.3

    static func missing(folder: SessionFolder, manifest: SessionManifest) -> Bool {
        let alignment = ARKitAlignmentFile.load(folder)
        guard let raised = manifest.raisedMillimeters, let (n, offset, k) = Underside.support(manifest: manifest, alignment: alignment),
              let url = ReconOutputs.objURL(for: folder), let mesh = try? OBJReader.read(url: url).mesh else { return false }
        let crop = PartGeometry.currentCrop(folder: folder, manifest: manifest, alignment: alignment, rawMesh: mesh)
        return gap(mesh: mesh, normal: n, offset: offset, millimetersPerUnit: k, raised: raised, keep: { crop?.containsLaterally($0) ?? true }).map { $0 < minimumGap } ?? false
    }
}
