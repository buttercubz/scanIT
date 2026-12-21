import Foundation
import ScanCore
import simd

/// Relationship between the ARKit world of a pass (real meters, Y up from gravity) and the system of the reconstructed
/// model (RealityKit units): `model = s · R · arkit + t`.
public struct ARKitPassAlignment: Codable, Sendable, Equatable {
    public var pass: Int
    /// Model units per ARKit meter (= 1 / scale factor).
    public var scale: Double
    /// ARKit → model rotation, by rows.
    public var rotationRows: [[Double]]
    public var translation: [Double]
    public var shotsUsed: Int
    /// Residual of the camera positions after aligning, in real millimeters.
    public var residualRMSMillimeters: Double
    /// Shots discarded for not fitting (ARKit tracking lost, photo badly aligned).
    public var outlierShots: [Int]

    public var rotation: simd_double3x3 {
        simd_double3x3(rows: rotationRows.map { SIMD3($0[0], $0[1], $0[2]) })
    }

    public var translationVector: SIMD3<Double> { SIMD3(translation[0], translation[1], translation[2]) }

    public func toModel(_ p: SIMD3<Double>) -> SIMD3<Double> { scale * (rotation * p) + translationVector }
    public func directionToModel(_ d: SIMD3<Double>) -> SIMD3<Double> { rotation * d }
    /// Real vertical (against gravity) of this pass, in the model system.
    public var upInModel: SIMD3<Double> { simd_normalize(rotation * SIMD3(0, 1, 0)) }

    init(pass: Int, scale: Double, rotation: simd_double3x3, translation: SIMD3<Double>, shotsUsed: Int,
         residualRMSMillimeters: Double, outlierShots: [Int]) {
        self.pass = pass
        self.scale = scale
        rotationRows = (0..<3).map { r in (0..<3).map { c in rotation[c][r] } }
        self.translation = [translation.x, translation.y, translation.z]
        self.shotsUsed = shotsUsed
        self.residualRMSMillimeters = residualRMSMillimeters
        self.outlierShots = outlierShots
    }
}

/// `exports/arkit_alignment.json`: per-pass alignments of the last reconstruction (used by the crop, the STL orientation
/// and the viewer layers).
public struct ARKitAlignmentFile: Codable, Sendable {
    public var passes: [ARKitPassAlignment]
    /// Fingerprint of the reconstruction poses it was computed with (if the mesh changes, it has to be recomputed).
    public var posesFingerprint: String
    public var estimatedAt: Date

    public static func url(_ folder: SessionFolder) -> URL { folder.exportsDirectory.appending(path: "arkit_alignment.json") }

    /// Only if it corresponds to the current reconstruction: model coordinates change with each one.
    public static func load(_ folder: SessionFolder) -> ARKitAlignmentFile? {
        guard let data = try? Data(contentsOf: url(folder)),
              let file = try? ScanJSON.decoder().decode(ARKitAlignmentFile.self, from: data),
              let current = try? Data(contentsOf: folder.posesURL),
              file.posesFingerprint == FileHasher.sha256Hex(of: current) else { return nil }
        return file
    }

    public func alignment(pass: Int) -> ARKitPassAlignment? { passes.first { $0.pass == pass } }
}

public enum ARKitScaleError: Error, LocalizedError {
    case noARKitPoses
    case notEnoughShots(Int)
    case degenerate

    public var errorDescription: String? {
        switch self {
        case .noARKitPoses: "This session has no ARKit poses (only guided capture provides them)"
        case .notEnoughShots(let n): "Only \(n) shots have both an ARKit pose and a reconstruction pose; at least 4 per pass are needed"
        case .degenerate: "The cameras are too close together to measure the scale"
        }
    }
}

/// Metric scale from the ARKit trajectory: compares distances between cameras measured by ARKit (meters, IMU) with the same
/// distances in the reconstructed model. Works on any iPhone, without LiDAR or a sheet.
public enum ARKitScale {
    public struct Options: Sendable {
        /// Camera pairs closer than this (or than 15% of the median distance) do not count: ARKit noise weighs too much on
        /// them.
        public var minBaselineMeters = 0.03
        public var relativeMinBaseline = 0.15
        /// A shot whose pose does not fit (more than this multiple of the median residual) is discarded.
        public var outlierFactor = 3.5
        public var minimumShotsPerPass = 4

        public init() {}
    }

    public struct Result: Sendable {
        public var estimate: ARKitScaleEstimate
        public var alignments: [ARKitPassAlignment]
    }

