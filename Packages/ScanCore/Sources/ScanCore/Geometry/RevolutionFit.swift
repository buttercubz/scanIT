import Foundation
import simd

/// Piezas de revolución (latas, botellas, casquillos, poleas): abolladuras que no son de la pieza.
///
/// En las zonas lisas y brillantes la fotogrametría casi no encuentra textura y la superficie sale ondulada, «abollada».
/// Si la pieza es de revolución se sabe cómo debería ser: a cada altura, un círculo. Se busca el eje, se mide el radio
/// a cada altura (mediana alrededor del eje, que no se deja llevar por las abolladuras) y, donde la sección es de
/// verdad circular, cada vértice va al radio del perfil. Las alturas que no lo son (el pulsador de un aerosol, una
/// pestaña, un rótulo en relieve) no se tocan, ni los vértices que se apartan mucho del perfil (una cara plana del fondo).
public enum RevolutionFit {
    public struct Options: Sendable {
        /// Alto de cada rodaja (mm).
        public var sliceHeight = 1.0
        /// Una rodaja es circular si al menos `minRoundFraction` de sus puntos están a esta distancia del círculo
        /// (relativa al radio)…
        public var maxRelativeSpread = 0.035
        /// …o a esta en mm (piezas pequeñas). Así una abolladura grande (un cuarto de la vuelta) no le quita la redondez.
        public var maxAbsoluteSpread = 0.35
        public var minRoundFraction = 0.5
        /// …y no más de esta fracción sobresale: las esquinas de un hexágono o un cuadrado sobresalen del círculo (y
        /// no son abolladuras); las abolladuras de la fotogrametría se hunden.
        public var maxOutwardFraction = 0.12
        /// Y tiene vértices en al menos esta fracción de las direcciones alrededor del eje (24 sectores).
        public var minAngularCoverage = 0.75
        /// Hacia fuera (relativo al radio y en mm) se corrige poco: lo que sobresale más puede ser de la pieza (un
        /// saliente, una pestaña). Hacia dentro mucho más: las abolladuras de la fotogrametría se hunden.
        public var maxOutwardRelative = 0.06
        public var maxOutwardAbsolute = 1.5
        public var maxInwardRelative = 0.3
        public var maxInwardAbsolute = 8.0
        /// En automático, la pieza es de revolución si lo es al menos esta fracción de su altura.
        public var autoMinimumCircularFraction = 0.6
        /// Llevar al perfil la aleta que deja la tapa de la base (ver `apply`). Apagado: aplastarla juntaba sus caras
        /// de arriba y de abajo contra la pared (aristas con tres caras, huecos de 2–3 mm y paredes de 0,01 mm en el
        /// aerosol de las 11:42); la aleta de 1 mm es menos mala.
        public var clampBaseFin = false

        public init() {}
    }

    public struct Report: Codable, Sendable, Equatable {
        /// Eje (mm, sistema de la malla).
        public var axisPoint: [Double]
        public var axisDirection: [Double]
        /// Fracción de la altura cuya sección es circular (y se corrigió).
        public var circularFraction: Double
        /// Corrección media y máxima de los vértices movidos (mm).
        public var meanCorrection: Double
        public var maxCorrection: Double
        public var verticesMoved: Int
        /// Diámetro mediano de las secciones circulares (mm), para el asistente y la interfaz.
        public var medianDiameter: Double
    }

    /// Eje y perfil de una malla, si se parece a una pieza de revolución.
    public struct Fit: Sendable {
        public var point: SIMD3<Double>
        public var direction: SIMD3<Double>
        public var bottom: Double
        /// Radio por rodaja (desde `bottom`, cada `sliceHeight`) y si la rodaja es circular.
        public var radius: [Double]
        public var circular: [Bool]
        public var circularFraction: Double
    }

    /// Busca el mejor eje entre los de la malla (X, Y, Z) y su eje principal. `nil` si ninguno da secciones circulares.
    public static func detect(_ mesh: TriangleMesh, options: Options = Options()) -> Fit? {
        let p = mesh.positions.map { SIMD3<Double>($0) }
        guard p.count >= 200 else { return nil }
        var candidates: [SIMD3<Double>] = [[0, 0, 1], [1, 0, 0], [0, 1, 0]]
        if let principal = principalAxis(p) { candidates.append(principal) }
        var best: Fit?
        for d in candidates {
            guard let fit = fit(p, direction: d, options: options) else { continue }
            if best == nil || fit.circularFraction > best!.circularFraction { best = fit }
        }
        return best
    }

