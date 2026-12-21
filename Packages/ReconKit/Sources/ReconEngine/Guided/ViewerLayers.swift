import Foundation
import ScanCore
import simd

/// What ReconStudio's 3D viewer can overlay on the model, all in model coordinates (those of the OBJ).
public struct ViewerLayerData: @unchecked Sendable {
    public struct Camera: Sendable {
        public var index: Int
        public var center: SIMD3<Float>
        public var forward: SIMD3<Float>
        public var up: SIMD3<Float>
        /// Vertical field of view (rad) and width/height ratio of the photo.
        public var fovY: Float
        public var aspect: Float
        public var excluded: Bool
    }

    public struct DomePoint: Sendable {
        public var position: SIMD3<Float>
        public var captured: Bool
        public var band: DomeBand
        public var pass: Int
    }

    public var cameras: [Camera] = []
    /// Camera positions measured by ARKit, brought into the model with the alignment (if there is a guided capture).
    public var arkitTrajectory: [SIMD3<Float>] = []
    public var crop: CropVolume?
    /// The mesh as it goes into the STL (cropped and with the base capped), if there is a crop.
    public var croppedMesh: TriangleMesh?
    public var dome: [DomePoint] = []
    /// Median camera–part distance (to size the markers).
    public var cameraDistance: Float = 0
}

public enum ViewerLayers {
    /// Cheap layers (no coverage): poses, ARKit, crop and dome.
    public static func load(folder: SessionFolder) -> ViewerLayerData {
        var data = ViewerLayerData()
        guard let manifest = try? folder.readManifest() else { return data }
        let shots = Dictionary(manifest.shots.map { ($0.index, $0) }, uniquingKeysWith: { a, _ in a })
        let convention = manifest.markerScale?.convention ?? .openGL
        if let raw = try? Data(contentsOf: folder.posesURL), let poses = try? ScanJSON.decoder().decode(PoseFile.self, from: raw) {
            for entry in poses.entries {
                let q = entry.pose.quaternion
                let forward = q.act(convention == .openGL ? SIMD3(0, 0, -1) : SIMD3(0, 0, 1))
                let up = q.act(convention == .openGL ? SIMD3(0, 1, 0) : SIMD3(0, -1, 0))
                let shot = shots[entry.id]
                let size = shot?.imageSize ?? PixelSize(width: 3024, height: 4032)
                var fovY: Float = 0.9
                if let k = shot?.intrinsics?.scaled(to: size), k.fy > 0 {
                    fovY = Float(2 * atan(Double(size.height) / 2 / k.fy))
                }
                data.cameras.append(.init(index: entry.id, center: entry.pose.translation, forward: forward, up: up, fovY: fovY,
                                          aspect: Float(size.width) / Float(max(1, size.height)), excluded: shot?.excluded ?? false))
            }
        }
        let model = ReconOutputs.objURL(for: folder).flatMap({ try? OBJReader.read(url: $0).mesh })
        if let model, !data.cameras.isEmpty {
            let b = model.bounds
            let c = (b.min + b.max) / 2
            let d = data.cameras.map { simd_distance($0.center, c) }.sorted()
            data.cameraDistance = d[d.count / 2]
        }
        // Manual mode with the sheet: the crop follows its plane (there is no ARKit).
        if manifest.guided == nil, manifest.markerScale != nil, let model {
            data.crop = PartGeometry.currentCrop(folder: folder, manifest: manifest, alignment: nil, rawMesh: model)
        }

        guard let alignment = ARKitAlignmentFile.load(folder) else { return data }
        for shot in manifest.shots {
            guard let a = shot.arkit, let pass = alignment.alignment(pass: a.pass) else { continue }
            data.arkitTrajectory.append(SIMD3<Float>(pass.toModel(a.position.simd)))
        }
        if let guided = manifest.guided {
            data.crop = PartGeometry.currentCrop(folder: folder, manifest: manifest, alignment: alignment)
            for pass in guided.passes {
                guard let a = alignment.alignment(pass: pass.id) else { continue }
                let center = pass.center.simd
                let distances = manifest.shots.compactMap { s -> Double? in
                    guard let p = s.arkit, p.pass == pass.id else { return nil }
                    return simd_distance(p.position.simd, center)
                }.sorted()
                let radius = distances.isEmpty ? 0.3 : distances[distances.count / 2]
                let captured = Set(pass.capturedTargets)
                // Pass with the part turned: only its points, at the heading they had in its world (the part's plus the
                // turn); its alignment already puts the part in its place in the model.
                let full = CaptureDome.standard(flipped: pass.flipped)
                let targets = pass.rotationDegrees.map { degrees in
                    full.rotated(keeping: pass.targetIDs ?? full.targets.map(\.id), byDegrees: degrees).targets
                } ?? full.targets
                for t in targets {
                    let az = t.azimuthDegrees * .pi / 180, el = t.elevationDegrees * .pi / 180
                    let dir = SIMD3(cos(el) * sin(az), sin(el), cos(el) * cos(az))
                    data.dome.append(.init(position: SIMD3<Float>(a.toModel(center + dir * radius)), captured: captured.contains(t.id),
                                           band: t.band, pass: pass.id))
                }
            }
        }
        return data
    }

