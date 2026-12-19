import CoreGraphics
import Foundation

// MARK: - Comprobación de la impresión

/// Qué tal imprimió la impresora la hoja, a partir de A–B y C–D medidos con el calibre (nominal 140 mm).
public enum SheetPrintCheck: Sendable, Equatable {
    /// Menos de un 0,5 % de desviación.
    case exact(deviation: Double)
    /// Hasta un 2 %: lo normal en impresoras domésticas; las medidas lo corrigen.
    case normal(deviation: Double)
    /// Más de un 2 %: casi seguro que no se imprimió al 100 %.
    case suspicious(deviation: Double)
    /// Medida imposible (mal tecleada, cm en vez de mm…).
    case invalid(String)

    public var isUsable: Bool {
        if case .invalid = self { return false }
        return true
    }

    public var message: String {
        switch self {
        case .exact(let d):
            "Impresión casi exacta (\(ScalePrecision.percent(d)) de desviación)."
        case .normal(let d):
            "Tu impresora se desvía un \(ScalePrecision.percent(d)): es normal y tus medidas lo corrigen."
        case .suspicious(let d):
            "Se desvía un \(ScalePrecision.percent(d)): comprueba que imprimiste a tamaño real (100 %, sin «ajustar a la página») y vuelve a medir."
        case .invalid(let m): m
        }
    }
}

extension CalibrationSheetInfo {
    /// `nil` si falta alguna de las dos medidas.
    public var printCheck: SheetPrintCheck? {
        guard isMeasured else { return nil }
        do { try validate() } catch { return .invalid(error.localizedDescription) }
        let d = maxDeviation ?? 0
        if d < 0.005 { return .exact(deviation: d) }
        if d <= 0.02 { return .normal(deviation: d) }
        return .suspicious(deviation: d)
    }
}

extension SheetPlacement {
    /// Cuánto giró la hoja (y la pieza que va encima) entre dos colocaciones, como cambio de rumbo de `CaptureDome`
    /// (grados, en (−180, 180]; + = como el rumbo, antihorario visto desde arriba).
    public func turnDegrees(since earlier: SheetPlacement) -> Double {
        CaptureDome.signedAzimuthDelta(from: 0, to: -(rotation - earlier.rotation) * 180 / .pi)
    }
}

extension CalibrationSheet {
    /// Punto de la hoja (mm, origen en el centro, Y hacia arriba) en coordenadas normalizadas de la imagen de la hoja
    /// (origen arriba a la izquierda), para dibujar encima A, B, C y D.
    public static func normalizedPoint(_ p: SIMD2<Double>, paper: Paper) -> CGPoint {
        let size = paper.sizeMillimeters
        return CGPoint(x: (size.width / 2 + p.x) / size.width, y: (size.height / 2 - p.y) / size.height)
    }

    /// Hay hoja a la vista: basta un marcador suyo (su código `SCANIT1:` no lo lleva ningún otro QR). De cerca, con la
    /// pieza llenando la imagen, a menudo solo se ve uno entero.
    public static func isDetected(markerIDs: some Sequence<Int>) -> Bool {
        markerIDs.contains { id in markers.contains { $0.id == id } }
    }
}

// MARK: - Precisión de la escala

/// Precisión que cabe esperar de la escala con la que se exporta el STL, según de dónde salió.
///
/// Son incertidumbres típicas (no garantías): la hoja medida con calibre ±0,2 %; sin medir, lo que se desvíe la
/// impresora (±1,2 %); LiDAR ±0,5 %; ARKit ±1,5 % (la IMU); calibre en dos puntos del modelo ±0,5 mm sobre lo medido.
/// Se suma lo que el propio cálculo diga de su dispersión.
public struct ScalePrecision: Sendable, Equatable {
    public var source: ScaleSource
    /// Incertidumbre relativa (0.002 = 0,2 %).
    public var relative: Double
    /// De dónde sale, en una línea.
    public var basis: String
    /// Mayor diferencia con otra fuente disponible (0.01 = 1 %).
    public var disagreement: Double?
    /// La otra fuente se aparta más de lo que explican las incertidumbres de las dos (por encima de 2σ combinada).
    public var sourcesDisagree: Bool

    /// Error esperado en milímetros sobre una longitud.
    public func millimeters(over length: Double) -> Double { length * relative }

    /// «±0,2 % · ±0,2 mm en 109 mm».
    public func describe(longestSide: Double?) -> String {
        let pct = Self.percent(relative)
        guard let longestSide, longestSide > 0 else { return "±\(pct)" }
        return "±\(pct) · ±\(Self.mm(millimeters(over: longestSide))) en \(Self.mm(longestSide, decimals: 0))"
    }

    public static func estimate(_ m: SessionManifest) -> ScalePrecision? {
        let source = m.effectiveScale.source
        guard let (relative, basis) = uncertainty(of: source, in: m) else { return nil }
        let effective = m.effectiveScale.factor
        var disagreement: Double?
        var disagree = false
        for other in m.availableScales where other.source != source && other.factor > 0 {
            let difference = abs(other.factor / effective - 1)
            disagreement = max(disagreement ?? 0, difference)
            // ARKit (±1,5 %) frente a la hoja (±0,2 %) puede diferir un 1,2 % sin que nada esté mal; un 4 % ya no.
            let otherRelative = uncertainty(of: other.source, in: m)?.relative ?? 0.015
            if difference > 2 * (relative * relative + otherRelative * otherRelative).squareRoot() { disagree = true }
        }
        return ScalePrecision(source: source, relative: relative, basis: basis, disagreement: disagreement, sourcesDisagree: disagree)
    }

