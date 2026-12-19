import Foundation
import simd

/// Escala métrica a partir de la hoja de calibración: guardada en `session.json`.
public struct MarkerScaleEstimate: Codable, Sendable, Equatable {
    /// Mismo significado que en el resto del proyecto: mm = coordenada_modelo_m × 1000 × factor.
    public var factor: Double
    /// Dispersión de los cocientes por pares de marcadores (0.001 = 0,1 %).
    public var relativeMAD: Double
    public var markersUsed: Int
    public var sightingsUsed: Int
    public var shotsUsed: Int
    public var reprojectionRMSPixels: Double
    /// Error de los centros triangulados frente a la hoja, tras alinear (mm).
    public var residualRMSMillimeters: Double
    public var residualMaxMillimeters: Double
    /// Escala de la hoja vista en horizontal frente a vertical, − 1 (−0,007 = el eje horizontal mide un 0,7 % menos).
    /// Si no es ≈ 0 delata una impresión no medida (impresoras que escalan cada eje distinto) o una hoja doblada.
    public var anisotropy: Double?
    /// Focal / lado largo de la imagen.
    public var focalNormalized: Double
    /// "known" si todas las tomas traían intrínsecos (p. ej. las de LiDAR), "estimated" si se estimó.
    public var focalSource: String
    public var convention: CameraAxisConvention
    public var sheet: CalibrationSheetInfo
    /// Similitud modelo → hoja: p_hoja(mm) = R · (1000 · factor · p_modelo) + t.
    public var sheetRotation: [Double]
    public var sheetTranslationMillimeters: [Double]
    public var estimatedAt: Date
    /// Puntos de chequeo: la escala calculada apartando marcadores y medida con ellos (error real, no supuesto).
    public var checks: CheckPoints?

    public struct CheckPoints: Codable, Sendable, Equatable {
        /// Pares de marcadores opuestos apartados y comprobados.
        public var pairs: Int
        /// Error relativo de la distancia entre los dos apartados de cada par (medida / real − 1), en el orden de `pairIDs`.
        public var scaleErrors: [Double]
        public var pairIDs: [[Int]]
        /// Error de posición de cada marcador apartado frente a su sitio en la hoja (mm).
        public var positionRMSMillimeters: Double
        public var positionMaxMillimeters: Double

        /// Error de escala típico comprobado (RMS de los pares).
        public var scaleRMS: Double { scaleErrors.isEmpty ? 0 : (scaleErrors.map { $0 * $0 }.reduce(0, +) / Double(scaleErrors.count)).squareRoot() }
        public var scaleMax: Double { scaleErrors.map(abs).max() ?? 0 }
    }

    public var rotation: simd_quatd {
        simd_quatd(ix: sheetRotation[0], iy: sheetRotation[1], iz: sheetRotation[2], r: sheetRotation[3])
    }
}