    /// The STL mesh (cropped) for the "Isolated part" layer; `nil` if there is no active crop.
    public static func croppedMesh(folder: SessionFolder) -> TriangleMesh? {
        guard let loaded = try? PartGeometry.load(folder: folder), loaded.cropReport != nil else { return nil }
        return loaded.mesh
    }

    /// The part AS IT IS PRINTED (cropped and prepared: repaired, with revolution dents corrected, straightened, fitted to
    /// the dimensions… and with the AI's changes), brought back to the model frame to see it in the viewer on top of
    /// everything else. `nil` if there is no active crop.
    public static func printedMesh(folder: SessionFolder) -> TriangleMesh? {
        guard let views = printedViews(folder: folder, texture: false) else { return croppedMesh(folder: folder) }
        return views.mesh
    }

    /// The textured part over the same surface that is printed (see `printedViews`).
    public static func printedTexturedOBJ(folder: SessionFolder) -> OBJModel? {
        printedViews(folder: folder)?.textured
    }

    /// Everything the viewer shows of the part that is printed, coming out of ONE preparation, so that "Shape", "Texture",
    /// "Coverage", the box with measurements and the bed show exactly the same part (before, the texture only had the
    /// revolution correction and the box came from the unprepared mesh: different sizes and shapes depending on the view).
    public struct PrintedViews: Sendable {
        /// The mesh that is printed, in the model frame.
        public var mesh: TriangleMesh
        /// The same one, 0.12 mm inward: it goes under the texture and fills in gray whatever does not appear in any photo
        /// (the base cap, the holes the repair closes) without poking through.
        public var underlay: TriangleMesh
        /// The textured model brought onto that same surface (each vertex to the closest point of the part that is printed,
        /// after undoing the scale change from the dimensions). Without the pieces the preparation removed.
        public var textured: OBJModel?
        /// Bed and box with measurements of the part that is printed (those of the STL).
        public var guides: BedGuides
        /// The frame from the model to the part's mm and how far it was lowered to rest it (to go from one system to the
        /// other).
        public var frame: PartFrame
        public var bedShift: Double
    }

    /// A saved version (the AI's draft, or the part at another moment) in the model frame, for the viewer.
    public static func previewMesh(folder: SessionFolder, id: String, shelf: ExactModel.Shelf) -> TriangleMesh? {
        guard let exact = ExactModel.load(folder, id: id, in: shelf), let frame = try? PrintPart.load(folder: folder).frame,
              var mesh = try? exact.placed(folder, in: frame, from: shelf) else { return nil }
        mesh.positions = mesh.positions.map { SIMD3<Float>(frame.inverse(SIMD3<Double>($0))) }
        return mesh
    }