    struct Pair { var arkit: SIMD3<Double>; var model: SIMD3<Double>; var index: Int }

    /// Computes the scale and the alignments without touching the session.
    public static func estimate(manifest: SessionManifest, poses: PoseFile, options: Options = Options()) throws -> Result {
        let model = poses.posesByID
        var byPass: [Int: [Pair]] = [:]
        var anyARKit = false
        for shot in manifest.shots where !shot.excluded {
            guard let a = shot.arkit else { continue }
            anyARKit = true
            guard a.tracking == "normal", let m = model[shot.index] else { continue }
            byPass[a.pass, default: []].append(Pair(arkit: a.position.simd, model: SIMD3<Double>(m.translation), index: shot.index))
        }
        guard anyARKit else { throw ARKitScaleError.noARKitPoses }
        var inliers = byPass.filter { $0.value.count >= options.minimumShotsPerPass }
        guard !inliers.isEmpty else { throw ARKitScaleError.notEnoughShots(byPass.values.map(\.count).max() ?? 0) }

        // Robust scale with all pairs → alignment per pass → drop the shots that do not fit → again.
        var factor = try robustFactor(inliers, options: options).factor
        var outliers: [Int: [Int]] = [:]
        for _ in 0..<2 {
            var cleaned: [Int: [Pair]] = [:]
            for (pass, pairs) in inliers {
                let fit = align(pairs, scale: 1 / factor)
                let residuals = pairs.map { simd_length($0.model - fit.apply($0.arkit)) }
                let median = residuals.sorted()[residuals.count / 2]
                let limit = max(options.outlierFactor * median, 1e-12)
                let keep = zip(pairs, residuals).filter { $0.1 <= limit }.map(\.0)
                if keep.count >= options.minimumShotsPerPass {
                    cleaned[pass] = keep
                    outliers[pass, default: []] += zip(pairs, residuals).filter { $0.1 > limit }.map(\.0.index)
                } else {
                    cleaned[pass] = pairs
                }
            }
            inliers = cleaned
            factor = try robustFactor(inliers, options: options).factor
        }
        let final = try robustFactor(inliers, options: options)
        var alignments: [ARKitPassAlignment] = []
        for (pass, pairs) in inliers.sorted(by: { $0.key < $1.key }) {
            let fit = align(pairs, scale: 1 / final.factor)
            let rms = (pairs.map { simd_length_squared($0.model - fit.apply($0.arkit)) }.reduce(0, +) / Double(pairs.count)).squareRoot()
            alignments.append(ARKitPassAlignment(pass: pass, scale: 1 / final.factor, rotation: fit.rotation, translation: fit.translation,
                                                 shotsUsed: pairs.count, residualRMSMillimeters: rms * final.factor * 1000,
                                                 outlierShots: (outliers[pass] ?? []).sorted()))
        }
        let shots = inliers.values.map(\.count).reduce(0, +)
        let rms = (alignments.map { $0.residualRMSMillimeters * $0.residualRMSMillimeters * Double($0.shotsUsed) }.reduce(0, +)
                   / Double(max(1, shots))).squareRoot()
        return Result(estimate: ARKitScaleEstimate(factor: final.factor, relativeMAD: final.mad, pairsUsed: final.pairs,
                                                   shotsUsed: shots, residualRMSMillimeters: rms),
                      alignments: alignments)
    }

    /// Reads the poses of the last reconstruction, estimates the scale and saves it in `session.json`, and the alignment in
    /// `exports/arkit_alignment.json`.
    @discardableResult
    public static func estimateAndStore(folder: SessionFolder, options: Options = Options()) throws -> Result {
        let manifest = try folder.readManifest()
        guard let data = try? Data(contentsOf: folder.posesURL) else { throw ReconError.missingPoses }
        let poses = try ScanJSON.decoder().decode(PoseFile.self, from: data)
        let result = try estimate(manifest: manifest, poses: poses, options: options)
        let file = ARKitAlignmentFile(passes: result.alignments, posesFingerprint: FileHasher.sha256Hex(of: data), estimatedAt: Date())
        try ScanJSON.encoder().encode(file).write(to: ARKitAlignmentFile.url(folder), options: .atomic)
        try folder.updateManifest { $0.arkitScale = result.estimate }
        return result
    }

    // MARK: - Computation

