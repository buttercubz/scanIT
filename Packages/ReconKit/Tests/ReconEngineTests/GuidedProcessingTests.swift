import CoreImage
import Foundation
import simd
import Testing
import RealityKit
@testable import ReconEngine
@testable import ScanCore

@Suite("Guided capture on the Mac: ARKit scale and crop")
struct GuidedProcessingTests {
    /// Deterministic generator for the noise.
    struct RNG {
        var state: UInt64
        mutating func next() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double(state >> 11) / Double(1 << 53)
        }
        mutating func gaussian() -> Double {
            let u = max(next(), 1e-12), v = next()
            return (-2 * log(u)).squareRoot() * cos(2 * .pi * v)
        }
    }

    /// Dome of cameras around the origin (real meters).
    static func dome(count: Int, radius: Double, rng: inout RNG) -> [SIMD3<Double>] {
        (0..<count).map { i in
            let az = Double(i) / Double(count) * 2 * .pi * 3 + rng.next() * 0.2
            let el = [0.17, 0.6, 1.05][i % 3]
            return SIMD3(cos(el) * sin(az), sin(el), cos(el) * cos(az)) * radius
        }
    }

    static func yaw(_ radians: Double) -> simd_double3x3 {
        simd_double3x3(simd_quatd(angle: radians, axis: [0, 1, 0]))
    }

    @Test func arkitScaleRecoversFactorRejectsOutliersAndHandlesTwoPasses() throws {
        var rng = RNG(state: 7)
        let truthFactor = 1.37 // real meters per model unit
        let modelRotation = simd_double3x3(simd_quatd(angle: 0.7, axis: simd_normalize(SIMD3(0.3, 1, -0.2))))
        let modelOffset = SIMD3<Double>(0.4, -0.2, 1.1)
        func toModel(_ world: SIMD3<Double>) -> SIMD3<Double> { modelRotation * world / truthFactor + modelOffset }

        var manifest = SessionManifest(name: "guided", captureMode: .heif48)
        var entries: [PoseFile.Entry] = []
        let outliers: Set<Int> = [5, 17, 33]
        var index = 0
        // Pass 1: part in its place. Pass 2 (flipped): another ARKit world (different heading and origin).
        for (pass, frame) in [(1, (Self.yaw(0.9), SIMD3<Double>(1.2, -0.7, 0.3))), (2, (Self.yaw(-2.1), SIMD3<Double>(-0.4, 0.1, 2.0)))] {
            for world in Self.dome(count: pass == 1 ? 48 : 24, radius: 0.32, rng: &rng) {
                index += 1
                var arkit = frame.0 * world + frame.1
                arkit += SIMD3(rng.gaussian(), rng.gaussian(), rng.gaussian()) * 0.002 // 2 mm of ARKit noise
                if outliers.contains(index) { arkit += SIMD3(0.08, 0, -0.05) }
                let pose = ARKitShotPose(pass: pass, position: Vector3(x: arkit.x, y: arkit.y, z: arkit.z),
                                         forward: Vector3(x: 0, y: 0, z: -1), transform: [])
                manifest.shots.append(ShotRecord(index: index, frameFile: "frames/\(index).jpg", sha256: "\(index)", byteCount: 1,
                                                 ring: .low, arkit: pose))
                let m = toModel(world)
                entries.append(.init(id: index, pose: CameraPose(translation: SIMD3<Float>(m), rotation: simd_quatf(ix: 0, iy: 0, iz: 0, r: 1))))
            }
        }
        let result = try ARKitScale.estimate(manifest: manifest, poses: PoseFile(entries: entries))
        #expect(abs(result.estimate.factor / truthFactor - 1) < 0.003, "factor \(result.estimate.factor)")
        #expect(result.estimate.relativeMAD < 0.02)
        #expect(result.alignments.count == 2)
        let p1 = try #require(result.alignments.first { $0.pass == 1 })
        #expect(Set(p1.outlierShots).isSuperset(of: outliers.filter { $0 <= 48 }))
        #expect(p1.residualRMSMillimeters < 6, "residual \(p1.residualRMSMillimeters) mm")
        // ARKit's vertical ends up as the vertical of the real world expressed in the model.
        let expectedUp = simd_normalize(modelRotation * SIMD3(0, 1, 0))
        #expect(simd_dot(p1.upInModel, expectedUp) > cos(1.0 * .pi / 180))
        let p2 = try #require(result.alignments.first { $0.pass == 2 })
        #expect(simd_dot(p2.upInModel, expectedUp) > cos(1.0 * .pi / 180))
    }

    @Test func arkitScaleNeedsPoses() {
        let manifest = SessionManifest(name: "manual", captureMode: .heif48,
                                       shots: [ShotRecord(index: 1, frameFile: "f", sha256: "a", byteCount: 1, ring: .low)])
        #expect(throws: ARKitScaleError.self) { try ARKitScale.estimate(manifest: manifest, poses: PoseFile(entries: [])) }
    }

    // MARK: - Crop

    static func box(min lo: SIMD3<Float>, max hi: SIMD3<Float>, offset: UInt32) -> ([SIMD3<Float>], [UInt32]) {
        let p: [SIMD3<Float>] = [
            [lo.x, lo.y, lo.z], [hi.x, lo.y, lo.z], [hi.x, hi.y, lo.z], [lo.x, hi.y, lo.z],
            [lo.x, lo.y, hi.z], [hi.x, lo.y, hi.z], [hi.x, hi.y, hi.z], [lo.x, hi.y, hi.z],
        ]
        // Normals facing outward.
        let f: [UInt32] = [0, 2, 1, 0, 3, 2, 4, 5, 6, 4, 6, 7, 0, 1, 5, 0, 5, 4, 3, 7, 6, 3, 6, 2, 0, 4, 7, 0, 7, 3, 1, 2, 6, 1, 6, 5]
        return (p, f.map { $0 + offset })
    }

    static func identityAlignment() -> ARKitAlignmentFile {
        ARKitAlignmentFile(passes: [ARKitPassAlignment(pass: 1, scale: 1, rotation: matrix_identity_double3x3, translation: .zero,
                                                       shotsUsed: 10, residualRMSMillimeters: 1, outlierShots: [])],
                           posesFingerprint: "", estimatedAt: Date())
    }

    /// The user's case: the iPhone did not measure the table (smooth part, little light) and placed the part "at 30 cm"
    /// with an assumed height. Before, the whole sheet ended up inside the STL; with the sheet plane it is cut and capped.
    @Test func cropUsesTheSheetPlaneWhenTheIPhoneHadNoTable() throws {
        var (positions, indices) = Self.box(min: [-0.02, -0.003, -0.02], max: [0.02, 0.04, 0.02], offset: 0)
        let t = UInt32(positions.count)
        // Sheet: a 20 cm square at y = 0 (inside the assumed cylinder, which is generous).
        positions += [[-0.1, 0, -0.1], [0.1, 0, -0.1], [0.1, 0, 0.1], [-0.1, 0, 0.1]]
        indices += [t, t + 2, t + 1, t, t + 3, t + 2]
        let mesh = TriangleMesh(positions: positions, indices: indices)
        // No table and with the assumed center too high.
        let guided = GuidedCaptureInfo(passes: [.init(id: 1, flipped: false, center: Vector3(x: 0, y: 0.08, z: 0), radius: 0.05,
                                                      height: 0.1, tableHeight: nil, targetsTotal: 60)])
        // Sheet: model in meters (factor 1 → 1000 mm per unit), sheet_z = model_y (90° about X), t = 0.
        let q = simd_quatd(angle: .pi / 2, axis: [1, 0, 0])
        let json = """
        {"factor":1,"relativeMAD":0.001,"markersUsed":8,"sightingsUsed":100,"shotsUsed":30,"reprojectionRMSPixels":1,
         "residualRMSMillimeters":0.4,"residualMaxMillimeters":0.6,"focalNormalized":0.8,"focalSource":"estimated",
         "convention":"openGL","sheet":{"layoutVersion":1},
         "sheetRotation":[\(q.imag.x),\(q.imag.y),\(q.imag.z),\(q.real)],"sheetTranslationMillimeters":[0,0,0],
         "estimatedAt":"2026-12-18T15:28:14Z"}
        """
        let sheet = try ScanJSON.decoder().decode(MarkerScaleEstimate.self, from: Data(json.utf8))

        // Before, without a table: with the assumed center high, the cylinder ate the part…
        let withoutSheet = try #require(CropVolume.make(guided: guided, alignments: Self.identityAlignment()))
        #expect(withoutSheet.planes.isEmpty, "without table or sheet there is nothing to cut by")
        let (eaten, _) = MeshCrop.apply(withoutSheet, to: mesh)
        #expect(!eaten.positions.contains { $0.y < 0.02 }, "before, the base of the part disappeared")
        // …and with the assumed center at the right height, the sheet stayed in the STL (the user's case).
        var lower = guided
        lower.passes[0].center = Vector3(x: 0, y: 0.02, z: 0)
        let (withSheetInside, _) = MeshCrop.apply(try #require(CropVolume.make(guided: lower, alignments: Self.identityAlignment())), to: mesh)
        #expect(withSheetInside.positions.contains { abs($0.y) < 1e-6 && abs($0.x) > 0.05 }, "before, the sheet stayed")
        let (fixedLower, _) = MeshCrop.apply(try #require(CropVolume.make(guided: lower, alignments: Self.identityAlignment(), sheet: sheet)), to: mesh)
        // Without a measurement of the paper: cut at 1 mm and the base goes down to the plane of the codes (y = 0); the
        // sheet, out.
        #expect(fixedLower.positions.allSatisfy { $0.y >= -1e-6 && abs($0.x) < 0.05 }, "with the sheet plane, out")

        let volume = try #require(CropVolume.make(guided: guided, alignments: Self.identityAlignment(), sheet: sheet))
        #expect(volume.planes.count == 1)
        let (cropped, report) = MeshCrop.apply(volume, to: mesh)
        #expect(report.capTriangles > 0)
        #expect(cropped.positions.allSatisfy { $0.y >= -1e-6 && abs($0.x) < 0.05 && abs($0.z) < 0.05 }, "no sheet")
        #expect(abs((cropped.positions.map(\.y).min() ?? 1)) < 1e-6, "base on the plane of the codes")
        #expect(cropped.positions.contains { $0.y > 0.039 }, "the part is still whole at the top")
    }

    /// RealityKit leaves the reconstructed sheet ~1 mm above the real paper (the user's capture: +1.06 mm): the cut at 0.6
    /// mm left it whole in the STL. With the measured height, the cut goes above that layer and the base goes down to it.
    @Test func cropRemovesTheReconstructedPaperLayerAndKeepsTheHeight() throws {
        var (positions, indices) = Self.box(min: [-0.02, -0.003, -0.02], max: [0.02, 0.04, 0.02], offset: 0)
        // Reconstructed sheet at +1.2 mm (y = 0.0012), grid of 20 × 20 cells in 20 cm.
        let n = 20, side = 0.2
        let base = UInt32(positions.count)
        for i in 0...n { for j in 0...n {
            positions.append([Float(-side / 2 + side * Double(i) / Double(n)), 0.0012, Float(-side / 2 + side * Double(j) / Double(n))])
        } }
        for i in 0..<n { for j in 0..<n {
            let a = base + UInt32(i * (n + 1) + j), b = a + 1, c = a + UInt32(n + 1), d = c + 1
            indices += [a, b, d, a, d, c]
        } }
        let mesh = TriangleMesh(positions: positions, indices: indices)
        let guided = GuidedCaptureInfo(passes: [.init(id: 1, flipped: false, center: Vector3(x: 0, y: 0.02, z: 0), radius: 0.05,
                                                      height: 0.1, tableHeight: nil, targetsTotal: 60)])
        let q = simd_quatd(angle: .pi / 2, axis: [1, 0, 0])
        let json = """
        {"factor":1,"relativeMAD":0.001,"markersUsed":8,"sightingsUsed":100,"shotsUsed":30,"reprojectionRMSPixels":1,
         "residualRMSMillimeters":0.4,"residualMaxMillimeters":0.6,"focalNormalized":0.8,"focalSource":"estimated",
         "convention":"openGL","sheet":{"layoutVersion":1},
         "sheetRotation":[\(q.imag.x),\(q.imag.y),\(q.imag.z),\(q.real)],"sheetTranslationMillimeters":[0,0,0],
         "estimatedAt":"2026-12-18T15:28:14Z"}
        """
        let sheet = try ScanJSON.decoder().decode(MarkerScaleEstimate.self, from: Data(json.utf8))

        let paper = try #require(SurfaceBias.fromSheet(mesh: mesh, estimate: sheet))
        #expect(abs(paper.millimeters - 1.2) < 0.01, "the reconstructed sheet is 1.2 mm above the paper")
        #expect(paper.areaSquareMillimeters > 30_000, "without the footprint of the part")

        // Without measuring the sheet: fixed cut at 1 mm; the layer at 1.2 mm is left as a flap and the base goes to the
        // plane of the codes.
        let (unmeasured, _) = MeshCrop.apply(try #require(CropVolume.make(guided: guided, alignments: Self.identityAlignment(), sheet: sheet)), to: mesh)
        #expect(unmeasured.positions.allSatisfy { abs($0.x) < 0.021 && abs($0.z) < 0.021 }, "no sheet even without measuring it")
        #expect(abs(unmeasured.positions.map(\.y).min() ?? 1) < 1e-5, "base on the plane of the codes")
        // Now: no sheet, the base at the level of the reconstructed paper and the part whole at the top.
        let volume = try #require(CropVolume.make(guided: guided, alignments: Self.identityAlignment(), sheet: sheet, paper: paper))
        let (after, report) = MeshCrop.apply(volume, to: mesh)
        #expect(report.capTriangles > 0)
        #expect(after.positions.allSatisfy { abs($0.x) < 0.021 && abs($0.z) < 0.021 }, "no sheet")
        let minY = after.positions.map(\.y).min() ?? 0
        #expect(abs(minY - 0.0012) < 1e-5, "base at the level of the reconstructed sheet: \(minY)")
        #expect(after.positions.contains { $0.y > 0.039 })
        #expect(MeshAnalyzer.analyze(after).boundaryEdges == 0, "closed after lowering the base")
    }

    /// A through hole that reaches the base stays through: before, the cap closed it from below (synthetic bracket) and
    /// left double layers on the base (edges shared by more than two faces on the user's hub).
    @Test func baseCapKeepsThroughHolesOpenAndTheMeshClosed() throws {
        // Square tube of 40 mm with a 10 mm hole, from y = −3 to y = 40 (units = mm), cut at y = 0.
        let outer: [SIMD2<Float>] = [[-20, -20], [20, -20], [20, 20], [-20, 20]]
        let inner: [SIMD2<Float>] = [[-5, -5], [5, -5], [5, 5], [-5, 5]]
        var positions: [SIMD3<Float>] = []
        for y in [Float(-3), 40] { for c in outer { positions.append([c.x, y, c.y]) } }   // 0–3 bottom, 4–7 top
        for y in [Float(-3), 40] { for c in inner { positions.append([c.x, y, c.y]) } }   // 8–11 bottom, 12–15 top
        var indices: [UInt32] = []
        func quad(_ a: Int, _ b: Int, _ c: Int, _ d: Int) { indices += [a, b, c, a, c, d].map(UInt32.init) }
        for k in 0..<4 {
            let k1 = (k + 1) % 4
            quad(k, k1, 4 + k1, 4 + k)                 // outer wall
            quad(8 + k1, 8 + k, 12 + k, 12 + k1)       // hole wall
            quad(4 + k, 4 + k1, 12 + k1, 12 + k)       // top face
            quad(k1, k, 8 + k, 8 + k1)                 // bottom face
        }
        let mesh = TriangleMesh(positions: positions, indices: indices)
        #expect(MeshAnalyzer.analyze(mesh).boundaryEdges == 0)
        let volume = CropVolume(enabled: true, axisPoint: [0, 0, 0], axisDirection: [0, 1, 0], radius: 100, bottom: -100, top: 100,
                                planes: [.init(pass: 1, normal: [0, 1, 0], offset: 0, capsBase: true)], builtAt: Date())
        let (cut, report) = MeshCrop.apply(volume, to: mesh, minComponentFraction: 0)
        #expect(report.capTriangles > 0)
        func covered(_ x: Float, _ z: Float) -> Int {
            stride(from: 0, to: cut.indices.count, by: 3).filter { i in
                let t = (0..<3).map { cut.positions[Int(cut.indices[i + $0])] }
                guard t.allSatisfy({ abs($0.y) < 1e-5 }) else { return false }
                func s(_ p: SIMD3<Float>, _ q: SIMD3<Float>) -> Float { (x - q.x) * (p.z - q.z) - (p.x - q.x) * (z - q.z) }
                let d1 = s(t[0], t[1]), d2 = s(t[1], t[2]), d3 = s(t[2], t[0])
                return !((d1 < 0 || d2 < 0 || d3 < 0) && (d1 > 0 || d2 > 0 || d3 > 0))
            }.count
        }
        #expect(covered(0, 0) == 0, "the hole stays through")
        #expect(covered(12, 0) >= 1 && covered(-15, 15) >= 1, "the base is capped around it")
        let analysis = MeshAnalyzer.analyze(cut)
        #expect(analysis.boundaryEdges == 0 && analysis.nonManifoldEdges == 0, "closed and without double layers")
    }

    /// A flap of sheet stuck to the foot (synthetic bracket: +7 mm of length in the STL) is removed; the part is not.
    @Test func skirtOfPaperAtTheFootIsRemoved() {
        // Units = mm (k = 1). Box of 40 mm resting on the cut (y = 0) and a 1 mm tall flap beside it.
        let (boxPositions, boxIndices) = Self.box(min: [-20, 0, -20], max: [20, 40, 20], offset: 0)
        var positions = boxPositions.map { SIMD3<Double>($0) }
        var triangles: [SIMD3<UInt32>] = stride(from: 0, to: boxIndices.count, by: 3).map {
            SIMD3(boxIndices[$0], boxIndices[$0 + 1], boxIndices[$0 + 2])
        }
        let boxCount = triangles.count
        let base = UInt32(positions.count)
        for i in 0...10 { for j in 0...10 { positions.append([23 + Double(i), 0.5 + 0.05 * Double(j), -5 + Double(j)]) } }
        for i in 0..<10 { for j in 0..<10 {
            let a = base + UInt32(i * 11 + j), b = a + 1, c = a + 11, d = c + 1
            triangles += [SIMD3(a, b, d), SIMD3(a, d, c)]
        } }
        let plane = CropVolume.Plane(pass: 1, normal: [0, 1, 0], offset: 0, capsBase: true, baseDrop: 0.5, millimetersPerUnit: 1)
        let kept = MeshCrop.removeSkirt(triangles, positions: &positions, plane: plane, millimetersPerUnit: 1)
        #expect(kept.count == boxCount, "only the box is left")
        // With nothing above (flat, thin part), nothing is touched.
        let flat = Array(triangles[boxCount...])
        #expect(MeshCrop.removeSkirt(flat, positions: &positions, plane: plane, millimetersPerUnit: 1).count == flat.count)
    }

    /// Part with an overhang (the blower from the real TrueDepth scan: handle and head on top): the flap of sheet under the
    /// head is removed. Before, the "footprint" was the shadow of the whole part and the head protected it.
    @Test func paperUnderAnOverhangIsRemoved() {
        let (handleP, handleI) = Self.box(min: [-10, 0, -10], max: [10, 40, 10], offset: 0)
        let (headP, headI) = Self.box(min: [-10, 40, -10], max: [45, 60, 10], offset: UInt32(handleP.count))
        var positions = (handleP + headP).map { SIMD3<Double>($0) }
        var triangles: [SIMD3<UInt32>] = stride(from: 0, to: handleI.count + headI.count, by: 3).map { i in
            let all = handleI + headI
            return SIMD3(all[i], all[i + 1], all[i + 2])
        }
        let partCount = triangles.count
        let base = UInt32(positions.count)
        for i in 0...10 { for j in 0...10 { positions.append([18 + 2 * Double(i), 0.5 + 0.05 * Double(j), -8 + 1.6 * Double(j)]) } }
        for i in 0..<10 { for j in 0..<10 {
            let a = base + UInt32(i * 11 + j), b = a + 1, c = a + 11, d = c + 1
            triangles += [SIMD3(a, b, d), SIMD3(a, d, c)]
        } }
        let plane = CropVolume.Plane(pass: 1, normal: [0, 1, 0], offset: 0, capsBase: true, baseDrop: 0.5, millimetersPerUnit: 1)
        let kept = MeshCrop.removeSkirt(triangles, positions: &positions, plane: plane, millimetersPerUnit: 1)
        #expect(kept.count == partCount, "the flap under the head goes; handle and head whole")
    }

    /// A piece of sheet lifted next to the foot (taller than a flap) only goes if the photos say it falls outside the
    /// part's silhouette; something marked outside but tall (a cable the mask did not pick up) is not touched, and the base
    /// is still closed.
    @Test func remnantOutsideTheSilhouetteIsRemovedOnlyNearTheBase() {
        let (boxPositions, boxIndices) = Self.box(min: [-20, 0, -20], max: [20, 40, 20], offset: 0)
        var positions = boxPositions.map { SIMD3<Double>($0) }
        var triangles: [SIMD3<UInt32>] = stride(from: 0, to: boxIndices.count, by: 3).map {
            SIMD3(boxIndices[$0], boxIndices[$0 + 1], boxIndices[$0 + 2])
        }
        let boxCount = triangles.count
        func patch(x: Double, y: Double) -> [SIMD3<UInt32>] {
            let base = UInt32(positions.count)
            for i in 0...10 { for j in 0...10 { positions.append([x + Double(i), y + 0.1 * Double(j), -5 + Double(j)]) } }
            var out: [SIMD3<UInt32>] = []
            for i in 0..<10 { for j in 0..<10 {
                let a = base + UInt32(i * 11 + j), b = a + 1, c = a + 11, d = c + 1
                out += [SIMD3(a, b, d), SIMD3(a, d, c)]
            } }
            return out
        }
        let lump = patch(x: 23, y: 3.5) // 3.5–4.5 mm: not a flap (> 1.5 mm) and falls within the footprint without the photos
        let lumpVertices = (boxPositions.count..<positions.count)
        let cable = patch(x: 23, y: 25) // tall: outside the base band
        let cableVertices = (lumpVertices.upperBound..<positions.count)
        triangles += lump + cable
        let plane = CropVolume.Plane(pass: 1, normal: [0, 1, 0], offset: 0, capsBase: true, baseDrop: 0.5, millimetersPerUnit: 1)

        var p1 = positions
        #expect(MeshCrop.removeSkirt(triangles, positions: &p1, plane: plane, millimetersPerUnit: 1).count == triangles.count,
                "without the silhouettes, the lifted piece stays")
        var carved = [Bool](repeating: false, count: positions.count)
        for v in lumpVertices { carved[v] = true }
        for v in cableVertices { carved[v] = true }
        var p2 = positions
        let kept = MeshCrop.removeSkirt(triangles, positions: &p2, plane: plane, millimetersPerUnit: 1, carved: carved)
        #expect(kept.count == boxCount + cable.count, "the piece of sheet goes; the tall “cable” does not")
        #expect(Array(kept[..<boxCount]) == Array(triangles[..<boxCount]), "the whole box")
    }

    /// What the photos say enlarges the crop (never shrinks it) and replaces an ARKit table they contradict; the sheet
    /// plane, which is accurate, stays.
    @Test func silhouettesExtendTheCropAndReplaceAWrongARKitTable() {
        let table = CropVolume.Plane(pass: 1, normal: [0, 1, 0], offset: 0.1, capsBase: true)
        let sheet = CropVolume.Plane(pass: 1, normal: [0, 1, 0], offset: 0.0, capsBase: true, baseDrop: 0.001, millimetersPerUnit: 1000)
        let crop = CropVolume(enabled: true, axisPoint: [0, 0, 0], axisDirection: [0, 1, 0], radius: 0.05, bottom: 0, top: 0.1,
                              planes: [table], builtAt: Date())
        let base = CropVolume.Plane(pass: 1, normal: [0, 1, 0], offset: 0.09, capsBase: true, baseDrop: 0.0006, millimetersPerUnit: 1000)
        let grown = crop.extended(extent: .init(bottom: -0.01, top: 0.2, radius: 0.03), basePlane: base)
        #expect(grown.bottom == -0.01 && grown.top == 0.2 && grown.radius == 0.05, "it grows where needed and does not shrink")
        #expect(grown.planes == [base], "the contradicted ARKit table is replaced")
        var withSheet = crop
        withSheet.planes = [sheet]
        #expect(withSheet.extended(extent: nil, basePlane: base).planes == [sheet], "the sheet rules")
        var bare = crop
        bare.planes = []
        #expect(bare.extended(extent: nil, basePlane: base).planes == [base], "without table or sheet, the base from the photos")
    }

    /// The iPhone cylinder bounds the reconstruction only if it is trustworthy and needed.
    @Test func reconstructionIsBoundedOnlyByATrustedEstimateWithoutPartMasks() {
        var manifest = SessionManifest(name: "guided", captureMode: .heif48)
        let located = GuidedCaptureInfo.Pass(id: 1, flipped: false, center: Vector3(x: 0, y: 0, z: 0), radius: 0.04, height: 0.2,
                                             tableHeight: -0.1, targetsTotal: 60)
        manifest.guided = GuidedCaptureInfo(passes: [located])
        manifest.shots = (1...10).map { ShotRecord(index: $0, frameFile: "frames/\($0).heic", sha256: "s\($0)", byteCount: 1, ring: .mid) }
        #expect(AutoPipeline.shouldBoundReconstruction(manifest))
        var guessed = located
        guessed.tableHeight = nil
        manifest.guided = GuidedCaptureInfo(passes: [guessed])
        #expect(!AutoPipeline.shouldBoundReconstruction(manifest), "part assumed at 30 cm: the cylinder is not valid")
        manifest.guided = GuidedCaptureInfo(passes: [located])
        for i in manifest.shots.indices { manifest.shots[i].maskFile = SessionFolder.partMaskFileName(index: i + 1) }
        #expect(!AutoPipeline.shouldBoundReconstruction(manifest), "with part masks it is not needed")
    }

    @Test func silhouetteVotesNeedEnoughViewsAndAClearMajority() {
        let votes = SilhouetteCarve.Votes(seen: [10, 10, 2, 10], outside: [6, 5, 2, 0], cameras: 10)
        #expect(SilhouetteCarve.decide(votes) == [true, false, false, false])
    }

    @Test func silhouetteRasterKeepsTheImageUpright() throws {
        // Mask of 20 × 40 with the top half white: the top is part, the bottom is not.
        var values = [UInt8](repeating: 0, count: 20 * 40)
        for i in 0..<(20 * 20) { values[i] = 255 }
        let url = FileManager.default.temporaryDirectory.appending(path: "raster-\(UUID().uuidString).tif")
        defer { try? FileManager.default.removeItem(at: url) }
        try AuxiliaryImageIO.writeMaskTIFF(values: values, width: 20, height: 40, to: url)
        let raster = try #require(SilhouetteCarve.Raster(url: url, longSide: 40, dilation: 0, context: CIContext()))
        #expect(raster.width == 20 && raster.height == 40)
        #expect(raster.inside(u: 0.5, v: 0.25))
        #expect(!raster.inside(u: 0.5, v: 0.75))
    }

    /// Guided capture: without RealityKit's crop (it swells the surface), unless the part moved between passes (flipped or
    /// turned to complete the side that could not be reached): then it is needed to join them.
    @Test func objectMaskingOnlyWhenThePartMovedBetweenPasses() {
        var manifest = SessionManifest(name: "guided", captureMode: .heif48)
        let pass1 = GuidedCaptureInfo.Pass(id: 1, flipped: false, center: Vector3(x: 0, y: 0, z: 0), radius: 0.05, height: 0.1,
                                           tableHeight: 0, targetsTotal: 60)
        manifest.guided = GuidedCaptureInfo(passes: [pass1])
        #expect(AutoPipeline.settings(for: manifest).objectMasking == false)
        var turned = pass1
        turned.id = 2
        turned.rotationDegrees = 180
        manifest.guided = GuidedCaptureInfo(passes: [pass1, turned])
        #expect(AutoPipeline.settings(for: manifest).objectMasking == true)
        var flipped = pass1
        flipped.id = 2
        flipped.flipped = true
        manifest.guided = GuidedCaptureInfo(passes: [pass1, flipped])
        #expect(AutoPipeline.settings(for: manifest).objectMasking == true)
        manifest.guided = nil
        #expect(AutoPipeline.settings(for: manifest).objectMasking == true, "manual: there is no other way to remove the surroundings")
    }

    /// Old masks (the whole sheet) or their absence are recalculated before reconstructing, only in guided captures or on
    /// the sheet; the part ones (`_part.tif`) are kept.
    @Test func partMasksAreRecomputedOnlyWhereTheyAreMissingOrOld() {
        func shot(_ i: Int, mask: String?) -> ShotRecord {
            var s = ShotRecord(index: i, frameFile: "frames/\(SessionFolder.padded(i)).heic", sha256: "x\(i)", byteCount: 1,
                               imageSize: PixelSize(width: 3024, height: 4032), ring: .mid)
            s.maskFile = mask
            return s
        }
        var manifest = SessionManifest(name: "guided", captureMode: .heif48)
        manifest.shots = [shot(1, mask: SessionFolder.maskFileName(index: 1)), shot(2, mask: SessionFolder.partMaskFileName(index: 2))]
        #expect(!PartMasks.shouldRegenerate(manifest), "manual without a sheet: the whole photo already isolates the part")
        manifest.guided = GuidedCaptureInfo(passes: [])
        #expect(PartMasks.shouldRegenerate(manifest))
        #expect(manifest.shots[1].hasPartMask && !manifest.shots[0].hasPartMask)
        manifest.shots[0].maskFile = SessionFolder.partMaskFileName(index: 1)
        #expect(!PartMasks.shouldRegenerate(manifest))
        manifest.shots.append(shot(3, mask: nil))
        #expect(PartMasks.shouldRegenerate(manifest), "without a mask too")
        manifest.shots[2].excluded = true
        #expect(!PartMasks.shouldRegenerate(manifest), "excluded ones do not count")
    }

    /// The mesh bounded to the part: the box is in the model system and contains the whole oriented volume (without
    /// `transform`, which in RealityKit moves the output model).
    @Test func partVolumeBoundsContainTheOrientedBoxInModelCoordinates() {
        let up = simd_normalize(SIMD3<Float>(0.2, 1, 0.1))
        let extents: SIMD3<Float> = [0.2, 0.3, 0.2], center: SIMD3<Float> = [0.5, -0.2, 1.0]
        let volume = ReconRunner.PartVolume(center: center, up: up, extents: extents)
        let geometry = volume.geometry
        #expect(geometry.transform == Transform.identity)
        let box = geometry.bounds
        let rotation = simd_quatf(from: [0, 1, 0], to: up)
        for sx in [-0.5, 0.5] as [Float] { for sy in [-0.5, 0.5] as [Float] { for sz in [-0.5, 0.5] as [Float] {
            let corner = center + rotation.act(extents * SIMD3(sx, sy, sz))
            #expect(all(corner .>= box.min - 1e-5) && all(corner .<= box.max + 1e-5))
        } } }
        #expect(abs(simd_length(box.center - center)) < 1e-5)
    }

    /// The viewer draws the bed (every 10 mm) under the part and its box, in the same system as the STL.
    @Test func bedGuidesSitUnderThePartInMillimetres() {
        let (positions, indices) = Self.box(min: [0, 0, 0], max: [0.04, 0.02, 0.03], offset: 0)
        let mesh = TriangleMesh(positions: positions, indices: indices)
        // Model in meters, Y up → Z up, 1000 mm per unit.
        var frame = PartFrame(rotation: PartFrame.yUpToZUp, scale: 1000, translation: .zero, factor: 1, source: .markers, alignedToSheet: false)
        frame.translation = [0, 0, 0]
        let guides = ViewerLayers.bedGuides(frame: frame, mesh: mesh)
        #expect(abs(guides.sizeMillimeters.x - 40) < 1e-6 && abs(guides.sizeMillimeters.z - 20) < 1e-6)
        // Grid on the base plane (y = 0 in the model) and the box with the height of the part.
        #expect(guides.grid.positions.allSatisfy { abs($0.y) < 1e-6 })
        #expect(guides.box.positions.contains { abs($0.y - 0.02) < 1e-3 })
    }

    @Test func cropRemovesTableAndLooseBitsAndCapsTheBase() throws {
        // Part: 4 cm box whose base, closed by RealityKit, goes 3 mm below the table.
        var (positions, indices) = Self.box(min: [-0.02, -0.003, -0.02], max: [0.02, 0.04, 0.02], offset: 0)
        // Table: a 30 cm square at y = 0.
        let t = UInt32(positions.count)
        positions += [[-0.15, 0, -0.15], [0.15, 0, -0.15], [0.15, 0, 0.15], [-0.15, 0, 0.15]]
        indices += [t, t + 2, t + 1, t, t + 3, t + 2]
        // Small loose remnant inside the volume and neighboring object outside it.
        let (small, smallI) = Self.box(min: [0.028, 0.03, 0], max: [0.031, 0.033, 0.003], offset: UInt32(positions.count))
        positions += small; indices += smallI
        let (other, otherI) = Self.box(min: [0.09, 0, 0.09], max: [0.12, 0.05, 0.12], offset: UInt32(positions.count))
        positions += other; indices += otherI
        let mesh = TriangleMesh(positions: positions, indices: indices)

        let guided = GuidedCaptureInfo(passes: [.init(id: 1, flipped: false, center: Vector3(x: 0, y: 0.02, z: 0), radius: 0.02,
                                                      height: 0.04, tableHeight: 0, targetsTotal: 60)])
        let volume = try #require(CropVolume.make(guided: guided, alignments: Self.identityAlignment()))
        let (cropped, report) = MeshCrop.apply(volume, to: mesh)

        #expect(report.componentsRemoved >= 1)
        #expect(report.capTriangles > 0)
        #expect(cropped.positions.allSatisfy { $0.y >= 0.0005 && abs($0.x) < 0.05 && abs($0.z) < 0.05 })
        // Closed: every edge is shared by exactly two triangles, with opposite orientations.
        var edges: [SIMD2<UInt32>: Int] = [:]
        for k in stride(from: 0, to: cropped.indices.count, by: 3) {
            let a = cropped.indices[k], b = cropped.indices[k + 1], c = cropped.indices[k + 2]
            for (u, v) in [(a, b), (b, c), (c, a)] { edges[SIMD2(u, v), default: 0] += 1 }
        }
        #expect(edges.allSatisfy { $0.value == 1 && edges[SIMD2($0.key.y, $0.key.x)] == 1 })
        // The cap faces down (out of the part): volume with positive sign.
        var volume6 = 0.0
        for k in stride(from: 0, to: cropped.indices.count, by: 3) {
            let a = SIMD3<Double>(cropped.positions[Int(cropped.indices[k])]), b = SIMD3<Double>(cropped.positions[Int(cropped.indices[k + 1])])
            let c = SIMD3<Double>(cropped.positions[Int(cropped.indices[k + 2])])
            volume6 += simd_dot(a, simd_cross(b, c))
        }
        #expect(abs(volume6 / 6 - 0.04 * 0.04 * (0.04 - 0.0006)) < 2e-6)
    }

    @Test func flippedPassKeepsTheFaceThatTouchedTheTable() throws {
        let (positions, indices) = Self.box(min: [-0.02, 0, -0.02], max: [0.02, 0.04, 0.02], offset: 0)
        let guided = GuidedCaptureInfo(passes: [
            .init(id: 1, flipped: false, center: Vector3(x: 0, y: 0.02, z: 0), radius: 0.02, height: 0.04, tableHeight: 0, targetsTotal: 60),
            .init(id: 2, flipped: true, center: Vector3(x: 0, y: 0.02, z: 0), radius: 0.02, height: 0.04, tableHeight: 0, targetsTotal: 28),
        ])
        var alignments = Self.identityAlignment()
        // Flipped pass: its world is turned 180° relative to the model (the table of that time touches the top face).
        alignments.passes.append(ARKitPassAlignment(pass: 2, scale: 1, rotation: simd_double3x3(simd_quatd(angle: .pi, axis: [1, 0, 0])),
                                                    translation: [0, 0.04, 0], shotsUsed: 10, residualRMSMillimeters: 1, outlierShots: []))
        let volume = try #require(CropVolume.make(guided: guided, alignments: alignments))
        let (cropped, report) = MeshCrop.apply(volume, to: TriangleMesh(positions: positions, indices: indices))
        #expect(report.capTriangles == 0)
        #expect(report.trianglesAfter == 12)
        #expect(cropped.positions.count == 8)
    }
}

/// Reference part: the design measures itself with no error, and a scan 1% too large shows in all the dimensions.
@Suite("Reference part")
struct ReferencePartTests {
    @Test func designMeasuresItselfAndDetectsScaleErrors() throws {
        let mesh = ReferencePart.mesh()
        let b = mesh.bounds
        #expect(abs(b.min.z) < 1e-4 && abs(Double(b.max.z) - 26) < 1e-3 && abs(Double(b.max.x - b.min.x) - 70) < 1e-3)
        let exact = ReferencePart.compare(mesh: mesh)
        #expect(exact.recognized)
        #expect(exact.measures.allSatisfy { $0.measured != nil }, "all the dimensions are found: \(exact.measures)")
        #expect((exact.meanAbsoluteError ?? 1) < 0.03, "the design against itself: \(exact.meanAbsoluteError ?? -1)")

        var big = mesh
        big.positions = mesh.positions.map { SIMD3($0.x * 1.01, $0.y * 1.01, $0.z * 1.01) }
        let scaled = ReferencePart.compare(mesh: big)
        let length = try #require(scaled.measures.first { $0.name == "Plate length" }?.deviation)
        #expect(abs(length - 0.7) < 0.05, "1% of 70 mm: \(length)")
        let hole = try #require(scaled.measures.first { $0.name == "Ø hole" }?.deviation)
        #expect(abs(hole - 0.1) < 0.03)

        let url = FileManager.default.temporaryDirectory.appending(path: "ref-\(UUID().uuidString).stl")
        defer { try? FileManager.default.removeItem(at: url) }
        let summary = try ReferencePart.writeSTL(to: url)
        #expect(summary.triangleCount == mesh.triangleCount)
    }
}