    public static func printedViews(folder: SessionFolder, texture: Bool = true) -> PrintedViews? {
        guard let prepared = try? PrintPart.prepare(folder: folder), prepared.part.cropReport != nil || prepared.report.exactModel != nil, !Task.isCancelled else { return nil }
        let frame = prepared.part.frame, shift = SIMD3<Double>(0, 0, prepared.bedShift)
        // In mm, where it was before resting it on the bed (the same place as the reconstruction).
        let printed = prepared.part.mesh.positions.map { SIMD3<Double>($0) + shift }
        let indices = prepared.part.mesh.indices
        var mesh = prepared.part.mesh
        mesh.positions = printed.map { SIMD3<Float>(frame.inverse($0)) }
        var underlay = mesh
        let normals = vertexNormals(printed, indices)
        underlay.positions = zip(printed, normals).map { SIMD3<Float>(frame.inverse($0 - $1 * 0.12)) }
        let guides = bedGuides(frame: frame, mesh: mesh)
        var views = PrintedViews(mesh: mesh, underlay: underlay, textured: nil, guides: guides, frame: frame, bedShift: prepared.bedShift)
        guard texture, let loaded = try? PartGeometry.load(folder: folder, includeTexturing: true), var obj = loaded.textured,
              !printed.isEmpty, !Task.isCancelled else { return views }

        var source = obj.mesh.positions.map { frame.apply($0) }
        // Fitting to the dimensions scales the part around the center of its base: the same is done before looking for the
        // closest point (otherwise, on a tall part the texture would slide millimeters upward).
        let k = prepared.report.scaleCorrection
        let lo = printed.reduce(SIMD3<Double>(repeating: .infinity)) { simd_min($0, $1) }
        let hi = printed.reduce(SIMD3<Double>(repeating: -.infinity)) { simd_max($0, $1) }
        if k.isFinite, k > 0, abs(k - 1) > 1e-6 {
            let pivot = SIMD3((lo.x + hi.x) / 2, (lo.y + hi.y) / 2, lo.z)
            source = source.map { pivot + ($0 - pivot) * k }
        }
        if prepared.report.exactModel != nil {
            // An exact model has edges and details that the scan mesh does not follow: glued on top, what was underneath
            // poked through along every edge. Here the model is painted with the scan colors.
            if let own = AssistantEditLog.colors(of: prepared.report.exactModel, folder: folder),
               let done = painted(printed, indices, with: own, at: own.mesh.positions.map { frame.apply($0) }, frame: frame) {
                views.textured = done
            } else {
                views.textured = painted(printed, indices, with: obj, at: source, frame: frame)
            }
            return views
        }
        let grid = ClosestPointGrid(positions: printed, indices: indices)
        // Anything the preparation moved more than this is no longer the same surface (remnants removed, flap flattened):
        // out.
        let maxDistance = max(3.0, 0.02 * simd_length(hi - lo))
        let n = source.count
        let results = UnsafeMutableBufferPointer<SIMD3<Double>?>.allocate(capacity: n)
        _ = results.initialize(from: repeatElement(nil, count: n))
        defer { results.deallocate() }
        nonisolated(unsafe) let out = results
        let frozen = source
        let chunks = max(1, min(64, n / 2000))
        DispatchQueue.concurrentPerform(iterations: chunks) { c in
            for i in stride(from: c, to: n, by: chunks) { out[i] = grid.closest(to: frozen[i], maxDistance: maxDistance)?.point }
        }
        let moved = Array(results)
        var keptIndices: [UInt32] = [], keptCorners: [UInt32] = [], keptMaterials: [UInt16] = []
        let hasCorners = obj.cornerUVIndices.count == obj.mesh.indices.count
        let hasMaterials = obj.triangleMaterials.count == obj.mesh.indices.count / 3
        for t in 0..<(obj.mesh.indices.count / 3) {
            let tri = (0..<3).map { Int(obj.mesh.indices[3 * t + $0]) }
            guard tri.allSatisfy({ moved[$0] != nil }) else { continue }
            keptIndices += tri.map(UInt32.init)
            if hasCorners { keptCorners += (0..<3).map { obj.cornerUVIndices[3 * t + $0] } }
            if hasMaterials { keptMaterials.append(obj.triangleMaterials[t]) }
        }
        obj.mesh.positions = moved.enumerated().map { i, p in SIMD3<Float>(frame.inverse(p ?? source[i])) }
        obj.mesh.indices = keptIndices
        if hasCorners { obj.cornerUVIndices = keptCorners }
        if hasMaterials { obj.triangleMaterials = keptMaterials }
        views.textured = obj
        return views
    }

