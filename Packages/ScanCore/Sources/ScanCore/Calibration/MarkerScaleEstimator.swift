import Foundation
import simd

/// Metric scale from the calibration sheet: saved in `session.json`.
public struct MarkerScaleEstimate: Codable, Sendable, Equatable {
    /// Same meaning as in the rest of the project: mm = model_coordinate_m × 1000 × factor.
    public var factor: Double
    /// Spread of the ratios over marker pairs (0.001 = 0.1%).
    public var relativeMAD: Double
    public var markersUsed: Int
    public var sightingsUsed: Int
    public var shotsUsed: Int
    public var reprojectionRMSPixels: Double
    /// Error of the triangulated centers against the sheet, after aligning (mm).
    public var residualRMSMillimeters: Double
    public var residualMaxMillimeters: Double
    /// Scale of the sheet seen horizontally versus vertically, − 1 (−0.007 = the horizontal axis measures 0.7% less). If it
    /// is not ≈ 0 it betrays an unmeasured print (printers that scale each axis differently) or a bent sheet.
    public var anisotropy: Double?
    /// Focal length / long side of the image.
    public var focalNormalized: Double
    /// "known" if all shots carried intrinsics (e.g. LiDAR ones), "estimated" if it was estimated.
    public var focalSource: String
    public var convention: CameraAxisConvention
    public var sheet: CalibrationSheetInfo
    /// Similarity model → sheet: p_sheet(mm) = R · (1000 · factor · p_model) + t.
    public var sheetRotation: [Double]
    public var sheetTranslationMillimeters: [Double]
    public var estimatedAt: Date
    /// Check points: the scale computed with markers held out and measured with them (real error, not assumed).
    public var checks: CheckPoints?

    public struct CheckPoints: Codable, Sendable, Equatable {
        /// Pairs of opposite markers held out and checked.
        public var pairs: Int
        /// Relative error of the distance between the two held-out markers of each pair (measured / real − 1), in `pairIDs`
        /// order.
        public var scaleErrors: [Double]
        public var pairIDs: [[Int]]
        /// Position error of each held-out marker against its place on the sheet (mm).
        public var positionRMSMillimeters: Double
        public var positionMaxMillimeters: Double

        /// Typical checked scale error (RMS of the pairs).
        public var scaleRMS: Double { scaleErrors.isEmpty ? 0 : (scaleErrors.map { $0 * $0 }.reduce(0, +) / Double(scaleErrors.count)).squareRoot() }
        public var scaleMax: Double { scaleErrors.map(abs).max() ?? 0 }
    }

    public var rotation: simd_quatd {
        simd_quatd(ix: sheetRotation[0], iy: sheetRotation[1], iz: sheetRotation[2], r: sheetRotation[3])
    }
}

/// What was seen of the sheet in a shot.
public struct MarkerObservation: Sendable {
    public var shotIndex: Int
    public var pose: CameraPose
    /// Size of the upright image in which it was detected.
    public var imageSize: PixelSize
    /// Known intrinsics (shots with LiDAR); `nil` = they are estimated.
    public var intrinsics: CameraIntrinsics?
    /// Center of each marker in pixels.
    public var centers: [Int: SIMD2<Double>]
    /// Corners of each marker in pixels (top left, top right, bottom right, bottom left of the code).
    public var corners: [Int: [SIMD2<Double>]]

    public init(shotIndex: Int, pose: CameraPose, imageSize: PixelSize, intrinsics: CameraIntrinsics?, centers: [Int: SIMD2<Double>],
                corners: [Int: [SIMD2<Double>]] = [:]) {
        self.shotIndex = shotIndex
        self.pose = pose
        self.imageSize = imageSize
        self.intrinsics = intrinsics
        self.centers = centers
        self.corners = corners
    }
}

