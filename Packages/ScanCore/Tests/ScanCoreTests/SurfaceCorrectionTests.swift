import Foundation
import simd
import Testing
@testable import ScanCore

@Suite("Corrección de superficie: desplazamiento, ajuste de rasgos y cotas")
struct SurfaceCorrectionTests {
    // MARK: - Mallas de prueba

    /// Caja subdividida en celdas de `cell`, con los vértices de las aristas compartidos.
    static func weldedGridBox(_ size: SIMD3<Double>, cell: Double = 2) -> TriangleMesh {
        MeshAnalyzer.welded(rawGridBox(size, cell: cell), tolerance: 1e-4)
    }

    /// Caja subdividida con los vértices repetidos en cada cara (como un STL sin indexar en las aristas).
    static func rawGridBox(_ size: SIMD3<Double>, cell: Double = 2) -> TriangleMesh {
        var rng = SystemRandomNumberGenerator() // sin ruido: no se usa de verdad
        return MeshDiagnosticsTests.gridBox(size: size, cell: cell, rng: &rng)
    }

    /// Ruido uniforme en [−amplitude, amplitude] por coordenada, reproducible.
    static func jittered(_ mesh: TriangleMesh, amplitude: Float, seed: UInt64) -> TriangleMesh {
        var rng = SplitMix(seed: seed)
        var m = mesh
        m.positions = m.positions.map { p in
            let x = Float(rng.unit() * 2 - 1), y = Float(rng.unit() * 2 - 1), z = Float(rng.unit() * 2 - 1)
            return p + amplitude * SIMD3(x, y, z)
        }
        return m
    }

    /// Icosaedro subdividido y proyectado a la esfera, normales hacia fuera.
    static func icosphere(radius: Float, subdivisions: Int) -> TriangleMesh {
        let t = Float((1 + 5.0.squareRoot()) / 2)
        var positions: [SIMD3<Float>] = [
            [-1, t, 0], [1, t, 0], [-1, -t, 0], [1, -t, 0], [0, -1, t], [0, 1, t],
            [0, -1, -t], [0, 1, -t], [t, 0, -1], [t, 0, 1], [-t, 0, -1], [-t, 0, 1],
        ].map { simd_normalize($0) }
        var faces: [SIMD3<UInt32>] = [
            [0, 11, 5], [0, 5, 1], [0, 1, 7], [0, 7, 10], [0, 10, 11], [1, 5, 9], [5, 11, 4], [11, 10, 2], [10, 7, 6], [7, 1, 8],
            [3, 9, 4], [3, 4, 2], [3, 2, 6], [3, 6, 8], [3, 8, 9], [4, 9, 5], [2, 4, 11], [6, 2, 10], [8, 6, 7], [9, 8, 1],
        ]
        for _ in 0..<subdivisions {
            var midpoints: [UInt64: UInt32] = [:]
            func midpoint(_ a: UInt32, _ b: UInt32) -> UInt32 {
                let key = MeshAnalyzer.key(a, b)
                if let m = midpoints[key] { return m }
                positions.append(simd_normalize((positions[Int(a)] + positions[Int(b)]) / 2))
                midpoints[key] = UInt32(positions.count - 1)
                return UInt32(positions.count - 1)
            }
            faces = faces.flatMap { f -> [SIMD3<UInt32>] in
                let ab = midpoint(f.x, f.y), bc = midpoint(f.y, f.z), ca = midpoint(f.z, f.x)
                return [[f.x, ab, ca], [f.y, bc, ab], [f.z, ca, bc], [ab, bc, ca]]
            }
        }
        return TriangleMesh(positions: positions.map { $0 * radius }, indices: faces.flatMap { [$0.x, $0.y, $0.z] })
    }