    /// A mesh in mm painted with the texture of another, almost identical one: each point takes the color of the closest
    /// point.
    static func painted(_ positions: [SIMD3<Double>], _ indices: [UInt32], with obj: OBJModel, at source: [SIMD3<Double>], frame: PartFrame,
                        step: Double = 1.2, maxDistance: Double = 6) -> OBJModel? {
        let n = obj.mesh.indices.count / 3
        guard n > 0, obj.cornerUVIndices.count == 3 * n, obj.triangleMaterials.count == n, !obj.uvs.isEmpty else { return nil }
        // Flat faces are huge triangles: they are split until each one falls within one patch of photo. Each corner is
        // shared by about six triangles: it is looked up once.
        let cut = TriangleMesh(positions: positions.map { SIMD3<Float>($0) }, indices: indices).subdivided(longestEdge: step).sharingVertices()
        let points = cut.positions.map { SIMD3<Double>($0) }, corners = cut.indices, count = corners.count / 3
        guard !Task.isCancelled else { return nil }
        let grid = ClosestPointGrid(positions: source, indices: obj.mesh.indices)
        /// Texture coordinates of `p` in the scan triangle `t` (outside it, following its plane).
        @Sendable func uv(_ p: SIMD3<Double>, _ t: Int) -> SIMD2<Double>? {
            let i = (0..<3).map { Int(obj.mesh.indices[3 * t + $0]) }, k = (0..<3).map { obj.cornerUVIndices[3 * t + $0] }
            guard k.allSatisfy({ Int($0) < obj.uvs.count }) else { return nil }
            let a = source[i[0]], e = source[i[1]] - a, f = source[i[2]] - a, q = p - a
            let ee = simd_dot(e, e), ef = simd_dot(e, f), ff = simd_dot(f, f), qe = simd_dot(q, e), qf = simd_dot(q, f), d = ee * ff - ef * ef
            guard d > 1e-14 else { return nil }
            let v = min(3, max(-2, (ff * qe - ef * qf) / d)), w = min(3, max(-2, (ee * qf - ef * qe) / d))
            let u0 = SIMD2<Double>(obj.uvs[Int(k[0])]), u1 = SIMD2<Double>(obj.uvs[Int(k[1])]), u2 = SIMD2<Double>(obj.uvs[Int(k[2])])
            return u0 + (u1 - u0) * v + (u2 - u0) * w
        }
        let uvs = UnsafeMutableBufferPointer<SIMD2<Float>>.allocate(capacity: 3 * count), materials = UnsafeMutableBufferPointer<UInt16>.allocate(capacity: count)
        uvs.initialize(repeating: .zero)
        materials.initialize(repeating: .max) // no color nearby
        defer { uvs.deallocate(); materials.deallocate() }
        nonisolated(unsafe) let outUV = uvs, outMaterial = materials
        let near = UnsafeMutableBufferPointer<ClosestPointGrid.Hit?>.allocate(capacity: points.count)
        near.initialize(repeating: nil)
        defer { near.deallocate() }
        nonisolated(unsafe) let owns = near
        let chunk = 512
        /// In batches, so it can be abandoned if another scan is already being viewed.
        func inParallel(_ n: Int, _ body: @Sendable (Int) -> Void) -> Bool {
            let chunks = (n + chunk - 1) / chunk
            for from in stride(from: 0, to: chunks, by: 128) {
                if Task.isCancelled { return false }
                DispatchQueue.concurrentPerform(iterations: min(128, chunks - from)) { c in
                    for i in ((from + c) * chunk)..<min(n, (from + c + 1) * chunk) { body(i) }
                }
            }
            return true
        }
        guard inParallel(points.count, { owns[$0] = grid.closest(to: points[$0], maxDistance: maxDistance) }) else { return nil }
        guard inParallel(count, { t in
                let at = (0..<3).map { Int(corners[3 * t + $0]) }
                guard let hit = grid.closest(to: (points[at[0]] + points[at[1]] + points[at[2]]) / 3, maxDistance: maxDistance) else { return }
                var ok = true
                for k in 0..<3 {
                    let p = points[at[k]]
                    guard let shared = uv(p, hit.triangle) else { ok = false; break }
                    var best = shared
                    // The point closest to the corner itself matches the neighboring triangle better, unless it falls in
                    // another texture patch: then the triangle would cross the whole image.
                    if let own = owns[at[k]], obj.triangleMaterials[own.triangle] == obj.triangleMaterials[hit.triangle],
                       let u = uv(own.point, own.triangle), simd_distance(u, shared) < 0.006 { best = u }
                    outUV[3 * t + k] = SIMD2<Float>(best)
                }
                if ok { outMaterial[t] = obj.triangleMaterials[hit.triangle] }
        }) else { return nil }
        var out = OBJModel(mesh: TriangleMesh(positions: [], indices: []), uvs: [], cornerUVIndices: [], triangleMaterials: [], materials: obj.materials)
        // Corners that share a color share a vertex: otherwise, each one went to the GPU about six times.
        var shared = [UInt32](repeating: .max, count: points.count)
        for t in 0..<count where materials[t] != .max {
            for k in 0..<3 {
                let corner = Int(corners[3 * t + k]), uv = uvs[3 * t + k]
                if shared[corner] != .max, out.uvs[Int(shared[corner])] == uv {
                    out.mesh.indices.append(shared[corner])
                    out.cornerUVIndices.append(shared[corner])
                    continue
                }
                let i = UInt32(out.mesh.positions.count)
                shared[corner] = i
                out.mesh.positions.append(SIMD3<Float>(frame.inverse(points[corner])))
                out.uvs.append(uv)
                out.mesh.indices.append(i)
                out.cornerUVIndices.append(i)
            }
            out.triangleMaterials.append(materials[t])
        }
        return out.mesh.indices.isEmpty ? nil : out
    }