/// Triangulates the marker centers with the RealityKit poses and aligns them with their known position on the sheet.
///
/// 1. For each candidate axis convention and focal length, each marker is triangulated (least squares of rays) with
///    rejection of outlier views, and the reprojection error is measured.
/// 2. The focal length is estimated by golden-section search if there are no intrinsics (iPhone without LiDAR).
/// 3. Horn similarity (rotation + scale + translation) between the triangulated centers and the sheet, with outlier
///    rejection.
/// 4. Joint fit (Levenberg–Marquardt) that enforces the exact geometry of the sheet: sheet pose and scale and focal length
///    at once, minimizing reprojection across all views. Triangulating each marker on its own leaves the focal length
///    almost undetermined (and 1% of focal length is ~1% of scale); with the sheet as a rigid body it is well pinned down.
///
/// Gives the scale, the residual error in mm and the sheet plane (to rest the STL as in the capture).
public enum MarkerScaleEstimator {
    public struct Options: Sendable {
        public var minViewsPerMarker = 2
        public var minMarkers = 3
        /// Minimum angle between the rays of a marker to triangulate reliably.
        public var minRayAngleDegrees = 4.0
        public var outlierPixels = 4.0
        /// Search interval for the normalized focal length (focal length / long side).
        public var focalRange: ClosedRange<Double> = 0.4...1.6
        public var initialFocal: Double?
        /// Weight of each QR's corners in the joint fit (0 = centers only). Vision's corners have no bias but are noisier
        /// than the center (which is the intersection of their diagonals).
        public var cornerWeight = 0.5

        public init() {}
    }

    public enum EstimationError: Error, LocalizedError, Equatable {
        case notEnoughMarkers(found: Int)
        case camerasBelowSheet
        case collinearMarkers

        public var errorDescription: String? {
            switch self {
            case .collinearMarkers:
                "The located markers are in a straight line: they do not define the plane of the sheet. Add photos that show markers from another side of the sheet."
            case .notEnoughMarkers(let n):
                "Only \(n) sheet markers could be located (3 are needed, each seen in at least 2 photos)."
            case .camerasBelowSheet:
                "The sheet geometry comes out mirrored: check that the sheet was flat and still."
            }
        }
    }

    public struct Result: Sendable {
        public var estimate: MarkerScaleEstimate
        /// Triangulated centers (model coordinates) and their error against the sheet (mm).
        public var markerPositions: [Int: SIMD3<Double>]
        public var markerResidualsMillimeters: [Int: Double]
    }

