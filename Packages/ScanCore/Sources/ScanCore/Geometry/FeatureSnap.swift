import Foundation
import simd

/// Ajusta los rasgos mecánicos detectados a su forma ideal: aplana las caras planas y redondea los cilindros (a su radio
/// ajustado o a un diámetro medido con calibre). Quita el ruido de la fotogrametría justo donde la pieza tiene que encajar.
///
/// Solo se mueven los vértices interiores de cada rasgo, aquellos cuyos triángulos están todos etiquetados con él: los del
/// borde entre rasgos, o entre un rasgo y superficie sin etiquetar, se quedan donde están para no crear pliegues. La única
/// excepción (`moveCylinderRims`) es el canto de un cilindro sobre una cara plana perpendicular a su eje, como la boca
/// de un agujero pasante: se mueve con el cilindro pero dentro de esa cara, así que la cara sigue plana y no queda un
/// reborde con el diámetro viejo. Ningún vértice se mueve más de `maxDisplacement`, y si un movimiento invierte algún
/// triángulo se deshace. La topología no cambia. Determinista.
///
/// `labels` es el de `FeatureExtractor.extractLabeled` sobre esta malla (o sobre otra con los mismos triángulos en el
/// mismo orden, como la salida de `SurfaceOffset`; entonces pasar los rasgos con `MeshFeatures.offset(by:)`).
public enum FeatureSnap {
    public struct Options: Sendable {
        public var flattenPlanes = true
        public var roundCylinders = true
        /// Desplazamiento máximo de un vértice (mm). Los que necesitarían más se quedan y se cuentan.
        public var maxDisplacement = 0.5
        /// Una cara con menos triángulos no se aplana: su ajuste es poco fiable.
        public var minPlaneTriangles = 20
        /// Mover el canto de un cilindro sobre una cara plana perpendicular a su eje (dentro de esa cara).
        public var moveCylinderRims = true
        /// Ángulo máximo entre el eje del cilindro y la normal de la cara para tratar su borde común como canto.
        public var rimAxisToleranceDegrees = 5.0

        public init() {}
    }

    public struct FeatureChange: Codable, Sendable, Equatable {
        /// `P1`, `C2`…
        public var id: String
        /// `"plane"` o `"cylinder"`.
        public var kind: String
        public var movedVertices: Int
        public var meanDisplacement: Double
        public var maxDisplacement: Double
        /// Solo cilindros: distancia media al eje ajustado de los vértices del rasgo (interiores y canto), antes y después.
        public var radiusBefore: Double?
        public var radiusAfter: Double?
        /// Vértices del rasgo que no se movieron: necesitaban más que `displacementLimit` o invertían un triángulo.
        public var skippedVertices: Int
        /// RMS de la distancia de los vértices del rasgo a su superficie ideal (plano ajustado; cilindro de `targetRadius`).
        public var rmsBefore: Double
        public var rmsAfter: Double
        /// Solo cilindros: radio al que se llevan (el ajustado o la mitad del diámetro pedido).
        public var targetRadius: Double?
        /// Desplazamiento máximo permitido en este rasgo (mayor que el general si se pidió un diámetro lejano).
        public var displacementLimit: Double
        public var note: String?
    }

    public struct Report: Codable, Sendable, Equatable {
        /// Un cambio por rasgo con vértices que ajustar: planos (`P1`…) y luego cilindros (`C1`…).
        public var changes: [FeatureChange]
        public var movedVertices: Int
        public var skippedVertices: Int
        public var maxDisplacement: Double
        /// Movimientos deshechos porque invertían algún triángulo (incluidos en `skippedVertices`).
        public var revertedVertices: Int
        /// Avisos para el usuario (etiquetas que no cuadran, diámetros de cilindros que no existen…).
        public var notes: [String]
    }