    static func vertexNormals(_ p: [SIMD3<Double>], _ indices: [UInt32]) -> [SIMD3<Double>] {
        var n = [SIMD3<Double>](repeating: .zero, count: p.count)
        for t in stride(from: 0, to: indices.count - 2, by: 3) {
            let a = Int(indices[t]), b = Int(indices[t + 1]), c = Int(indices[t + 2])
            let f = simd_cross(p[b] - p[a], p[c] - p[a])
            n[a] += f; n[b] += f; n[c] += f
        }
        return n.map { simd_length($0) > 0 ? simd_normalize($0) : .zero }
    }

    /// Coverage (cameras that see each triangle) of the part that is printed, to show it isolated like the other views.
    public static func printedCoverage(folder: SessionFolder) throws -> (mesh: TriangleMesh, views: [UInt8])? {
        guard let views = printedViews(folder: folder, texture: false) else { return nil }
        let manifest = try folder.readManifest()
        guard let raw = try? Data(contentsOf: folder.posesURL) else { throw ReconError.missingPoses }
        let poses = try ScanJSON.decoder().decode(PoseFile.self, from: raw)
        let (cameras, focal) = Diagnostics.cameras(folder: folder, manifest: manifest, poses: poses, frame: views.frame)
        var mm = views.mesh
        mm.positions = views.mesh.positions.map { SIMD3<Float>(views.frame.apply($0)) }
        return (views.mesh, CoverageAnalyzer.analyze(partMesh: mm, cameras: cameras, focalSource: focal).triangleViews)
    }