    /// Corrige las abolladuras. `force`: aunque la pieza entera no lo parezca, corrige las rodajas que sí son circulares.
    public static func apply(_ mesh: TriangleMesh, force: Bool = false, options: Options = Options()) -> (mesh: TriangleMesh, report: Report?) {
        guard let fit = detect(mesh, options: options), qualifies(fit, force: force, options: options) else { return (mesh, nil) }
        return apply(mesh, fit: fit, force: force, options: options)
    }

    /// El ajuste vale para corregir (en automático, la mayor parte de la altura circular).
    public static func qualifies(_ fit: Fit, force: Bool = false, options: Options = Options()) -> Bool {
        fit.circularFraction >= (force ? 0.15 : options.autoMinimumCircularFraction)
    }

    /// Corrige `mesh` con un ajuste ya hecho (en el mismo sistema): así el modelo con textura recibe exactamente la misma
    /// corrección que la malla que se imprime.
    public static func apply(_ mesh: TriangleMesh, fit: Fit, force: Bool = false, options: Options = Options()) -> (mesh: TriangleMesh, report: Report?) {
        let n = fit.radius.count
        // Perfil suavizado (mediana de 5 rodajas) y peso que pasa de 1 a 0 en dos rodajas en el borde de las zonas circulares
        // (sin escalón entre lo corregido y lo que no).
        var profile = [Double](repeating: 0, count: n), weight = [Double](repeating: 0, count: n)
        for i in 0..<n {
            let window = (max(0, i - 2)...min(n - 1, i + 2)).filter { fit.circular[$0] }.map { fit.radius[$0] }.sorted()
            profile[i] = window.isEmpty ? fit.radius[i] : window[window.count / 2]
            let near = (max(0, i - 2)...min(n - 1, i + 2)).filter { fit.circular[$0] }.count
            weight[i] = fit.circular[i] ? Double(near) / Double(min(n - 1, i + 2) - max(0, i - 2) + 1) : 0
        }
        var out = mesh
        let d = fit.direction
        let count = mesh.positions.count
        // Corrección radial de cada vértice; los que se apartan más de lo permitido dentro de una zona circular quedan
        // «libres» y toman la de sus vecinos (si no, la abolladura profunda quedaba como un cráter de caras estiradas).
        var correction = [Double](repeating: 0, count: count)
        var free = [Bool](repeating: false, count: count), protruding = [Bool](repeating: false, count: count)
        var geometry = [(h: Double, radial: SIMD3<Double>, r: Double)](repeating: (0, .zero, 0), count: count)
        for (k, q) in mesh.positions.enumerated() {
            let v = SIMD3<Double>(q) - fit.point
            let h = simd_dot(v, d)
            let radial = v - h * d
            let r = simd_length(radial)
            geometry[k] = (h, radial, r)
            guard r > 1e-9 else { continue }
            let x = (h - fit.bottom) / options.sliceHeight - 0.5
            let i0 = max(0, min(n - 1, Int(x.rounded(.down)))), i1 = min(n - 1, i0 + 1)
            let t = max(0, min(1, x - Double(i0)))
            let w = weight[i0] * (1 - t) + weight[i1] * t
            guard w > 0 else { continue }
            let target = profile[i0] * (1 - t) + profile[i1] * t
            let delta = target - r
            // Forzado (lo pidió el usuario o el asistente), también los bultos hacia fuera de hasta el doble.
            let outward = force ? 2.0 : 1.0
            let limit = delta > 0 ? min(options.maxInwardRelative * target, options.maxInwardAbsolute)
                                  : outward * min(options.maxOutwardRelative * target, options.maxOutwardAbsolute)
            if abs(delta) <= limit { correction[k] = w * delta } else if delta > 0 { free[k] = true } else { protruding[k] = true }
        }
        var neighbors = [[Int]](repeating: [], count: count)
        for t in stride(from: 0, to: mesh.indices.count - 2, by: 3) {
            let a = Int(mesh.indices[t]), b = Int(mesh.indices[t + 1]), c = Int(mesh.indices[t + 2])
            neighbors[a] += [b, c]; neighbors[b] += [a, c]; neighbors[c] += [a, b]
        }
        // Lo que sobresale se respeta (un saliente), salvo un pico suelto: si casi ninguno de sus vecinos sobresale,
        // es ruido y sigue a los de alrededor.
        for k in 0..<count where protruding[k] && !neighbors[k].isEmpty {
            let alsoOut = neighbors[k].filter { protruding[$0] }.count
            if Double(alsoOut) < 0.3 * Double(neighbors[k].count) { free[k] = true }
        }
        if free.contains(true) {
            for _ in 0..<20 {
                for k in 0..<count where free[k] && !neighbors[k].isEmpty {
                    correction[k] = neighbors[k].map { correction[$0] }.reduce(0, +) / Double(neighbors[k].count)
                }
            }
        }
        // Aleta en el pie: lo que sobresale en los 2 mm de abajo es lo que queda al tapar la base donde había restos de
        // mesa u hoja (una pestaña de 1 mm), no la pieza: va al radio del perfil justo encima. Un pie de verdad es más alto.
        let lowest = geometry.map(\.h).min() ?? 0
        let start = min(n - 1, max(0, Int(((lowest - fit.bottom) + 3) / options.sliceHeight)))
        if options.clampBaseFin, let reference = (start..<min(n, start + Int(12 / options.sliceHeight))).first(where: { fit.circular[$0] }) {
            let rRef = profile[reference]
            for k in 0..<count where geometry[k].h - lowest < 2 && geometry[k].r > rRef + max(0.3, options.maxRelativeSpread * rRef) {
                correction[k] = rRef - geometry[k].r
            }
        }
        var moved = 0, total = 0.0, maxC = 0.0
        for k in 0..<count {
            let c = correction[k], g = geometry[k]
            guard abs(c) > 1e-6, g.r > 1e-9 else { continue }
            out.positions[k] = SIMD3<Float>(fit.point + g.h * d + g.radial / g.r * (g.r + c))
            moved += 1
            total += abs(c)
            maxC = max(maxC, abs(c))
        }
        let diameters = zip(fit.radius, fit.circular).filter(\.1).map { 2 * $0.0 }.sorted()
        let report = Report(axisPoint: [fit.point.x, fit.point.y, fit.point.z], axisDirection: [d.x, d.y, d.z],
                            circularFraction: fit.circularFraction, meanCorrection: moved > 0 ? total / Double(moved) : 0,
                            maxCorrection: maxC, verticesMoved: moved,
                            medianDiameter: diameters.isEmpty ? 0 : diameters[diameters.count / 2])
        return (out, moved > 0 ? report : nil)
    }

