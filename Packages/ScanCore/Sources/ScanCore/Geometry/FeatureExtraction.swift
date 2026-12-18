import Foundation
import simd

/// Rasgos geométricos medibles de la pieza: caras planas y superficies cilíndricas (agujeros y resaltes).
/// Con IDs estables (`P1`, `C1`…) para que el usuario y el asistente se refieran a ellos sin ambigüedad.
public struct MeshFeatures: Codable, Sendable, Equatable {
    public struct Plane: Codable, Sendable, Equatable {
        public var id: String
        /// Normal unitaria (hacia fuera del material).
        public var normal: Vector3
        /// Plano: normal · x = offset.
        public var offset: Double
        public var centroid: Vector3
        public var area: Double
        /// Desviación RMS de los vértices respecto al plano ajustado (planitud).
        public var flatnessRMS: Double
        public var triangleCount: Int
    }

    public struct Cylinder: Codable, Sendable, Equatable {
        public var id: String
        public var axis: Vector3
        /// Punto del eje en el centro de la superficie.
        public var center: Vector3
        public var radius: Double
        public var diameter: Double { 2 * radius }
        /// Longitud de la superficie a lo largo del eje.
        public var length: Double
        /// Fracción de la circunferencia cubierta por la superficie (1 = cilindro completo).
        public var arcCoverage: Double
        /// `true` = agujero (las normales miran al eje); `false` = resalte o eje macizo.
        public var isHole: Bool
        public var residualRMS: Double
        public var area: Double
        public var triangleCount: Int
    }

    public var planes: [Plane]
    public var cylinders: [Cylinder]
}

public enum FeatureExtractor {
    public struct Options: Sendable {
        /// Tolerancia de distancia a la superficie del rasgo (unidades de la malla: mm en el informe).
        public var distanceTolerance = 0.3
        /// Ángulo máximo entre la normal de un triángulo y la del rasgo.
        public var angleToleranceDegrees = 15.0
        /// Área mínima de una cara plana, relativa al área total (evita "caras" en superficies orgánicas).
        public var minPlaneRelativeArea = 0.01
        /// Un agujero pequeño es poca superficie pero importa: umbral relativo menor y mínimo absoluto.
        public var minCylinderRelativeArea = 0.002
        public var minCylinderArea = 15.0
        /// Cobertura angular mínima para aceptar un cilindro (0,33 = 120°).
        public var minCylinderArc = 0.33
        public var maxCylinderRelativeResidual = 0.04
        public var maxFeatures = 40
        /// Candidatos aleatorios por rasgo y triángulos de muestra para puntuarlos.
        public var candidates = 600
        public var scoringSample = 4000
        public var seed: UInt64 = 0x5CA7

        public init() {}
    }

    /// RANSAC sobre triángulos (centroide + normal + área): en cada ronda compiten candidatos de plano
    /// (1 triángulo) y de cilindro (2 triángulos: eje = n₁ × n₂) por área de inliers; el mejor se refina,
    /// se queda con su componente conexa más grande y se retira. Determinista (semilla fija) → IDs estables.
    public static func extract(_ input: TriangleMesh, options: Options = Options()) -> MeshFeatures {
        extractLabeled(input, options: options).features
    }

