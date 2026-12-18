import Foundation
import simd

/// Pieza mecánica de prueba («escuadra») de medidas nominales conocidas: placa rectangular con un agujero pasante y un
/// saliente cilíndrico encima. Valida lo que la piedra no puede: caras planas, diámetros, alturas y distancias entre ejes.
///
/// Sistema propio (mm, Y arriba, como la escena): huella de la placa centrada en el origen en XZ y cara inferior en
/// y = 0 (`surface(bottomY:)` la sube o la baja); el lado largo va por X, el agujero hacia −X y el saliente hacia +X,
/// los dos en z = 0.
///
/// Malla: una sola superficie cerrada (2-variedad de género 1, por el agujero) orientada hacia fuera. El saliente no es
/// un cilindro aparte apoyado en la placa: la cara superior tiene un hueco circular del diámetro del saliente y la pared
/// de este arranca de ese mismo círculo, igual que la del agujero. Así la verdad de terreno no tiene caras internas ni
/// cáscaras solapadas: el volumen, las distancias a la superficie y el rayo de profundidad son los de la pieza real.
///
/// Triangulación: alrededor de cada círculo, una franja entre el círculo y un cuadrado de semilado `collarHalfSide` con
/// el mismo número de puntos en los dos; el resto de las caras superior e inferior es una rejilla de rectángulos cuyas
/// líneas pasan por los puntos de esos cuadrados (sin vértices en T), y las paredes laterales reutilizan esas divisiones.
public struct SyntheticBracket: Sendable, Equatable {
    /// Largo de la placa (X).
    public var plateLength = 70.0
    /// Ancho de la placa (Z).
    public var plateWidth = 45.0
    /// Grosor de la placa (Y).
    public var plateThickness = 12.0
    public var holeDiameter = 10.0
    /// Del eje del agujero al extremo corto −X.
    public var holeOffset = 17.0
    public var bossDiameter = 16.0
    /// Altura del saliente sobre la cara superior de la placa.
    public var bossHeight = 14.0
    /// Del eje del saliente al extremo corto +X.
    public var bossOffset = 17.0
    /// Segmentos por circunferencia (múltiplo de 4). Con 96, el facetado se aparta < 0,005 mm del círculo en Ø16.
    public var segments = 96
    /// Semilado del cuadrado que rodea cada círculo en las caras superior e inferior.
    public var collarHalfSide = 12.0

    public init() {}

    public var totalHeight: Double { plateThickness + bossHeight }
    /// Eje del agujero en el plano XZ (x, z).
    public var holeCenter: SIMD2<Double> { [-plateLength / 2 + holeOffset, 0] }
    /// Eje del saliente en el plano XZ (x, z).
    public var bossCenter: SIMD2<Double> { [plateLength / 2 - bossOffset, 0] }

    /// Volumen con círculos exactos (mm³).
    public var volume: Double {
        plateLength * plateWidth * plateThickness - .pi * pow(holeDiameter / 2, 2) * plateThickness
            + .pi * pow(bossDiameter / 2, 2) * bossHeight
    }

    /// Volumen de la malla facetada (polígonos inscritos de `segments` lados), mm³.
    public var facetedVolume: Double {
        plateLength * plateWidth * plateThickness - polygonArea(holeDiameter / 2) * plateThickness
            + polygonArea(bossDiameter / 2) * bossHeight
    }

    /// Área de la superficie facetada (mm²).
    public var facetedSurfaceArea: Double {
        let rh = holeDiameter / 2, rb = bossDiameter / 2
        let top = plateLength * plateWidth - polygonArea(rh) - polygonArea(rb)
        let bottom = plateLength * plateWidth - polygonArea(rh)
        let sides = 2 * (plateLength + plateWidth) * plateThickness
        return top + bottom + sides + polygonPerimeter(rh) * plateThickness + polygonPerimeter(rb) * bossHeight + polygonArea(rb)
    }

    private func polygonArea(_ r: Double) -> Double { Double(segments) / 2 * r * r * sin(2 * .pi / Double(segments)) }
    private func polygonPerimeter(_ r: Double) -> Double { Double(segments) * 2 * r * sin(.pi / Double(segments)) }

    /// Medidas coherentes: círculos dentro de sus cuadrados, cuadrados dentro de la placa y sin tocarse.
    public var isValid: Bool {
        let a = collarHalfSide
        return [plateLength, plateWidth, plateThickness, holeDiameter, bossDiameter, bossHeight].allSatisfy { $0 > 0 }
            && segments >= 8 && segments % 4 == 0
            && a > max(holeDiameter, bossDiameter) / 2 && a < plateWidth / 2
            && holeCenter.x - a > -plateLength / 2 && bossCenter.x + a < plateLength / 2
            && holeCenter.x + a < bossCenter.x - a
            && holeCenter.y == bossCenter.y
    }

