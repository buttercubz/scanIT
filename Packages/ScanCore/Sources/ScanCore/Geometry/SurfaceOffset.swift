import Foundation
import simd

/// Desplaza toda la superficie de la malla a lo largo de su normal hacia fuera; `distance` < 0 la encoge (erosión).
///
/// Para qué: la malla de fotogrametría de RealityKit sale «hinchada»: las superficies quedan ~0,3–0,4 mm por fuera de
/// las reales, así que las cotas exteriores salen ~0,6–0,8 mm grandes y los agujeros ~0,6–0,8 mm pequeños. Con
/// `distance = −0,3` se quita esa capa: las piezas encogen 0,6 mm y los agujeros crecen 0,6 mm de diámetro.
///
/// Es un desplazamiento a inglete: en cada vértice se agrupan las caras que lo tocan por superficie (normales a menos de
/// `featureAngleDegrees`, promediadas por ángulo en el vértice) y se busca el desplazamiento `d` que mueve cada
/// superficie exactamente `distance` por su normal: mínimos cuadrados Σ w (n·d − distance)², regularizados hacia
/// `distance` × normal del vértice en las direcciones que las caras no fijan (la de una arista, o las que solo fija el
/// ruido), así que el sistema 3×3 nunca es singular. En una arista o esquina de una caja cada cara se mueve justo
/// `distance` y las caras siguen planas (un cubo de 20 mm con −0,3 queda de 19,4 mm); en zonas lisas el vértice se mueve
/// `distance` por su normal (una esfera de radio 10 pasa a 9,7).
///
/// Límites: no detecta autointersecciones. Una pared más fina que 2 × |distance| se cruza consigo misma, y una curva
/// convexa de radio menor que |distance| se pliega; con −0,3 mm eso es detalle que la fotogrametría no resuelve.
///
/// Supone la malla orientada hacia fuera (`MeshRepair` lo garantiza). Si es cerrada y su volumen sale negativo, está del
/// revés entera y se desplaza al contrario de sus normales (`Report.orientationInverted`). La topología no cambia: mismos
/// índices en el mismo orden; solo se mueven posiciones. Los vértices repetidos en la misma posición (costuras de UV,
/// STL sin indexar) se mueven juntos, sin abrir grietas. Determinista.
public enum SurfaceOffset {
    public struct Options: Sendable {
        /// Tope del desplazamiento de un vértice: |d| ≤ factor × |distance| (mínimo 1). El inglete de un filo crece sin
        /// límite (distance / sen(θ/2)); por encima del tope se recorta, conservando la dirección.
        public var maxDisplacementFactor = 3.0
        /// Caras que se tocan en un vértice con normales a menos de este ángulo son la misma superficie (se promedian y el
        /// vértice se mueve por la normal); por encima es una arista viva y el vértice se mueve a inglete.
        public var featureAngleDegrees = 30.0
        /// Los vértices de bordes abiertos se mueven igual, con las caras que tienen; `false` los deja quietos.
        public var moveBoundaryVertices = true

        public init() {}
    }

    public struct Report: Codable, Sendable, Equatable {
        /// Distancia pedida, en unidades de la malla (< 0 = hacia dentro del material).
        public var distance: Double
        /// Vértices de la malla que cambiaron de posición.
        public var movedVertices: Int
        /// Vértices cuyo inglete pasaba del tope y se recortó (filos, picos de ruido).
        public var cappedVertices: Int
        /// Vértices sobre bordes abiertos. Con `moveBoundaryVertices` (por defecto) se mueven igual, pero solo con las caras
        /// que existen: junto a un hueco el resultado es menos fiable. Con `false`, se quedan donde estaban.
        public var skippedBoundaryVertices: Int
        /// Volumen antes y después si la malla es cerrada (cada arista en dos triángulos); si no, `nil`.
        public var volumeBefore: Double?
        public var volumeAfter: Double?
        /// Mayor desplazamiento aplicado a un vértice.
        public var maxDisplacement: Double
        /// La malla era cerrada con las normales hacia dentro (volumen negativo): se desplazó al contrario de sus normales
        /// para que `distance` siga contando hacia fuera del material.
        public var orientationInverted: Bool
    }