    /// Igual que `extract`, y además el rasgo de cada triángulo (−1 = ninguno; 0…P−1 planos `P1…`; P… cilindros `C1…`),
    /// para colorear la malla en los renders.
    public static func extractLabeled(_ input: TriangleMesh, options: Options = Options()) -> (features: MeshFeatures, labels: [Int32]) {
        let b = input.bounds
        let mesh = MeshAnalyzer.welded(input, tolerance: max(Double(simd_length(b.max - b.min)) * 1e-5, 1e-9))
        let n = mesh.triangleCount
        guard n > 0 else { return (MeshFeatures(planes: [], cylinders: []), []) }
        let p = mesh.positions.map { SIMD3<Double>($0) }
        var normals = [SIMD3<Double>](repeating: .zero, count: n)
        var areas = [Double](repeating: 0, count: n)
        var centroids = [SIMD3<Double>](repeating: .zero, count: n)
        for t in 0..<n {
            let a = p[Int(mesh.indices[3 * t])], bb = p[Int(mesh.indices[3 * t + 1])], c = p[Int(mesh.indices[3 * t + 2])]
            let cr = simd_cross(bb - a, c - a)
            let l = simd_length(cr)
            areas[t] = l / 2
            normals[t] = l > 0 ? cr / l : .zero
            centroids[t] = (a + bb + c) / 3
        }
        let totalArea = areas.reduce(0, +)
        let minPlaneArea = totalArea * options.minPlaneRelativeArea
        let minCylinderArea = max(totalArea * options.minCylinderRelativeArea, options.minCylinderArea)
        let minArea = min(minPlaneArea, minCylinderArea)
        let adjacency = triangleAdjacency(mesh)
        var planeRegions: [[Int]] = []
        var cylinderRegions: [[Int]] = []
        let cosTol = cos(options.angleToleranceDegrees * .pi / 180)
        let sinTol = sin(options.angleToleranceDegrees * .pi / 180)
        let eps = options.distanceTolerance
        var rng = SplitMix(seed: options.seed)

        enum Candidate {
            case plane(normal: SIMD3<Double>, point: SIMD3<Double>)
            case cylinder(axis: SIMD3<Double>, point: SIMD3<Double>, radius: Double)
        }
        func isInlier(_ t: Int, _ c: Candidate) -> Bool {
            switch c {
            case .plane(let nn, let pt):
                return simd_dot(normals[t], nn) >= cosTol && abs(simd_dot(centroids[t] - pt, nn)) <= eps
            case .cylinder(let axis, let pt, let r):
                let d = centroids[t] - pt
                let radial = d - simd_dot(d, axis) * axis
                let dist = simd_length(radial)
                guard dist > 1e-12, abs(dist - r) <= eps, abs(simd_dot(normals[t], axis)) <= sinTol else { return false }
                return abs(simd_dot(normals[t], radial / dist)) >= cosTol
            }
        }

        var alive = [Bool](repeating: true, count: n)
        for t in 0..<n where areas[t] <= 0 { alive[t] = false }
        var planes: [MeshFeatures.Plane] = []
        var cylinders: [MeshFeatures.Cylinder] = []
        var failures = 0
        while planes.count + cylinders.count < options.maxFeatures, failures < 3 {
            let remaining = (0..<n).filter { alive[$0] }
            let remainingArea = remaining.reduce(0) { $0 + areas[$1] }
            guard remainingArea >= minArea, remaining.count >= 3 else { break }
            // Muestreo ponderado por área para semillas y para puntuar.
            var cumulative: [Double] = []
            cumulative.reserveCapacity(remaining.count)
            var acc = 0.0
            for t in remaining { acc += areas[t]; cumulative.append(acc) }
            func pick() -> Int {
                let x = rng.unit() * acc
                var lo = 0, hi = cumulative.count - 1
                while lo < hi { let mid = (lo + hi) / 2; if cumulative[mid] < x { lo = mid + 1 } else { hi = mid } }
                return remaining[lo]
            }
            let sample = (0..<min(options.scoringSample, remaining.count * 2)).map { _ in pick() }

            /// Segundo triángulo para un candidato de cilindro, tomado del entorno del primero (BFS acotado).
            /// Con dos semillas al azar en toda la malla, un agujero pequeño casi nunca recibe las dos a la vez.
            func neighbor(of t1: Int) -> Int? {
                var queue = [t1]
                var seen: Set<Int> = [t1]
                var head = 0
                while head < queue.count, queue.count < 160 {
                    let t = queue[head]
                    head += 1
                    for u in adjacency[t] where alive[u] && !seen.contains(u) {
                        seen.insert(u)
                        queue.append(u)
                    }
                }
                let usable = queue.dropFirst().filter { simd_length(simd_cross(normals[t1], normals[$0])) > 0.3 }
                guard !usable.isEmpty else { return nil }
                return usable[usable.startIndex + min(usable.count - 1, Int(rng.unit() * Double(usable.count)))]
            }

            var scored: [(candidate: Candidate, score: Double)] = []
            for k in 0..<options.candidates {
                let t1 = pick()
                let candidate: Candidate
                if k % 2 == 0 {
                    candidate = .plane(normal: normals[t1], point: centroids[t1])
                } else {
                    // Alterna semilla global (cilindros grandes) y local (agujeros y resaltes pequeños).
                    guard let t2 = k % 4 == 1 ? pick() : neighbor(of: t1) else { continue }
                    let axisRaw = simd_cross(normals[t1], normals[t2])
                    let la = simd_length(axisRaw)
                    guard la > 0.2 else { continue }
                    let axis = axisRaw / la
                    // Intersección de las rectas normales proyectadas en el plano perpendicular al eje.
                    func proj(_ v: SIMD3<Double>) -> SIMD3<Double> { v - simd_dot(v, axis) * axis }
                    let c1 = proj(centroids[t1]), c2 = proj(centroids[t2])
                    let n1 = simd_normalize(proj(normals[t1])), n2 = simd_normalize(proj(normals[t2]))
                    // c1 + s·n1 = c2 + u·n2  → mínimos cuadrados en 3D (las rectas son coplanares).
                    let w0 = c1 - c2
                    let bdot = simd_dot(n1, n2), d1 = simd_dot(n1, w0), e1 = simd_dot(n2, w0)
                    let den = 1 - bdot * bdot
                    guard den > 1e-6 else { continue }
                    let sParam = (bdot * e1 - d1) / den
                    let center = c1 + sParam * n1
                    let r = (simd_distance(c1, center) + simd_distance(c2, center)) / 2
                    guard r > eps, r < Double(simd_length(b.max - b.min)) else { continue }
                    candidate = .cylinder(axis: axis, point: center, radius: r)
                }
                // La muestra ya está ponderada por área: cada acierto vale 1 (sumar el área la contaría dos veces
                // y ganaría la región de triángulos más grandes, no la de más superficie).
                let score = sample.reduce(0.0) { isInlier($1, candidate) ? $0 + 1 : $0 }
                if score > 0 { scored.append((candidate, score)) }
            }
            // Se validan de mejor a peor: que el favorito no pase la validación no impide encontrar el siguiente.
            let ranked = scored.indices.sorted { scored[$0].score != scored[$1].score ? scored[$0].score > scored[$1].score : $0 < $1 }

            // Inliers en toda la malla → mayor componente conexa → reajuste → otra pasada de inliers.
            func component(_ c: Candidate) -> [Int] {
                largestComponent(remaining.filter { isInlier($0, c) }, adjacency: adjacency)
            }
            var region: [Int] = []
            var accepted = false
            for index in ranked.prefix(12) {
                let (winner, score) = scored[index]
                // Área estimada por la muestra: por debajo de la mitad del mínimo no merece la validación completa.
                if score / Double(sample.count) * remainingArea < 0.5 * minArea { break }
                region = component(winner)
                switch winner {
            case .plane:
                guard region.reduce(0, { $0 + areas[$1] }) >= minPlaneArea else { break }
                let fit = fitPlane(region, mesh: mesh, p: p, normals: normals, areas: areas)
                region = component(.plane(normal: fit.normal.simd, point: fit.centroid.simd))
                if region.reduce(0, { $0 + areas[$1] }) >= minPlaneArea {
                    planes.append(fitPlane(region, mesh: mesh, p: p, normals: normals, areas: areas))
                    planeRegions.append(region)
                    accepted = true
                }
            case .cylinder:
                guard region.count >= 6, region.reduce(0, { $0 + areas[$1] }) >= minCylinderArea,
                      let fit = fitCylinder(region, mesh: mesh, p: p, normals: normals, areas: areas, options: options) else { break }
                region = component(.cylinder(axis: fit.axis.simd, point: fit.center.simd, radius: fit.radius))
                if region.count >= 6, region.reduce(0, { $0 + areas[$1] }) >= minCylinderArea,
                   let refit = fitCylinder(region, mesh: mesh, p: p, normals: normals, areas: areas, options: options) {
                    cylinders.append(refit)
                    cylinderRegions.append(region)
                    accepted = true
                }
                }
                if accepted { break }
            }
            if accepted {
                for t in region { alive[t] = false }
                failures = 0
            } else {
                failures += 1
            }
        }

        let planeOrder = planes.indices.sorted { planes[$0].area > planes[$1].area }
        let cylinderOrder = cylinders.indices.sorted { cylinders[$0].area > cylinders[$1].area }
        var labels = [Int32](repeating: -1, count: n)
        for (rank, i) in planeOrder.enumerated() { for t in planeRegions[i] { labels[t] = Int32(rank) } }
        for (rank, i) in cylinderOrder.enumerated() { for t in cylinderRegions[i] { labels[t] = Int32(planes.count + rank) } }
        var sortedPlanes = planeOrder.map { planes[$0] }
        for i in sortedPlanes.indices { sortedPlanes[i].id = "P\(i + 1)" }
        var sortedCylinders = cylinderOrder.map { cylinders[$0] }
        for i in sortedCylinders.indices { sortedCylinders[i].id = "C\(i + 1)" }
        return (MeshFeatures(planes: sortedPlanes, cylinders: sortedCylinders), labels)
    }

