import Foundation
import simd
import Testing
@testable import ScanCore

@Suite("Mesh repair and thin walls")
struct MeshRepairTests {
    // MARK: - Test meshes

    /// 12-triangle box with normals outward.
    static func box(_ size: SIMD3<Float>, at center: SIMD3<Float> = .zero) -> TriangleMesh {
        var m = TestSupport.cube(side: 1)
        m.positions = m.positions.map { $0 * size + center }
        return m
    }

    /// Subdivided box (each face with its own vertices: the edges have to be welded).
    static func gridBox(_ size: SIMD3<Double>, cell: Double = 2) -> TriangleMesh {
        var rng = SystemRandomNumberGenerator()
        return MeshDiagnosticsTests.gridBox(size: size, cell: cell, rng: &rng)
    }

    /// Deterministic noise that depends only on position: duplicated vertices move the same way and stay weldable.
    static func perturbed(_ mesh: TriangleMesh, amplitude: Float) -> TriangleMesh {
        var m = mesh
        m.positions = m.positions.map { p in
            let h = SIMD3<Float>(sin(simd_dot(p, [12.9898, 78.233, 37.719])), sin(simd_dot(p, [39.346, 11.135, 83.155])),
                                 sin(simd_dot(p, [73.156, 52.235, 9.151])))
            return p + amplitude * h
        }
        return m
    }

    /// Removes the triangles whose centroid satisfies `predicate`.
    static func removing(_ mesh: TriangleMesh, where predicate: (SIMD3<Float>) -> Bool) -> TriangleMesh {
        var m = mesh
        m.indices = []
        for t in 0..<mesh.triangleCount {
            let (a, b, c) = mesh.triangle(t)
            if !predicate((a + b + c) / 3) { m.indices += mesh.indices[(3 * t)..<(3 * t + 3)] }
        }
        return m
    }

    static func flipping(_ mesh: TriangleMesh, _ triangles: [Int]) -> TriangleMesh {
        var m = mesh
        for t in triangles { m.indices.swapAt(3 * t + 1, 3 * t + 2) }
        return m
    }

    static func signedVolume(_ mesh: TriangleMesh) -> Double {
        (0..<mesh.triangleCount).reduce(0.0) { sum, t in
            let (a, b, c) = mesh.triangle(t)
            return sum + simd_dot(SIMD3<Double>(a), simd_cross(SIMD3<Double>(b), SIMD3<Double>(c))) / 6
        }
    }

    /// Normal (unnormalized: 2 × area) of the triangle.
    static func areaNormal(_ mesh: TriangleMesh, _ t: Int) -> SIMD3<Double> {
        let (a, b, c) = mesh.triangle(t)
        return simd_cross(SIMD3<Double>(b - a), SIMD3<Double>(c - a))
    }

    // MARK: - Holes