    public static func estimate(observations: [MarkerObservation], sheet: CalibrationSheetInfo,
                                options: Options = Options()) throws -> Result {
        try sheet.validate()
        let allHaveIntrinsics = !observations.isEmpty && observations.allSatisfy { $0.intrinsics != nil }
        // In alternating LiDAR mode only some shots carry intrinsics: their focal length is a better starting point than
        // EXIF.
        let knownFocals = observations.compactMap { o -> Double? in
            guard let k = o.intrinsics?.scaled(to: o.imageSize) else { return nil }
            return k.fx / Double(max(o.imageSize.width, o.imageSize.height))
        }
        let seedFocal = knownFocals.isEmpty ? options.initialFocal : median(knownFocals)
        var best: (cost: Double, fn: Double, convention: CameraAxisConvention, solution: Triangulation)?
        for convention in CameraAxisConvention.allCases {
            let fn: Double
            if allHaveIntrinsics {
                // Known focal length: it is only reported (normalized by the long side).
                fn = median(observations.map { o -> Double in
                    let k = o.intrinsics!.scaled(to: o.imageSize)
                    return k.fx / Double(max(o.imageSize.width, o.imageSize.height))
                })
            } else {
                var range = options.focalRange
                if let f0 = seedFocal, f0.isFinite, f0 > 0 {
                    // A telephoto or a macro falls outside the default interval: then the starting focal length wins.
                    let lo = max(range.lowerBound, f0 * 0.7), hi = min(range.upperBound, f0 * 1.3)
                    range = lo <= hi ? lo...hi : (f0 * 0.7)...(f0 * 1.3)
                }
                fn = goldenSection(range) { triangulate(observations, fn: $0, convention: convention, options: options).cost }
            }
            let solution = triangulate(observations, fn: fn, convention: convention, options: options)
            if solution.positions.count >= options.minMarkers, solution.cost < (best?.cost ?? .infinity) {
                best = (solution.cost, fn, convention, solution)
            }
        }
        guard let best else {
            let n = CameraAxisConvention.allCases
                .map { triangulate(observations, fn: seedFocal ?? 0.75, convention: $0, options: options).positions.count }
                .max() ?? 0
            throw EstimationError.notEnoughMarkers(found: n)
        }

        // Alignment with the sheet, removing outlier markers (e.g. a mismatched detection).
        let centers = sheet.centers
        var ids = best.solution.positions.keys.filter { centers[$0] != nil }.sorted()
        guard ids.count >= options.minMarkers else { throw EstimationError.notEnoughMarkers(found: ids.count) }
        var fit = similarity(ids: ids, model: best.solution.positions, sheet: centers)
        while ids.count > options.minMarkers {
            let residuals = ids.map { fit.residual($0, best.solution.positions, centers) }
            let sorted = residuals.sorted()
            let median = sorted[sorted.count / 2]
            guard let worst = residuals.indices.max(by: { residuals[$0] < residuals[$1] }),
                  residuals[worst] > max(1.0, 3 * median) else { break }
            ids.remove(at: worst)
            fit = similarity(ids: ids, model: best.solution.positions, sheet: centers)
        }
        // Three markers in a row fix the scale but not the plane: the part would come out tilted with no warning at all.
        guard spansPlane(ids.compactMap { centers[$0] }) else { throw EstimationError.collinearMarkers }

        // Joint fit with the sheet as a rigid body (and the focal length if unknown).
        let refined = refine(observations: observations, ids: Set(ids), inlierViews: best.solution.inlierViews,
                             initial: fit, fn: best.fn, estimateFocal: !allHaveIntrinsics,
                             convention: best.convention, sheet: centers, corners: sheet.corners, cornerWeight: options.cornerWeight)
        fit = refined.fit
        let fn = refined.fn
        let solution = triangulate(observations, fn: fn, convention: best.convention, options: options)

        // The cameras must end up on the part side (z > 0 on the sheet).
        let cameraHeights = observations.map { fit.apply(SIMD3<Double>($0.pose.translation)).z }.sorted()
        if let m = cameraHeights.dropFirst(cameraHeights.count / 2).first, m < 0 { throw EstimationError.camerasBelowSheet }

        let positions = solution.positions.filter { ids.contains($0.key) }
        let residuals = Dictionary(uniqueKeysWithValues: positions.keys.map { ($0, fit.residual($0, positions, centers)) })
        let rms = sqrt(residuals.values.reduce(0) { $0 + $1 * $1 } / Double(residuals.count))
        var ratios: [Double] = [], horizontal: [Double] = [], vertical: [Double] = []
        let pairIDs = positions.keys.sorted()
        for (a, i) in pairIDs.enumerated() {
            for j in pairIDs[(a + 1)...] {
                let dq = centers[i]! - centers[j]!
                let dp = simd_distance(positions[i]!, positions[j]!)
                guard dp > 0 else { continue }
                let r = simd_length(dq) / (1000 * dp)
                ratios.append(r)
                if abs(dq.x) > 3 * abs(dq.y) { horizontal.append(r) }
                if abs(dq.y) > 3 * abs(dq.x) { vertical.append(r) }
            }
        }
        let medRatio = median(ratios.isEmpty ? [fit.scale / 1000] : ratios)
        let relMAD = median(ratios.map { abs($0 - medRatio) }) / medRatio
        // The ratios are sheet mm per mm measured on the model: a shorter printed axis gives larger ratios.
        let anisotropy = horizontal.isEmpty || vertical.isEmpty ? nil : median(vertical) / median(horizontal) - 1
        let usedViews = best.solution.inlierViews.filter { ids.contains($0.key) }
        let reprojection = refined.rmsPixels

        let estimate = MarkerScaleEstimate(
            factor: fit.scale / 1000,
            relativeMAD: relMAD,
            markersUsed: ids.count,
            sightingsUsed: usedViews.values.reduce(0) { $0 + $1.count },
            shotsUsed: Set(usedViews.values.flatMap { $0 }).count,
            reprojectionRMSPixels: reprojection,
            residualRMSMillimeters: rms,
            residualMaxMillimeters: residuals.values.max() ?? 0,
            anisotropy: anisotropy,
            focalNormalized: fn,
            focalSource: allHaveIntrinsics ? "known" : "estimated",
            convention: best.convention,
            sheet: sheet,
            sheetRotation: [fit.rotation.imag.x, fit.rotation.imag.y, fit.rotation.imag.z, fit.rotation.real],
            sheetTranslationMillimeters: [fit.translation.x, fit.translation.y, fit.translation.z],
            estimatedAt: Date(),
            checks: checkPoints(observations: observations, ids: ids, positions: solution.positions, inlierViews: best.solution.inlierViews,
                                fn: fn, estimateFocal: !allHaveIntrinsics, convention: best.convention, sheet: centers,
                                corners: sheet.corners, options: options)
        )
        return Result(estimate: estimate, markerPositions: positions, markerResidualsMillimeters: residuals)
    }