    /// - Parameter diameterTargets: diámetro (mm) por ID de cilindro, p. ej. `["C1": 8]` para un agujero medido con
    ///   calibre. Si queda a más de `maxDisplacement` del radio ajustado, ese cilindro admite |objetivo − ajustado| + 0,1.
    public static func apply(_ mesh: TriangleMesh, features: MeshFeatures, labels: [Int32],
                             diameterTargets: [String: Double] = [:], options: Options = Options())
        -> (mesh: TriangleMesh, report: Report) {
        var report = Report(changes: [], movedVertices: 0, skippedVertices: 0, maxDisplacement: 0, revertedVertices: 0, notes: [])
        guard labels.count == mesh.triangleCount else {
            report.notes.append("Las etiquetas (\(labels.count)) no corresponden a esta malla (\(mesh.triangleCount) triángulos): "
                + "no se ajusta nada.")
            return (mesh, report)
        }
        let planeCount = features.planes.count
        let featureCount = planeCount + features.cylinders.count
        let baseLimit = options.maxDisplacement.isFinite ? max(options.maxDisplacement, 0) : 0.5

        // Superficie ideal y límite de cada rasgo.
        var enabled = [Bool](repeating: false, count: featureCount)
        var limit = [Double](repeating: baseLimit, count: featureCount)
        var radius = [Double](repeating: 0, count: featureCount)
        var notes = [String?](repeating: nil, count: featureCount)
        for (i, plane) in features.planes.enumerated() {
            enabled[i] = options.flattenPlanes && plane.triangleCount >= options.minPlaneTriangles
                && simd_length(plane.normal.simd) > 0.5
        }
        for (j, cylinder) in features.cylinders.enumerated() {
            let i = planeCount + j
            enabled[i] = options.roundCylinders && cylinder.radius > 0 && simd_length(cylinder.axis.simd) > 0.5
            radius[i] = cylinder.radius
            guard let diameter = diameterTargets[cylinder.id] else { continue }
            guard diameter.isFinite, diameter > 0 else {
                report.notes.append("\(cylinder.id): el diámetro pedido no es válido; se usa el ajustado.")
                continue
            }
            radius[i] = diameter / 2
            let need = abs(diameter / 2 - cylinder.radius) + 0.1
            if need > baseLimit {
                limit[i] = need
                let mm = { (v: Double) in ScalePrecision.mm(v, decimals: 2) }
                notes[i] = "Ø pedido \(mm(diameter)) a \(mm(abs(diameter / 2 - cylinder.radius))) del radio ajustado "
                    + "(Ø \(mm(cylinder.diameter))): se permite mover hasta \(mm(need)) en este cilindro."
            }
        }
        let known = Set(features.cylinders.map(\.id))
        for id in diameterTargets.keys.sorted() where !known.contains(id) {
            report.notes.append("No hay ningún cilindro \(id): se ignora su diámetro.")
        }

        let stars = VertexStars(mesh)
        let cosRim = cos(min(max(options.rimAxisToleranceDegrees, 0), 90) * .pi / 180)
        // Rasgo de cada vértice soldado (−1 = se queda), si es canto, y su desplazamiento propuesto.
        var owner = [Int32](repeating: -1, count: stars.count)
        var rim = [Bool](repeating: false, count: stars.count)
        var displacement = [SIMD3<Double>](repeating: .zero, count: stars.count)
        var deviationBefore = [Double](repeating: 0, count: stars.count)
        var tooFar = [Bool](repeating: false, count: stars.count)
        for v in 0..<stars.count {
            let corners = stars.cornerRange(v)
            guard !corners.isEmpty else { continue }
            // Hasta dos etiquetas distintas; una tercera (o un triángulo sin rasgo) deja el vértice quieto.
            var first: Int32 = -2, second: Int32 = -2, mixed = false
            for c in corners {
                let l = labels[Int(stars.corners[c]) / 3]
                let label = l >= 0 && Int(l) < featureCount ? l : -1
                if first == -2 || label == first {
                    first = label
                } else if second == -2 || label == second {
                    second = label
                } else {
                    mixed = true
                }
            }
            guard first >= 0, !mixed else { continue }
            let p = SIMD3<Double>(stars.positions[v])
            if second == -2 {
                let f = Int(first)
                guard enabled[f] else { continue }
                owner[v] = first
                if f < planeCount {
                    let plane = features.planes[f]
                    let n = simd_normalize(plane.normal.simd)
                    let distance = simd_dot(n, p) - plane.offset
                    deviationBefore[v] = distance
                    displacement[v] = -distance * n
                } else {
                    let (radial, r) = radialPart(p, features.cylinders[f - planeCount])
                    guard r > 1e-9 else { owner[v] = -1; continue }
                    deviationBefore[v] = r - radius[f]
                    displacement[v] = (radius[f] - r) / r * radial
                }
            } else {
                // Canto: un cilindro y una cara plana perpendicular a su eje, nada más.
                guard options.moveCylinderRims, second >= 0 else { continue }
                let (c, q) = Int(first) >= planeCount ? (Int(first), Int(second)) : (Int(second), Int(first))
                guard c >= planeCount, q < planeCount, enabled[c] else { continue }
                let cylinder = features.cylinders[c - planeCount]
                let n = simd_normalize(features.planes[q].normal.simd), axis = simd_normalize(cylinder.axis.simd)
                guard abs(simd_dot(n, axis)) >= cosRim else { continue }
                let (radial, r) = radialPart(p, cylinder)
                guard r > 1e-9 else { continue }
                let outward = radial / r
                // Radial, pero dentro de la cara: el vértice no se separa de ella aunque no sea del todo perpendicular.
                var u = outward - simd_dot(outward, n) * n
                let ul = simd_length(u)
                guard ul > 1e-9 else { continue }
                u /= ul
                let along = simd_dot(u, outward)
                guard along > 0.5 else { continue }
                owner[v] = Int32(c)
                rim[v] = true
                deviationBefore[v] = r - radius[c]
                displacement[v] = (radius[c] - r) / along * u
            }
            if simd_length(displacement[v]) > limit[Int(owner[v])] {
                tooFar[v] = true
                displacement[v] = .zero
            }
        }

        // Nada debe invertir un triángulo: si pasa, se deshacen primero los cantos y, si no basta, el resto de sus vértices.
        var reverted = [Bool](repeating: false, count: stars.count)
        for _ in 0..<6 {
            var changed = false
            for t in stars.tris.indices where stars.usable[t] {
                let tri = stars.tris[t], x = Int(tri.x), y = Int(tri.y), z = Int(tri.z)
                guard displacement[x] != .zero || displacement[y] != .zero || displacement[z] != .zero else { continue }
                let a = SIMD3<Double>(stars.positions[x]), b = SIMD3<Double>(stars.positions[y])
                let c = SIMD3<Double>(stars.positions[z])
                let before = simd_cross(b - a, c - a)
                let lengthBefore = simd_length(before)
                guard lengthBefore > 0 else { continue }
                let a2 = a + displacement[x], b2 = b + displacement[y], c2 = c + displacement[z]
                let after = simd_cross(b2 - a2, c2 - a2)
                guard simd_dot(after, before) <= 0 || simd_length(after) < 0.05 * lengthBefore else { continue }
                let onlyRims = [x, y, z].contains { rim[$0] && displacement[$0] != .zero }
                for v in [x, y, z] where displacement[v] != .zero && (!onlyRims || rim[v]) {
                    displacement[v] = .zero
                    reverted[v] = true
                }
                changed = true
            }
            if !changed { break }
        }

        // Informe por rasgo (cada vértice original cuenta, como en `mesh.positions`) y malla final.
        var multiplicity = [Int32](repeating: 0, count: stars.count)
        for w in stars.weld { multiplicity[Int(w)] += 1 }
        struct Stats {
            var candidates = 0, moved = 0, skipped = 0
            var sumDisplacement = 0.0, maxDisplacement = 0.0
            var sumRadiusBefore = 0.0, sumRadiusAfter = 0.0
            var sumSquaresBefore = 0.0, sumSquaresAfter = 0.0
        }
        var stats = [Stats](repeating: Stats(), count: featureCount)
        for v in 0..<stars.count where owner[v] >= 0 {
            let f = Int(owner[v]), m = Int(multiplicity[v]), dm = Double(m)
            let d = simd_length(displacement[v])
            stats[f].candidates += m
            if d > 0 {
                stats[f].moved += m
                stats[f].sumDisplacement += d * dm
                stats[f].maxDisplacement = max(stats[f].maxDisplacement, d)
            } else if tooFar[v] || reverted[v] {
                stats[f].skipped += m
            }
            let before = deviationBefore[v]
            stats[f].sumSquaresBefore += before * before * dm
            let p = SIMD3<Double>(stars.positions[v])
            if f >= planeCount {
                let cylinder = features.cylinders[f - planeCount]
                let rBefore = radialPart(p, cylinder).length, rAfter = radialPart(p + displacement[v], cylinder).length
                stats[f].sumRadiusBefore += rBefore * dm
                stats[f].sumRadiusAfter += rAfter * dm
                stats[f].sumSquaresAfter += pow(rAfter - radius[f], 2) * dm
            } else {
                let plane = features.planes[f]
                let after = simd_dot(simd_normalize(plane.normal.simd), p + displacement[v]) - plane.offset
                stats[f].sumSquaresAfter += after * after * dm
            }
        }
        for f in 0..<featureCount where stats[f].candidates > 0 {
            let s = stats[f], n = Double(s.candidates)
            let isPlane = f < planeCount
            report.changes.append(FeatureChange(
                id: isPlane ? features.planes[f].id : features.cylinders[f - planeCount].id,
                kind: isPlane ? "plane" : "cylinder",
                movedVertices: s.moved,
                meanDisplacement: s.moved > 0 ? s.sumDisplacement / Double(s.moved) : 0,
                maxDisplacement: s.maxDisplacement,
                radiusBefore: isPlane ? nil : s.sumRadiusBefore / n,
                radiusAfter: isPlane ? nil : s.sumRadiusAfter / n,
                skippedVertices: s.skipped,
                rmsBefore: (s.sumSquaresBefore / n).squareRoot(),
                rmsAfter: (s.sumSquaresAfter / n).squareRoot(),
                targetRadius: isPlane ? nil : radius[f],
                displacementLimit: limit[f],
                note: notes[f]))
            report.movedVertices += s.moved
            report.skippedVertices += s.skipped
            report.maxDisplacement = max(report.maxDisplacement, s.maxDisplacement)
        }
        for v in 0..<stars.count where reverted[v] && owner[v] >= 0 { report.revertedVertices += Int(multiplicity[v]) }
        if report.revertedVertices > 0 {
            report.notes.append("\(report.revertedVertices) vértices no se movieron porque invertían algún triángulo.")
        }

        var out = mesh.positions
        for v in mesh.positions.indices {
            let d = displacement[Int(stars.weld[v])]
            if d != .zero { out[v] = SIMD3<Float>(SIMD3<Double>(mesh.positions[v]) + d) }
        }
        return (TriangleMesh(positions: out, indices: mesh.indices), report)
    }

    /// Componente de `p` perpendicular al eje del cilindro (desde el eje) y su longitud.
    @inline(__always)
    static func radialPart(_ p: SIMD3<Double>, _ cylinder: MeshFeatures.Cylinder) -> (vector: SIMD3<Double>, length: Double) {
        let axis = simd_normalize(cylinder.axis.simd)
        let v = p - cylinder.center.simd
        let radial = v - simd_dot(v, axis) * axis
        return (radial, simd_length(radial))
    }
}
