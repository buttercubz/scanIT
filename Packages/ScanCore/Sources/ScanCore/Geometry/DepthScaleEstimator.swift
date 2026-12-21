import Dispatch
import Foundation
import simd

/// LiDAR depth of a shot plus what is needed to project it onto the mesh.
public struct DepthObservation: Sendable {
    public var shotIndex: Int
    /// Camera → model-world pose (`PhotogrammetrySession.Pose`).
    public var pose: CameraPose
    /// Intrinsics of the upright image; they are rescaled on their own to the size of the depth map.
    public var intrinsics: CameraIntrinsics
    /// Depth z in meters, row by row, already in upright orientation. 0, NaN or ∞ = no data.
    public var depth: [Float]
    public var width: Int
    public var height: Int

    public init(shotIndex: Int, pose: CameraPose, intrinsics: CameraIntrinsics, depth: [Float], width: Int, height: Int) {
        precondition(depth.count == width * height)
        self.shotIndex = shotIndex
        self.pose = pose
        self.intrinsics = intrinsics
        self.depth = depth
        self.width = width
        self.height = height
    }
}

/// Axes of the camera frame in the poses.
public enum CameraAxisConvention: String, Codable, Sendable, CaseIterable {
    /// x to the right, y up, looks toward −z (RealityKit/ARKit).
    case openGL
    /// x to the right, y down, looks toward +z.
    case openCV

    /// Ray in camera coordinates toward the center of pixel (u, v), with a forward component of magnitude 1: that way the
    /// intersection parameter is directly the depth z.
    @inline(__always)
    public func ray(u: Float, v: Float, fx: Float, fy: Float, cx: Float, cy: Float) -> SIMD3<Float> {
        let x = (u + 0.5 - cx) / fx
        let y = (v + 0.5 - cy) / fy
        switch self {
        case .openGL: return SIMD3(x, -y, -1)
        case .openCV: return SIMD3(x, y, 1)
        }
    }
}

/// LiDAR ↔ photogrammetry fusion: estimates the metric scale of the mesh by comparing, ray by ray, the LiDAR depth with the
/// model depth seen from the reconstructed pose of each shot.
///
/// Since it is not documented which camera axes RealityKit poses use, the two usual conventions are tried and the one
/// giving more matches and less spread is chosen.
public enum DepthScaleEstimator {
    public struct Options: Sendable {
        public var gridColumns = 32
        public var gridRows = 24
        public var minDepthMeters: Float = 0.05
        public var maxDepthMeters: Float = 5
        /// Outlier rejection: |ratio − median| > `outlierMADs` × 1.4826 × MAD.
        public var outlierMADs: Double = 3
        public var minimumSamples = 30

        public init() {}
    }

    public struct Result: Sendable {
        public var estimate: DepthScaleEstimate
        public var convention: CameraAxisConvention
        /// Median of the ratio per shot: a shot that deviates a lot betrays a bad pose or noisy depth.
        public var perShotFactor: [Int: Double]
    }

    public enum EstimationError: Error, LocalizedError {
        case notEnoughSamples(Int)

        public var errorDescription: String? {
            switch self {
            case .notEnoughSamples(let n): "Only \(n) depth rays match the mesh; more shots with depth are needed."
            }
        }
    }

    private struct Sample {
        var shot: Int
        var lidar: Float
        var model: Float
        var ratio: Double { Double(lidar / model) }
    }