    // MARK: - Check points

    /// Pairs of opposite markers on the sheet (diagonally or side to side): as far apart as possible.
    static let checkPairs: [(Int, Int)] = [(0, 4), (2, 6), (1, 5), (3, 7)]

    /// For each opposite pair: scale, plane and focal length WITHOUT those two markers (with the others), and then they are
    /// measured with them. The distance between the two against the real one says how far off the scale is in an
    /// independent measurement; their position against the sheet, how far off the whole is. `nil` if there is no pair with
    /// enough markers to compute without it.
    static func checkPoints(observations: [MarkerObservation], ids: [Int], positions: [Int: SIMD3<Double>], inlierViews: [Int: [Int]],
                            fn: Double, estimateFocal: Bool, convention: CameraAxisConvention, sheet: [Int: SIMD2<Double>],
                            corners: [Int: [SIMD2<Double>]] = [:], options: Options) -> MarkerScaleEstimate.CheckPoints? {
        var scaleErrors: [Double] = [], pairIDs: [[Int]] = [], positionErrors: [Double] = []
        let used = Set(ids)
        for (a, b) in checkPairs where used.contains(a) && used.contains(b) {
            let training = ids.filter { $0 != a && $0 != b }
            guard training.count >= options.minMarkers, spansPlane(training.compactMap { sheet[$0] }),
                  let qa = sheet[a], let qb = sheet[b] else { continue }
            let initial = similarity(ids: training, model: positions, sheet: sheet)
            let refined = refine(observations: observations, ids: Set(training), inlierViews: inlierViews, initial: initial,
                                 fn: fn, estimateFocal: estimateFocal, convention: convention, sheet: sheet,
                                 corners: corners, cornerWeight: options.cornerWeight)
            // The two held-out ones, triangulated with the focal length obtained without them.
            let tri = triangulate(observations, fn: refined.fn, convention: convention, options: options)
            guard let pa = tri.positions[a], let pb = tri.positions[b] else { continue }
            let ma = refined.fit.apply(pa), mb = refined.fit.apply(pb)
            let known = simd_length(qa - qb)
            guard known > 50 else { continue }
            scaleErrors.append(simd_distance(ma, mb) / known - 1)
            pairIDs.append([a, b])
            positionErrors += [simd_distance(ma, SIMD3(qa.x, qa.y, 0)), simd_distance(mb, SIMD3(qb.x, qb.y, 0))]
        }
        guard !scaleErrors.isEmpty else { return nil }
        return .init(pairs: scaleErrors.count, scaleErrors: scaleErrors, pairIDs: pairIDs,
                     positionRMSMillimeters: (positionErrors.map { $0 * $0 }.reduce(0, +) / Double(positionErrors.count)).squareRoot(),
                     positionMaxMillimeters: positionErrors.max() ?? 0)
    }

    // MARK: - Triangulation

    struct Triangulation {
        var positions: [Int: SIMD3<Double>] = [:]
        /// Shots (index) that remained as inliers for each marker.
        var inlierViews: [Int: [Int]] = [:]
        var cost = Double.infinity
        var rmsPixels = Double.infinity
    }

    private struct View {
        var shot: Int
        var origin: SIMD3<Double>
        var rotation: simd_double3x3
        var fx: Double, fy: Double, cx: Double, cy: Double
        var pixel: SIMD2<Double>
    }