    static func largestComponent(_ tris: [Int], adjacency: [[Int]]) -> [Int] {
        let set = Set(tris)
        var seen = Set<Int>()
        var best: [Int] = []
        for start in tris where !seen.contains(start) {
            var comp = [start]
            seen.insert(start)
            var head = 0
            while head < comp.count {
                let t = comp[head]; head += 1
                for u in adjacency[t] where set.contains(u) && !seen.contains(u) {
                    seen.insert(u)
                    comp.append(u)
                }
            }
            if comp.count > best.count { best = comp }
        }
        return best
    }

    // MARK: - Medidas entre rasgos

    /// Distancia entre dos caras planas casi paralelas (espesor). `nil` si forman más de `maxAngle` grados.
    public static func distance(between a: MeshFeatures.Plane, and b: MeshFeatures.Plane, maxAngleDegrees: Double = 5) -> Double? {
        let na = a.normal.simd, nb = b.normal.simd
        let c = abs(simd_dot(na, nb))
        guard c >= cos(maxAngleDegrees * .pi / 180) else { return nil }
        // Distancia de los centroides medida en la normal media (robusta a pequeñas inclinaciones).
        let n = simd_normalize(simd_dot(na, nb) >= 0 ? na + nb : na - nb)
        return abs(simd_dot(a.centroid.simd - b.centroid.simd, n))
    }

