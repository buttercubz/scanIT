import Foundation
import simd

/// Scale and mesh "swelling" from known dimensions (calipers, drawing), to correct the other measurements.
///
/// Model: measurement = scale × nominal + sign × δ. `δ` is how far each surface sticks out beyond the real one (positive =
/// swollen, typical in photogrammetry: ~0.3 mm). The sign says how many surfaces add or subtract: +2 on an outer
/// measurement (total length, Ø of a boss, thickness of a wall: two faces looking outward), −2 on an inner one (Ø of a
/// hole, width of a slot: the faces look at each other) and 0 between centers (swelling does not move it).
///
/// Bayesian least squares with Gaussian priors on both parameters (2×2 normal equations): with a single outer dimension,
/// scale and δ cannot be separated, and the priors decide which one moves (the scale comes from the marker calibration,
/// much more precise, so by default δ gives way). `scaleConstrained`/`offsetConstrained` say whether the data really
/// contributed anything (final σ < 0.5 × prior σ).
public enum DimensionFit {
    public struct Observation: Codable, Sendable, Equatable {
        public var id: String
        /// Measurement on the mesh (mm).
        public var measured: Double
        /// Real measurement: calipers or drawing (mm).
        public var nominal: Double
        /// Uncertainty of the measurement (mm).
        public var sigma: Double
        /// +2 outer (total length, boss Ø, thickness between faces looking outward); −2 inner (hole Ø, slot width); 0
        /// between centers or unknown.
        public var surfaceSign: Double

        public init(id: String, measured: Double, nominal: Double, sigma: Double = 0.05, surfaceSign: Double) {
            self.id = id
            self.measured = measured
            self.nominal = nominal
            self.sigma = sigma
            self.surfaceSign = surfaceSign
        }
    }

    public struct Prior: Codable, Sendable, Equatable {
        public var mean: Double
        /// σ ≤ 0 fixes the parameter at `mean`.
        public var sigma: Double

        public init(mean: Double, sigma: Double) {
            self.mean = mean
            self.sigma = sigma
        }
    }

    public struct Result: Codable, Sendable, Equatable {
        /// Mesh / real: 1.004 = the mesh comes out 0.4% large.
        public var scale: Double
        /// δ (mm): how far each surface sticks out beyond the real one (positive = swollen).
        public var offset: Double
        public var scaleSigma: Double
        public var offsetSigma: Double
        /// The data pinned down the parameter: final σ < 0.5 × prior σ.
        public var scaleConstrained: Bool
        public var offsetConstrained: Bool
        /// Measurement − nominal, uncorrected and with the fit, in `observationIDs` order.
        public var residualsBefore: [Double]
        public var residualsAfter: [Double]
        public var rmsBefore: Double
        public var rmsAfter: Double
        /// Observations used (non-finite ones are discarded).
        public var observationIDs: [String]
        /// Posterior correlation between scale and δ (near ±1: the data do not separate them).
        public var correlation: Double
    }

    /// `nil` if there is no usable observation.
    public static func solve(_ obs: [Observation], scalePrior: Prior = .init(mean: 1, sigma: 0.003),
                             offsetPrior: Prior = .init(mean: 0, sigma: 0.5)) -> Result? {
        let used = obs.filter { $0.measured.isFinite && $0.nominal.isFinite && $0.surfaceSign.isFinite }
        guard !used.isEmpty else { return nil }
        // Precision of a prior; σ ≤ 0 (or non-finite) fixes it.
        func precision(_ p: Prior) -> Double { p.sigma.isFinite && p.sigma > 0 ? 1 / (p.sigma * p.sigma) : 1e18 }
        let ps = precision(scalePrior), po = precision(offsetPrior)
        var a00 = ps, a01 = 0.0, a11 = po
        var b0 = ps * scalePrior.mean, b1 = po * offsetPrior.mean
        for o in used {
            let sigma = o.sigma.isFinite && o.sigma > 0 ? o.sigma : 0.05
            let w = 1 / (sigma * sigma)
            a00 += w * o.nominal * o.nominal
            a01 += w * o.nominal * o.surfaceSign
            a11 += w * o.surfaceSign * o.surfaceSign
            b0 += w * o.nominal * o.measured
            b1 += w * o.surfaceSign * o.measured
        }
        let det = a00 * a11 - a01 * a01
        guard det > 0, det.isFinite else { return nil }
        let scale = (a11 * b0 - a01 * b1) / det
        let offset = (a00 * b1 - a01 * b0) / det
        let varScale = a11 / det, varOffset = a00 / det, cov = -a01 / det
        let before = used.map { $0.measured - $0.nominal }
        let after = used.map { $0.measured - (scale * $0.nominal + $0.surfaceSign * offset) }
        func rms(_ r: [Double]) -> Double { (r.reduce(0) { $0 + $1 * $1 } / Double(r.count)).squareRoot() }
        let scaleSigma = varScale.squareRoot(), offsetSigma = varOffset.squareRoot()
        func constrained(_ posterior: Double, _ prior: Prior) -> Bool {
            prior.sigma.isFinite && prior.sigma > 0 && posterior < 0.5 * prior.sigma
        }
        return Result(scale: scale, offset: offset, scaleSigma: scaleSigma, offsetSigma: offsetSigma,
                      scaleConstrained: constrained(scaleSigma, scalePrior),
                      offsetConstrained: constrained(offsetSigma, offsetPrior),
                      residualsBefore: before, residualsAfter: after, rmsBefore: rms(before), rmsAfter: rms(after),
                      observationIDs: used.map(\.id),
                      correlation: scaleSigma > 0 && offsetSigma > 0 ? cov / (scaleSigma * offsetSigma) : 0)
    }