    static func triangulate(_ observations: [MarkerObservation], fn: Double, convention: CameraAxisConvention,
                            options: Options) -> Triangulation {
        var byMarker: [Int: [View]] = [:]
        for o in observations {
            let k: (Double, Double, Double, Double)
            if let intr = o.intrinsics {
                let s = intr.scaled(to: o.imageSize)
                k = (s.fx, s.fy, s.cx, s.cy)
            } else {
                let f = fn * Double(max(o.imageSize.width, o.imageSize.height))
                k = (f, f, Double(o.imageSize.width) / 2, Double(o.imageSize.height) / 2)
            }
            let q = o.pose.quaternion
            let rq = simd_quatd(ix: Double(q.imag.x), iy: Double(q.imag.y), iz: Double(q.imag.z), r: Double(q.real))
            for (id, px) in o.centers {
                byMarker[id, default: []].append(View(shot: o.shotIndex, origin: SIMD3<Double>(o.pose.translation),
                                                      rotation: simd_double3x3(rq), fx: k.0, fy: k.1, cx: k.2, cy: k.3, pixel: px))
            }
        }

        var result = Triangulation()
        var errors: [Double] = []
        for (id, allViews) in byMarker {
            var views = allViews
            var position: SIMD3<Double>?
            var viewErrors: [Double] = []
            // Up to 3 rounds of rejection; the final position and errors always correspond to the views that remain.
            for round in 0..<4 {
                guard views.count >= options.minViewsPerMarker,
                      let x = intersect(views, convention: convention, minAngle: options.minRayAngleDegrees) else { position = nil; break }
                position = x
                viewErrors = views.map { reprojectionError(x, $0, convention) }
                if round == 3 { break }
                let med = median(viewErrors)
                let limit = max(options.outlierPixels, 3 * med)
                let keep = views.indices.filter { viewErrors[$0] <= limit }
                if keep.count == views.count { break }
                views = keep.map { views[$0] }
            }
            guard let position, views.count >= options.minViewsPerMarker else { continue }
            result.positions[id] = position
            result.inlierViews[id] = views.map(\.shot)
            errors += viewErrors.filter(\.isFinite)
        }
        guard !errors.isEmpty else { return result }
        // Cost: RMS of the lowest 80% of errors (robust and smooth for the focal length search), penalizing lost markers so
        // as not to favor focal lengths that "throw away" views.
        let sorted = errors.sorted()
        let kept = sorted.prefix(max(1, Int(Double(sorted.count) * 0.8)))
        let trimmed = sqrt(kept.reduce(0) { $0 + $1 * $1 } / Double(kept.count))
        result.cost = trimmed * (1 + Double(byMarker.count - result.positions.count))
        result.rmsPixels = sqrt(sorted.reduce(0) { $0 + $1 * $1 } / Double(sorted.count))
        return result
    }

    private static func direction(_ v: View, _ convention: CameraAxisConvention) -> SIMD3<Double> {
        let x = (v.pixel.x - v.cx) / v.fx
        let y = (v.pixel.y - v.cy) / v.fy
        let cam: SIMD3<Double> = convention == .openGL ? SIMD3(x, -y, -1) : SIMD3(x, y, 1)
        return simd_normalize(v.rotation * cam)
    }

    /// Point closest to all the rays (least squares).
    private static func intersect(_ views: [View], convention: CameraAxisConvention, minAngle: Double) -> SIMD3<Double>? {
        let dirs = views.map { direction($0, convention) }
        // One pair of rays with enough angle is enough (the cosine is compared and it exits at the first that passes).
        let cosLimit = cos(minAngle * .pi / 180)
        var wideEnough = false
        search: for i in dirs.indices {
            for j in dirs.indices where j > i && simd_dot(dirs[i], dirs[j]) <= cosLimit {
                wideEnough = true
                break search
            }
        }
        guard wideEnough else { return nil }
        var a = simd_double3x3(0)
        var b = SIMD3<Double>(repeating: 0)
        for (v, d) in zip(views, dirs) {
            let m = matrix_identity_double3x3 - simd_double3x3(columns: (d * d.x, d * d.y, d * d.z))
            a += m
            b += m * v.origin
        }
        guard abs(a.determinant) > 1e-12 else { return nil }
        return a.inverse * b
    }

    private static func reprojectionError(_ x: SIMD3<Double>, _ v: View, _ convention: CameraAxisConvention) -> Double {
        let c = v.rotation.transpose * (x - v.origin)
        let (px, py): (Double, Double)
        switch convention {
        case .openGL:
            guard c.z < 0 else { return .infinity }
            px = v.cx + v.fx * c.x / -c.z
            py = v.cy - v.fy * c.y / -c.z
        case .openCV:
            guard c.z > 0 else { return .infinity }
            px = v.cx + v.fx * c.x / c.z
            py = v.cy + v.fy * c.y / c.z
        }
        return simd_distance(SIMD2(px, py), v.pixel)
    }

    // MARK: - Joint fit (Levenberg–Marquardt)

    struct Refinement {
        var fit: Similarity
        var fn: Double
        var rmsPixels: Double
    }