/// Lo que se vio de la hoja en una toma.
public struct MarkerObservation: Sendable {
    public var shotIndex: Int
    public var pose: CameraPose
    /// Tamaño de la imagen vertical en la que se detectó.
    public var imageSize: PixelSize
    /// Intrínsecos conocidos (tomas con LiDAR); `nil` = se estiman.
    public var intrinsics: CameraIntrinsics?
    /// Centro de cada marcador en píxeles.
    public var centers: [Int: SIMD2<Double>]
    /// Esquinas de cada marcador en píxeles (arriba izquierda, arriba derecha, abajo derecha, abajo izquierda del código).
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

/// Triangula los centros de los marcadores con las poses de RealityKit y los alinea con su posición conocida en la hoja.
///
/// 1. Para cada convención de ejes y focal candidata se triangula cada marcador (mínimos cuadrados de rayos)
///    con rechazo de vistas atípicas, y se mide el error de reproyección.
/// 2. La focal se estima por búsqueda áurea si no hay intrínsecos (iPhone sin LiDAR).
/// 3. Similitud de Horn (rotación + escala + traslación) entre centros triangulados y la hoja, con rechazo de atípicos.
/// 4. Ajuste conjunto (Levenberg–Marquardt) que impone la geometría exacta de la hoja: pose y escala de la hoja y focal
///    a la vez, minimizando la reproyección en todas las vistas. Triangular cada marcador suelto deja la focal casi
///    indeterminada (y un 1 % de focal es ~1 % de escala); con la hoja como cuerpo rígido queda bien fijada.
///
/// Da la escala, el error residual en mm y el plano de la hoja (para apoyar el STL como en la captura).
public enum MarkerScaleEstimator {
    public struct Options: Sendable {
        public var minViewsPerMarker = 2
        public var minMarkers = 3
        /// Ángulo mínimo entre rayos de un marcador para triangular con fiabilidad.
        public var minRayAngleDegrees = 4.0
        public var outlierPixels = 4.0
        /// Intervalo de búsqueda de la focal normalizada (focal / lado largo).
        public var focalRange: ClosedRange<Double> = 0.4...1.6
        public var initialFocal: Double?
        /// Peso de las esquinas de cada QR en el ajuste conjunto (0 = solo los centros). Las de Vision no tienen sesgo pero
        /// son más ruidosas que el centro (que es el cruce de sus diagonales).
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
                "Los marcadores localizados están en línea recta: no definen el plano de la hoja. Añade fotos en las que se vean marcadores de otro lado de la hoja."
            case .notEnoughMarkers(let n):
                "Solo se pudieron situar \(n) marcadores de la hoja (hacen falta 3, vistos en al menos 2 fotos cada uno)."
            case .camerasBelowSheet:
                "La geometría de la hoja sale invertida: revisa que la hoja estuviera plana y quieta."
            }
        }
    }

    public struct Result: Sendable {
        public var estimate: MarkerScaleEstimate
        /// Centros triangulados (coordenadas del modelo) y su error frente a la hoja (mm).
        public var markerPositions: [Int: SIMD3<Double>]
        public var markerResidualsMillimeters: [Int: Double]
    }

    public static func estimate(observations: [MarkerObservation], sheet: CalibrationSheetInfo,
                                options: Options = Options()) throws -> Result {
        try sheet.validate()
        let allHaveIntrinsics = !observations.isEmpty && observations.allSatisfy { $0.intrinsics != nil }
        // En modo LiDAR alterno solo algunas tomas traen intrínsecos: su focal es mejor punto de partida que el EXIF.
        let knownFocals = observations.compactMap { o -> Double? in
            guard let k = o.intrinsics?.scaled(to: o.imageSize) else { return nil }
            return k.fx / Double(max(o.imageSize.width, o.imageSize.height))
        }
        let seedFocal = knownFocals.isEmpty ? options.initialFocal : median(knownFocals)
        var best: (cost: Double, fn: Double, convention: CameraAxisConvention, solution: Triangulation)?
        for convention in CameraAxisConvention.allCases {
            let fn: Double
            if allHaveIntrinsics {
                // Focal conocida: solo se informa (normalizada por el lado largo).
                fn = median(observations.map { o -> Double in
                    let k = o.intrinsics!.scaled(to: o.imageSize)
                    return k.fx / Double(max(o.imageSize.width, o.imageSize.height))
                })
            } else {
                var range = options.focalRange
                if let f0 = seedFocal, f0.isFinite, f0 > 0 {
                    // Un teleobjetivo o un macro quedan fuera del intervalo por defecto: entonces manda la focal de partida.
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

        // Alineación con la hoja, quitando marcadores atípicos (p. ej. una detección mal emparejada).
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
        // Tres marcadores en fila fijan la escala pero no el plano: la pieza saldría inclinada sin ningún aviso.
        guard spansPlane(ids.compactMap { centers[$0] }) else { throw EstimationError.collinearMarkers }

        // Ajuste conjunto con la hoja como cuerpo rígido (y la focal si no se conoce).
        let refined = refine(observations: observations, ids: Set(ids), inlierViews: best.solution.inlierViews,
                             initial: fit, fn: best.fn, estimateFocal: !allHaveIntrinsics,
                             convention: best.convention, sheet: centers, corners: sheet.corners, cornerWeight: options.cornerWeight)
        fit = refined.fit
        let fn = refined.fn
        let solution = triangulate(observations, fn: fn, convention: best.convention, options: options)

        // Las cámaras deben quedar del lado de la pieza (z > 0 en la hoja).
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
        // Los cocientes son mm de la hoja por mm medidos en el modelo: un eje impreso más corto da cocientes mayores.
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

    // MARK: - Puntos de chequeo

    /// Pares de marcadores opuestos de la hoja (en diagonal o de lado a lado): lo más separado posible.
    static let checkPairs: [(Int, Int)] = [(0, 4), (2, 6), (1, 5), (3, 7)]

    /// Para cada par opuesto: escala, plano y focal SIN esos dos marcadores (con los demás), y luego se mide con ellos. La
    /// distancia entre los dos frente a la real dice cuánto se equivoca la escala en una medida independiente; su posición
    /// frente a la hoja, cuánto el conjunto. `nil` si no hay ningún par con bastantes marcadores para calcular sin él.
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
            // Los dos apartados, triangulados con la focal que salió sin ellos.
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

    // MARK: - Triangulación

    struct Triangulation {
        var positions: [Int: SIMD3<Double>] = [:]
        /// Tomas (índice) que quedaron como inliers para cada marcador.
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
            // Hasta 3 rondas de rechazo; la posición y los errores finales siempre corresponden a las vistas que quedan.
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
        // Coste: RMS del 80 % de errores más bajos (robusto y suave para la búsqueda de la focal),
        // penalizando marcadores perdidos para no favorecer focales que "tiran" vistas.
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

    /// Punto más cercano a todos los rayos (mínimos cuadrados).
    private static func intersect(_ views: [View], convention: CameraAxisConvention, minAngle: Double) -> SIMD3<Double>? {
        let dirs = views.map { direction($0, convention) }
        // Basta un par de rayos con ángulo suficiente (se compara el coseno y se sale al primero que cumple).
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

    // MARK: - Ajuste conjunto (Levenberg–Marquardt)

    struct Refinement {
        var fit: Similarity
        var fn: Double
        var rmsPixels: Double
    }

    /// Parámetros: giro incremental ω (3), origen de la hoja en el modelo c (3), log(modelo por mm) (1) y log(focal) (1).
    /// Punto del marcador i en el modelo: X_i = c + λ · R_m · Q_i, con R_m = exp(ω) · R_m0 (hoja → modelo).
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
                // Las cuatro esquinas del QR: más puntos de la hoja en cada vista para fijar plano, escala y focal.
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
        // Inicial: modelo = (Rᵀ(hoja − t)) / s  →  R_m0 = Rᵀ, λ = 1/s, c = −Rᵀ t / s.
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
            // Pesos de Huber (k = 2 px): atenúan avistamientos dudosos sin descartarlos.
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

    /// Eliminación gaussiana con pivoteo parcial (sistemas pequeños).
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

    // MARK: - Similitud (Horn, cuaterniones)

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
        var s = simd_double3x3(0) // s[a][b] = Σ p'_a q'_b  (columna a, fila b)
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

    /// Autovalores y autovectores de una matriz simétrica pequeña (Jacobi cíclico).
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
        // Autovector i = columna i de v.
        return ((0..<n).map { a[$0][$0] }, (0..<n).map { i in (0..<n).map { v[$0][i] } })
    }

    // MARK: - Utilidades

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

    /// Hay tres puntos de la hoja que forman un triángulo con área apreciable (los marcadores no están en fila).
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
