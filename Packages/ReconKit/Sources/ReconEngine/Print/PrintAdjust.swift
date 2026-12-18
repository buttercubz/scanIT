import Foundation
import ScanCore
import simd

/// Ajustes de impresión sobre la malla en mm (Z arriba, apoyada en la cama): compensación de contracción del
/// material y compensación XY ("XY compensation" / "horizontal expansion" de los slicers).
///
/// Sirve para que la pieza impresa encaje con la real: el escaneo da la medida exacta, pero el plástico encoge al
/// enfriarse y el ancho de línea hace crecer las paredes exteriores y cerrarse los agujeros.
public enum PrintAdjust {
    public struct Options: Sendable, Equatable, Codable {
        /// Factor por eje (1,004 = +0,4 %). Se aplica respecto al centro XY y la base, así la pieza no se mueve de
        /// la cama.
        public var scale: SIMD3<Double>
        /// Desplazamiento horizontal de las paredes, en mm. Positivo: las paredes exteriores crecen y los agujeros
        /// se cierran; negativo, al revés. Igual que la compensación XY de los slicers (aquí sobre la malla).
        public var xyOffset: Double
        /// Tope del desplazamiento de un vértice en múltiplos de `|xyOffset|` (como el "miter limit" de un offset
        /// 2D): en una esquina de 90° hace falta √2; más allá solo llegan las aristas muy agudas, que se recortan.
        public var miterLimit: Double

        public init(scale: SIMD3<Double> = .one, xyOffset: Double = 0, miterLimit: Double = 2) {
            self.scale = scale
            self.xyOffset = xyOffset
            self.miterLimit = miterLimit
        }

        public static let none = Options()

        /// A partir de la contracción del material en % (p. ej. 0,4 en XY): escala por 1 / (1 − p/100), que es lo
        /// que hacen los slicers con su "shrinkage", para que tras encoger quede la medida del modelo.
        public static func compensatingShrinkage(xyPercent: Double, zPercent: Double = 0, xyOffset: Double = 0) -> Options {
            let xy = 1 / (1 - xyPercent / 100), z = 1 / (1 - zPercent / 100)
            return Options(scale: SIMD3(xy, xy, z), xyOffset: xyOffset)
        }

        public var isIdentity: Bool { scale == .one && xyOffset == 0 }
    }

    /// Devuelve la malla ajustada con la misma topología (mismos índices) y con el mínimo de Z en 0.
    ///
    /// La compensación XY desplaza cada vértice solo en horizontal, de forma que cada cara vecina no horizontal
    /// avance `xyOffset` según su normal proyectada en XY: se resuelve por mínimos cuadrados con las caras
    /// ponderadas por área (el término independiente es la normal de vértice ponderada por área proyectada en XY).
    /// En una pared plana es exactamente esa normal × offset; en una esquina convexa de 90° el vértice se mueve
    /// √2 × offset en diagonal, como en el offset 2D de un slicer. Es aproximada en esquinas cóncavas agudas y
    /// en aristas muy finas (el desplazamiento se limita con `miterLimit`), y con offsets mayores que los detalles
    /// de la malla los triángulos pequeños pueden invertirse: pensada para décimas de milímetro.
    ///
    /// Las zonas casi horizontales (pendiente < ~20°) apenas se mueven: ahí el desplazamiento equivaldría a menos
    /// de una capa en vertical, y en el borde de una malla abierta o en una superficie con ruido su dirección no
    /// está definida (movería vértices sueltos hacia cualquier lado).
    ///
    /// Los vértices con la misma posición (costuras de UV del OBJ) se mueven juntos, así que no se abren grietas.
    /// Si la malla está del revés (volumen con signo negativo) se invierte el sentido para que "crecer" siga
    /// siendo crecer.
    public static func apply(_ mesh: TriangleMesh, options: Options) -> TriangleMesh {
        guard !mesh.positions.isEmpty else { return mesh }
        var p = mesh.positions.map { SIMD3<Double>($0) }

        // 1. Contracción: respecto al centro XY de la caja y a la base, para no despegarla de la cama.
        if options.scale != .one {
            var lo = p[0], hi = p[0]
            for q in p { lo = simd_min(lo, q); hi = simd_max(hi, q) }
            let pivot = SIMD3((lo.x + hi.x) / 2, (lo.y + hi.y) / 2, lo.z)
            for i in p.indices { p[i] = pivot + (p[i] - pivot) * options.scale }
        }

        // 2. Compensación XY sobre la geometría ya escalada (el slicer también compensa después de escalar).
        if options.xyOffset != 0, mesh.triangleCount > 0 {
            let shifts = xyShifts(positions: p, mesh: mesh, offset: options.xyOffset, miterLimit: options.miterLimit)
            for i in p.indices {
                p[i].x += shifts[i].x
                p[i].y += shifts[i].y
            }
        }

        // 3. Apoyada en la cama.
        let minZ = p.reduce(Double.infinity) { min($0, $1.z) }
        return TriangleMesh(positions: p.map { SIMD3<Float>(Float($0.x), Float($0.y), Float($0.z - minZ)) },
                            indices: mesh.indices)
    }