    /// Surface sign of an already checked dimension: `overall` +2; `diameter` −2 if the cylinder (`featureIDs[0]`) is a
    /// hole, +2 if it is a boss; `thickness` +2 if the material lies between the two faces (each normal points away from
    /// the other face), −2 if it is a gap or slot (the normals face each other); `distance` 0. Also 0 if the feature is
    /// missing.
    public static func surfaceSign(for result: KnownDimensionResult, features: MeshFeatures) -> Double {
        switch result.kind {
        case .overall:
            return 2
        case .distance:
            return 0
        case .diameter:
            guard let id = result.featureIDs.first,
                  let cylinder = features.cylinders.first(where: { $0.id == id }) else { return 0 }
            return cylinder.isHole ? -2 : 2
        case .thickness:
            guard result.featureIDs.count >= 2,
                  let a = features.planes.first(where: { $0.id == result.featureIDs[0] }),
                  let b = features.planes.first(where: { $0.id == result.featureIDs[1] }) else { return 0 }
            let ab = a.centroid.simd - b.centroid.simd
            let awayA = simd_dot(a.normal.simd, ab), awayB = simd_dot(b.normal.simd, -ab)
            if awayA > 0, awayB > 0 { return 2 }
            if awayA < 0, awayB < 0 { return -2 }
            return 0
        }
    }

    /// Observation from a checked dimension; `nil` if it could not be measured or has no valid nominal.
    public static func observation(for result: KnownDimensionResult, features: MeshFeatures,
                                   sigma: Double = 0.05) -> Observation? {
        guard let measured = result.measuredMillimeters, measured.isFinite, result.nominalMillimeters.isFinite,
              result.nominalMillimeters > 0 else { return nil }
        return Observation(id: result.id, measured: measured, nominal: result.nominalMillimeters, sigma: sigma,
                           surfaceSign: surfaceSign(for: result, features: features))
    }

    /// Corrected measurement: (measurement − sign × δ) / scale.
    public static func corrected(_ measured: Double, surfaceSign: Double, fit: Result) -> Double {
        (measured - surfaceSign * fit.offset) / fit.scale
    }

    /// Corrects the mesh: `SurfaceOffset` of −δ (removes the swelling) and then scale 1/scale about `center`.
    public static func apply(_ mesh: TriangleMesh, fit: Result, center: SIMD3<Float>) -> TriangleMesh {
        var out = fit.offset.isFinite && fit.offset != 0 ? SurfaceOffset.apply(mesh, distance: -fit.offset).mesh : mesh
        guard fit.scale.isFinite, fit.scale > 0, fit.scale != 1 else { return out }
        let s = 1 / fit.scale, c = SIMD3<Double>(center)
        out.positions = out.positions.map { SIMD3<Float>(c + (SIMD3<Double>($0) - c) * s) }
        return out
    }

    /// The features of the mesh corrected by `apply(_:fit:center:)`, with the same IDs.
    public static func apply(_ features: MeshFeatures, fit: Result, center: SIMD3<Float>) -> MeshFeatures {
        var out = fit.offset.isFinite ? features.offset(by: -fit.offset) : features
        if fit.scale.isFinite, fit.scale > 0 { out = out.scaled(by: 1 / fit.scale, about: SIMD3<Double>(center)) }
        return out
    }
}