    // MARK: - Ajuste

    /// Rodajas a lo largo de `direction`: centro de cada sección (círculo por mínimos cuadrados), eje por la mediana de
    /// los centros, y radio y redondez de cada rodaja.
    static func fit(_ p: [SIMD3<Double>], direction: SIMD3<Double>, options: Options) -> Fit? {
        let d = simd_normalize(direction)
        let helper: SIMD3<Double> = abs(d.x) < 0.9 ? [1, 0, 0] : [0, 1, 0]
        let u = simd_normalize(simd_cross(helper, d)), v = simd_cross(d, u)
        let heights = p.map { simd_dot($0, d) }
        guard let lo = heights.min(), let hi = heights.max(), hi - lo > 3 * options.sliceHeight else { return nil }
        let n = max(1, Int(((hi - lo) / options.sliceHeight).rounded(.up)))
        var slices = [[SIMD2<Double>]](repeating: [], count: n)
        var sliceHeights = [[Double]](repeating: [], count: n)
        for (i, q) in p.enumerated() {
            let s = min(n - 1, Int((heights[i] - lo) / options.sliceHeight))
            slices[s].append(SIMD2(simd_dot(q, u), simd_dot(q, v)))
            sliceHeights[s].append(heights[i] - lo)
        }
        // Centro: mediana de los centros de las rodajas con bastantes puntos (las tapas no cuentan: sus puntos llenan el disco).
        var cu: [Double] = [], cv: [Double] = []
        for s in slices where s.count >= 12 {
            if let c = circleCenter(s) { cu.append(c.x); cv.append(c.y) }
        }
        guard cu.count >= 3 else { return nil }
        cu.sort(); cv.sort()
        let center2 = SIMD2(cu[cu.count / 2], cv[cv.count / 2])
        var radius = [Double](repeating: 0, count: n), circular = [Bool](repeating: false, count: n)
        var circularCount = 0, populated = 0
        for (s, pts) in slices.enumerated() {
            guard pts.count >= 12 else { continue }
            populated += 1
            // Radio frente a altura dentro de la rodaja (recta por mínimos cuadrados): en un hombro o un cono el radio
            // cambia con la altura y eso no es falta de redondez. Radio = la recta en el centro de la rodaja.
            let rs = pts.map { simd_length($0 - center2) }
            let hs = sliceHeights[s]
            let mh = hs.reduce(0, +) / Double(hs.count), mr = rs.reduce(0, +) / Double(rs.count)
            var sxy = 0.0, sxx = 0.0
            for (h, r) in zip(hs, rs) { sxy += (h - mh) * (r - mr); sxx += (h - mh) * (h - mh) }
            let slope = sxx > 1e-12 ? sxy / sxx : 0
            let residuals = zip(hs, rs).map { $1 - slope * ($0 - mh) }.sorted()
            let atCenter = residuals[residuals.count / 2] + slope * ((Double(s) + 0.5) * options.sliceHeight - mh)
            let r = atCenter
            let mad = residuals.map { abs($0 - residuals[residuals.count / 2]) }.sorted()[residuals.count / 2]
            var sectors = Set<Int>()
            for q in pts { sectors.insert(Int(((atan2(q.y - center2.y, q.x - center2.x) + .pi) / (2 * .pi) * 24).rounded(.down)) % 24) }
            radius[s] = r
            let tolerance = max(options.maxRelativeSpread * r, options.maxAbsoluteSpread)
            let median = residuals[residuals.count / 2]
            let onCircle = residuals.filter { abs($0 - median) <= tolerance }.count
            let outward = residuals.filter { $0 - median > tolerance }.count
            let round = r > 0 && Double(onCircle) >= options.minRoundFraction * Double(residuals.count)
                && Double(outward) <= options.maxOutwardFraction * Double(residuals.count)
            _ = mad
            circular[s] = round && Double(sectors.count) / 24 >= options.minAngularCoverage
            if circular[s] { circularCount += 1 }
        }
        guard populated > 0 else { return nil }
        let point = center2.x * u + center2.y * v + lo * d
        return Fit(point: point, direction: d, bottom: 0, radius: radius, circular: circular,
                   circularFraction: Double(circularCount) / Double(populated))
    }