    /// Placa cuadrada de `side` × `side` × `thickness` centrada en el origen con un agujero pasante de eje z y radio
    /// `radius`. Las caras de arriba y abajo son una corona entre el círculo y el cuadrado (cada segmento del círculo
    /// mira a un punto del cuadrado en el mismo ángulo; las esquinas caen en segmentos). Cerrada y orientada hacia fuera.
    static func plateWithHole(side: Double = 40, thickness: Double = 6, radius: Double = 4, segments: Int = 64,
                              rings: Int = 6, layers: Int = 6) -> TriangleMesh {
        precondition(segments % 8 == 0)
        var positions: [SIMD3<Float>] = []
        var lookup: [SIMD3<Float>: UInt32] = [:]
        var indices: [UInt32] = []
        func vertex(_ q: SIMD2<Double>, _ z: Double) -> UInt32 {
            let p = SIMD3<Float>(Float(q.x), Float(q.y), Float(z))
            if let i = lookup[p] { return i }
            positions.append(p)
            lookup[p] = UInt32(positions.count - 1)
            return UInt32(positions.count - 1)
        }
        func quad(_ a: UInt32, _ b: UInt32, _ c: UInt32, _ d: UInt32) { indices += [a, b, c, a, c, d] }
        let h = side / 2, z0 = -thickness / 2
        let circle = (0..<segments).map { i -> SIMD2<Double> in
            let a = 2 * Double.pi * Double(i) / Double(segments)
            return radius * SIMD2(cos(a), sin(a))
        }
        let square = (0..<segments).map { i -> SIMD2<Double> in
            let a = 2 * Double.pi * Double(i) / Double(segments)
            let d = SIMD2(cos(a), sin(a))
            return abs(d.x) >= abs(d.y) ? SIMD2(d.x > 0 ? h : -h, d.y / abs(d.x) * h) : SIMD2(d.x / abs(d.y) * h, d.y > 0 ? h : -h)
        }
        func ring(_ i: Int, _ r: Int) -> SIMD2<Double> {
            r == 0 ? circle[i] : r == rings ? square[i] : circle[i] + (square[i] - circle[i]) * (Double(r) / Double(rings))
        }
        func level(_ l: Int) -> Double { l == layers ? thickness / 2 : z0 + thickness * Double(l) / Double(layers) }
        for i in 0..<segments {
            let j = (i + 1) % segments
            for r in 0..<rings {
                // Arriba (+z): radial × tangencial = +z. Abajo, al revés.
                quad(vertex(ring(i, r), level(layers)), vertex(ring(i, r + 1), level(layers)),
                     vertex(ring(j, r + 1), level(layers)), vertex(ring(j, r), level(layers)))
                quad(vertex(ring(i, r), level(0)), vertex(ring(j, r), level(0)),
                     vertex(ring(j, r + 1), level(0)), vertex(ring(i, r + 1), level(0)))
            }
            for l in 0..<layers {
                // Laterales hacia fuera (tangencial × z); pared del agujero hacia el eje (z × tangencial).
                quad(vertex(square[i], level(l)), vertex(square[j], level(l)),
                     vertex(square[j], level(l + 1)), vertex(square[i], level(l + 1)))
                quad(vertex(circle[i], level(l)), vertex(circle[i], level(l + 1)),
                     vertex(circle[j], level(l + 1)), vertex(circle[j], level(l)))
            }
        }
        return TriangleMesh(positions: positions, indices: indices)
    }

    /// Prisma triangular con un filo de `apexDegrees` (arista viva muy aguda), de base 2·halfWidth y alto `height`.
    static func knifePrism(apexDegrees: Double = 10, height: Float = 20, depth: Float = 10) -> TriangleMesh {
        let w = height * Float(tan(apexDegrees / 2 * .pi / 180)), d = depth / 2
        let p: [SIMD3<Float>] = [[-w, 0, -d], [w, 0, -d], [0, height, -d], [-w, 0, d], [w, 0, d], [0, height, d]]
        let i: [UInt32] = [0, 2, 1, 3, 4, 5, 0, 1, 4, 0, 4, 3, 1, 2, 5, 1, 5, 4, 2, 0, 3, 2, 3, 5]
        return TriangleMesh(positions: p, indices: i)
    }

    static func signedVolume(_ mesh: TriangleMesh) -> Double { MeshRepairTests.signedVolume(mesh) }

    static func distanceToZAxis(_ p: SIMD3<Float>) -> Double { Double(simd_length(SIMD2(p.x, p.y))) }

    /// Etiqueta de cada vértice si todos sus triángulos tienen la misma; −1 si se mezclan o no tienen rasgo.
    static func interiorLabels(_ mesh: TriangleMesh, _ labels: [Int32]) -> [Int32] {
        var label = [Int32](repeating: -2, count: mesh.positions.count)
        for t in 0..<mesh.triangleCount {
            for k in 0..<3 {
                let v = Int(mesh.indices[3 * t + k])
                if label[v] == -2 { label[v] = labels[t] } else if label[v] != labels[t] { label[v] = -1 }
            }
        }
        return label.map { $0 == -2 ? -1 : $0 }
    }

    // MARK: - SurfaceOffset