    /// Parameters: incremental turn ω (3), sheet origin in the model c (3), log(model per mm) (1) and log(focal) (1). Point
    /// of marker i in the model: X_i = c + λ · R_m · Q_i, with R_m = exp(ω) · R_m0 (sheet → model).
    static func refine(observations: [MarkerObservation], ids: Set<Int>, inlierViews: [Int: [Int]], initial: Similarity,
                       fn: Double, estimateFocal: Bool, convention: CameraAxisConvention,
                       sheet: [Int: SIMD2<Double>], corners: [Int: [SIMD2<Double>]] = [:], cornerWeight: Double = 0) -> Refinement {
        struct Sight {
            var origin: SIMD3<Double>, rotationT: simd_double3x3
            var fx: Double?, fy: Double?, cx: Double, cy: Double, longSide: Double
            var pixel: SIMD2<Double>, q: SIMD3<Double>
            var weight = 1.0
        }
        var sights: [Sight] = []
        for o in observations {
            let qf = o.pose.quaternion
            let rq = simd_quatd(ix: Double(qf.imag.x), iy: Double(qf.imag.y), iz: Double(qf.imag.z), r: Double(qf.real))
            let k = o.intrinsics?.scaled(to: o.imageSize)
            for (id, px) in o.centers where ids.contains(id) && (inlierViews[id]?.contains(o.shotIndex) ?? false) {
                guard let q = sheet[id] else { continue }
                let base = Sight(origin: SIMD3<Double>(o.pose.translation), rotationT: simd_double3x3(rq).transpose,
                                 fx: k?.fx, fy: k?.fy, cx: k?.cx ?? Double(o.imageSize.width) / 2,
                                 cy: k?.cy ?? Double(o.imageSize.height) / 2,
                                 longSide: Double(max(o.imageSize.width, o.imageSize.height)), pixel: px, q: SIMD3(q.x, q.y, 0))
                sights.append(base)
                // The four corners of the QR: more sheet points in each view to fix plane, scale and focal length.
                if cornerWeight > 0, let seen = o.corners[id], let known = corners[id], seen.count == 4, known.count == 4 {
                    for (pixel, q) in zip(seen, known) {
                        var corner = base
                        corner.pixel = pixel
                        corner.q = SIMD3(q.x, q.y, 0)
                        corner.weight = cornerWeight
                        sights.append(corner)
                    }
                }
            }
        }
        // Initial: model = (Rᵀ(sheet − t)) / s  →  R_m0 = Rᵀ, λ = 1/s, c = −Rᵀ t / s.
        let rm0 = initial.rotation.inverse
        let c0 = rm0.act(-initial.translation) / initial.scale
        var p: [Double] = [0, 0, 0, c0.x, c0.y, c0.z, log(1 / initial.scale), log(fn)]
        let n = estimateFocal ? 8 : 7

        func residuals(_ p: [Double], weights: [Double]?) -> [Double] {
            let w = SIMD3(p[0], p[1], p[2])
            let angle = simd_length(w)
            let rm = (angle > 0 ? simd_quatd(angle: angle, axis: w / angle) : simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)) * rm0
            let c = SIMD3(p[3], p[4], p[5]), lambda = exp(p[6]), f = exp(p[7])
            var out: [Double] = []
            out.reserveCapacity(sights.count * 2)
            for (k, s) in sights.enumerated() {
                let x = c + lambda * rm.act(s.q)
                let cam = s.rotationT * (x - s.origin)
                let fx = s.fx ?? f * s.longSide, fy = s.fy ?? f * s.longSide
                var du: Double, dv: Double
                switch convention {
                case .openGL:
                    let z = max(-cam.z, 1e-9)
                    du = s.cx + fx * cam.x / z - s.pixel.x
                    dv = s.cy - fy * cam.y / z - s.pixel.y
                case .openCV:
                    let z = max(cam.z, 1e-9)
                    du = s.cx + fx * cam.x / z - s.pixel.x
                    dv = s.cy + fy * cam.y / z - s.pixel.y
                }
                let sw = (weights.map { sqrt($0[k]) } ?? 1) * s.weight.squareRoot()
                out.append(du * sw)
                out.append(dv * sw)
            }
            return out
        }
        func cost(_ r: [Double]) -> Double { r.reduce(0) { $0 + $1 * $1 } }