    /// Median of the ratios ARKit distance / model distance, over pairs from the same pass.
    static func robustFactor(_ passes: [Int: [Pair]], options: Options) throws -> (factor: Double, mad: Double, pairs: Int) {
        var ratios: [Double] = []
        for pairs in passes.values where pairs.count >= 2 {
            var distances: [(Double, Double)] = []
            for i in 0..<pairs.count {
                for j in (i + 1)..<pairs.count {
                    distances.append((simd_distance(pairs[i].arkit, pairs[j].arkit), simd_distance(pairs[i].model, pairs[j].model)))
                }
            }
            let sortedA = distances.map(\.0).sorted()
            let minBaseline = max(options.minBaselineMeters, options.relativeMinBaseline * sortedA[sortedA.count / 2])
            ratios += distances.filter { $0.0 >= minBaseline && $0.1 > 0 }.map { $0.0 / $0.1 }
        }
        guard ratios.count >= 6 else { throw ARKitScaleError.degenerate }
        ratios.sort()
        let median = ratios[ratios.count / 2]
        let deviations = ratios.map { abs($0 - median) }.sorted()
        return (median, deviations[deviations.count / 2] / median, ratios.count)
    }

    struct Fit {
        var rotation: simd_double3x3
        var scale: Double
        var translation: SIMD3<Double>
        func apply(_ p: SIMD3<Double>) -> SIMD3<Double> { scale * (rotation * p) + translation }
    }

    /// Rotation by Horn's method (quaternions) with the scale fixed; translation from the centroids.
    static func align(_ pairs: [Pair], scale: Double) -> Fit {
        let n = Double(pairs.count)
        let ca = pairs.map(\.arkit).reduce(.zero, +) / n
        let cm = pairs.map(\.model).reduce(.zero, +) / n
        var s = [[Double]](repeating: [0, 0, 0], count: 3) // s[i][j] = Σ a_i · b_j
        for p in pairs {
            let a = p.arkit - ca, b = p.model - cm
            for i in 0..<3 { for j in 0..<3 { s[i][j] += a[i] * b[j] } }
        }
        let (sxx, sxy, sxz) = (s[0][0], s[0][1], s[0][2])
        let (syx, syy, syz) = (s[1][0], s[1][1], s[1][2])
        let (szx, szy, szz) = (s[2][0], s[2][1], s[2][2])
        let horn: [[Double]] = [
            [sxx + syy + szz, syz - szy, szx - sxz, sxy - syx],
            [syz - szy, sxx - syy - szz, sxy + syx, szx + sxz],
            [szx - sxz, sxy + syx, -sxx + syy - szz, syz + szy],
            [sxy - syx, szx + sxz, syz + szy, -sxx - syy + szz],
        ]
        let q = SymmetricEigen.largestEigenvector(horn)
        let rotation = simd_double3x3(simd_normalize(simd_quatd(ix: q[1], iy: q[2], iz: q[3], r: q[0])))
        return Fit(rotation: rotation, scale: scale, translation: cm - scale * (rotation * ca))
    }
}

/// Eigenvector with the largest eigenvalue of a small symmetric matrix (cyclic Jacobi).
enum SymmetricEigen {
    static func largestEigenvector(_ input: [[Double]]) -> [Double] {
        let n = input.count
        var a = input
        var v = (0..<n).map { i in (0..<n).map { $0 == i ? 1.0 : 0.0 } }
        for _ in 0..<60 {
            var off = 0.0, scale = 0.0
            for i in 0..<n {
                scale += a[i][i] * a[i][i]
                for j in (i + 1)..<n { off += a[i][j] * a[i][j] }
            }
            if off <= 1e-30 * max(scale, 1e-300) { break }
            for p in 0..<n {
                for q in (p + 1)..<n where a[p][q] != 0 {
                    let theta = (a[q][q] - a[p][p]) / (2 * a[p][q])
                    let t = (theta >= 0 ? 1.0 : -1.0) / (abs(theta) + (theta * theta + 1).squareRoot())
                    let c = 1 / (t * t + 1).squareRoot(), s = t * c
                    for k in 0..<n {
                        let akp = a[k][p], akq = a[k][q]
                        a[k][p] = c * akp - s * akq
                        a[k][q] = s * akp + c * akq
                    }
                    for k in 0..<n {
                        let apk = a[p][k], aqk = a[q][k]
                        a[p][k] = c * apk - s * aqk
                        a[q][k] = s * apk + c * aqk
                    }
                    for k in 0..<n {
                        let vkp = v[k][p], vkq = v[k][q]
                        v[k][p] = c * vkp - s * vkq
                        v[k][q] = s * vkp + c * vkq
                    }
                }
            }
        }
        let best = (0..<n).max { a[$0][$0] < a[$1][$1] }!
        return (0..<n).map { v[$0][best] }
    }
}
