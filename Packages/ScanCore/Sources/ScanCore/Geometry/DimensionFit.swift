import Foundation
import simd

/// Escala y «hinchado» de la malla a partir de cotas conocidas (calibre, plano), para corregir el resto de medidas.
///
/// Modelo: medida = escala × nominal + signo × δ. `δ` es cuánto sale cada superficie por fuera de la real (positivo =
/// hinchada, lo típico en fotogrametría: ~0,3 mm). El signo dice cuántas superficies suman o restan: +2 en una medida
/// exterior (longitud total, Ø de un resalte, espesor de una pared: dos caras que miran hacia fuera), −2 en una interior
/// (Ø de un agujero, ancho de una ranura: las caras se miran) y 0 entre centros (el hinchado no la mueve).
///
/// Mínimos cuadrados bayesianos con priors gaussianos en los dos parámetros (ecuaciones normales 2×2): con una sola
/// cota exterior no se pueden separar escala y δ, y los priors deciden cuál se mueve (la escala viene de la calibración
/// con marcadores, mucho más precisa, así que por defecto cede δ). `scaleConstrained`/`offsetConstrained` dicen si los
/// datos aportaron algo de verdad (σ final < 0,5 × σ del prior).
public enum DimensionFit {
    public struct Observation: Codable, Sendable, Equatable {
        public var id: String
        /// Medida en la malla (mm).
        public var measured: Double
        /// Medida real: calibre o plano (mm).
        public var nominal: Double
        /// Incertidumbre de la medida (mm).
        public var sigma: Double
        /// +2 exterior (longitud total, Ø de resalte, espesor entre caras que miran hacia fuera); −2 interior (Ø de agujero,
        /// ancho de ranura); 0 entre centros o desconocido.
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
        /// σ ≤ 0 fija el parámetro en `mean`.
        public var sigma: Double

        public init(mean: Double, sigma: Double) {
            self.mean = mean
            self.sigma = sigma
        }
    }

    public struct Result: Codable, Sendable, Equatable {
        /// Malla / real: 1,004 = la malla sale un 0,4 % grande.
        public var scale: Double
        /// δ (mm): cuánto sale cada superficie por fuera de la real (positivo = hinchada).
        public var offset: Double
        public var scaleSigma: Double
        public var offsetSigma: Double
        /// Los datos fijaron el parámetro: σ final < 0,5 × σ del prior.
        public var scaleConstrained: Bool
        public var offsetConstrained: Bool
        /// Medida − nominal, sin corregir y con el ajuste, en el orden de `observationIDs`.
        public var residualsBefore: [Double]
        public var residualsAfter: [Double]
        public var rmsBefore: Double
        public var rmsAfter: Double
        /// Observaciones usadas (las no finitas se descartan).
        public var observationIDs: [String]
        /// Correlación a posteriori entre escala y δ (cerca de ±1: los datos no los separan).
        public var correlation: Double
    }

    /// `nil` si no hay ninguna observación utilizable.
    public static func solve(_ obs: [Observation], scalePrior: Prior = .init(mean: 1, sigma: 0.003),
                             offsetPrior: Prior = .init(mean: 0, sigma: 0.5)) -> Result? {
        let used = obs.filter { $0.measured.isFinite && $0.nominal.isFinite && $0.surfaceSign.isFinite }
        guard !used.isEmpty else { return nil }
        // Precisión de un prior; σ ≤ 0 (o no finita) lo fija.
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

    /// Signo de superficie de una cota ya comprobada: `overall` +2; `diameter` −2 si el cilindro (`featureIDs[0]`) es un
    /// agujero, +2 si es un resalte; `thickness` +2 si el material queda entre las dos caras (cada normal se aleja de la
    /// otra cara), −2 si es un hueco o ranura (las normales se miran); `distance` 0. 0 también si falta el rasgo.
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

    /// Observación a partir de una cota comprobada; `nil` si no se pudo medir o no tiene nominal válido.
    public static func observation(for result: KnownDimensionResult, features: MeshFeatures,
                                   sigma: Double = 0.05) -> Observation? {
        guard let measured = result.measuredMillimeters, measured.isFinite, result.nominalMillimeters.isFinite,
              result.nominalMillimeters > 0 else { return nil }
        return Observation(id: result.id, measured: measured, nominal: result.nominalMillimeters, sigma: sigma,
                           surfaceSign: surfaceSign(for: result, features: features))
    }

    /// Medida corregida: (medida − signo × δ) / escala.
    public static func corrected(_ measured: Double, surfaceSign: Double, fit: Result) -> Double {
        (measured - surfaceSign * fit.offset) / fit.scale
    }

    /// Corrige la malla: `SurfaceOffset` de −δ (quita el hinchado) y luego escala 1/escala respecto a `center`.
    public static func apply(_ mesh: TriangleMesh, fit: Result, center: SIMD3<Float>) -> TriangleMesh {
        var out = fit.offset.isFinite && fit.offset != 0 ? SurfaceOffset.apply(mesh, distance: -fit.offset).mesh : mesh
        guard fit.scale.isFinite, fit.scale > 0, fit.scale != 1 else { return out }
        let s = 1 / fit.scale, c = SIMD3<Double>(center)
        out.positions = out.positions.map { SIMD3<Float>(c + (SIMD3<Double>($0) - c) * s) }
        return out
    }

    /// Los rasgos de la malla corregida por `apply(_:fit:center:)`, con los mismos IDs.
    public static func apply(_ features: MeshFeatures, fit: Result, center: SIMD3<Float>) -> MeshFeatures {
        var out = fit.offset.isFinite ? features.offset(by: -fit.offset) : features
        if fit.scale.isFinite, fit.scale > 0 { out = out.scaled(by: 1 / fit.scale, about: SIMD3<Double>(center)) }
        return out
    }
}