        var mu = 1e-3
        for _ in 0..<40 {
            // Huber weights (k = 2 px): they damp doubtful sightings without discarding them.
            let raw = residuals(p, weights: nil)
            let weights = (0..<sights.count).map { k -> Double in
                let e = hypot(raw[2 * k], raw[2 * k + 1])
                return e <= 2 ? 1 : 2 / e
            }
            let r = residuals(p, weights: weights)
            var jac = [[Double]](repeating: [Double](repeating: 0, count: n), count: r.count)
            for j in 0..<n {
                let h = 1e-6 * max(1, abs(p[j]))
                var pp = p, pm = p
                pp[j] += h
                pm[j] -= h
                let rp = residuals(pp, weights: weights), rm = residuals(pm, weights: weights)
                for i in r.indices { jac[i][j] = (rp[i] - rm[i]) / (2 * h) }
            }
            var a = [[Double]](repeating: [Double](repeating: 0, count: n), count: n)
            var g = [Double](repeating: 0, count: n)
            for i in r.indices {
                for j in 0..<n {
                    g[j] += jac[i][j] * r[i]
                    for k in j..<n { a[j][k] += jac[i][j] * jac[i][k] }
                }
            }
            for j in 0..<n { for k in 0..<j { a[j][k] = a[k][j] } }
            let current = cost(r)
            var improved = false
            for _ in 0..<8 {
                var damped = a
                for j in 0..<n { damped[j][j] += mu * max(a[j][j], 1e-12) }
                guard let delta = solve(damped, g.map { -$0 }) else { mu *= 10; continue }
                var candidate = p
                for j in 0..<n { candidate[j] += delta[j] }
                if cost(residuals(candidate, weights: weights)) < current {
                    p = candidate
                    mu = max(mu / 3, 1e-9)
                    improved = delta.map(abs).max() ?? 0 > 1e-12
                    break
                }
                mu *= 4
            }
            if !improved { break }
        }