    // MARK: - Ajustes

    private static func regionVertices(_ region: [Int], mesh: TriangleMesh) -> [Int] {
        var set = Set<Int>()
        for t in region { for k in 0..<3 { set.insert(Int(mesh.indices[3 * t + k])) } }
        return set.sorted() // orden fijo: el de Set varía entre procesos y cambiaría las sumas en coma flotante
    }

    static func fitPlane(_ region: [Int], mesh: TriangleMesh, p: [SIMD3<Double>], normals: [SIMD3<Double>],
                         areas: [Double]) -> MeshFeatures.Plane {
        let verts = regionVertices(region, mesh: mesh).map { p[$0] }
        let c = verts.reduce(.zero, +) / Double(verts.count)
        var cov = simd_double3x3(0)
        for v in verts { let d = v - c; cov += simd_double3x3(columns: (d * d.x, d * d.y, d * d.z)) }
        let (values, vectors) = symmetricEigen3(cov)
        var normal = vectors[values.indices.min { values[$0] < values[$1] }!]
        let meanN = region.reduce(SIMD3<Double>.zero) { $0 + normals[$1] * areas[$1] }
        if simd_dot(normal, meanN) < 0 { normal = -normal }
        let offset = simd_dot(normal, c)
        let rms = sqrt(verts.reduce(0) { $0 + pow(simd_dot($1, normal) - offset, 2) } / Double(verts.count))
        return MeshFeatures.Plane(id: "", normal: Vector3(x: normal.x, y: normal.y, z: normal.z), offset: offset,
                                  centroid: Vector3(x: c.x, y: c.y, z: c.z), area: region.reduce(0) { $0 + areas[$1] },
                                  flatnessRMS: rms, triangleCount: region.count)
    }