    // MARK: - Superficie

    /// Superficie para renderizar y verdad de terreno.
    public struct Surface: Sendable {
        /// Una cara de la pieza: sus triángulos y su región (px) en el atlas de textura.
        public struct Face: Sendable {
            public var name: String
            public var triangles: Range<Int>
            public var atlasOrigin: SIMD2<Int>
            public var atlasSize: SIMD2<Int>
        }

        /// Vértices propios por cara (metros, Y arriba): cada cara lleva sus UV sin costuras compartidas.
        public var positions: [SIMD3<Float>]
        /// UV normalizadas en el atlas: planas en las caras planas (proyección por el eje dominante de la normal) y
        /// cilíndricas (longitud de arco, altura) en las paredes curvas; todas con la misma escala, sin estirar.
        public var uvs: [SIMD2<Float>]
        /// Normales hacia fuera: de la cara en las planas y radiales (suaves) en las paredes curvas.
        public var normals: [SIMD3<Float>]
        public var indices: [UInt32]
        public var faces: [Face]
        public var atlasSide: Int
        public var pixelsPerMillimeter: Double

        /// La misma superficie con los vértices soldados: malla cerrada, indexada y orientada hacia fuera.
        public var closedMesh: TriangleMesh {
            MeshAnalyzer.welded(TriangleMesh(positions: positions, indices: indices), tolerance: 1e-7)
        }
    }

    private struct Corner {
        var p: SIMD3<Double>
        var uv: SIMD2<Double>
        /// Normal propia (paredes curvas); si falta, la de la cara.
        var n: SIMD3<Double>? = nil
    }

    /// Una cara en construcción: triángulos con UV en mm de la propia cara.
    private struct FaceBuilder {
        var name: String
        var corners: [Corner] = []

        /// Añade el triángulo girado de modo que su normal apunte hacia `outward`.
        mutating func triangle(_ a: Corner, _ b: Corner, _ c: Corner, outward: SIMD3<Double>) {
            let n = simd_cross(b.p - a.p, c.p - a.p)
            let flat = simd_normalize(outward)
            let abc = [a, b, c].map { Corner(p: $0.p, uv: $0.uv, n: $0.n ?? flat) }
            corners += simd_dot(n, outward) >= 0 ? abc : [abc[0], abc[2], abc[1]]
        }

        /// Cuadrilátero `a b c d` en orden cíclico (cualquier sentido).
        mutating func quad(_ a: Corner, _ b: Corner, _ c: Corner, _ d: Corner, outward: SIMD3<Double>) {
            triangle(a, b, c, outward: outward)
            triangle(a, c, d, outward: outward)
        }
    }