    /// Cameras that see each triangle of the OBJ (same order), for the coverage layer.
    public static func coverage(folder: SessionFolder) throws -> [UInt8] {
        let manifest = try folder.readManifest()
        guard let objURL = ReconOutputs.objURL(for: folder) else { throw ReconError.missingModel }
        guard let raw = try? Data(contentsOf: folder.posesURL) else { throw ReconError.missingPoses }
        let poses = try ScanJSON.decoder().decode(PoseFile.self, from: raw)
        let mesh = try OBJReader.read(url: objURL).mesh
        let tableUp = manifest.guided?.passes.first.flatMap { ARKitAlignmentFile.load(folder)?.alignment(pass: $0.id)?.upInModel }
        let frame = PartFrame.make(manifest: manifest, mesh: mesh, tableUp: tableUp)
        let (cameras, focal) = Diagnostics.cameras(folder: folder, manifest: manifest, poses: poses, frame: frame)
        return CoverageAnalyzer.analyze(partMesh: frame.transform(mesh), cameras: cameras, focalSource: focal).triangleViews
    }
}

// MARK: - Print bed and box with measurements

/// Viewer guides in the model frame: the bed grid (every 10 mm, like a slicer's) under the part as it goes into the STL,
/// and the box around it. This way you can see the actual size at a glance and how it rests.
public struct BedGuides: Sendable {
    /// Grid lines (thin ribbons) and box edges (thin prisms), in model coordinates.
    public var grid: TriangleMesh
    public var box: TriangleMesh
    /// Part size in mm (X, Y, Z of the STL).
    public var sizeMillimeters: SIMD3<Double>
    /// What the viewer camera orbits around.
    public var orbit: OrbitFrame
}

/// Viewer rotation as on a turntable: the axis is the bed's vertical through the center of the part's base, and the camera
/// looks at mid-height so the part does not leave the frame when zooming in. With the model's vertical (Y) and the center
/// of its box, a scan that RealityKit left lying down spun sideways, and a part with an overhang spun off-center.
public struct OrbitFrame: Sendable, Equatable {
    /// Point on the axis at mid-height, vertical (unit) and radius enclosing the part, in model coordinates.
    public var center: SIMD3<Float>
    public var up: SIMD3<Float>
    public var radius: Float

    public init(center: SIMD3<Float>, up: SIMD3<Float> = [0, 1, 0], radius: Float) {
        self.center = center
        self.up = up
        self.radius = radius
    }

    public init(frame: PartFrame, mesh: TriangleMesh) {
        let points = mesh.positions.map { frame.apply($0) }
        let zs = points.map(\.z)
        let bottom = zs.min() ?? 0, height = (zs.max() ?? 0) - bottom
        // Center of the cross section next to the base (from 4 to 12% of the height: above sheet remnants); the box of
        // those points without their outer 2%.
        var foot = points.filter { $0.z >= bottom + 0.04 * height && $0.z <= bottom + 0.12 * height }
        if foot.count < 12 { foot = points }
        func middle(_ v: [Double]) -> Double {
            guard !v.isEmpty else { return 0 }
            let s = v.sorted()
            return (s[s.count / 50] + s[s.count - 1 - s.count / 50]) / 2
        }
        let pivot = SIMD3(middle(foot.map(\.x)), middle(foot.map(\.y)), bottom + height / 2)
        let reach = points.map { simd_distance($0, pivot) }.max() ?? 1
        self.init(center: SIMD3<Float>(frame.rotation.inverse.act(pivot - frame.translation) / frame.scale),
                  up: SIMD3<Float>(simd_normalize(frame.rotation.inverse.act(SIMD3(0, 0, 1)))),
                  radius: Float(max(1e-4, reach / frame.scale)))
    }

    /// With the orientation the scan already stores (the sheet), without waiting to prepare the part for printing.
    public init(manifest: SessionManifest, mesh: TriangleMesh) {
        self.init(frame: PartFrame.make(manifest: manifest, mesh: mesh), mesh: mesh)
    }