    @Test func cubeShrinksByTwiceTheDistanceAndStaysFlat() {
        let (out, report) = SurfaceOffset.apply(TestSupport.cube(side: 20), distance: -0.3)
        let b = out.bounds
        for k in 0..<3 { #expect(abs(Double(b.max[k] - b.min[k]) - 19.4) < 0.01) }
        // Las 8 esquinas siguen siendo esquinas: cada coordenada vale ±9,7, así que cada cara sigue plana.
        for p in out.positions { for k in 0..<3 { #expect(abs(abs(Double(p[k])) - 9.7) < 1e-4) } }
        #expect(abs((report.volumeBefore ?? 0) - 8000) < 1e-2)
        #expect(abs((report.volumeAfter ?? 0) - pow(19.4, 3)) < 0.05)
        #expect(abs(Self.signedVolume(out) - pow(19.4, 3)) < 0.05)
        #expect(report.movedVertices == 8 && report.cappedVertices == 0 && report.skippedBoundaryVertices == 0)
        #expect(!report.orientationInverted)
        #expect(abs(report.maxDisplacement - 0.3 * 3.0.squareRoot()) < 1e-4)
        #expect(out.indices == TestSupport.cube(side: 20).indices)
    }

    @Test func positiveDistanceGrowsTheCube() {
        let (out, report) = SurfaceOffset.apply(TestSupport.cube(side: 20), distance: 0.5)
        let b = out.bounds
        for k in 0..<3 { #expect(abs(Double(b.max[k] - b.min[k]) - 21) < 0.01) }
        #expect(abs((report.volumeAfter ?? 0) - 9261) < 0.05)
    }

    @Test(arguments: [false, true])
    func denseCubeFacesStayFlat(welded: Bool) {
        let input = welded ? Self.weldedGridBox([20, 20, 20]) : Self.rawGridBox([20, 20, 20])
        let (out, report) = SurfaceOffset.apply(input, distance: -0.3)
        let b = out.bounds
        for k in 0..<3 { #expect(abs(Double(b.max[k] - b.min[k]) - 19.4) < 0.01) }
        // Todo vértice queda sobre la superficie del cubo de 19,4: su mayor coordenada vale 9,7 y ninguna pasa de ahí.
        var worst = 0.0
        for p in out.positions {
            let m = Double(simd_reduce_max(simd_abs(p)))
            worst = max(worst, abs(m - 9.7))
        }
        #expect(worst < 1e-4)
        #expect(report.cappedVertices == 0)
        #expect(report.movedVertices == input.positions.count)
        // Las copias de un mismo vértice se mueven igual: no se abren grietas en las aristas.
        let analysis = MeshAnalyzer.analyze(out)
        #expect(analysis.isWatertight)
        #expect(abs((analysis.volume ?? 0) - pow(19.4, 3)) < 0.05)
        #expect(abs((report.volumeAfter ?? 0) - pow(19.4, 3)) < 0.05)
    }

    @Test func icosphereRadiusShrinks() {
        let sphere = Self.icosphere(radius: 10, subdivisions: 4)
        #expect(Self.signedVolume(sphere) > 0)
        let (out, report) = SurfaceOffset.apply(sphere, distance: -0.3)
        for p in out.positions { #expect(abs(Double(simd_length(p)) - 9.7) < 0.02) }
        #expect(report.cappedVertices == 0 && report.movedVertices == sphere.positions.count)
        #expect(report.volumeAfter != nil && report.volumeAfter! < report.volumeBefore!)
    }

    @Test func uvSphereRadiusShrinks() {
        let sphere = MeshAnalyzer.welded(TestSupport.sphere(radius: 10, segments: 48, rings: 24), tolerance: 1e-4)
        let (out, report) = SurfaceOffset.apply(sphere, distance: -0.3)
        var worst = 0.0
        for p in out.positions { worst = max(worst, abs(Double(simd_length(p)) - 9.7)) }
        #expect(worst < 0.02)
        #expect(report.cappedVertices == 0)
        #expect(report.volumeAfter != nil)
    }

    @Test func plateHoleGrowsAndOutsideShrinks() {
        let plate = Self.plateWithHole()
        #expect(MeshAnalyzer.analyze(plate).isWatertight)
        #expect(Self.signedVolume(plate) > 0)
        let (out, report) = SurfaceOffset.apply(plate, distance: -0.3)
        let b = out.bounds
        #expect(abs(Double(b.max.x - b.min.x) - 39.4) < 0.01)
        #expect(abs(Double(b.max.y - b.min.y) - 39.4) < 0.01)
        #expect(abs(Double(b.max.z - b.min.z) - 5.4) < 0.01)
        var holeVertices = 0
        for (p, q) in zip(plate.positions, out.positions) where abs(Self.distanceToZAxis(p) - 4) < 1e-4 {
            holeVertices += 1
            #expect(abs(Self.distanceToZAxis(q) - 4.3) < 1e-3)
            // El canto de la boca baja con la cara (inglete entre pared y cara), los de dentro no se mueven en z.
            #expect(abs(abs(Double(q.z)) - (abs(Double(p.z)) == 3 ? 2.7 : abs(Double(p.z)))) < 1e-4)
        }
        #expect(holeVertices == 64 * 7)
        // Las caras de arriba y abajo siguen planas.
        for (p, q) in zip(plate.positions, out.positions) where abs(Double(p.z)) == 3 {
            #expect(abs(abs(Double(q.z)) - 2.7) < 1e-4)
        }
        #expect(report.cappedVertices == 0 && report.skippedBoundaryVertices == 0)
        #expect((report.volumeAfter ?? .infinity) < (report.volumeBefore ?? 0))
    }

    @Test func insideOutClosedMeshIsStillShrunk() {
        let cube = MeshRepairTests.flipping(TestSupport.cube(side: 20), Array(0..<12))
        let (out, report) = SurfaceOffset.apply(cube, distance: -0.3)
        #expect(report.orientationInverted)
        let b = out.bounds
        #expect(abs(Double(b.max.x - b.min.x) - 19.4) < 0.01)
    }

    @Test func openBoundaryVerticesAreReportedAndMoved() {
        let open = MeshRepairTests.removing(TestSupport.cube(side: 20)) { $0.z > 9.9 }
        let (out, report) = SurfaceOffset.apply(open, distance: -0.3)
        #expect(report.skippedBoundaryVertices == 4)
        #expect(report.volumeBefore == nil && report.volumeAfter == nil)
        #expect(report.movedVertices == 8)
        // Los del borde solo tienen dos caras laterales: se mueven en x e y, no en z.
        for (p, q) in zip(open.positions, out.positions) where p.z > 9.9 {
            #expect(abs(q.z - 10) < 1e-5 && abs(abs(q.x) - 9.7) < 1e-4 && abs(abs(q.y) - 9.7) < 1e-4)
        }
        var options = SurfaceOffset.Options()
        options.moveBoundaryVertices = false
        let (kept, keptReport) = SurfaceOffset.apply(open, distance: -0.3, options: options)
        #expect(keptReport.skippedBoundaryVertices == 4 && keptReport.movedVertices == 4)
        for (p, q) in zip(open.positions, kept.positions) where p.z > 9.9 { #expect(p == q) }
    }

    @Test func knifeEdgeMitreIsCapped() {
        // Filo de 20°: el inglete pediría 0,3 / sen 10° = 1,7 mm; se queda en 3 × 0,3.
        let prism = Self.knifePrism(apexDegrees: 20)
        #expect(Self.signedVolume(prism) > 0)
        let (out, report) = SurfaceOffset.apply(prism, distance: -0.3)
        #expect(report.cappedVertices == 2)
        #expect(abs(report.maxDisplacement - 0.9) < 1e-9)
        for (p, q) in zip(prism.positions, out.positions) { #expect(Double(simd_distance(p, q)) <= 0.9 + 1e-5) }
        // Filo de 6°: las caras apenas fijan la dirección del filo y el vértice sigue su normal.
        let (sharp, sharpReport) = SurfaceOffset.apply(Self.knifePrism(apexDegrees: 6), distance: -0.3)
        #expect(sharpReport.maxDisplacement <= 0.9 + 1e-9)
        #expect(sharp.positions.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite })
    }

    @Test func noisyDenseBoxFacesMoveByTheDistance() {
        // Celdas de 0,5 mm con ±0,08 de ruido: las normales de los triángulos bailan bastante más que en un escaneo real.
        let clean = Self.weldedGridBox([20, 20, 20], cell: 0.5)
        let box = Self.jittered(clean, amplitude: 0.08, seed: 5)
        let (out, report) = SurfaceOffset.apply(box, distance: -0.3)
        var shifts: [Double] = []
        for v in clean.positions.indices {
            let c = clean.positions[v]
            for k in 0..<3 where abs(abs(c[k]) - 10) < 1e-4 && abs(c[(k + 1) % 3]) < 9 && abs(c[(k + 2) % 3]) < 9 {
                let d = out.positions[v] - box.positions[v]
                shifts.append(Double(c[k] > 0 ? d[k] : -d[k]))
                #expect(Double(simd_length(d)) < 0.5)
            }
        }
        let mean = shifts.reduce(0, +) / Double(shifts.count)
        #expect(shifts.count > 6000)
        #expect(abs(mean + 0.3) < 0.005)
        #expect(shifts.allSatisfy { $0 < -0.25 && $0 > -0.35 })
        #expect(report.cappedVertices == 0)
    }

    @Test func offsetIsDeterministicAndKeepsTopology() {
        let plate = Self.jittered(Self.plateWithHole(), amplitude: 0.05, seed: 3)
        let a = SurfaceOffset.apply(plate, distance: -0.3), b = SurfaceOffset.apply(plate, distance: -0.3)
        #expect(a.mesh.positions == b.mesh.positions && a.report == b.report)
        #expect(a.mesh.indices == plate.indices && a.mesh.positions.count == plate.positions.count)
    }

    @Test func symmetricEigenDecomposes() {
        var rng = SplitMix(seed: 9)
        for _ in 0..<200 {
            let a = SIMD3(rng.unit(), rng.unit(), rng.unit()) - 0.5, b = SIMD3(rng.unit(), rng.unit(), rng.unit()) - 0.5
            let m = simd_double3x3(columns: (a * a.x + b * b.x, a * a.y + b * b.y, a * a.z + b * b.z))
                + simd_double3x3(diagonal: [rng.unit() * 0.01, 0, 0])
            let (values, vectors) = SurfaceOffset.symmetricEigen(m)
            for i in 0..<3 {
                #expect(simd_length(m * vectors[i] - values[i] * vectors[i]) < 1e-10)
                #expect(abs(simd_length(vectors[i]) - 1) < 1e-10)
            }
        }
    }

    @Test func zeroDistanceLeavesMeshUntouched() {
        let cube = TestSupport.cube(side: 20)
        let (out, report) = SurfaceOffset.apply(cube, distance: 0)
        #expect(out.positions == cube.positions && report.movedVertices == 0)
        #expect(report.volumeBefore == report.volumeAfter)
    }

    @Test func featuresFollowTheOffset() {
        let features = MeshFeatures(
            planes: [MeshFeatures.Plane(id: "P1", normal: Vector3(x: 0, y: 0, z: 1), offset: 3, centroid: Vector3(x: 0, y: 0, z: 3),
                                        area: 100, flatnessRMS: 0.01, triangleCount: 50)],
            cylinders: [MeshFeatures.Cylinder(id: "C1", axis: Vector3(x: 0, y: 0, z: 1), center: .init(x: 0, y: 0, z: 0), radius: 3.7,
                                              length: 6, arcCoverage: 1, isHole: true, residualRMS: 0.01, area: 140, triangleCount: 90),
                        MeshFeatures.Cylinder(id: "C2", axis: Vector3(x: 0, y: 0, z: 1), center: .init(x: 10, y: 0, z: 0), radius: 5,
                                              length: 6, arcCoverage: 1, isHole: false, residualRMS: 0.01, area: 190, triangleCount: 90)])
        let shifted = features.offset(by: -0.3)
        #expect(abs(shifted.planes[0].offset - 2.7) < 1e-12 && abs(shifted.planes[0].centroid.z - 2.7) < 1e-12)
        #expect(abs(shifted.cylinders[0].radius - 4.0) < 1e-12)
        #expect(abs(shifted.cylinders[1].radius - 4.7) < 1e-12)
        #expect(shifted.cylinders.map(\.id) == ["C1", "C2"])
        let scaled = features.scaled(by: 2, about: .zero)
        #expect(abs(scaled.planes[0].offset - 6) < 1e-12 && abs(scaled.cylinders[1].center.x - 20) < 1e-12)
    }

    // MARK: - FeatureSnap

    @Test func snapFlattensNoisyBoxWithoutMovingBorders() {
        let box = Self.jittered(Self.weldedGridBox([40, 30, 20]), amplitude: 0.08, seed: 7)
        let (features, labels) = FeatureExtractor.extractLabeled(box)
        #expect(features.planes.count == 6)
        let (out, report) = FeatureSnap.apply(box, features: features, labels: labels)
        let owner = Self.interiorLabels(box, labels)
        var sums = [(before: Double, after: Double, count: Int)](repeating: (0, 0, 0), count: features.planes.count)
        var borders = 0
        for v in box.positions.indices {
            let l = Int(owner[v])
            guard l >= 0, l < features.planes.count else {
                borders += 1
                #expect(out.positions[v] == box.positions[v])
                continue
            }
            let plane = features.planes[l]
            let before = simd_dot(plane.normal.simd, SIMD3<Double>(box.positions[v])) - plane.offset
            let after = simd_dot(plane.normal.simd, SIMD3<Double>(out.positions[v])) - plane.offset
            sums[l].before += before * before
            sums[l].after += after * after
            sums[l].count += 1
        }
        #expect(borders > 0)
        for (i, s) in sums.enumerated() {
            #expect(s.count > 50)
            let before = (s.before / Double(s.count)).squareRoot(), after = (s.after / Double(s.count)).squareRoot()
            #expect(before > 0.03, "\(features.planes[i].id) antes \(before)")
            #expect(after < 0.01, "\(features.planes[i].id) después \(after)")
        }
        #expect(report.changes.count == 6 && report.changes.allSatisfy { $0.kind == "plane" })
        #expect(report.skippedVertices == 0 && report.revertedVertices == 0)
        #expect(report.movedVertices == sums.reduce(0) { $0 + $1.count })
        #expect(report.maxDisplacement < 0.15)
        for c in report.changes { #expect(c.rmsAfter < 1e-4 && c.rmsBefore > 0.03 && c.radiusBefore == nil) }
        #expect(out.indices == box.indices)
    }

    /// Placa con agujero de Ø7,4 y ruido, para llevarlo a un diámetro medido.
    static func noisyHolePlate() -> (mesh: TriangleMesh, features: MeshFeatures, labels: [Int32], hole: MeshFeatures.Cylinder) {
        let plate = Self.jittered(Self.plateWithHole(radius: 3.7, segments: 48, layers: 4), amplitude: 0.03, seed: 11)
        let (features, labels) = FeatureExtractor.extractLabeled(plate)
        let hole = features.cylinders.first { $0.isHole }!
        return (plate, features, labels, hole)
    }

    @Test func snapRoundsHoleToRequestedDiameter() throws {
        let (plate, features, labels, hole) = Self.noisyHolePlate()
        #expect(abs(hole.diameter - 7.4) < 0.05)
        let (out, report) = FeatureSnap.apply(plate, features: features, labels: labels, diameterTargets: [hole.id: 8])
        let change = try #require(report.changes.first { $0.id == hole.id })
        #expect(change.kind == "cylinder" && change.targetRadius == 4 && change.note == nil)
        #expect(abs((change.radiusAfter ?? 0) - 4) < 1e-4)
        #expect(abs((change.radiusBefore ?? 0) - 3.7) < 0.03)
        #expect(change.skippedVertices == 0 && change.rmsAfter < 1e-4)
        #expect(change.displacementLimit == 0.5)
        // Todos los vértices del agujero (también los de las dos bocas) quedan a 4 mm del eje ajustado.
        let owner = Self.interiorLabels(plate, labels)
        let index = Int32(features.planes.count + features.cylinders.firstIndex { $0.id == hole.id }!)
        var wall = 0, rims = 0
        for v in plate.positions.indices where Self.distanceToZAxis(plate.positions[v]) < 3.9 {
            let r = FeatureSnap.radialPart(SIMD3<Double>(out.positions[v]), hole).length
            if owner[v] == index {
                wall += 1
                #expect(abs(r - 4) < 1e-4)
                #expect(abs(Self.distanceToZAxis(out.positions[v]) - 4) < 0.05)
            } else if abs(r - 4) < 1e-4 {
                rims += 1
                // La boca se movió dentro de su cara: no cambia de altura.
                #expect(abs(out.positions[v].z - plate.positions[v].z) < 2e-3)
            }
        }
        #expect(wall >= 48 * 3)
        #expect(rims >= 48)
    }

    @Test func farDiameterTargetWidensLimitForThatCylinderOnly() throws {
        let (plate, features, labels, hole) = Self.noisyHolePlate()
        let (_, report) = FeatureSnap.apply(plate, features: features, labels: labels, diameterTargets: [hole.id: 9, "C99": 5])
        let change = try #require(report.changes.first { $0.id == hole.id })
        #expect(abs(change.displacementLimit - (4.5 - hole.radius + 0.1)) < 1e-9)
        #expect(change.note?.contains("9,00 mm") == true)
        #expect(change.skippedVertices == 0 && abs((change.radiusAfter ?? 0) - 4.5) < 1e-4)
        #expect(report.notes.contains { $0.contains("C99") })
        for c in report.changes where c.kind == "plane" { #expect(c.displacementLimit == 0.5) }
    }

    @Test func snapRespectsMaxDisplacement() throws {
        let (plate, features, labels, hole) = Self.noisyHolePlate()
        var options = FeatureSnap.Options()
        options.flattenPlanes = false
        options.maxDisplacement = 0.01
        let (out, report) = FeatureSnap.apply(plate, features: features, labels: labels, options: options)
        let change = try #require(report.changes.first { $0.id == hole.id })
        #expect(change.skippedVertices > 0)
        #expect(report.maxDisplacement <= 0.01)
        for (p, q) in zip(plate.positions, out.positions) { #expect(Double(simd_distance(p, q)) <= 0.01 + 1e-6) }
        #expect(report.changes.allSatisfy { $0.kind == "cylinder" })
    }

    /// Placa limpia con etiquetas puestas a mano: P1 arriba, P2 abajo, C1 el agujero; los laterales sin rasgo.
    static func labelledPlate(radius: Double, rings: Int) -> (mesh: TriangleMesh, features: MeshFeatures, labels: [Int32]) {
        let plate = Self.plateWithHole(radius: radius, segments: 48, rings: rings, layers: 4)
        var labels = [Int32](repeating: -1, count: plate.triangleCount)
        for t in 0..<plate.triangleCount {
            let (a, b, c) = plate.triangle(t)
            let n = simd_normalize(simd_cross(b - a, c - a)), centroid = (a + b + c) / 3
            if abs(n.z) > 0.9 { labels[t] = centroid.z > 0 ? 0 : 1 } else if Self.distanceToZAxis(centroid) < radius + 0.1 { labels[t] = 2 }
        }
        let features = MeshFeatures(
            planes: [Self.plane("P1", normal: [0, 0, 1], at: [10, 10, 3]), Self.plane("P2", normal: [0, 0, -1], at: [10, 10, -3])],
            cylinders: [MeshFeatures.Cylinder(id: "C1", axis: Vector3(x: 0, y: 0, z: 1), center: Vector3(x: 0, y: 0, z: 0),
                                              radius: radius, length: 6, arcCoverage: 1, isHole: true, residualRMS: 0, area: 140,
                                              triangleCount: 48 * 8)])
        return (plate, features, labels)
    }

    @Test func rimMovesThatWouldFlipTrianglesAreUndone() {
        // Corona muy fina junto al agujero (primer anillo a ~0,27 mm) y un Ø pedido 1 mm mayor: la boca no cabe.
        let (plate, features, labels) = Self.labelledPlate(radius: 3.7, rings: 60)
        let (out, report) = FeatureSnap.apply(plate, features: features, labels: labels, diameterTargets: ["C1": 8.4])
        #expect(report.revertedVertices > 0 && !report.notes.isEmpty)
        for t in 0..<plate.triangleCount {
            #expect(simd_dot(MeshRepairTests.areaNormal(out, t), MeshRepairTests.areaNormal(plate, t)) > 0)
        }
        // La pared sí llega al diámetro pedido; la boca se queda en el viejo.
        for (p, q) in zip(plate.positions, out.positions) where Self.distanceToZAxis(p) < 3.8 {
            let expected = abs(p.z) == 3 ? 3.7 : 4.2
            #expect(abs(Self.distanceToZAxis(q) - expected) < 1e-4)
        }
        #expect(MeshAnalyzer.analyze(out).isWatertight)
    }

    @Test func rimsFollowTheHoleUnlessDisabled() {
        let (plate, features, labels) = Self.labelledPlate(radius: 3.7, rings: 6)
        let (out, report) = FeatureSnap.apply(plate, features: features, labels: labels, diameterTargets: ["C1": 8])
        #expect(report.revertedVertices == 0)
        for (p, q) in zip(plate.positions, out.positions) where Self.distanceToZAxis(p) < 3.8 {
            #expect(abs(Self.distanceToZAxis(q) - 4) < 1e-4 && q.z == p.z)
        }
        var options = FeatureSnap.Options()
        options.moveCylinderRims = false
        let (kept, _) = FeatureSnap.apply(plate, features: features, labels: labels, diameterTargets: ["C1": 8], options: options)
        for (p, q) in zip(plate.positions, kept.positions) where Self.distanceToZAxis(p) < 3.8 {
            #expect(abs(Self.distanceToZAxis(q) - (abs(p.z) == 3 ? 3.7 : 4)) < 1e-4)
        }
    }

    @Test func mismatchedLabelsChangeNothing() {
        let box = Self.weldedGridBox([20, 20, 20])
        let (features, labels) = FeatureExtractor.extractLabeled(box)
        let (out, report) = FeatureSnap.apply(box, features: features, labels: Array(labels.dropLast()))
        #expect(out.positions == box.positions && report.changes.isEmpty && !report.notes.isEmpty)
    }

    @Test func snapAfterOffsetUsesShiftedFeatures() throws {
        // Flujo previsto: rasgos de la malla escaneada → quitar el hinchado → mismos rasgos desplazados → ajustar.
        let (plate, features, labels, hole) = Self.noisyHolePlate()
        let shrunk = SurfaceOffset.apply(plate, distance: -0.3).mesh
        let shifted = features.offset(by: -0.3)
        let (_, report) = FeatureSnap.apply(shrunk, features: shifted, labels: labels, diameterTargets: [hole.id: 8])
        let change = try #require(report.changes.first { $0.id == hole.id })
        #expect(abs((change.radiusBefore ?? 0) - 4.0) < 0.03)
        #expect(abs((change.radiusAfter ?? 0) - 4.0) < 1e-4)
        #expect(change.skippedVertices == 0 && change.maxDisplacement < 0.15)
    }

    // MARK: - DimensionFit

    static let truth = (scale: 1.004, offset: 0.32)

    static func observation(_ id: String, nominal: Double, sign: Double) -> DimensionFit.Observation {
        DimensionFit.Observation(id: id, measured: truth.scale * nominal + sign * truth.offset, nominal: nominal, surfaceSign: sign)
    }

    @Test func recoversScaleAndOffset() throws {
        let obs = [Self.observation("largo", nominal: 50, sign: 2), Self.observation("ancho", nominal: 30, sign: 2),
                   Self.observation("agujero", nominal: 8, sign: -2), Self.observation("entre centros", nominal: 40, sign: 0)]
        let fit = try #require(DimensionFit.solve(obs))
        #expect(abs(fit.scale - 1.004) < 1e-3)
        #expect(abs(fit.offset - 0.32) < 0.02)
        #expect(fit.scaleConstrained && fit.offsetConstrained)
        #expect(fit.residualsAfter.allSatisfy { abs($0) < 0.02 })
        #expect(fit.rmsAfter < 0.01 && fit.rmsBefore > 0.3)
        #expect(fit.residualsBefore.count == 4 && fit.observationIDs == obs.map(\.id))
        #expect(abs(fit.residualsBefore[2] - (1.004 * 8 - 0.64 - 8)) < 1e-12)
        // Las medidas corregidas vuelven a las nominales.
        for o in obs {
            #expect(abs(DimensionFit.corrected(o.measured, surfaceSign: o.surfaceSign, fit: fit) - o.nominal) < 0.02)
        }
    }

    @Test func singleExternalObservationMovesOnlyTheOffset() throws {
        let fit = try #require(DimensionFit.solve([Self.observation("largo", nominal: 50, sign: 2)]))
        // Una ecuación y dos incógnitas: el prior de escala (estrecho) manda y el exceso se atribuye a δ.
        #expect(!fit.scaleConstrained)
        #expect(fit.offsetConstrained)
        #expect(abs(fit.scaleSigma - 0.003) < 0.0002)
        #expect(fit.offsetSigma < 0.25)
        #expect(fit.offset > 0.2)
        #expect(abs(fit.residualsAfter[0]) < 0.01)
    }

    @Test func centreDistanceSaysNothingAboutOffset() throws {
        let fit = try #require(DimensionFit.solve([Self.observation("entre centros", nominal: 40, sign: 0)]))
        #expect(!fit.offsetConstrained)
        #expect(abs(fit.offsetSigma - 0.5) < 1e-9 && fit.offset == 0)
        #expect(fit.scaleConstrained)
        #expect(abs(fit.scale - 1.004) < 0.001)
    }

    @Test func noObservationsGiveNoFit() {
        #expect(DimensionFit.solve([]) == nil)
        #expect(DimensionFit.solve([DimensionFit.Observation(id: "x", measured: .nan, nominal: 10, surfaceSign: 2)]) == nil)
    }

    @Test func applyUndoesInflationAndScale() throws {
        let fit = try #require(DimensionFit.solve([
            Self.observation("x", nominal: 20, sign: 2), Self.observation("diag", nominal: 60, sign: 0),
            Self.observation("y", nominal: 40, sign: 2), Self.observation("agujero", nominal: 6, sign: -2),
        ], scalePrior: .init(mean: 1, sigma: 0.01)))
        // Cubo de 20 mm escaneado: escalado e hinchado.
        let side = Float(1.004 * 20 + 2 * 0.32)
        let scanned = TestSupport.cube(side: side)
        let corrected = DimensionFit.apply(scanned, fit: fit, center: .zero)
        let b = corrected.bounds
        for k in 0..<3 { #expect(abs(Double(b.max[k] - b.min[k]) - 20) < 0.02) }
    }

    // MARK: - Signo de superficie

    static func result(_ kind: KnownDimension.Kind, _ ids: [String]) -> KnownDimensionResult {
        KnownDimensionResult(id: "d", name: "d", kind: kind, nominalMillimeters: 10, toleranceMillimeters: 0.2, measuredMillimeters: 10.5,
                             deviationMillimeters: 0.5, status: .outOfTolerance, featureIDs: ids, note: nil)
    }

    static func plane(_ id: String, normal: SIMD3<Double>, at c: SIMD3<Double>) -> MeshFeatures.Plane {
        MeshFeatures.Plane(id: id, normal: Vector3(x: normal.x, y: normal.y, z: normal.z), offset: simd_dot(normal, c),
                           centroid: Vector3(x: c.x, y: c.y, z: c.z), area: 100, flatnessRMS: 0.01, triangleCount: 50)
    }

    static func cylinder(_ id: String, hole: Bool) -> MeshFeatures.Cylinder {
        MeshFeatures.Cylinder(id: id, axis: Vector3(x: 0, y: 0, z: 1), center: Vector3(x: 0, y: 0, z: 0), radius: 4, length: 6,
                              arcCoverage: 1, isHole: hole, residualRMS: 0.01, area: 150, triangleCount: 90)
    }

    @Test func surfaceSigns() {
        let features = MeshFeatures(
            planes: [Self.plane("P1", normal: [0, 0, 1], at: [0, 0, 3]), Self.plane("P2", normal: [0, 0, -1], at: [0, 0, -3]),
                     // Ranura: dos paredes que se miran.
                     Self.plane("P3", normal: [1, 0, 0], at: [-2, 0, 0]), Self.plane("P4", normal: [-1, 0, 0], at: [2, 0, 0]),
                     // Escalón: las dos normales en el mismo sentido.
                     Self.plane("P5", normal: [0, 0, 1], at: [5, 0, 1])],
            cylinders: [Self.cylinder("C1", hole: true), Self.cylinder("C2", hole: false)])
        #expect(DimensionFit.surfaceSign(for: Self.result(.overall, []), features: features) == 2)
        #expect(DimensionFit.surfaceSign(for: Self.result(.distance, []), features: features) == 0)
        #expect(DimensionFit.surfaceSign(for: Self.result(.diameter, ["C1"]), features: features) == -2)
        #expect(DimensionFit.surfaceSign(for: Self.result(.diameter, ["C2"]), features: features) == 2)
        #expect(DimensionFit.surfaceSign(for: Self.result(.diameter, ["C7"]), features: features) == 0)
        #expect(DimensionFit.surfaceSign(for: Self.result(.thickness, ["P1", "P2"]), features: features) == 2)
        #expect(DimensionFit.surfaceSign(for: Self.result(.thickness, ["P2", "P1"]), features: features) == 2)
        #expect(DimensionFit.surfaceSign(for: Self.result(.thickness, ["P3", "P4"]), features: features) == -2)
        #expect(DimensionFit.surfaceSign(for: Self.result(.thickness, ["P1", "P5"]), features: features) == 0)
        #expect(DimensionFit.surfaceSign(for: Self.result(.thickness, ["P1"]), features: features) == 0)

        let obs = DimensionFit.observation(for: Self.result(.diameter, ["C1"]), features: features)
        #expect(obs == DimensionFit.Observation(id: "d", measured: 10.5, nominal: 10, sigma: 0.05, surfaceSign: -2))
        var unresolved = Self.result(.diameter, [])
        unresolved.measuredMillimeters = nil
        #expect(DimensionFit.observation(for: unresolved, features: features) == nil)
    }

    // MARK: - Rendimiento

    /// 2 M de triángulos. Solo con `SCANIT_PERF=1` (y en release: `swift test -c release -Xswiftc -enable-testing`).
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SCANIT_PERF"] != nil))
    func twoMillionTrianglesInSeconds() {
        // Con ruido: muchos vértices con varias «superficies» y el sistema 3×3 completo.
        let sphere = Self.jittered(TestSupport.sphere(radius: 50, segments: 1000, rings: 1000), amplitude: 0.05, seed: 1)
        #expect(sphere.triangleCount == 2_000_000)
        let clock = ContinuousClock()
        var offset: (mesh: TriangleMesh, report: SurfaceOffset.Report)?
        let t1 = clock.measure { offset = SurfaceOffset.apply(sphere, distance: -0.3) }
        var labels = [Int32](repeating: -1, count: sphere.triangleCount)
        for t in 0..<(sphere.triangleCount / 2) { labels[t] = 0 }
        let features = MeshFeatures(planes: [], cylinders: [MeshFeatures.Cylinder(
            id: "C1", axis: Vector3(x: 0, y: 1, z: 0), center: Vector3(x: 0, y: 0, z: 0), radius: 50, length: 100, arcCoverage: 1,
            isHole: false, residualRMS: 0, area: 0, triangleCount: sphere.triangleCount / 2)])
        var snap: (mesh: TriangleMesh, report: FeatureSnap.Report)?
        let t2 = clock.measure { snap = FeatureSnap.apply(sphere, features: features, labels: labels) }
        print("SurfaceOffset 2M: \(t1), FeatureSnap 2M: \(t2), movidos \(offset!.report.movedVertices), \(snap!.report.movedVertices)")
        #expect(t1 < .seconds(10) && t2 < .seconds(10))
    }
}