    public static func estimate(mesh: RayMesh, observations: [DepthObservation], options: Options = Options()) throws -> Result {
        var best: (CameraAxisConvention, [Sample], Double, Double)? // convention, inliers, median, relative MAD
        for convention in CameraAxisConvention.allCases {
            let samples = collect(mesh: mesh, observations: observations, convention: convention, options: options)
            guard samples.count >= options.minimumSamples else { continue }
            let (inliers, median, relMAD) = robustFilter(samples, options: options)
            guard inliers.count >= options.minimumSamples else { continue }
            if let current = best {
                let better = inliers.count > current.1.count * 11 / 10
                    || (inliers.count * 11 / 10 >= current.1.count && relMAD < current.3)
                if better { best = (convention, inliers, median, relMAD) }
            } else {
                best = (convention, inliers, median, relMAD)
            }
        }
        guard let (convention, inliers, factor, relMAD) = best else {
            let n = CameraAxisConvention.allCases
                .map { collect(mesh: mesh, observations: observations, convention: $0, options: options).count }
                .max() ?? 0
            throw EstimationError.notEnoughSamples(n)
        }

        let residualsMM = inliers.map { abs(Double($0.lidar) - Double($0.model) * factor) * 1000 }.sorted()
        let rms = sqrt(residualsMM.reduce(0) { $0 + $1 * $1 } / Double(residualsMM.count))
        let p90 = residualsMM[min(residualsMM.count - 1, Int(Double(residualsMM.count) * 0.9))]
        var perShot: [Int: [Double]] = [:]
        for s in inliers { perShot[s.shot, default: []].append(s.ratio) }

        return Result(
            estimate: DepthScaleEstimate(
                factor: factor,
                relativeMAD: relMAD,
                samplesUsed: inliers.count,
                shotsUsed: perShot.count,
                residualRMSMillimeters: rms,
                residualP90Millimeters: p90
            ),
            convention: convention,
            perShotFactor: perShot.mapValues { median(of: $0.sorted()) }
        )
    }

    private static func collect(mesh: RayMesh, observations: [DepthObservation],
                                convention: CameraAxisConvention, options: Options) -> [Sample] {
        // Each iteration writes only to its own position `o`, so concurrent access is safe.
        let results = UnsafeMutableBufferPointer<[Sample]>.allocate(capacity: observations.count)
        _ = results.initialize(from: repeatElement([], count: observations.count))
        defer {
            results.baseAddress?.deinitialize(count: observations.count)
            results.deallocate()
        }
        nonisolated(unsafe) let out = results
        do {
            DispatchQueue.concurrentPerform(iterations: observations.count) { o in
                let obs = observations[o]
                let k = obs.intrinsics.scaled(to: PixelSize(width: obs.width, height: obs.height))
                let (fx, fy, cx, cy) = (Float(k.fx), Float(k.fy), Float(k.cx), Float(k.cy))
                let q = obs.pose.quaternion
                var local: [Sample] = []
                let cols = min(options.gridColumns, obs.width)
                let rows = min(options.gridRows, obs.height)
                for r in 0..<rows {
                    let v = (r * obs.height + obs.height / 2) / rows
                    for c in 0..<cols {
                        let u = (c * obs.width + obs.width / 2) / cols
                        let d = obs.depth[v * obs.width + u]
                        guard d.isFinite, d >= options.minDepthMeters, d <= options.maxDepthMeters else { continue }
                        let dirCam = convention.ray(u: Float(u), v: Float(v), fx: fx, fy: fy, cx: cx, cy: cy)
                        let dirWorld = q.act(dirCam)
                        if let hit = mesh.intersect(origin: obs.pose.translation, direction: dirWorld), hit.distance > 0 {
                            local.append(Sample(shot: obs.shotIndex, lidar: d, model: hit.distance))
                        }
                    }
                }
                out[o] = local
            }
        }
        return results.flatMap { $0 }
    }

    private static func robustFilter(_ samples: [Sample], options: Options) -> ([Sample], Double, Double) {
        let ratios = samples.map(\.ratio).sorted()
        let med = median(of: ratios)
        let mad = median(of: ratios.map { abs($0 - med) }.sorted())
        let limit = options.outlierMADs * 1.4826 * max(mad, med * 1e-4)
        let inliers = samples.filter { abs($0.ratio - med) <= limit }
        let finalMedian = median(of: inliers.map(\.ratio).sorted())
        let finalMAD = median(of: inliers.map { abs($0.ratio - finalMedian) }.sorted())
        return (inliers, finalMedian, finalMedian > 0 ? finalMAD / finalMedian : .infinity)
    }

    static func median(of sorted: [Double]) -> Double {
        guard !sorted.isEmpty else { return .nan }
        let m = sorted.count / 2
        return sorted.count % 2 == 0 ? (sorted[m - 1] + sorted[m]) / 2 : sorted[m]
    }
}
