import Foundation
import simd
import Testing
@testable import ScanCore

@Suite("Geometría: OBJ, STL, calibración, rayos")
struct GeometryTests {
    @Test func objParsesQuadsNegativeIndicesAndMaterials() throws {
        let obj = """
        # comentario
        mtllib model.mtl
        v 0 0 0
        v 1 0 0
        v 1 1 0
        v 0 1 0
        vt 0 0
        vt 1 0
        vt 1 1
        vt 0 1
        vn 0 0 1
        usemtl matA
        f 1/1/1 2/2/1 3/3/1 4/4/1
        usemtl matB
        f -4/-4 -2/-2 -1/-1
        f 1//1 2//1 3//1
        """
        let model = try OBJReader.read(string: obj, includeTexturing: true)
        #expect(model.mesh.positions.count == 4)
        #expect(model.mesh.triangleCount == 4)
        #expect(Array(model.mesh.indices.prefix(6)) == [0, 1, 2, 0, 2, 3])
        #expect(Array(model.mesh.indices[6..<9]) == [0, 2, 3])
        #expect(model.triangleMaterials == [1, 1, 2, 2])
        #expect(model.materials.map(\.name) == ["default", "matA", "matB"])
        #expect(Array(model.cornerUVIndices[6..<9]) == [0, 2, 3])
        #expect(model.cornerUVIndices[9] == UInt32.max)
    }

    @Test func objRejectsOutOfRangeIndex() {
        #expect(throws: ScanCoreError.self) { try OBJReader.read(string: "v 0 0 0\nv 1 0 0\nf 1 2 7\n") }
    }

    @Test func objFileWithMTLResolvesDiffuseTexture() throws {
        let dir = try TestSupport.temporaryDirectory()
        try "newmtl m0\nmap_Kd baked_mesh_tex0.png\n".write(to: dir.appending(path: "baked_mesh.mtl"), atomically: true, encoding: .utf8)
        try "mtllib baked_mesh.mtl\nv 0 0 0\nv 1 0 0\nv 0 1 0\nvt 0 0\nvt 1 0\nvt 0 1\nusemtl m0\nf 1/1 2/2 3/3\n"
            .write(to: dir.appending(path: "baked_mesh.obj"), atomically: true, encoding: .utf8)
        let model = try OBJReader.read(url: dir.appending(path: "baked_mesh.obj"), includeTexturing: true)
        #expect(model.materials[1].diffuseTexture?.lastPathComponent == "baked_mesh_tex0.png")
    }

    @Test func stlCubeInMillimetersWithZUpOnBed() throws {
        // Cubo de 2 cm en metros de RealityKit, desplazado: debe salir 20 mm, apoyado en Z = 0 y centrado.
        var cube = TestSupport.cube(side: 0.02)
        cube.positions = cube.positions.map { $0 + SIMD3(0.5, 0.3, -0.2) }
        let url = try TestSupport.temporaryDirectory().appending(path: "cube.stl")
        let summary = try STLWriter.writeBinary(mesh: cube, to: url, options: .millimeters(calibrationFactor: 1))
        #expect(summary.triangleCount == 12)
        #expect(simd_length(summary.size - SIMD3(20, 20, 20)) < 1e-3)
        #expect(abs(summary.boundsMin.z) < 1e-4)
        #expect(abs(summary.boundsMin.x + 10) < 1e-3)

        let (tris, header) = try STLReader.readBinary(url: url)
        #expect(tris.count == 12)
        #expect(header.hasPrefix("scanIT"))
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attrs[.size] as? NSNumber)?.intValue == 84 + 12 * 50)
    }

    @Test func yUpToZUpIsARotationNotAMirror() throws {
        // Triángulo en el plano XY mirando a +Z (normal Y-up: +Z) debe acabar con normal −Y, conservando el sentido de giro.
        let mesh = TriangleMesh(positions: [[0, 0, 0], [1, 0, 0], [0, 1, 0]], indices: [0, 1, 2])
        let url = try TestSupport.temporaryDirectory().appending(path: "t.stl")
        try STLWriter.writeBinary(mesh: mesh, to: url, options: .init(scale: 1, placeOnBed: false))
        let (tris, _) = try STLReader.readBinary(url: url)
        let (a, b, c) = tris[0]
        let n = simd_normalize(simd_cross(b - a, c - a))
        #expect(simd_length(n - SIMD3(0, -1, 0)) < 1e-6)
        #expect(simd_length(c - SIMD3(0, 0, 1)) < 1e-6)
    }

    @Test func calibrationFactorFromCaliper() throws {
        let a = SIMD3<Float>(0, 0, 0), b = SIMD3<Float>(0.025, 0, 0) // 25 mm en el modelo
        let cal = try Calibration.make(pointA: a, pointB: b, measuredMillimeters: 50)
        #expect(abs(cal.factor - 2) < 1e-6)
        #expect(abs(Calibration.millimeters(between: a, and: b, factor: cal.factor) - 50) < 1e-4)
        #expect(Calibration.outputScale(factor: cal.factor) == 2000)
        #expect(throws: ScanCoreError.self) { try Calibration.make(pointA: a, pointB: a, measuredMillimeters: 10) }
        #expect(throws: ScanCoreError.self) { try Calibration.make(pointA: a, pointB: b, measuredMillimeters: 0) }
    }

    @Test func rayHitsCubeFaceAtExpectedDistance() throws {
        let ray = RayMesh(mesh: TestSupport.cube(side: 2))
        let hit = try #require(ray.intersect(origin: [0, 0, 5], direction: [0, 0, -1]))
        #expect(abs(hit.distance - 4) < 1e-5)
        #expect(abs(hit.point.z - 1) < 1e-5)
        #expect(ray.intersect(origin: [0, 0, 5], direction: [0, 0, 1]) == nil)
        #expect(ray.intersect(origin: [3, 3, 5], direction: [0, 0, -1]) == nil)
    }

    @Test func bvhAgreesWithBruteForce() {
        let mesh = TestSupport.sphere(radius: 1, segments: 24, rings: 12)
        let ray = RayMesh(mesh: mesh)
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<300 {
            let origin = simd_normalize(SIMD3<Float>(.random(in: -1...1, using: &rng), .random(in: -1...1, using: &rng),
                                                     .random(in: -1...1, using: &rng))) * 3
            let dir = simd_normalize(SIMD3<Float>(.random(in: -0.4...0.4, using: &rng), .random(in: -0.4...0.4, using: &rng),
                                                  .random(in: -0.4...0.4, using: &rng)) - origin / 3)
            var brute: Float?
            for t in 0..<mesh.triangleCount {
                let single = RayMesh(mesh: TriangleMesh(positions: mesh.positions, indices: Array(mesh.indices[3 * t ..< 3 * t + 3])))
                if let h = single.intersect(origin: origin, direction: dir), h.distance < (brute ?? .infinity) { brute = h.distance }
            }
            let fast = ray.intersect(origin: origin, direction: dir)?.distance
            #expect((brute == nil) == (fast == nil))
            if let brute, let fast { #expect(abs(brute - fast) < 1e-4) }
        }
    }
}