    /// Autovalor mínimo (los pesos de las superficies suman 1) para resolver una dirección con las caras; por debajo se
    /// toma de la normal del vértice. Una arista de 30° entre dos superficies de peso parecido da 0,07; ruido que separa
    /// una superficie en trozos casi coplanarios, del orden de 1e-4.
    static let minEigenvalue = 0.01

    /// Autovalores y autovectores de una simétrica 3×3 (Jacobi cíclico, sin reservar memoria).
    static func symmetricEigen(_ matrix: simd_double3x3) -> (values: SIMD3<Double>, vectors: simd_double3x3) {
        var a = matrix
        var v = matrix_identity_double3x3
        let scale = max(abs(a[0][0]) + abs(a[1][1]) + abs(a[2][2]), 1e-300)
        for _ in 0..<16 {
            let off = abs(a[1][0]) + abs(a[2][0]) + abs(a[2][1])
            if off <= 1e-15 * scale { break }
            for (p, q) in [(0, 1), (0, 2), (1, 2)] {
                let apq = a[q][p]
                guard abs(apq) > 1e-300 else { continue }
                let theta = (a[q][q] - a[p][p]) / (2 * apq)
                let t = (theta >= 0 ? 1.0 : -1.0) / (abs(theta) + (theta * theta + 1).squareRoot())
                let c = 1 / (t * t + 1).squareRoot(), s = t * c
                // Rotación P, con r[columna][fila]: P_pp = P_qq = c, P_pq = s, P_qp = −s (Numerical Recipes).
                var r = matrix_identity_double3x3
                r[p][p] = c
                r[q][q] = c
                r[q][p] = s
                r[p][q] = -s
                a = r.transpose * a * r
                v = v * r
            }
        }
        return (SIMD3(a[0][0], a[1][1], a[2][2]), v)
    }