    static func fitCylinder(_ region: [Int], mesh: TriangleMesh, p: [SIMD3<Double>], normals: [SIMD3<Double>],
                            areas: [Double], options: Options) -> MeshFeatures.Cylinder? {
        // Eje: las normales de un cilindro son perpendiculares al eje → dirección de mínima varianza de las normales.
        var cov = simd_double3x3(0)
        for t in region { let nn = normals[t] * sqrt(areas[t]); cov += simd_double3x3(columns: (nn * nn.x, nn * nn.y, nn * nn.z)) }
        let (values, vectors) = symmetricEigen3(cov)
        let order = values.indices.sorted { values[$0] < values[$1] }
        // Una superficie curva de verdad tiene normales repartidas en dos direcciones (no casi constantes).
        guard values[order[1]] > 0.05 * values[order[2]] else { return nil }
        let axis = simd_normalize(vectors[order[0]])
        // Base ortonormal del plano perpendicular al eje.
        let helper: SIMD3<Double> = abs(axis.x) < 0.9 ? [1, 0, 0] : [0, 1, 0]
        let u = simd_normalize(simd_cross(axis, helper)), w = simd_cross(axis, u)
        let verts = regionVertices(region, mesh: mesh).map { p[$0] }
        let pts2 = verts.map { SIMD2(simd_dot($0, u), simd_dot($0, w)) }
        guard var (center, radius) = fitCircle(pts2), radius > 0 else { return nil }
        (center, radius) = refineCircle(pts2, center: center, radius: radius)
        let residuals = pts2.map { simd_distance($0, center) - radius }
        let rms = sqrt(residuals.reduce(0) { $0 + $1 * $1 } / Double(residuals.count))
        guard rms <= max(0.05, options.maxCylinderRelativeResidual * radius) else { return nil }

        // Cobertura angular (36 sectores) y sentido de las normales. Cada triángulo marca todos los sectores que
        // abarcan sus vértices: contando solo el centroide, un cilindro completo de 12 facetas daba un 67 % de arco.
        var sectorHit = [Bool](repeating: false, count: 36)
        var towardAxis = 0.0, total = 0.0
        // Regresión (ponderada por área) de la inclinación de la normal respecto al eje frente a la posición axial.
        var sh = 0.0, sn = 0.0, shh = 0.0, shn = 0.0, snn = 0.0
        for t in region {
            let corners = (0..<3).map { p[Int(mesh.indices[3 * t + $0])] }
            let c3 = corners.reduce(.zero, +) / 3
            let c2 = SIMD2(simd_dot(c3, u), simd_dot(c3, w)) - center
            let angle = atan2(c2.y, c2.x)
            var lo = 0.0, hi = 0.0
            for v in corners {
                let q = SIMD2(simd_dot(v, u), simd_dot(v, w)) - center
                var d = atan2(q.y, q.x) - angle
                while d > .pi { d -= 2 * .pi }
                while d <= -.pi { d += 2 * .pi }
                lo = min(lo, d)
                hi = max(hi, d)
            }
            let first = Int(((angle + lo + .pi) / (2 * .pi) * 36).rounded(.down))
            let last = Int(((angle + hi + .pi) / (2 * .pi) * 36).rounded(.down))
            for s in first...max(first, last) { sectorHit[((s % 36) + 36) % 36] = true }
            let radial = simd_normalize(c2.x * u + c2.y * w)
            towardAxis += -simd_dot(normals[t], radial) * areas[t]
            total += areas[t]
            let h = simd_dot(c3, axis), tilt = simd_dot(normals[t], axis), wgt = areas[t]
            sh += wgt * h; sn += wgt * tilt; shh += wgt * h * h; shn += wgt * h * tilt; snn += wgt * tilt * tilt
        }
        let arc = Double(sectorHit.filter { $0 }.count) / 36
        guard arc >= options.minCylinderArc else { return nil }
        let heights = verts.map { simd_dot($0, axis) }
        let hMin = heights.min()!, hMax = heights.max()!
        // Una banda de esfera (o un toro) también encaja como cilindro corto, pero sus normales se inclinan hacia el eje
        // de forma sistemática a lo largo de él. En un cilindro esa inclinación es ruido sin tendencia.
        if total > 0 {
            let varH = shh / total - pow(sh / total, 2), varN = snn / total - pow(sn / total, 2)
            let cov = shn / total - (sh / total) * (sn / total)
            if varH > 1e-12, varN > 1e-12, abs(cov / varH) * (hMax - hMin) > 0.15, cov * cov / (varH * varN) > 0.6 { return nil }
        }
        let centerPoint = center.x * u + center.y * w + axis * ((hMin + hMax) / 2)
        return MeshFeatures.Cylinder(
            id: "", axis: Vector3(x: axis.x, y: axis.y, z: axis.z),
            center: Vector3(x: centerPoint.x, y: centerPoint.y, z: centerPoint.z),
            radius: radius, length: hMax - hMin, arcCoverage: arc, isHole: towardAxis > 0,
            residualRMS: rms, area: total, triangleCount: region.count)
    }

