import Foundation
import ScanCore
import simd

/// The points measured by each photo's depth (TrueDepth, LiDAR or stereo), brought into the model with the photo's pose in
/// the reconstruction: it shows what the sensor captured and whether it falls on the mesh.
public struct DepthPointCloud: Sendable {
    /// Color group by distance to the mesh.
    public enum Band: Int, Sendable, CaseIterable {
        /// ≤ 1 mm: on the surface.
        case onSurface
        /// 1–3 mm.
        case near
        /// 3–8 mm.
        case off
        /// > 8 mm: what is not the part (table, sheet) or noise.
        case background
    }

    public var points: [SIMD3<Float>] = []
    public var bands: [Band] = []
    public var shots = 0
    public var sources: [DepthSource] = []
    /// Factor (meters per model unit) with which the points were placed and its difference from the current scale.
    public var metersPerUnit = 0.0
    public var differenceFromCurrentScale: Double?
    /// Median distance to the mesh (mm) of the points on the part (the first three groups).
    public var medianDistanceMillimeters: Double?

    public func count(_ band: Band) -> Int { bands.filter { $0 == band }.count }
}

public enum DepthPoints {
    public static let bandLimitsMillimeters: [Double] = [1, 3, 8]

    /// - Parameters:
    ///   - stride: one of every `stride` pixels of the map on each axis (480 × 640 → 80 × 107 with 6).
    ///   - maxPoints: cap for the viewer; if exceeded, points are thinned evenly.
    public static func load(folder: SessionFolder, stride: Int = 6, maxPoints: Int = 120_000) -> DepthPointCloud? {
        guard let manifest = try? folder.readManifest(),
              let raw = try? Data(contentsOf: folder.posesURL),
              let poses = try? ScanJSON.decoder().decode(PoseFile.self, from: raw).posesByID,
              let mesh = ReconOutputs.objURL(for: folder).flatMap({ try? OBJReader.read(url: $0).mesh }),
              !mesh.indices.isEmpty else { return nil }
        let shots = manifest.shots.filter { !$0.excluded && $0.depthFile != nil && $0.intrinsics != nil && poses[$0.index] != nil }
        guard !shots.isEmpty else { return nil }

        // Scale: the one the depth itself fitted (so the shape it measured is visible); if there is none, the current one.
        let current = manifest.effectiveScale
        let metersPerUnit = manifest.depthScale?.factor ?? current.factor
        guard metersPerUnit > 0 else { return nil }
        let millimetersPerUnit = (current.source == .none ? metersPerUnit : current.factor) * 1000
        let convention = manifest.markerScale?.convention ?? .openGL
        let trueDepth = shots.contains { $0.depthSource == .truedepth }
            ? DepthEncodingCheck.trueDepthEncoding(folder: folder, manifest: manifest).encoding : .meters

        // Only what falls near the part: its box with a margin of 25% of the radius (some table around it).
        let b = mesh.bounds
        let margin = simd_length(b.max - b.min) / 2 * 0.25
        let lo = b.min - SIMD3(repeating: margin), hi = b.max + SIMD3(repeating: margin)

        var cloud = DepthPointCloud()
        cloud.metersPerUnit = metersPerUnit
        if current.source != .none, manifest.depthScale != nil { cloud.differenceFromCurrentScale = metersPerUnit / current.factor - 1 }
        var sources = Set<DepthSource>()
        for shot in shots {
            if Task.isCancelled { return nil }
            guard let pose = poses[shot.index], let k = shot.intrinsics, let file = shot.depthFile,
                  let url = try? folder.resolve(file),
                  let (values, w, h) = try? AuxiliaryImageIO.readDepthMeters(
                    from: url, encoding: DepthEncodingCheck.encoding(of: shot, trueDepth: trueDepth)) else { continue }
            let kk = k.scaled(to: PixelSize(width: w, height: h))
            let (fx, fy, cx, cy) = (Float(kk.fx), Float(kk.fy), Float(kk.cx), Float(kk.cy))
            let q = pose.quaternion
            var added = 0
            for v in Swift.stride(from: stride / 2, to: h, by: stride) {
                for u in Swift.stride(from: stride / 2, to: w, by: stride) {
                    let d = values[v * w + u]
                    guard d.isFinite, d > 0.05, d < 5 else { continue }
                    let p = pose.translation + q.act(convention.ray(u: Float(u), v: Float(v), fx: fx, fy: fy, cx: cx, cy: cy))
                        * Float(Double(d) / metersPerUnit)
                    guard all(p .>= lo), all(p .<= hi) else { continue }
                    cloud.points.append(p)
                    added += 1
                }
            }
            if added > 0 {
                cloud.shots += 1
                sources.insert(manifest.depthSource(of: shot))
            }
        }
        guard !cloud.points.isEmpty else { return nil }
        if cloud.points.count > maxPoints {
            let step = Double(cloud.points.count) / Double(maxPoints)
            cloud.points = (0..<maxPoints).map { cloud.points[Int(Double($0) * step)] }
        }
        cloud.sources = DepthSource.allCases.filter(sources.contains)

        // Distance from each point to the mesh, in mm of the current scale.
        let grid = ClosestPointGrid(positions: mesh.positions.map(SIMD3<Double>.init), indices: mesh.indices)
        let limit = bandLimitsMillimeters.last! / millimetersPerUnit
        var onPart: [Double] = []
        cloud.bands = cloud.points.map { p in
            guard let hit = grid.closest(to: SIMD3<Double>(p), maxDistance: limit) else { return .background }
            let mm = hit.distance * millimetersPerUnit
            onPart.append(mm)
            return mm <= bandLimitsMillimeters[0] ? .onSurface : mm <= bandLimitsMillimeters[1] ? .near : .off
        }
        if !onPart.isEmpty { cloud.medianDistanceMillimeters = onPart.sorted()[onPart.count / 2] }
        return cloud
    }
}