    public static func apply(_ mesh: TriangleMesh, distance: Double, options: Options = Options())
        -> (mesh: TriangleMesh, report: Report) {
        let stars = VertexStars(mesh)
        let (boundary, closed) = stars.boundaryFlags()
        let signedBefore = closed ? stars.signedVolume(stars.positions) : nil
        let inverted = (signedBefore ?? 0) < 0
        var report = Report(distance: distance, movedVertices: 0, cappedVertices: 0, skippedBoundaryVertices: 0,
                            volumeBefore: signedBefore.map(abs), volumeAfter: signedBefore.map(abs), maxDisplacement: 0,
                            orientationInverted: inverted)
        for v in mesh.positions.indices where boundary[Int(stars.weld[v])] { report.skippedBoundaryVertices += 1 }
        guard distance.isFinite, distance != 0, mesh.triangleCount > 0 else { return (mesh, report) }

        let target = inverted ? -distance : distance
        let cap = max(options.maxDisplacementFactor.isFinite ? options.maxDisplacementFactor : 3, 1) * abs(distance)
        let featureAngle = min(max(options.featureAngleDegrees.isFinite ? options.featureAngleDegrees : 30, 0), 180)
        let cosFeature = cos(featureAngle * .pi / 180)

        var displacement = [SIMD3<Double>](repeating: .zero, count: stars.count)
        var capped = [Bool](repeating: false, count: stars.count)
        var faces: [(normal: SIMD3<Double>, weight: Double)] = []
        var clusters: [(sum: SIMD3<Double>, mean: SIMD3<Double>, weight: Double)] = []
        for v in 0..<stars.count {
            let corners = stars.cornerRange(v)
            guard !corners.isEmpty, options.moveBoundaryVertices || !boundary[v] else { continue }
            // Normal y ángulo de cada cara en el vértice. Pesar por ángulo (y no por área) hace la normal independiente de
            // cómo esté triangulada cada superficie.
            faces.removeAll(keepingCapacity: true)
            var vertexNormal = SIMD3<Double>.zero
            for c in corners {
                let h = Int(stars.corners[c]), tri = stars.tris[h / 3], k = h % 3
                let a = SIMD3<Double>(stars.positions[Int(tri[k])])
                let e1 = SIMD3<Double>(stars.positions[Int(tri[(k + 1) % 3])]) - a
                let e2 = SIMD3<Double>(stars.positions[Int(tri[(k + 2) % 3])]) - a
                let cross = simd_cross(e1, e2)
                let length = simd_length(cross)
                guard length > 0 else { continue }
                let angle = atan2(length, simd_dot(e1, e2))
                faces.append((cross / length, angle))
                vertexNormal += cross / length * angle
            }
            guard !faces.isEmpty else { continue }
            let normalLength = simd_length(vertexNormal)
            vertexNormal = normalLength > 1e-12 ? vertexNormal / normalLength : .zero

            // Superficies: cada cara se une a la superficie de normal media más parecida si está dentro del ángulo.
            clusters.removeAll(keepingCapacity: true)
            for f in faces {
                var best = -1, bestDot = cosFeature
                for i in clusters.indices {
                    let d = simd_dot(clusters[i].mean, f.normal)
                    if d >= bestDot { bestDot = d; best = i }
                }
                if best < 0 {
                    clusters.append((f.normal * f.weight, f.normal, f.weight))
                } else {
                    clusters[best].sum += f.normal * f.weight
                    clusters[best].weight += f.weight
                    let l = simd_length(clusters[best].sum)
                    if l > 0 { clusters[best].mean = clusters[best].sum / l }
                }
            }

            var d: SIMD3<Double>
            if clusters.count == 1 {
                d = target * clusters[0].mean
            } else {
                // M = Σ w m mᵀ, b = Σ w distance m (pesos que suman 1). Cada dirección propia de M que las superficies fijan
                // bien se resuelve exacta; las que apenas fijan (autovalor pequeño: la dirección de una arista, o normales
                // casi coplanarias por ruido) toman la solución por la normal del vértice.
                let total = clusters.reduce(0) { $0 + $1.weight }
                var m = simd_double3x3(0)
                var b = SIMD3<Double>.zero
                for c in clusters {
                    let w = c.weight / total
                    m += simd_double3x3(columns: (c.mean * (w * c.mean.x), c.mean * (w * c.mean.y), c.mean * (w * c.mean.z)))
                    b += (w * target) * c.mean
                }
                let (values, vectors) = symmetricEigen(m)
                let fallback = target * vertexNormal
                d = .zero
                for i in 0..<3 {
                    let e = vectors[i]
                    d += (values[i] >= minEigenvalue ? simd_dot(e, b) / values[i] : simd_dot(e, fallback)) * e
                }
                if !(d.x.isFinite && d.y.isFinite && d.z.isFinite) { d = fallback }
            }
            let length = simd_length(d)
            if length > cap {
                d *= cap / length
                capped[v] = true
            }
            displacement[v] = d
        }

        var out = mesh.positions
        for v in mesh.positions.indices {
            let w = Int(stars.weld[v])
            let d = displacement[w]
            guard d != .zero else { continue }
            out[v] = SIMD3<Float>(SIMD3<Double>(mesh.positions[v]) + d)
            report.movedVertices += 1
            if capped[w] { report.cappedVertices += 1 }
            report.maxDisplacement = max(report.maxDisplacement, simd_length(d))
        }
        if closed {
            let moved = stars.positions.indices.map { v in
                displacement[v] == .zero ? stars.positions[v] : SIMD3<Float>(SIMD3<Double>(stars.positions[v]) + displacement[v])
            }
            report.volumeAfter = abs(stars.signedVolume(moved))
        }
        return (TriangleMesh(positions: out, indices: mesh.indices), report)
    }
}

// MARK: - Rasgos tras desplazar o escalar

extension MeshFeatures {
    /// Los mismos rasgos tras `SurfaceOffset.apply(…, distance:)`: cada plano se desplaza `distance` por su normal; los
    /// agujeros pierden `distance` de radio y los resaltes lo ganan (con `distance` < 0, los agujeros crecen). Conserva los
    /// IDs, así que las cotas y los `diameterTargets` de `FeatureSnap` siguen valiendo sin volver a extraer (otra extracción
    /// podría numerarlos distinto). Áreas, planitud y longitudes no se recalculan.
    public func offset(by distance: Double) -> MeshFeatures {
        var f = self
        for i in f.planes.indices {
            let n = f.planes[i].normal.simd
            f.planes[i].offset += distance
            f.planes[i].centroid = vector3(f.planes[i].centroid.simd + n * distance)
        }
        for i in f.cylinders.indices {
            let r = f.cylinders[i].radius
            let newRadius = max(r + (f.cylinders[i].isHole ? -distance : distance), 0)
            if r > 0 { f.cylinders[i].area *= newRadius / r }
            f.cylinders[i].radius = newRadius
        }
        return f
    }