        let w = SIMD3(p[0], p[1], p[2]), angle = simd_length(w)
        let rm = (angle > 0 ? simd_quatd(angle: angle, axis: w / angle) : simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)) * rm0
        let scale = 1 / exp(p[6])
        let rotation = rm.inverse
        let translation = -scale * rotation.act(SIMD3(p[3], p[4], p[5]))
        let final = residuals(p, weights: nil)
        let rms = sights.isEmpty ? .nan : sqrt(cost(final) / Double(sights.count))
        return Refinement(fit: Similarity(rotation: rotation, scale: scale, translation: translation), fn: exp(p[7]), rmsPixels: rms)
    }

    /// Gaussian elimination with partial pivoting (small systems).
    static func solve(_ matrix: [[Double]], _ rhs: [Double]) -> [Double]? {
        var a = matrix, b = rhs
        let n = b.count
        for col in 0..<n {
            guard let pivot = (col..<n).max(by: { abs(a[$0][col]) < abs(a[$1][col]) }), abs(a[pivot][col]) > 1e-300 else { return nil }
            a.swapAt(col, pivot)
            b.swapAt(col, pivot)
            for row in (col + 1)..<n {
                let f = a[row][col] / a[col][col]
                for k in col..<n { a[row][k] -= f * a[col][k] }
                b[row] -= f * b[col]
            }
        }
        var x = [Double](repeating: 0, count: n)
        for row in stride(from: n - 1, through: 0, by: -1) {
            var sum = b[row]
            for k in (row + 1)..<n { sum -= a[row][k] * x[k] }
            x[row] = sum / a[row][row]
        }
        return x
    }

    // MARK: - Similarity (Horn, quaternions)

    struct Similarity {
        var rotation: simd_quatd
        var scale: Double
        var translation: SIMD3<Double>

        func apply(_ p: SIMD3<Double>) -> SIMD3<Double> { rotation.act(scale * p) + translation }

        func residual(_ id: Int, _ model: [Int: SIMD3<Double>], _ sheet: [Int: SIMD2<Double>]) -> Double {
            let q = sheet[id]!
            return simd_distance(apply(model[id]!), SIMD3(q.x, q.y, 0))
        }
    }

    static func similarity(ids: [Int], model: [Int: SIMD3<Double>], sheet: [Int: SIMD2<Double>]) -> Similarity {
        let p = ids.map { model[$0]! }
        let q = ids.map { SIMD3(sheet[$0]!.x, sheet[$0]!.y, 0) }
        let mp = p.reduce(.zero, +) / Double(p.count)
        let mq = q.reduce(.zero, +) / Double(q.count)
        var s = simd_double3x3(0) // s[a][b] = Σ p'_a q'_b  (column a, row b)
        for (pi, qi) in zip(p, q) {
            let a = pi - mp, b = qi - mq
            s += simd_double3x3(columns: (a.x * b, a.y * b, a.z * b))
        }
        func S(_ a: Int, _ b: Int) -> Double { s[a][b] }
        let n: [[Double]] = [
            [S(0, 0) + S(1, 1) + S(2, 2), S(1, 2) - S(2, 1), S(2, 0) - S(0, 2), S(0, 1) - S(1, 0)],
            [S(1, 2) - S(2, 1), S(0, 0) - S(1, 1) - S(2, 2), S(0, 1) + S(1, 0), S(2, 0) + S(0, 2)],
            [S(2, 0) - S(0, 2), S(0, 1) + S(1, 0), -S(0, 0) + S(1, 1) - S(2, 2), S(1, 2) + S(2, 1)],
            [S(0, 1) - S(1, 0), S(2, 0) + S(0, 2), S(1, 2) + S(2, 1), -S(0, 0) - S(1, 1) + S(2, 2)],
        ]
        let (values, vectors) = jacobiEigen(n)
        let k = values.indices.max { values[$0] < values[$1] }!
        let w = vectors[k]
        let rotation = simd_normalize(simd_quatd(ix: w[1], iy: w[2], iz: w[3], r: w[0]))
        var num = 0.0, den = 0.0
        for (pi, qi) in zip(p, q) {
            let a = pi - mp, b = qi - mq
            num += simd_dot(b, rotation.act(a))
            den += simd_length_squared(a)
        }
        let scale = den > 0 ? num / den : 1
        return Similarity(rotation: rotation, scale: scale, translation: mq - rotation.act(scale * mp))
    }

    /// Eigenvalues and eigenvectors of a small symmetric matrix (cyclic Jacobi).
    static func jacobiEigen(_ input: [[Double]]) -> (values: [Double], vectors: [[Double]]) {
        var a = input
        let n = a.count
        var v = (0..<n).map { i in (0..<n).map { $0 == i ? 1.0 : 0.0 } }
        for _ in 0..<100 {
            var off = 0.0
            for i in 0..<n { for j in (i + 1)..<n { off += a[i][j] * a[i][j] } }
            if off < 1e-22 { break }
            for p in 0..<n {
                for q in (p + 1)..<n where abs(a[p][q]) > 1e-300 {
                    let theta = (a[q][q] - a[p][p]) / (2 * a[p][q])
                    let t = (theta >= 0 ? 1.0 : -1.0) / (abs(theta) + sqrt(theta * theta + 1))
                    let c = 1 / sqrt(t * t + 1), s = t * c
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
        // Eigenvector i = column i of v.
        return ((0..<n).map { a[$0][$0] }, (0..<n).map { i in (0..<n).map { v[$0][i] } })
    }

    // MARK: - Utilities

    static func goldenSection(_ range: ClosedRange<Double>, iterations: Int = 48, _ f: (Double) -> Double) -> Double {
        let g = (sqrt(5.0) - 1) / 2
        var a = range.lowerBound, b = range.upperBound
        var c = b - g * (b - a), d = a + g * (b - a)
        var fc = f(c), fd = f(d)
        for _ in 0..<iterations {
            if fc < fd { b = d; d = c; fd = fc; c = b - g * (b - a); fc = f(c) }
            else { a = c; c = d; fc = fd; d = a + g * (b - a); fd = f(d) }
        }
        return (a + b) / 2
    }

    /// There are three sheet points forming a triangle of appreciable area (the markers are not in a row).
    static func spansPlane(_ points: [SIMD2<Double>], minimumArea: Double = 500) -> Bool {
        guard points.count >= 3 else { return false }
        for i in points.indices {
            for j in points.indices where j > i {
                for k in points.indices where k > j {
                    let a = points[j] - points[i], b = points[k] - points[i]
                    if abs(a.x * b.y - a.y * b.x) / 2 >= minimumArea { return true }
                }
            }
        }
        return false
    }

    static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return .nan }
        let s = values.sorted()
        return s.count % 2 == 0 ? (s[s.count / 2 - 1] + s[s.count / 2]) / 2 : s[s.count / 2]
    }
}