    /// Desplazamiento XY de cada vértice (índice de `positions`).
    static func xyShifts(positions p: [SIMD3<Double>], mesh: TriangleMesh, offset: Double, miterLimit: Double) -> [SIMD2<Double>] {
        // Vértices por posición exacta (en la malla original): las copias de una costura comparten acumulador.
        var groupOf = [Int](repeating: 0, count: p.count)
        var lookup: [SIMD3<Float>: Int] = [:]
        lookup.reserveCapacity(p.count)
        for (i, v) in mesh.positions.enumerated() {
            if let g = lookup[v] {
                groupOf[i] = g
            } else {
                groupOf[i] = lookup.count
                lookup[v] = lookup.count
            }
        }
        let groups = lookup.count

        // Por grupo: matriz simétrica [[a, b], [b, c]] = Σ c_xy c_xyᵀ / (2|c_xy|) y r = Σ c_xy / 2, con c el
        // producto vectorial de la cara (2 × área × normal). Con m = c_xy/|c_xy| y peso w = área·|n_xy|, son
        // Σ w m mᵀ y Σ w m: las ecuaciones normales de "m · u = offset" para cada cara vecina.
        var a = [Double](repeating: 0, count: groups), b = a, c = a, rx = a, ry = a
        // Σ área·|n_xy|²: dividido por la traza (Σ área·|n_xy|) da la pendiente media, pesando más las caras empinadas.
        var steep = a
        var signedVolume = 0.0
        for t in 0..<mesh.triangleCount {
            let i0 = Int(mesh.indices[3 * t]), i1 = Int(mesh.indices[3 * t + 1]), i2 = Int(mesh.indices[3 * t + 2])
            let p0 = p[i0], p1 = p[i1], p2 = p[i2]
            let cr = simd_cross(p1 - p0, p2 - p0)
            signedVolume += simd_dot(p0, simd_cross(p1, p2)) / 6
            let len = (cr.x * cr.x + cr.y * cr.y).squareRoot()
            // Caras horizontales (techos y bases) o degeneradas: no tienen contorno que desplazar. Las casi
            // horizontales sí cuentan, pero su peso (∝ |c_xy|) se apaga solo.
            guard len > 1e-9 * simd_length(cr) else { continue }
            let ka = cr.x * cr.x / (2 * len), kb = cr.x * cr.y / (2 * len), kc = cr.y * cr.y / (2 * len)
            let ks = len * len / (2 * simd_length(cr))
            for k in 0..<3 {
                let g = groupOf[k == 0 ? i0 : k == 1 ? i1 : i2]
                a[g] += ka; b[g] += kb; c[g] += kc; steep[g] += ks
                rx[g] += cr.x / 2; ry[g] += cr.y / 2
            }
        }
        // Con las normales hacia dentro, "crecer" sería encoger: se corrige con el signo del volumen.
        let d = signedVolume < 0 ? -offset : offset
        let maxShift = abs(offset) * max(miterLimit, 1)

        var shiftOfGroup = [SIMD2<Double>](repeating: .zero, count: groups)
        for g in 0..<groups {
            let r = SIMD2(rx[g], ry[g]) * d
            let tr = a[g] + c[g]
            let disc = (((a[g] - c[g]) / 2) * ((a[g] - c[g]) / 2) + b[g] * b[g]).squareRoot()
            let l1 = tr / 2 + disc, l2 = tr / 2 - disc
            guard l1 > 0 else { continue }
            var u: SIMD2<Double>
            if l2 > 1e-3 * l1 {
                // Caras en direcciones distintas (esquina): solución exacta del sistema 2 × 2.
                let det = a[g] * c[g] - b[g] * b[g]
                u = SIMD2(c[g] * r.x - b[g] * r.y, a[g] * r.y - b[g] * r.x) / det
            } else {
                // Todas las caras miran casi igual (pared plana o curva suave): solo se avanza en esa dirección.
                let e: SIMD2<Double> = abs(b[g]) > 1e-12 * l1 ? simd_normalize(SIMD2(l1 - c[g], b[g]))
                    : a[g] >= c[g] ? SIMD2(1, 0) : SIMD2(0, 1)
                u = e * (simd_dot(e, r) / l1)
            }
            let n = simd_length(u)
            if n > maxShift { u *= maxShift / n }
            // |n_xy| medio = seno de la pendiente: 0,1 ≈ 6°, 0,35 ≈ 20°. Por encima, desplazamiento completo.
            let slope = steep[g] / tr
            let x = min(max((slope - 0.1) / 0.25, 0), 1)
            shiftOfGroup[g] = u * (x * x * (3 - 2 * x))
        }
        return groupOf.map { shiftOfGroup[$0] }
    }
}