    /// Los mismos rasgos tras escalar la malla `factor` veces respecto a `center` (mismos IDs).
    public func scaled(by factor: Double, about center: SIMD3<Double>) -> MeshFeatures {
        var f = self
        for i in f.planes.indices {
            let c = center + (f.planes[i].centroid.simd - center) * factor
            f.planes[i].centroid = vector3(c)
            f.planes[i].offset = simd_dot(f.planes[i].normal.simd, c)
            f.planes[i].area *= factor * factor
            f.planes[i].flatnessRMS *= abs(factor)
        }
        for i in f.cylinders.indices {
            f.cylinders[i].center = vector3(center + (f.cylinders[i].center.simd - center) * factor)
            f.cylinders[i].radius *= abs(factor)
            f.cylinders[i].length *= abs(factor)
            f.cylinders[i].area *= factor * factor
            f.cylinders[i].residualRMS *= abs(factor)
        }
        return f
    }
}

@inline(__always) func vector3(_ v: SIMD3<Double>) -> Vector3 { Vector3(x: v.x, y: v.y, z: v.z) }

// MARK: - Estrellas de vértice

/// Vértices soldados por posición idéntica (costuras de UV, STL sin indexar) y, por cada uno, las esquinas de triángulo
/// que lo tocan, en arrays planos (CSR). Lo comparten `SurfaceOffset` y `FeatureSnap`: con 2 M de triángulos no hay
/// diccionarios ni arrays de arrays, y todo es O(n).
struct VertexStars {
    /// Vértice soldado de cada vértice original (los no finitos quedan solos).
    let weld: [Int32]
    /// Posición de cada vértice soldado.
    let positions: [SIMD3<Float>]
    /// Un triángulo por triángulo de la malla, en el mismo orden, con índices soldados (los inválidos, a cero).
    let tris: [SIMD3<UInt32>]
    /// Índices en rango, vértices finitos y tres vértices soldados distintos. Solo estos entran en las estrellas.
    let usable: [Bool]
    /// Esquinas `3·t + k` del vértice soldado `v`: `corners[first[v]..<first[v + 1]]`.
    let first: [Int32]
    let corners: [Int32]

    var count: Int { positions.count }

    @inline(__always) func cornerRange(_ v: Int) -> Range<Int> { Int(first[v])..<Int(first[v + 1]) }

    init(_ mesh: TriangleMesh) {
        let n = mesh.positions.count
        // Tabla hash de direccionamiento abierto sobre las posiciones (−0 y +0 cuentan como la misma).
        var capacity = 16
        while capacity < 2 * n { capacity <<= 1 }
        let mask = capacity - 1
        var table = [Int32](repeating: -1, count: capacity)
        var weld = [Int32](repeating: 0, count: n)
        var positions: [SIMD3<Float>] = []
        positions.reserveCapacity(n)
        var finite: [Bool] = []
        finite.reserveCapacity(n)
        for v in 0..<n {
            let p = mesh.positions[v]
            guard p.x.isFinite, p.y.isFinite, p.z.isFinite else {
                weld[v] = Int32(positions.count)
                positions.append(p)
                finite.append(false)
                continue
            }
            var slot = Int(truncatingIfNeeded: Self.hash(p)) & mask
            while true {
                let id = table[slot]
                if id < 0 {
                    table[slot] = Int32(positions.count)
                    weld[v] = Int32(positions.count)
                    positions.append(p)
                    finite.append(true)
                    break
                }
                if positions[Int(id)] == p {
                    weld[v] = id
                    break
                }
                slot = (slot + 1) & mask
            }
        }

        let triangleCount = mesh.indices.count / 3
        var tris = [SIMD3<UInt32>](repeating: .zero, count: triangleCount)
        var usable = [Bool](repeating: false, count: triangleCount)
        var first = [Int32](repeating: 0, count: positions.count + 1)
        for t in 0..<triangleCount {
            let i0 = Int(mesh.indices[3 * t]), i1 = Int(mesh.indices[3 * t + 1]), i2 = Int(mesh.indices[3 * t + 2])
            guard i0 < n, i1 < n, i2 < n else { continue }
            let a = weld[i0], b = weld[i1], c = weld[i2]
            tris[t] = SIMD3(UInt32(a), UInt32(b), UInt32(c))
            guard a != b, b != c, a != c, finite[Int(a)], finite[Int(b)], finite[Int(c)] else { continue }
            usable[t] = true
            first[Int(a) + 1] += 1
            first[Int(b) + 1] += 1
            first[Int(c) + 1] += 1
        }
        for v in 0..<positions.count { first[v + 1] += first[v] }
        var fill = first
        var corners = [Int32](repeating: 0, count: Int(first[positions.count]))
        for t in 0..<triangleCount where usable[t] {
            for k in 0..<3 {
                let v = Int(tris[t][k])
                corners[Int(fill[v])] = Int32(3 * t + k)
                fill[v] += 1
            }
        }
        self.weld = weld
        self.positions = positions
        self.tris = tris
        self.usable = usable
        self.first = first
        self.corners = corners
    }