    /// Hasta dónde pueden diferir dos fuentes sin que nada esté mal: 2σ de las dos juntas (ARKit ±1,5 % y la hoja
    /// ±0,2 % pueden diferir un 3 %; la hoja y el LiDAR, un 1,1 %).
    public static func expectedDifference(_ a: ScaleSource, _ b: ScaleSource, in m: SessionManifest) -> Double? {
        guard let ra = uncertainty(of: a, in: m)?.relative, let rb = uncertainty(of: b, in: m)?.relative else { return nil }
        return 2 * (ra * ra + rb * rb).squareRoot()
    }

    /// Incertidumbre relativa típica de una fuente de escala y en qué se basa.
    public static func uncertainty(of source: ScaleSource, in m: SessionManifest) -> (relative: Double, basis: String)? {
        switch source {
        case .none:
            return nil
        case .markers:
            guard let e = m.markerScale else { return nil }
            // Lo que usó el cálculo, no lo que haya ahora en la sesión: medir la hoja después no mejora una escala ya hecha.
            let measured = e.sheet.isMeasured
            let base = measured ? 0.002 : 0.012
            let claimed = (base * base + e.relativeMAD * e.relativeMAD).squareRoot()
            // Comprobada con marcadores apartados: si el error medido es mayor que el supuesto, manda el medido.
            if let checks = e.checks, checks.scaleRMS > claimed {
                return (checks.scaleRMS, (measured ? "Hoja medida" : "Hoja sin medir") + String(format: "; comprobada con %d par(es) de marcadores apartados", checks.pairs))
            }
            return (claimed, (measured ? "Hoja de calibración medida con calibre" : "Hoja de calibración sin medir (se asume impresión al 100 %)")
                    + (e.checks.map { String(format: "; comprobada con %d par(es) de marcadores apartados (±%.2f %%)", $0.pairs, $0.scaleRMS * 100) } ?? ""))
        case .lidar:
            let sources = m.depthSourcesUsed.filter(\.isMetric)
            let name = sources == [.truedepth] ? "Profundidad TrueDepth (infrarroja, cámara frontal)"
                : sources.contains(.truedepth) ? "Profundidad LiDAR y TrueDepth" : "Profundidad LiDAR"
            return (max(0.005, m.depthScale?.relativeMAD ?? 0.005), name)
        case .caliper:
            guard let c = m.calibration, c.measuredMillimeters > 0 else { return nil }
            return (max(0.002, 0.5 / c.measuredMillimeters), "Calibre entre dos puntos (\(mm(c.measuredMillimeters, decimals: 1)))")
        case .arkit:
            return (max(0.015, m.arkitScale?.relativeMAD ?? 0.015), "Trayectoria de ARKit (IMU del iPhone)")
        }
    }

    public static func percent(_ r: Double) -> String {
        String(format: "%.1f", r * 100).replacingOccurrences(of: ".", with: ",") + " %"
    }

    public static func mm(_ v: Double, decimals: Int? = nil) -> String {
        let d = decimals ?? (v < 1 ? 2 : 1)
        return String(format: "%.\(d)f", v).replacingOccurrences(of: ".", with: ",") + " mm"
    }
}

// MARK: - Dónde está la hoja (iPhone, antes de empezar)

/// La hoja sobre la mesa, en el mundo de ARKit: su centro (donde va la pieza) y la altura de la mesa.
public struct SheetPlacement: Sendable, Equatable {
    /// Centro de la hoja (m, mundo de ARKit; y = altura de la mesa).
    public var center: SIMD3<Double>
    public var tableHeight: Double
    /// Giro de la hoja alrededor de la vertical (rad).
    public var rotation: Double
    /// Error medio de los marcadores frente a la hoja colocada (m).
    public var residual: Double
}

extension CalibrationSheet {
    /// Coloca la hoja a partir de dónde cayeron sus marcadores en el mundo (rayos contra la mesa). Con la hoja tumbada
    /// (z de la hoja = vertical del mundo) solo hay que averiguar el giro: x de la hoja → (cos θ, 0, sin θ) y
    /// y de la hoja → (sin θ, 0, −cos θ). Hacen falta dos marcadores; `nil` si no cuadran (rayos que no dieron en la
    /// mesa, hoja doblada).
    public static func place(markers world: [Int: SIMD3<Double>], maxResidual: Double = 0.015) -> SheetPlacement? {
        let pairs = world.compactMap { id, w in markers.first { $0.id == id }.map { (sheet: $0.center / 1000, world: w) } }
        guard pairs.count >= 2 else { return nil }
        let sMean = pairs.map(\.sheet).reduce(.zero, +) / Double(pairs.count)
        let wMean = pairs.map(\.world).reduce(.zero, +) / Double(pairs.count)
        var a = 0.0, b = 0.0
        for p in pairs {
            let d = p.sheet - sMean, w = p.world - wMean
            a += w.x * d.x - w.z * d.y
            b += w.x * d.y + w.z * d.x
        }
        let theta = atan2(b, a)
        func toWorld(_ v: SIMD2<Double>) -> SIMD3<Double> {
            SIMD3(v.x * cos(theta) + v.y * sin(theta), 0, v.x * sin(theta) - v.y * cos(theta))
        }
        var center = wMean - toWorld(sMean)
        let heights = pairs.map(\.world.y).sorted()
        let table = heights[heights.count / 2]
        center.y = table
        let residual = pairs.map { p in
            let e = (center + toWorld(p.sheet)) - p.world
            return SIMD2(e.x, e.z).length
        }.reduce(0, +) / Double(pairs.count)
        guard residual <= maxResidual else { return nil }
        return SheetPlacement(center: center, tableHeight: table, rotation: theta, residual: residual)
    }
}

private extension SIMD2 where Scalar == Double {
    var length: Double { (x * x + y * y).squareRoot() }
}

