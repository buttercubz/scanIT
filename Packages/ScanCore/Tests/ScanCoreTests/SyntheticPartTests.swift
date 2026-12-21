import Foundation
import simd
import Testing
@testable import ScanCore

@Suite("Synthetic parts")
struct SyntheticPartTests {
    /// The bracket's ground truth is a single closed mesh, consistent and facing outward, with the analytic volume.
    @Test func bracketTruthMeshIsClosedAndOutward() {
        let k = SyntheticBracket()
        #expect(k.isValid)
        let mesh = k.surface().closedMesh
        let a = MeshAnalyzer.analyze(mesh)
        #expect(a.boundaryEdges == 0, "open edges: \(a.boundaryEdges)")
        #expect(a.nonManifoldEdges == 0)
        #expect(a.isWatertight)
        #expect(a.degenerateTriangles == 0)
        #expect(a.components.count == 1)

        let volume = (a.volume ?? 0) * 1e9 // m³ → mm³
        #expect(abs(volume / k.volume - 1) < 0.005, "volume \(volume) mm³ versus \(k.volume)")
        #expect(abs(volume / k.facetedVolume - 1) < 1e-4)
        // No folds or overlaps: the area adds up exactly to that of each face.
        #expect(abs(a.surfaceArea * 1e6 / k.facetedSurfaceArea - 1) < 1e-4, "area \(a.surfaceArea * 1e6) mm²")

        // Consistent orientation (each directed edge appears once) and outward (positive signed volume).
        var directed = Set<UInt64>()
        var duplicated = 0
        var signedVolume = 0.0
        var edges = Set<UInt64>()
        for t in 0..<mesh.triangleCount {
            let i = [mesh.indices[3 * t], mesh.indices[3 * t + 1], mesh.indices[3 * t + 2]]
            for e in 0..<3 {
                let u = i[e], v = i[(e + 1) % 3]
                if !directed.insert(UInt64(u) << 32 | UInt64(v)).inserted { duplicated += 1 }
                edges.insert(UInt64(min(u, v)) << 32 | UInt64(max(u, v)))
            }
            let (p0, p1, p2) = mesh.triangle(t)
            signedVolume += Double(simd_dot(p0, simd_cross(p1, p2))) / 6
        }
        #expect(duplicated == 0)
        #expect(signedVolume > 0)
        // Genus 1 (the through hole): V − E + F = 0.
        #expect(mesh.positions.count - edges.count + mesh.triangleCount == 0)
        // ≥ 96 segments: the faceting deviates < 0.01 mm from the circle at both diameters.
        #expect(k.segments >= 96 && k.bossDiameter / 2 * (1 - cos(.pi / Double(k.segments))) < 0.01)
    }

    /// Through hole and boss where the dimensions say: vertical rays against the ground truth.
    @Test func bracketHoleAndBossAreWhereNominal() {
        let k = SyntheticBracket()
        let rays = RayMesh(mesh: k.surface().closedMesh)
        func heightMM(_ x: Double, _ z: Double) -> Double? {
            guard let hit = rays.intersect(origin: SIMD3(Float(x / 1000), 1, Float(z / 1000)), direction: [0, -1, 0]) else { return nil }
            return Double(1 - hit.distance) * 1000
        }
        let h = k.holeCenter, b = k.bossCenter
        // Inside the hole the ray goes through the part; just outside, it hits the top face.
        #expect(heightMM(h.x, h.y) == nil)
        #expect(heightMM(h.x + 4.95, h.y) == nil)
        #expect(heightMM(h.x, h.y - 4.95) == nil)
        #expect(abs((heightMM(h.x + 5.1, h.y) ?? 0) - k.plateThickness) < 1e-3)
        // Top of the boss at 26 mm; outside its diameter, the plate at 12 mm.
        #expect(abs((heightMM(b.x, b.y) ?? 0) - k.totalHeight) < 1e-3)
        #expect(abs((heightMM(b.x - 7.9, b.y + 0.5) ?? 0) - k.totalHeight) < 1e-3)
        #expect(abs((heightMM(b.x + 8.1, b.y) ?? 0) - k.plateThickness) < 1e-3)
        #expect(abs((heightMM(0, 20) ?? 0) - k.plateThickness) < 1e-3)
        #expect(heightMM(k.plateLength / 2 + 0.1, 0) == nil)
    }