    /// Construye la superficie con la cara inferior en `bottomY` (mm) y la textura a `pixelsPerMillimeter` en un atlas
    /// cuadrado de `atlasSide` px (una región propia por cara: ninguna repite textura de otra).
    public func surface(bottomY: Double = 0, pixelsPerMillimeter density: Double = 12, atlasSide: Int = 2048) -> Surface {
        precondition(isValid, "medidas de escuadra no válidas")
        let L = plateLength, W = plateWidth, T = plateThickness, H = bossHeight
        let n = segments, m = segments / 4, a = collarHalfSide
        let hc = holeCenter, bc = bossCenter
        let rh = holeDiameter / 2, rb = bossDiameter / 2

        // Divisiones de la rejilla: bordes de la placa y los m + 1 puntos de cada lado de los dos cuadrados.
        func coord(_ c: Double, _ i: Int) -> Double { c - a + 2 * a * Double(i) / Double(m) }
        let xs = [-L / 2] + (0...m).map { coord(hc.x, $0) } + (0...m).map { coord(bc.x, $0) } + [L / 2]
        let zs = [-W / 2] + (0...m).map { coord(hc.y, $0) } + [W / 2]

        // Punto k del círculo (k = 0 en la esquina +x +z del cuadrado, sentido creciente del ángulo en XZ) y punto k
        // del cuadrado: los lados se recorren a paso constante y sus puntos coinciden con la rejilla.
        func circle(_ c: SIMD2<Double>, _ r: Double, _ k: Int) -> SIMD2<Double> {
            let t = Double.pi / 4 + 2 * Double.pi * Double(k % n) / Double(n)
            return c + r * SIMD2(cos(t), sin(t))
        }
        func square(_ c: SIMD2<Double>, _ k: Int) -> SIMD2<Double> {
            let k = k % n, j = k % m
            switch k / m {
            case 0: return [coord(c.x, m - j), coord(c.y, m)]
            case 1: return [coord(c.x, 0), coord(c.y, m - j)]
            case 2: return [coord(c.x, j), coord(c.y, 0)]
            default: return [coord(c.x, m), coord(c.y, j)]
            }
        }
        func p(_ xz: SIMD2<Double>, _ y: Double) -> SIMD3<Double> { [xz.x, y, xz.y] }

        let up = SIMD3<Double>(0, 1, 0)
        // Caras superior e inferior: UV = (x, z) desde la esquina de la placa.
        func planarXZ(_ q: SIMD3<Double>) -> Corner { Corner(p: q, uv: [q.x + L / 2, q.z + W / 2]) }

        func grid(_ f: inout FaceBuilder, y: Double, skipping squares: [SIMD2<Double>], outward: SIMD3<Double>) {
            for i in 0..<(xs.count - 1) {
                for j in 0..<(zs.count - 1) {
                    let mid = SIMD2((xs[i] + xs[i + 1]) / 2, (zs[j] + zs[j + 1]) / 2)
                    if squares.contains(where: { abs(mid.x - $0.x) < a && abs(mid.y - $0.y) < a }) { continue }
                    f.quad(planarXZ([xs[i], y, zs[j]]), planarXZ([xs[i + 1], y, zs[j]]),
                           planarXZ([xs[i + 1], y, zs[j + 1]]), planarXZ([xs[i], y, zs[j + 1]]), outward: outward)
                }
            }
        }
        func collar(_ f: inout FaceBuilder, center: SIMD2<Double>, radius: Double, y: Double, outward: SIMD3<Double>) {
            for k in 0..<n {
                f.quad(planarXZ(p(circle(center, radius, k), y)), planarXZ(p(circle(center, radius, k + 1), y)),
                       planarXZ(p(square(center, k + 1), y)), planarXZ(p(square(center, k), y)), outward: outward)
            }
        }
        // Pared cilíndrica: UV = (longitud de arco, altura); la costura repite el primer punto con u = perímetro.
        func wall(_ f: inout FaceBuilder, center: SIMD2<Double>, radius: Double, from y0: Double, to y1: Double, inward: Bool) {
            let step = 2 * Double.pi * radius / Double(n)
            for k in 0..<n {
                let c0 = circle(center, radius, k), c1 = circle(center, radius, k + 1)
                let radial = (c0 + c1) / 2 - center
                let outward = SIMD3(radial.x, 0, radial.y) * (inward ? -1 : 1)
                let u0 = Double(k) * step, u1 = Double(k + 1) * step
                let n0 = p(c0 - center, 0) / radius * (inward ? -1 : 1), n1 = p(c1 - center, 0) / radius * (inward ? -1 : 1)
                f.quad(Corner(p: p(c0, y0), uv: [u0, y0], n: n0), Corner(p: p(c1, y0), uv: [u1, y0], n: n1),
                       Corner(p: p(c1, y1), uv: [u1, y1], n: n1), Corner(p: p(c0, y1), uv: [u0, y1], n: n0), outward: outward)
            }
        }

        var top = FaceBuilder(name: "superior")
        grid(&top, y: T, skipping: [hc, bc], outward: up)
        collar(&top, center: hc, radius: rh, y: T, outward: up)
        collar(&top, center: bc, radius: rb, y: T, outward: up)

        var bottom = FaceBuilder(name: "inferior")
        grid(&bottom, y: 0, skipping: [hc], outward: -up)
        collar(&bottom, center: hc, radius: rh, y: 0, outward: -up)

        // Laterales: UV = (posición a lo largo del lado vista desde fuera, altura).
        var front = FaceBuilder(name: "lateral +z"), back = FaceBuilder(name: "lateral −z")
        for i in 0..<(xs.count - 1) {
            let x0 = xs[i], x1 = xs[i + 1]
            front.quad(Corner(p: [x0, 0, W / 2], uv: [x0 + L / 2, 0]), Corner(p: [x1, 0, W / 2], uv: [x1 + L / 2, 0]),
                       Corner(p: [x1, T, W / 2], uv: [x1 + L / 2, T]), Corner(p: [x0, T, W / 2], uv: [x0 + L / 2, T]),
                       outward: [0, 0, 1])
            back.quad(Corner(p: [x0, 0, -W / 2], uv: [L / 2 - x0, 0]), Corner(p: [x1, 0, -W / 2], uv: [L / 2 - x1, 0]),
                      Corner(p: [x1, T, -W / 2], uv: [L / 2 - x1, T]), Corner(p: [x0, T, -W / 2], uv: [L / 2 - x0, T]),
                      outward: [0, 0, -1])
        }
        var left = FaceBuilder(name: "extremo −x"), right = FaceBuilder(name: "extremo +x")
        for j in 0..<(zs.count - 1) {
            let z0 = zs[j], z1 = zs[j + 1]
            left.quad(Corner(p: [-L / 2, 0, z0], uv: [z0 + W / 2, 0]), Corner(p: [-L / 2, 0, z1], uv: [z1 + W / 2, 0]),
                      Corner(p: [-L / 2, T, z1], uv: [z1 + W / 2, T]), Corner(p: [-L / 2, T, z0], uv: [z0 + W / 2, T]),
                      outward: [-1, 0, 0])
            right.quad(Corner(p: [L / 2, 0, z0], uv: [W / 2 - z0, 0]), Corner(p: [L / 2, 0, z1], uv: [W / 2 - z1, 0]),
                       Corner(p: [L / 2, T, z1], uv: [W / 2 - z1, T]), Corner(p: [L / 2, T, z0], uv: [W / 2 - z0, T]),
                       outward: [1, 0, 0])
        }

        var hole = FaceBuilder(name: "agujero")
        wall(&hole, center: hc, radius: rh, from: 0, to: T, inward: true)
        var bossWall = FaceBuilder(name: "saliente")
        wall(&bossWall, center: bc, radius: rb, from: T, to: T + H, inward: false)
        var cap = FaceBuilder(name: "tapa del saliente")
        let capCenter = Corner(p: p(bc, T + H), uv: [rb, rb])
        for k in 0..<n {
            let c0 = circle(bc, rb, k) - bc, c1 = circle(bc, rb, k + 1) - bc
            cap.triangle(capCenter, Corner(p: p(bc + c0, T + H), uv: c0 + rb), Corner(p: p(bc + c1, T + H), uv: c1 + rb),
                         outward: up)
        }

        // Atlas: estantes de alto decreciente, con margen para que los mipmaps no mezclen caras.
        let builders = [top, bottom, front, back, left, right, hole, bossWall, cap]
        let padding = 16
        struct Placed { var builder: FaceBuilder; var uvMin: SIMD2<Double>; var origin: SIMD2<Int>; var size: SIMD2<Int> }
        var placed: [Placed] = builders.map { f in
            var lo = SIMD2<Double>(repeating: .infinity), hi = SIMD2<Double>(repeating: -.infinity)
            for c in f.corners { lo = simd_min(lo, c.uv); hi = simd_max(hi, c.uv) }
            let size = SIMD2(Int(((hi.x - lo.x) * density).rounded(.up)), Int(((hi.y - lo.y) * density).rounded(.up)))
            return Placed(builder: f, uvMin: lo, origin: .zero, size: size)
        }
        var cursor = SIMD2(padding, padding), rowHeight = 0
        for i in placed.indices.sorted(by: { placed[$0].size.y > placed[$1].size.y }) {
            if cursor.x + placed[i].size.x + padding > atlasSide {
                cursor = [padding, cursor.y + rowHeight + padding]
                rowHeight = 0
            }
            placed[i].origin = cursor
            cursor.x += placed[i].size.x + padding
            rowHeight = max(rowHeight, placed[i].size.y)
        }
        precondition(cursor.y + rowHeight + padding <= atlasSide, "las caras de la escuadra no caben en el atlas")

        var positions: [SIMD3<Float>] = [], uvs: [SIMD2<Float>] = [], normals: [SIMD3<Float>] = [], faces: [Surface.Face] = []
        for f in placed {
            let first = positions.count / 3
            for c in f.builder.corners {
                positions.append(SIMD3(Float(c.p.x / 1000), Float((c.p.y + bottomY) / 1000), Float(c.p.z / 1000)))
                let px = SIMD2<Double>(f.origin) + (c.uv - f.uvMin) * density
                uvs.append(SIMD2<Float>(px / Double(atlasSide)))
                normals.append(SIMD3<Float>(c.n ?? .zero))
            }
            faces.append(.init(name: f.builder.name, triangles: first..<(positions.count / 3), atlasOrigin: f.origin, atlasSize: f.size))
        }
        return Surface(positions: positions, uvs: uvs, normals: normals, indices: (0..<UInt32(positions.count)).map { $0 }, faces: faces,
                       atlasSide: atlasSide, pixelsPerMillimeter: density)
    }
}