    @Test func fillsMissingCubeFaceAndClosesIt() {
        let open = Self.removing(Self.box([5, 5, 5])) { $0.z > 2.4 }
        #expect(open.triangleCount == 10)
        let r = MeshRepair.repair(open)

        #expect(r.report.filledHoles.count == 1)
        #expect(r.report.holesLeft.isEmpty)
        #expect(r.report.isWatertight)
        #expect(abs((r.report.volumeAfter ?? 0) - 125) < 1e-3)
        #expect(r.report.volumeBefore == nil)
        #expect(abs(Self.signedVolume(r.mesh) - 125) < 1e-3)
        let hole = r.report.filledHoles[0]
        #expect(hole.edgeCount == 4 && hole.method == .earClipping)
        #expect(abs(hole.perimeter - 20) < 1e-4 && abs(hole.area - 25) < 1e-3)
        #expect(abs(hole.centroid.z - 2.5) < 1e-4)
        // The patch is made of invented triangles, at the end, and they face outward like the missing face.
        #expect(r.report.patchTriangles == 10..<12 && hole.triangles == 10..<12)
        #expect(r.patchMask == Array(repeating: false, count: 10) + [true, true])
        for t in r.report.patchTriangles { #expect(simd_normalize(Self.areaNormal(r.mesh, t)).z > 0.999) }
    }

    @Test func fillsSubdividedFaceWithCollinearBorder() {
        let open = Self.removing(Self.gridBox([20, 20, 20])) { $0.z > 9.9 }
        let r = MeshRepair.repair(open, options: MeshRepair.Options(maxHolePerimeter: 100))

        #expect(r.report.weldedVertices > 0) // the gridBox faces do not share vertices
        #expect(r.report.filledHoles.count == 1)
        let hole = r.report.filledHoles[0]
        #expect(hole.edgeCount == 40 && hole.method == .earClipping)
        #expect(hole.triangles.count == 38)
        #expect(abs(hole.area - 400) < 1e-2)
        #expect(r.report.isWatertight)
        #expect(abs((r.report.volumeAfter ?? 0) - 8000) < 1e-2)
        for t in hole.triangles {
            let n = Self.areaNormal(r.mesh, t)
            #expect(simd_length(n) > 1e-6) // no zero-area triangles despite the collinear vertices
            #expect(simd_normalize(n).z > 0.999)
        }
    }

    @Test func fillsNonPlanarHoleOnSphere() throws {
        let sphere = TestSupport.sphere(radius: 10)
        let full = MeshRepair.repair(sphere)
        #expect(full.report.isWatertight)
        let fullVolume = try #require(full.report.volumeAfter)

        // Slanted cut: the boundary follows the edges in zigzag and does not lie in a plane.
        let axis = simd_normalize(SIMD3<Float>(0.35, 1, 0))
        let open = Self.removing(sphere) { simd_dot($0, axis) > 8 }
        let r = MeshRepair.repair(open, options: MeshRepair.Options(maxHolePerimeter: 100))

        #expect(r.report.filledHoles.count == 1)
        #expect(r.report.filledHoles.first?.method == .earClipping)
        #expect(r.report.isWatertight)
        let volume = try #require(r.report.volumeAfter)
        #expect(volume < fullVolume && volume > 0.95 * fullVolume)
        #expect(Self.signedVolume(r.mesh) > 0)
        var patchNormal = SIMD3<Double>.zero
        for t in r.report.patchTriangles {
            let n = Self.areaNormal(r.mesh, t)
            #expect(simd_dot(n, SIMD3<Double>(axis)) > 0)
            patchNormal += n
        }
        #expect(simd_dot(simd_normalize(patchNormal), SIMD3<Double>(axis)) > 0.99)
    }

    @Test func fillsNoisyHoleOnSubdividedBox() {
        let open = Self.removing(Self.perturbed(Self.gridBox([20, 20, 20]), amplitude: 0.05)) { $0.z > 9.5 }
        let r = MeshRepair.repair(open, options: MeshRepair.Options(maxHolePerimeter: 100))
        #expect(r.report.filledHoles.count == 1)
        #expect(r.report.isWatertight)
        #expect(abs((r.report.volumeAfter ?? 0) - 8000) < 40)
        #expect(r.report.after.nonManifoldEdges == 0)
    }

    @Test func holesTouchingAtOneVertexAreFilledSeparately() {
        // Two diagonal cells on the top face: their boundaries touch at (0, 0, 10).
        let open = Self.removing(Self.gridBox([20, 20, 20])) { c in
            c.z > 9.9 && ((c.x < 0 && c.x > -2 && c.y < 0 && c.y > -2) || (c.x > 0 && c.x < 2 && c.y > 0 && c.y < 2))
        }
        let r = MeshRepair.repair(open)
        #expect(r.report.filledHoles.count == 2)
        #expect(r.report.filledHoles.allSatisfy { $0.edgeCount == 4 && abs($0.area - 4) < 1e-3 })
        #expect(r.report.isWatertight)
        #expect(abs((r.report.volumeAfter ?? 0) - 8000) < 1e-2)
    }

    @Test func largeHoleIsLeftOpenAndReported() {
        let open = Self.removing(Self.box([10, 10, 10])) { $0.z > 4.9 }
        let r = MeshRepair.repair(open) // perimeter 40 > 30 by default

        #expect(r.report.filledHoles.isEmpty)
        #expect(r.report.patchTriangles.isEmpty)
        #expect(r.mesh.triangleCount == 10)
        #expect(!r.report.isWatertight && r.report.volumeAfter == nil)
        #expect(r.report.holesLeft.count == 1)
        let hole = r.report.holesLeft[0]
        #expect(abs(hole.perimeter - 40) < 1e-4)
        #expect(abs(hole.centroid.z - 5) < 1e-4)
        #expect(simd_distance(hole.normal.simd, [0, 0, 1]) < 1e-6)
        #expect(r.report.flippedTriangles == 0) // open, but already facing outward: the capped volume recognizes it
    }

    // MARK: - Loose pieces

    @Test func removesSmallFloaterAndKeepsMain() {
        let mesh = MeshDiagnosticsTests.merge([Self.box([10, 10, 10]), Self.box([1, 1, 1], at: [30, 0, 0])])
        let r = MeshRepair.repair(mesh)

        #expect(r.report.removedFloaters.count == 1)
        let floater = r.report.removedFloaters[0]
        #expect(floater.triangleCount == 12 && abs(floater.area - 6) < 1e-4)
        #expect(simd_distance(floater.centroid.simd, [30, 0, 0]) < 1e-4)
        #expect(r.report.floaterTrianglesRemoved == 12)
        #expect(r.mesh.triangleCount == 12 && r.mesh.positions.count == 8)
        #expect(r.mesh.positions.allSatisfy { simd_length($0) < 10 })
        #expect(r.report.after.components.count == 1)
        #expect(abs((r.report.volumeAfter ?? 0) - 1000) < 1e-3)
    }

    @Test func keepsComparableComponents() {
        let mesh = MeshDiagnosticsTests.merge([Self.box([10, 10, 10]), Self.box([8, 8, 8], at: [30, 0, 0])])
        let r = MeshRepair.repair(mesh)
        #expect(r.report.removedFloaters.isEmpty)
        #expect(r.mesh.triangleCount == 24)
        #expect(r.report.after.components.count == 2)
    }

    @Test func floaterRemovalCanBeDisabled() {
        let mesh = MeshDiagnosticsTests.merge([Self.box([10, 10, 10]), Self.box([1, 1, 1], at: [30, 0, 0])])
        let r = MeshRepair.repair(mesh, options: MeshRepair.Options(removeFloaters: false))
        #expect(r.report.removedFloaters.isEmpty && r.mesh.triangleCount == 24)
    }

    // MARK: - Orientation

    @Test func flippedTrianglesAreReoriented() {
        let cube = Self.box([10, 10, 10])
        let r = MeshRepair.repair(Self.flipping(cube, [1, 4, 9]))

        #expect(r.report.flippedTriangles == 3)
        #expect(r.report.orientationConflicts == 0)
        #expect(r.report.isWatertight)
        #expect(abs(Self.signedVolume(r.mesh) - 1000) < 1e-3)
        // No other changes: same vertices, same order and the original winding.
        #expect(r.mesh.positions == cube.positions && r.mesh.indices == cube.indices)
    }

    @Test func insideOutCubeIsTurnedOutward() {
        let r = MeshRepair.repair(Self.flipping(Self.box([10, 10, 10]), Array(0..<12)))
        #expect(r.report.flippedTriangles == 12)
        #expect(abs(Self.signedVolume(r.mesh) - 1000) < 1e-3)
    }

    @Test func openInsideOutMeshIsTurnedOutwardBeforeFilling() {
        let open = Self.removing(Self.box([5, 5, 5])) { $0.z > 2.4 }
        let r = MeshRepair.repair(Self.flipping(open, Array(0..<open.triangleCount)))
        #expect(r.report.flippedTriangles == 10)
        #expect(r.report.isWatertight)
        #expect(abs(Self.signedVolume(r.mesh) - 125) < 1e-3)
        for t in r.report.patchTriangles { #expect(Self.areaNormal(r.mesh, t).z > 0) }
    }

    // MARK: - Cleanup

    @Test func cleansDuplicatesDegeneratesAndInvalidTriangles() {
        let cube = Self.box([10, 10, 10])
        var soup = TriangleMesh(positions: [], indices: [])
        for t in 0..<cube.triangleCount { // each triangle with its own vertices, like an OBJ with seams
            let (a, b, c) = cube.triangle(t)
            let base = UInt32(soup.positions.count)
            soup.positions += [a, b, c]
            soup.indices += [base, base + 1, base + 2]
        }
        soup.indices += [1, 2, 0]      // rotated duplicate
        soup.indices += [15, 17, 16]   // duplicate with the opposite winding
        soup.indices += [3, 3, 4]      // repeated vertex
        soup.indices += [0, 1, 999]    // index out of range
        soup.positions.append([.nan, 0, 0])
        soup.indices += [0, 1, UInt32(soup.positions.count - 1)] // non-finite vertex

        let r = MeshRepair.repair(soup)
        #expect(r.report.inputTriangleCount == 17)
        #expect(r.report.weldedVertices == 28)
        #expect(r.report.duplicateTrianglesRemoved == 2)
        #expect(r.report.degenerateTrianglesRemoved == 1)
        #expect(r.report.invalidTrianglesRemoved == 2)
        #expect(r.mesh.triangleCount == 12 && r.mesh.positions.count == 8)
        #expect(r.report.isWatertight)
        #expect(abs(Self.signedVolume(r.mesh) - 1000) < 1e-3)
        #expect((try? r.mesh.validate()) != nil)
    }

    @Test func zeroAreaSliverIsAbsorbedWithoutOpeningAHole() {
        // Top face with a point M midway along diagonal AC: (A,B,M) (M,B,C) on one side, (A,C,D) on the other and the
        // sliver (A,M,C) that stitches the T. Closed, but with a zero-area triangle.
        var m = Self.box([10, 10, 10])
        m.positions.append([0, 0, 5]) // M = 8
        m.indices.removeSubrange(6..<9) // outside (A,B,C) = (4,5,6)
        m.indices += [4, 5, 8, 8, 5, 6, 4, 8, 6]
        #expect(MeshAnalyzer.analyze(m).isWatertight)

        let r = MeshRepair.repair(m)
        #expect(r.report.degenerateTrianglesRemoved == 1)
        #expect(r.report.trianglesSplitForSlivers == 1)
        #expect(abs((r.report.volumeBefore ?? 0) - 1000) < 1e-3)
        #expect(r.report.isWatertight)
        #expect(r.mesh.triangleCount == 14)
        #expect((0..<r.mesh.triangleCount).allSatisfy { simd_length(Self.areaNormal(r.mesh, $0)) > 1e-3 })
        #expect(abs(Self.signedVolume(r.mesh) - 1000) < 1e-3)
    }

    @Test func crackIsZippedByWeldingBoundaryVertices() {
        // The top lid with its own vertices, 1 µm above: a crack, not a hole to invent.
        var m = Self.box([10, 10, 10])
        m.positions += m.positions[4...7].map { $0 + [0, 0, 0.001] }
        for i in 6..<12 { m.indices[i] += 4 }
        #expect(!MeshAnalyzer.analyze(m).isWatertight)

        let r = MeshRepair.repair(m)
        #expect(r.report.weldedVertices == 4)
        #expect(r.report.filledHoles.isEmpty)
        #expect(r.report.isWatertight)
        #expect(abs((r.report.volumeAfter ?? 0) - 1000) < 0.1)
    }

    @Test func interiorVerticesAreNotCollapsedByALargeTolerance() {
        // Tolerance larger than the edges (2 mm): in a closed mesh there are no boundaries to stitch and only the
        // duplicated edges between faces are welded.
        let r = MeshRepair.repair(Self.gridBox([20, 20, 20]), options: MeshRepair.Options(weldTolerance: 3))
        #expect(r.mesh.positions.count == 602 && r.report.weldedVertices == 124)
        #expect(r.mesh.triangleCount == 1200)
        #expect(r.report.isWatertight)
        #expect(abs((r.report.volumeAfter ?? 0) - 8000) < 1e-2)
    }

    @Test func cleanMeshIsLeftUntouched() {
        let cube = Self.box([10, 10, 10])
        let r = MeshRepair.repair(cube)
        #expect(!r.report.changedGeometry)
        #expect(r.mesh.positions == cube.positions && r.mesh.indices == cube.indices)
        #expect(abs((r.report.volumeBefore ?? 0) - 1000) < 1e-3)
    }

    @Test func repairIsDeterministic() {
        let mesh = MeshDiagnosticsTests.merge([
            Self.removing(Self.perturbed(Self.gridBox([20, 20, 20]), amplitude: 0.05)) { $0.z > 9.5 || ($0.x > 9.5 && $0.y > 0) },
            Self.box([1, 1, 1], at: [40, 0, 0]),
        ])
        let a = MeshRepair.repair(mesh), b = MeshRepair.repair(mesh)
        #expect(a.report == b.report)
        #expect(a.mesh.positions == b.mesh.positions && a.mesh.indices == b.mesh.indices)
    }

    // MARK: - Triangulation

    @Test func earClippingTriangulatesConcavePolygon() {
        // "L" in the z = 0 plane, counterclockwise seen from +z.
        let pts: [SIMD3<Double>] = [[0, 0, 0], [4, 0, 0], [4, 1, 0], [1, 1, 0], [1, 4, 0], [0, 4, 0]]
        let (tris, method) = MeshRepair.triangulateLoop(pts)
        #expect(method == .earClipping && tris.count == 4)
        var area = 0.0
        for t in tris {
            let n = simd_cross(pts[t.y] - pts[t.x], pts[t.z] - pts[t.x])
            #expect(n.z > 0)
            area += n.z / 2
        }
        #expect(abs(area - 7) < 1e-9)
    }

    @Test func selfIntersectingProjectionFallsBackToFan() {
        // The last side comes back crossing the first.
        let pts: [SIMD3<Double>] = [[0, 0, 0], [10, 0, 0], [10, 10, 0], [0, 10, 0], [5, -2, 0]]
        let (tris, method) = MeshRepair.triangulateLoop(pts)
        #expect(method == .centroidFan)
        #expect(tris.count == pts.count && tris.allSatisfy { $0.z == pts.count })
    }

    // MARK: - Thin walls

    @Test func thinPlateIsReported() throws {
        let plate = Self.box([40, 40, 0.6])
        let regions = MeshRepair.thinWalls(plate, minThickness: 1.0)
        #expect(regions.count == 1)
        let region = try #require(regions.first)
        #expect(region.id == "T1")
        #expect(abs(region.minThickness - 0.6) < 1e-3)
        #expect(abs(region.medianThickness - 0.6) < 1e-3)
        #expect(abs(region.area - 3200) < 160) // the two large faces
        #expect(simd_length(region.centroid.simd) < 1)
        #expect(region.sampleCount > 3500)
    }

    @Test func solidCubeHasNoThinWalls() {
        #expect(MeshRepair.thinWalls(Self.box([20, 20, 20]), minThickness: 1.0).isEmpty)
    }

    @Test func separateThinFinsAreSeparateRegions() {
        let mesh = MeshDiagnosticsTests.merge([
            Self.box([20, 20, 10]),
            Self.box([0.6, 15, 8], at: [25, 0, 0]),
            Self.box([0.8, 15, 8], at: [-25, 0, 0]),
        ])
        let regions = MeshRepair.thinWalls(mesh, minThickness: 1.0)
        #expect(regions.count == 2)
        let right = regions.first { $0.centroid.x > 0 }, left = regions.first { $0.centroid.x < 0 }
        #expect(abs((right?.minThickness ?? 0) - 0.6) < 1e-3)
        #expect(abs((left?.minThickness ?? 0) - 0.8) < 1e-3)
        #expect(abs((right?.centroid.x ?? 0) - 25) < 0.5)
        #expect(regions.allSatisfy { $0.boundsMin.x > -26 && $0.boundsMax.x < 26 && abs($0.boundsMin.x) > 24 })
    }

    @Test func thinWallsToleratesInsideOutMeshAndIsDeterministic() {
        let plate = Self.flipping(Self.box([40, 40, 0.6]), Array(0..<12))
        let a = MeshRepair.thinWalls(plate, minThickness: 1.0), b = MeshRepair.thinWalls(plate, minThickness: 1.0)
        #expect(a == b)
        #expect(a.count == 1 && abs((a.first?.minThickness ?? 0) - 0.6) < 1e-3)
    }

    @Test func noisySharpEdgesAreNotThinWalls() {
        // With noisy normals, a sample next to a sharp edge exits through the adjacent face: it is a corner.
        let box = Self.perturbed(Self.gridBox([20, 20, 20], cell: 0.5), amplitude: 0.03)
        #expect(MeshRepair.thinWalls(box, minThickness: 1.0).isEmpty)
    }

    @Test func knifeEdgeOfRepairedWedgeIsThin() throws {
        // 40 × 20 wedge 6 high (8.5° knife edge), with unoriented faces: first `repair`, then the thickness.
        let wedge = TriangleMesh(
            positions: [[0, 0, 0], [40, 0, 0], [40, 0, 6], [0, 20, 0], [40, 20, 0], [40, 20, 6]],
            indices: [0, 1, 2, 3, 4, 5, 0, 3, 4, 0, 1, 4, 1, 4, 5, 1, 2, 5, 0, 2, 5, 0, 3, 5]
        )
        let repaired = MeshRepair.repair(wedge)
        #expect(repaired.report.isWatertight && abs((repaired.report.volumeAfter ?? 0) - 2400) < 1e-3)
        #expect(Self.signedVolume(repaired.mesh) > 0)

        let regions = MeshRepair.thinWalls(repaired.mesh, minThickness: 1.0)
        let edge = try #require(regions.first)
        #expect(edge.minThickness < 0.3)
        #expect(edge.centroid.x < 7)
        // Only next to the edge (thickness < 1 up to x ≈ 6.7); the 81.5° corner at the other end does not count.
        #expect(regions.allSatisfy { $0.boundsMax.x < 7.5 })
    }

    @Test func openMeshMissesAreIgnored() {
        // Only the top lid: the inward rays hit nothing.
        let lid = Self.removing(Self.box([40, 40, 0.6])) { $0.z < 0.29 }
        #expect(MeshRepair.thinWalls(lid, minThickness: 1.0).isEmpty)
    }

    // MARK: - Print check

    @Test func printCheckSummarisesIssues() {
        let cube = MeshRepair.printCheck(Self.box([20, 20, 20]))
        #expect(cube.check.isPrintReady && cube.check.issues.isEmpty)

        let plate = MeshRepair.printCheck(Self.box([40, 40, 0.6]))
        #expect(plate.check.isPrintReady)
        #expect(plate.check.issues.map(\.kind) == [.thinWalls])
        #expect(plate.check.issues.first?.message.contains("0.60 mm") == true)

        let open = MeshRepair.printCheck(Self.removing(Self.box([10, 10, 10])) { $0.z > 4.9 })
        #expect(!open.check.isPrintReady)
        #expect(open.check.issues.first?.kind == .openHoles && open.check.issues.first?.severity == .blocker)

        let patched = MeshRepair.printCheck(MeshDiagnosticsTests.merge([
            Self.removing(Self.box([5, 5, 5])) { $0.z > 2.4 }, Self.box([0.5, 0.5, 0.5], at: [20, 0, 0]),
        ]))
        #expect(patched.check.isPrintReady)
        #expect(patched.check.issues.map(\.kind) == [.patchedHoles, .removedFloaters])
        #expect(patched.repaired.report.isWatertight)
    }

    @Test func emptyMeshIsNotPrintable() {
        let r = MeshRepair.printCheck(TriangleMesh(positions: [], indices: []))
        #expect(r.repaired.mesh.triangleCount == 0)
        #expect(!r.check.isPrintReady && r.check.issues.first?.kind == .empty)
    }
}