    /// Almost the same framing (a mesh touch-up): no need to move the camera.
    public func isClose(to other: OrbitFrame) -> Bool {
        simd_distance(center, other.center) < 0.05 * radius && abs(radius - other.radius) < 0.05 * radius && simd_dot(up, other.up) > 0.9998
    }
}

extension ViewerLayers {
    public static func bedGuides(folder: SessionFolder) -> BedGuides? {
        guard let manifest = try? folder.readManifest(), let part = try? PartGeometry.load(folder: folder),
              !part.mesh.positions.isEmpty else { return nil }
        let frame = PartFrame.make(manifest: manifest, mesh: part.mesh, tableUp: part.tableUp)
        return bedGuides(frame: frame, mesh: part.mesh)
    }

    /// With the part frame (model → bed mm) and its mesh.
    public static func bedGuides(frame: PartFrame, mesh: TriangleMesh) -> BedGuides {
        var lo = SIMD3<Double>(repeating: .infinity), hi = -lo
        for v in mesh.positions {
            let q = frame.apply(v)
            lo = simd_min(lo, q)
            hi = simd_max(hi, q)
        }
        let size = hi - lo
        func toModel(_ q: SIMD3<Double>) -> SIMD3<Float> {
            SIMD3<Float>(frame.rotation.inverse.act(q - frame.translation) / frame.scale)
        }
        let width = max(0.15, max(size.x, size.y) / 500)
        var grid = TriangleMesh(positions: [], indices: [])
        let step = 10.0, margin = 20.0
        let x0 = (floor((lo.x - margin) / step)) * step, x1 = (ceil((hi.x + margin) / step)) * step
        let y0 = (floor((lo.y - margin) / step)) * step, y1 = (ceil((hi.y + margin) / step)) * step
        func ribbon(_ a: SIMD3<Double>, _ b: SIMD3<Double>, across: SIMD3<Double>, into mesh: inout TriangleMesh) {
            let base = UInt32(mesh.positions.count)
            let h = across * width / 2
            mesh.positions += [toModel(a - h), toModel(b - h), toModel(b + h), toModel(a + h)]
            mesh.indices += [base, base + 1, base + 2, base, base + 2, base + 3, base, base + 2, base + 1, base, base + 3, base + 2]
        }
        var x = x0
        // The bed, where the part rests in the STL (its lowest point), not on the table plane.
        let bed = lo.z
        while x <= x1 + 1e-9 { ribbon([x, y0, bed], [x, y1, bed], across: [1, 0, 0], into: &grid); x += step }
        var y = y0
        while y <= y1 + 1e-9 { ribbon([x0, y, bed], [x1, y, bed], across: [0, 1, 0], into: &grid); y += step }

        var box = TriangleMesh(positions: [], indices: [])
        let c = [SIMD3(lo.x, lo.y, lo.z), SIMD3(hi.x, lo.y, lo.z), SIMD3(hi.x, hi.y, lo.z), SIMD3(lo.x, hi.y, lo.z),
                 SIMD3(lo.x, lo.y, hi.z), SIMD3(hi.x, lo.y, hi.z), SIMD3(hi.x, hi.y, hi.z), SIMD3(lo.x, hi.y, hi.z)]
        let edges = [(0, 1), (1, 2), (2, 3), (3, 0), (4, 5), (5, 6), (6, 7), (7, 4), (0, 4), (1, 5), (2, 6), (3, 7)]
        for (i, j) in edges {
            let d = simd_normalize(c[j] - c[i])
            let side = abs(d.z) > 0.9 ? SIMD3<Double>(1, 0, 0) : SIMD3<Double>(0, 0, 1)
            ribbon(c[i], c[j], across: simd_normalize(simd_cross(d, side)), into: &box)
            ribbon(c[i], c[j], across: simd_normalize(simd_cross(d, simd_cross(d, side))), into: &box)
        }
        return BedGuides(grid: grid, box: box, sizeMillimeters: size, orbit: OrbitFrame(frame: frame, mesh: mesh))
    }
}