    /// Texture: its own atlas region per face (nothing repeats) and the same scale on all triangles (nothing stretched).
    @Test func bracketUVsAreUniqueAndUnstretched() {
        let s = SyntheticBracket().surface()
        #expect(s.faces.count == 9)
        #expect(s.positions.count == s.uvs.count && s.positions.count == s.normals.count && s.indices.count == s.positions.count)
        for f in s.faces { #expect(!f.triangles.isEmpty, "face \(f.name) empty") }
        for (i, f) in s.faces.enumerated() {
            #expect(f.atlasOrigin.x >= 0 && f.atlasOrigin.y >= 0)
            #expect(f.atlasOrigin.x + f.atlasSize.x <= s.atlasSide && f.atlasOrigin.y + f.atlasSize.y <= s.atlasSide)
            for g in s.faces[(i + 1)...] {
                let apart = f.atlasOrigin.x + f.atlasSize.x <= g.atlasOrigin.x || g.atlasOrigin.x + g.atlasSize.x <= f.atlasOrigin.x
                    || f.atlasOrigin.y + f.atlasSize.y <= g.atlasOrigin.y || g.atlasOrigin.y + g.atlasSize.y <= f.atlasOrigin.y
                #expect(apart, "\(f.name) and \(g.name) share texture")
            }
        }
        var worst = 0.0
        for f in s.faces {
            for t in f.triangles {
                let p = (0..<3).map { SIMD3<Double>(s.positions[3 * t + $0]) * 1000 }
                let uv = (0..<3).map { SIMD2<Double>(s.uvs[3 * t + $0]) * Double(s.atlasSide) }
                #expect(uv.allSatisfy { $0.x >= 0 && $0.y >= 0 && $0.x <= Double(s.atlasSide) && $0.y <= Double(s.atlasSide) })
                let cross = simd_cross(p[1] - p[0], p[2] - p[0])
                let area3D = simd_length(cross) / 2
                // Unit normals on the outer side of the triangle (those of the curved walls, radial).
                for c in 0..<3 {
                    let n = SIMD3<Double>(s.normals[3 * t + c])
                    #expect(abs(simd_length(n) - 1) < 1e-4 && simd_dot(n, cross) > 0, "normal of \(f.name)")
                }
                let e1 = uv[1] - uv[0], e2 = uv[2] - uv[0]
                let areaUV = abs(e1.x * e2.y - e1.y * e2.x) / 2
                worst = max(worst, abs(areaUV / (area3D * s.pixelsPerMillimeter * s.pixelsPerMillimeter) - 1))
            }
        }
        #expect(worst < 0.01, "maximum stretch \(worst)")
    }

    #if canImport(SceneKit)
    /// In the scene: nominal size, resting on the sheet (or centered without it) and without covering the markers.
    @Test func bracketSceneMatchesNominalSize() throws {
        let k = SyntheticBracket()
        var o = SyntheticScene.Options()
        o.part = .bracket
        o.withSheet = true
        let scene = try SyntheticScene(options: o)
        let b = scene.mesh.bounds
        let size = SIMD3<Double>(b.max - b.min) * 1000
        #expect(abs(size.x - k.plateLength) < 1e-3 && abs(size.y - k.totalHeight) < 1e-3 && abs(size.z - k.plateWidth) < 1e-3,
                "size \(size)")
        #expect(abs(b.min.y - SyntheticScene.sheetY) < 1e-6, "resting on the paper, no gap: \(b.min.y)")
        #expect(simd_length(SIMD2(b.min.x + b.max.x, b.min.z + b.max.z)) < 1e-7)

        // Footprint inside the free box and away from the markers (sheet: x = x, top of the page = −z).
        let free = CalibrationSheet.freeArea
        #expect(Double(b.max.x) * 1000 < free.width / 2 && Double(b.max.z) * 1000 < free.height / 2)
        for marker in CalibrationSheet.markers {
            let gap = SIMD2(abs(marker.center.x) - Double(b.max.x) * 1000, abs(marker.center.y) - Double(b.max.z) * 1000)
            #expect(max(gap.x, gap.y) > CalibrationSheet.markerSide / 2 + 5, "marker \(marker.id) under the part")
        }
        // In the orbits of `scanit synth` at least as many markers are read as with the stone (it covers fewer, being
        // lower).
        func markersSeen(_ s: SyntheticScene) -> Int {
            [22, 40, 58, 75].reduce(0) { sum, elevation in
                sum + (0..<6).reduce(0) { $0 + s.visibleSheetMarkers(pose: s.pose(azimuth: Float($1) / 6 * 2 * .pi, elevationDegrees: elevation),
                                                                     width: 1600, height: 1200).count }
            }
        }
        let rockOnSheet = try SyntheticScene(options: { var r = SyntheticScene.Options(); r.withSheet = true; return r }())
        #expect(markersSeen(scene) >= max(1, markersSeen(rockOnSheet)))

        let image = try scene.render(azimuth: 0.3, elevationDegrees: 40, width: 320, height: 240)
        #expect(image.width == 320 && image.height == 240)
        let depth = scene.depth(pose: scene.pose(azimuth: 0.3, elevationDegrees: 40), width: 64, height: 48)
        #expect(depth.filter { $0 > 0 }.count > 50)

        o.withSheet = false
        let floating = try SyntheticScene(options: o).mesh.bounds
        #expect(abs(floating.min.y + floating.max.y) < 1e-7 && abs(Double(floating.max.y) * 2000 - k.totalHeight) < 1e-3)
    }

    /// The stone is still the same as always by default (CaptureApp's simulated camera depends on it).
    @Test func rockStaysTheDefault() throws {
        #expect(SyntheticScene.Options().part == .rock)
        let plain = try SyntheticScene()
        let rock = SyntheticScene.rock(radius: 0.06)
        #expect(plain.mesh.positions == rock.positions && plain.mesh.indices == rock.indices)
        #expect(plain.target == .zero && plain.orbitDistance == 0.06 * 4.2)

        let onSheet = try SyntheticScene(options: { var o = SyntheticScene.Options(); o.withSheet = true; return o }())
        let small = SyntheticScene.rock(radius: 0.045)
        let minY = small.bounds.min.y
        #expect(onSheet.mesh.positions == small.positions.map { $0 - SIMD3(0, minY, 0) } && onSheet.mesh.indices == small.indices)
        #expect(onSheet.orbitDistance == 0.33 && onSheet.target == SIMD3(0, onSheet.mesh.bounds.max.y * 0.35, 0))
    }
    #endif
}