    /// Ajuste algebraico de círculo (Kåsa): x² + y² + D x + E y + F = 0.
    static func fitCircle(_ pts: [SIMD2<Double>]) -> (SIMD2<Double>, Double)? {
        guard pts.count >= 3 else { return nil }
        var a = [[Double]](repeating: [0, 0, 0], count: 3)
        var b = [Double](repeating: 0, count: 3)
        for q in pts {
            let row = [q.x, q.y, 1.0], rhs = -(q.x * q.x + q.y * q.y)
            for i in 0..<3 { b[i] += row[i] * rhs; for j in 0..<3 { a[i][j] += row[i] * row[j] } }
        }
        guard let s = MarkerScaleEstimator.solve(a, b) else { return nil }
        let c = SIMD2(-s[0] / 2, -s[1] / 2)
        let r2 = simd_length_squared(c) - s[2]
        return r2 > 0 ? (c, sqrt(r2)) : nil
    }

    /// Refinamiento geométrico (Gauss–Newton) del círculo: el algebraico sesga el radio con ruido o arcos cortos.
    static func refineCircle(_ pts: [SIMD2<Double>], center: SIMD2<Double>, radius: Double) -> (SIMD2<Double>, Double) {
        var c = center, r = radius
        for _ in 0..<20 {
            var jtj = [[Double]](repeating: [0, 0, 0], count: 3)
            var jtr = [Double](repeating: 0, count: 3)
            for q in pts {
                let d = q - c
                let dist = simd_length(d)
                guard dist > 1e-12 else { continue }
                let res = dist - r
                let j = [-d.x / dist, -d.y / dist, -1.0]
                for i in 0..<3 { jtr[i] += j[i] * res; for k in 0..<3 { jtj[i][k] += j[i] * j[k] } }
            }
            guard let step = MarkerScaleEstimator.solve(jtj, jtr.map { -$0 }) else { break }
            c += SIMD2(step[0], step[1])
            r += step[2]
            if abs(step[0]) + abs(step[1]) + abs(step[2]) < 1e-12 { break }
        }
        return (c, r)
    }

    /// Autovalores/autovectores de una matriz simétrica 3×3 (Jacobi).
    static func symmetricEigen3(_ m: simd_double3x3) -> ([Double], [SIMD3<Double>]) {
        let rows = (0..<3).map { i in (0..<3).map { j in m[j][i] } }
        let (values, vectors) = MarkerScaleEstimator.jacobiEigen(rows)
        return (values, vectors.map { SIMD3($0[0], $0[1], $0[2]) })
    }

    /// Triángulos vecinos por arista compartida.
    public static func triangleAdjacency(_ mesh: TriangleMesh) -> [[Int]] {
        var byEdge: [UInt64: [Int]] = [:]
        for t in 0..<mesh.triangleCount {
            for k in 0..<3 {
                let a = mesh.indices[3 * t + k], b = mesh.indices[3 * t + (k + 1) % 3]
                byEdge[MeshAnalyzer.key(a, b), default: []].append(t)
            }
        }
        var adjacency = [[Int]](repeating: [], count: mesh.triangleCount)
        for tris in byEdge.values where tris.count >= 2 {
            for a in tris { for b in tris where a != b { adjacency[a].append(b) } }
        }
        // El orden de un Dictionary varía entre procesos: se ordena para que el resultado sea determinista.
        return adjacency.map { $0.sorted() }
    }
}

/// Generador pseudoaleatorio reproducible (SplitMix64).
struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
}