    @inline(__always) static func hash(_ p: SIMD3<Float>) -> UInt64 {
        @inline(__always) func bits(_ f: Float) -> UInt64 { f == 0 ? 0 : UInt64(f.bitPattern) }
        var h = bits(p.x) &* 0x9E37_79B9_7F4A_7C15
        h = (h ^ (h >> 29) ^ bits(p.y)) &* 0xBF58_476D_1CE4_E5B9
        h = (h ^ (h >> 32) ^ bits(p.z)) &* 0x94D0_49BB_1331_11EB
        return h ^ (h >> 31)
    }

    /// Vértices sobre un borde abierto y si la malla es cerrada. Cada arista interior aparece en exactamente dos
    /// triángulos de la estrella de cada extremo: un vecino que sale una vez es borde; tres o más, arista no-manifold.
    func boundaryFlags() -> (boundary: [Bool], closed: Bool) {
        var boundary = [Bool](repeating: false, count: count)
        var closed = true, any = false
        var neighbours: [UInt32] = []
        for v in 0..<count {
            let range = cornerRange(v)
            guard !range.isEmpty else { continue }
            any = true
            neighbours.removeAll(keepingCapacity: true)
            for c in range {
                let h = Int(corners[c]), tri = tris[h / 3], k = h % 3
                neighbours.append(tri[(k + 1) % 3])
                neighbours.append(tri[(k + 2) % 3])
            }
            neighbours.sort()
            var i = 0
            while i < neighbours.count {
                var j = i + 1
                while j < neighbours.count, neighbours[j] == neighbours[i] { j += 1 }
                if j - i == 1 {
                    boundary[v] = true
                    closed = false
                } else if j - i > 2 {
                    closed = false
                }
                i = j
            }
        }
        return (boundary, closed && any)
    }

    /// Volumen con signo de los triángulos utilizables con las posiciones soldadas `p`, respecto al centro de su caja.
    func signedVolume(_ p: [SIMD3<Float>]) -> Double {
        var lo = SIMD3<Double>(repeating: .infinity), hi = -lo
        for t in tris.indices where usable[t] {
            for k in 0..<3 {
                let q = SIMD3<Double>(p[Int(tris[t][k])])
                lo = simd_min(lo, q)
                hi = simd_max(hi, q)
            }
        }
        guard lo.x.isFinite else { return 0 }
        let ref = (lo + hi) / 2
        var volume = 0.0
        for t in tris.indices where usable[t] {
            let tri = tris[t]
            let a = SIMD3<Double>(p[Int(tri.x)]) - ref, b = SIMD3<Double>(p[Int(tri.y)]) - ref
            let c = SIMD3<Double>(p[Int(tri.z)]) - ref
            volume += simd_dot(a, simd_cross(b, c)) / 6
        }
        return volume
    }
}