    /// Círculo por mínimos cuadrados (Kåsa): centro de los puntos de una sección.
    public static func circleCenter(_ pts: [SIMD2<Double>]) -> SIMD2<Double>? {
        var sxx = 0.0, sxy = 0.0, syy = 0.0, sx = 0.0, sy = 0.0, sxz = 0.0, syz = 0.0, sz = 0.0
        let n = Double(pts.count)
        for q in pts {
            let z = q.x * q.x + q.y * q.y
            sxx += q.x * q.x; sxy += q.x * q.y; syy += q.y * q.y; sx += q.x; sy += q.y
            sxz += q.x * z; syz += q.y * z; sz += z
        }
        // [sxx sxy sx; sxy syy sy; sx sy n] · [a b c] = [sxz syz sz]; centro = (a/2, b/2).
        let m = simd_double3x3(rows: [SIMD3(sxx, sxy, sx), SIMD3(sxy, syy, sy), SIMD3(sx, sy, n)])
        guard abs(m.determinant) > 1e-12 else { return nil }
        let sol = m.inverse * SIMD3(sxz, syz, sz)
        return SIMD2(sol.x / 2, sol.y / 2)
    }

    /// Eje principal (el de mayor extensión) de los puntos.
    static func principalAxis(_ p: [SIMD3<Double>]) -> SIMD3<Double>? {
        let c = p.reduce(.zero, +) / Double(p.count)
        var cov = simd_double3x3(0)
        for q in p {
            let v = q - c
            cov += simd_double3x3(columns: (v * v.x, v * v.y, v * v.z))
        }
        // Iteración de potencias.
        var x = SIMD3<Double>(0.577, 0.577, 0.577)
        for _ in 0..<50 {
            let y = cov * x
            let len = simd_length(y)
            guard len > 1e-12 else { return nil }
            x = y / len
        }
        return x
    }
}
