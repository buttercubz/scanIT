import Foundation
import ScanCore
import simd

/// Volume of the part in the model system, deduced from the guided capture (center, radius and height measured by the
/// iPhone, and the table of each pass) and from the ARKit ↔ model alignment. Everything outside (table, floor, neighboring
/// objects, loose remnants) is cropped away before the STL and the diagnosis.
public struct CropVolume: Codable, Sendable, Equatable {
    /// Table plane: `normal · x ≥ offset` is kept.
    public struct Plane: Codable, Sendable, Equatable {
        public var pass: Int
        public var normal: [Double]
        public var offset: Double
        /// The cut at this plane is the base of the part: the hole is closed with a flat cap.
        public var capsBase: Bool
        /// After capping, the base is lowered by this (model units, against the normal) down to the paper as reconstructed:
        /// the cut goes above the sheet layer left by RealityKit and the part keeps its height.
        public var baseDrop: Double?
        /// mm per model unit (with the measured sheet): to remove the sheet flaps stuck to the foot.
        public var millimetersPerUnit: Double?

        public var n: SIMD3<Double> { SIMD3(normal[0], normal[1], normal[2]) }
        public func distance(_ p: SIMD3<Double>) -> Double { simd_dot(n, p) - offset }
    }

    /// The user can disable it (saved in `exports/crop.json`).
    public var enabled: Bool
    /// Vertical axis of the part (main pass) in the model.
    public var axisPoint: [Double]
    public var axisDirection: [Double]
    /// Radius of the cylinder and ends along the axis, in model units.
    public var radius: Double
    public var bottom: Double
    public var top: Double
    public var planes: [Plane]
    public var builtAt: Date

    public var axisP: SIMD3<Double> { SIMD3(axisPoint[0], axisPoint[1], axisPoint[2]) }
    public var axisD: SIMD3<Double> { SIMD3(axisDirection[0], axisDirection[1], axisDirection[2]) }

    public static func url(_ folder: SessionFolder) -> URL { folder.exportsDirectory.appending(path: "crop.json") }

    public static func load(_ folder: SessionFolder) -> CropVolume? {
        guard let data = try? Data(contentsOf: url(folder)) else { return nil }
        return try? ScanJSON.decoder().decode(CropVolume.self, from: data)
    }

    public func save(_ folder: SessionFolder) throws {
        try ScanJSON.encoder().encode(self).write(to: Self.url(folder), options: .atomic)
    }

    /// Inside the cylinder and between the heights (the table planes are applied separately, with an exact cut).
    public func containsLaterally(_ p: SIMD3<Double>) -> Bool {
        let v = p - axisP
        let h = simd_dot(v, axisD)
        guard h >= bottom, h <= top else { return false }
        return simd_length_squared(v - h * axisD) <= radius * radius
    }

    /// Builds the volume. `nil` if there is no data from the guided capture or from the alignment of its main pass.
    ///
    /// - Parameter sheet: calibration-sheet scale. Its plane (known precisely from the codes) is the surface the part rests
    ///   on: it is used to cut the base of the unflipped pass instead of the ARKit table, and above all when the iPhone
    ///   never measured the table (smooth part or low light). Without it, the whole sheet ended up inside the STL.
    /// - Parameter paper: height of the reconstructed paper above the plane of the codes (`SurfaceBias`). RealityKit leaves
    ///   a sheet layer somewhat above the real paper (+1 mm in low-light captures): without this the cut left it whole.
    /// - Parameter underside: whether the photos of the flipped part fit with the rest (`Underside`); `nil` = if its pass
    ///   was aligned.
    /// - Parameter raised: height of the risers under the part, in millimeters.
    public static func make(guided: GuidedCaptureInfo, alignments: ARKitAlignmentFile, sheet: MarkerScaleEstimate? = nil,
                            paper: SurfaceBias.Measurement? = nil, underside: Bool? = nil, raised: Double = 0) -> CropVolume? {
        guard let primary = guided.passes.first(where: { !$0.flipped }) ?? guided.passes.first,
              let a = alignments.alignment(pass: primary.id) else { return nil }
        let s = a.scale // model units per meter
        let multiPass = underside ?? guided.passes.contains { $0.flipped && alignments.alignment(pass: $0.id) != nil }
        let center = primary.center.simd
        let up = a.upInModel
        // Generous margins: the iPhone's radius and height are approximate (mask + ARKit points).
        let radius = (max(primary.radius, 0.005) * 1.35 + 0.012) * s
        let height = max(primary.height, 0.01)
        let tableY = primary.tableHeight ?? (center.y - height / 2)
        let bottom = (tableY - center.y - 0.004) * s
        let top = (tableY + height * 1.35 + 0.015 - center.y) * s

        let sheetPlane = sheet.flatMap { Self.sheetPlane($0) }
        var planes: [Plane] = []
        for pass in guided.passes {
            // The unflipped pass rests on the sheet: its plane rules (see below).
            if sheetPlane != nil, !pass.flipped { continue }
            guard let table = pass.tableHeight, let ap = alignments.alignment(pass: pass.id) else { continue }
            let n = ap.upInModel
            // The risers were under the part in its position; flipped, it is assumed to rest on the table.
            let onTable = ap.toModel(SIMD3(pass.center.x, table + (pass.flipped ? 0 : raised / 1000), pass.center.z))
            // With a single pass the base was not photographed: it is cut just above the table and capped flat. With a
            // flipped part, the face that touched the table is there: it is cut slightly below to keep it.
            let epsilon = (multiPass ? -0.001 : 0.0006) * s
            planes.append(Plane(pass: pass.id, normal: [n.x, n.y, n.z], offset: simd_dot(n, onTable) + epsilon,
                                capsBase: !multiPass))
        }
        let p = a.toModel(center)
        var bottomOnAxis = bottom, topOnAxis = top
        if let (n, offsetMM, k) = sheetPlane {
            planes.append(sheetBase(normal: n, offsetMillimeters: offsetMM, millimetersPerUnit: k, paper: paper, raised: raised,
                                    multiPass: multiPass, pass: guided.passes.first { !$0.flipped }?.id ?? primary.id))
            // The cylinder starts at the sheet (if the iPhone placed the part by eye, its assumed "table" could end up
            // above the real base and cut it off).
            let along = simd_dot(n, up)
            if abs(along) > 0.5 {
                let h = (offsetMM / k - simd_dot(n, p)) / along
                bottomOnAxis = min(bottom, h - 0.004 * s)
                topOnAxis = max(top, h + (height * 1.35 + 0.015) * s)
            }
        }
        return CropVolume(enabled: true, axisPoint: [p.x, p.y, p.z], axisDirection: [up.x, up.y, up.z], radius: radius,
                          bottom: bottomOnAxis, top: topOnAxis, planes: planes, builtAt: Date())
    }

    /// Cut by the sheet plane. Same criterion as with the table: a single pass → cut above the sheet layer and cap; with
    /// the part flipped → 1 mm below to keep the supporting face, which was photographed.
    static func sheetBase(normal n: SIMD3<Double>, offsetMillimeters offsetMM: Double, millimetersPerUnit k: Double,
                          paper: SurfaceBias.Measurement?, raised: Double = 0, multiPass: Bool, pass: Int) -> Plane {
        if raised > 0 {
            // On risers there is no paper next to the base: cut just above their tips and base at their height.
            let margin = 0.5
            return Plane(pass: pass, normal: [n.x, n.y, n.z], offset: (offsetMM + raised + (multiPass ? -margin : margin)) / k,
                         capsBase: !multiPass, baseDrop: multiPass ? nil : margin / k, millimetersPerUnit: multiPass ? nil : k)
        }
        var epsilon = (multiPass ? -1.0 : 0.6) / k
        var drop: Double?
        if !multiPass, let paper, paper.spreadMillimeters < 0.6, abs(paper.millimeters) < 3 {
            // Cut above the reconstructed sheet layer (median + 3σ + 0.4 mm) and base at the level of that sheet.
            let cut = max(paper.millimeters + 3 * paper.spreadMillimeters + 0.4, 0.6)
            epsilon = cut / k
            drop = (cut - paper.millimeters) / k
        } else if !multiPass {
            // Without a reliable measurement of the paper (little sheet reconstructed, or smooth and noisy next to the
            // part): cut at 1 mm and base on the plane of the codes. Without lowering it, the part lost that millimeter of
            // height.
            epsilon = 1.0 / k
            drop = 1.0 / k
        }
        return Plane(pass: pass, normal: [n.x, n.y, n.z], offset: offsetMM / k + epsilon, capsBase: !multiPass,
                     baseDrop: drop, millimetersPerUnit: drop == nil ? nil : k)
    }

    /// Manual mode with the sheet: without ARKit there is no volume measured by the iPhone, but the sheet gives the plane
    /// the part rests on precisely. Volume: a cylinder perpendicular to the sheet that wraps everything left above it (the
    /// mesh already comes isolated by the masks or bounded to the part), with the base cut of guided mode. Without this the
    /// sheet (or a piece of it under the part) ended up in the STL.
    /// - Parameter multiPass: there are photos of the flipped part (its base was photographed: it is not capped).
    public static func make(sheet: MarkerScaleEstimate, mesh: TriangleMesh, paper: SurfaceBias.Measurement?,
                            multiPass: Bool, raised: Double = 0) -> CropVolume? {
        guard let (n, offsetMM, k) = sheetPlane(sheet) else { return nil }
        let plane = offsetMM / k
        // What is more than 1.5 mm above the sheet (or above the risers).
        let above = mesh.positions.map(SIMD3<Double>.init).filter { (simd_dot(n, $0) - plane) * k > 1.5 + raised }
        guard above.count >= 100 else { return nil }
        // Axis through the center of the footprint (median per coordinate: a few remnants do not shift it).
        let onPlane = above.map { $0 - (simd_dot(n, $0) - plane) * n }
        func median(_ v: [Double]) -> Double { let s = v.sorted(); return s[s.count / 2] }
        let center = SIMD3(median(onPlane.map(\.x)), median(onPlane.map(\.y)), median(onPlane.map(\.z)))
        let radius = onPlane.map { simd_distance($0, center) }.max()! * 1.02 + 2 / k
        let top = above.map { simd_dot(n, $0) - plane }.max()! * 1.02 + 2 / k
        let base = sheetBase(normal: n, offsetMillimeters: offsetMM, millimetersPerUnit: k, paper: paper, raised: raised, multiPass: multiPass, pass: 0)
        return CropVolume(enabled: true, axisPoint: [center.x, center.y, center.z], axisDirection: [n.x, n.y, n.z],
                          radius: radius, bottom: -5 / k, top: top, planes: [base], builtAt: Date())
    }

    /// Sheet plane in the model: normal (unit, toward the part's side), offset in mm of the scaled model and the scale (mm
    /// per model unit). From p_sheet = R · (k · p) + t, the plane z_sheet = 0 is n · p = −t_z / k with n = R⁻¹ · ẑ.
    static func sheetPlane(_ e: MarkerScaleEstimate) -> (SIMD3<Double>, Double, Double)? {
        let k = 1000 * e.factor
        guard k > 0, e.sheetTranslationMillimeters.count == 3, e.sheetRotation.count == 4,
              e.residualRMSMillimeters < 3 else { return nil }
        let n = simd_normalize(e.rotation.inverse.act(SIMD3(0, 0, 1)))
        return (n, -e.sheetTranslationMillimeters[2], k)
    }

    /// The volume enlarged to as far as the part reaches according to the photos (`SilhouetteCarve`) and, if it had no
    /// base, with the one derived from them. It never shrinks: the iPhone estimate can fall short, not be excessive.
    public func extended(extent: SilhouetteCarve.Extent?, basePlane: Plane?) -> CropVolume {
        var c = self
        if let e = extent {
            c.bottom = min(bottom, e.bottom)
            c.top = max(top, e.top)
            c.radius = max(radius, e.radius)
        }
        if let basePlane {
            // Replaces the ARKit table (the sheet one does not get here: it is precise).
            c.planes.removeAll { $0.capsBase && $0.millimetersPerUnit == nil }
            if !c.planes.contains(where: \.capsBase) { c.planes.append(basePlane) }
        }
        return c
    }

    /// Same volume except for the date and the user's switch.
    public func hasSameGeometry(as other: CropVolume) -> Bool {
        var a = self, b = other
        a.builtAt = .distantPast; b.builtAt = .distantPast
        a.enabled = true; b.enabled = true
        return a == b
    }
}

/// Mesh cropping with a `CropVolume`.
public enum MeshCrop {
    public struct Report: Codable, Sendable, Equatable {
        public var trianglesBefore: Int
        public var trianglesAfter: Int
        public var componentsRemoved: Int
        public var capTriangles: Int
    }

    /// Crops: exact cut by the table planes, drop what falls outside the cylinder, drop the small loose pieces and, if the
    /// cut is the base of the part, a flat cap.
    /// `carved` (per vertex of `mesh`): remnants that fall outside the part's silhouette in the photos (`SilhouetteCarve`).
    public static func apply(_ volume: CropVolume, to mesh: TriangleMesh, minComponentFraction: Double = 0.03,
                             carved: [Bool]? = nil) -> (TriangleMesh, Report) {
        var positions = mesh.positions.map { SIMD3<Double>($0) }
        var triangles: [SIMD3<UInt32>] = stride(from: 0, to: mesh.indices.count - 2, by: 3).map {
            SIMD3(mesh.indices[$0], mesh.indices[$0 + 1], mesh.indices[$0 + 2])
        }
        let before = triangles.count

        // How far the mesh continued below each cut (paper, or the real base).
        let below = volume.planes.map { plane in
            -(positions.lazy.filter { volume.containsLaterally($0) }.map { plane.distance($0) }.min() ?? 0)
        }

        for plane in volume.planes { triangles = clip(triangles, positions: &positions, plane: plane) }

        // Side and height: by the triangle's center (what is outside is surroundings, far from the part).
        triangles = triangles.filter { t in
            volume.containsLaterally((positions[Int(t.x)] + positions[Int(t.y)] + positions[Int(t.z)]) / 3)
        }

        // Sheet flaps left stuck to the foot of the part (above the cut, outside its footprint). With `carved`, also the
        // remnants (a lifted piece of sheet, taller than a flap) that fall outside the part's silhouette in the photos and
        // outside its footprint.
        for plane in volume.planes where plane.capsBase && plane.baseDrop != nil {
            if let k = plane.millimetersPerUnit {
                triangles = removeSkirt(triangles, positions: &positions, plane: plane, millimetersPerUnit: k, carved: carved)
            }
        }

        let (kept, removed) = dropSmallComponents(triangles, positions: positions, minFraction: minComponentFraction)
        triangles = kept

        // Triangles left lying in the cut plane: the cap covers them (otherwise, double layers at the base).
        for plane in volume.planes where plane.capsBase {
            let tolerance = planeTolerance(plane)
            triangles.removeAll { t in
                abs(plane.distance(positions[Int(t.x)])) <= tolerance && abs(plane.distance(positions[Int(t.y)])) <= tolerance
                    && abs(plane.distance(positions[Int(t.z)])) <= tolerance
            }
        }

        var capTriangles = 0
        for (plane, below) in zip(volume.planes, below) where plane.capsBase {
            let cap = capHoles(triangles, positions: &positions, plane: plane)
            capTriangles += cap.count
            triangles += cap
            // Base at the level of the reconstructed paper: the cut edge and the cap are lowered (the bottom strip is
            // stretched). If the mesh ended right there (an already clean base, with no paper underneath), it is not
            // lowered beyond what there was: when the scale changed, the cut grazed it and the part grew 1 mm in height.
            if let full = plane.baseDrop, case let drop = below < full / 2 ? max(0, below) : full, drop > 0, !cap.isEmpty {
                let tolerance = max(volume.radius, 1e-9) * 1e-6
                var onPlane = Set<UInt32>()
                for t in triangles { for v in [t.x, t.y, t.z] where abs(plane.distance(positions[Int(v)])) <= tolerance { onPlane.insert(v) } }
                for v in onPlane { positions[Int(v)] -= drop * plane.n }
            }
        }

        // Compact: drop the vertices no triangle uses anymore.
        var remap = [UInt32](repeating: .max, count: positions.count)
        var out: [SIMD3<Float>] = []
        var indices: [UInt32] = []
        indices.reserveCapacity(triangles.count * 3)
        for t in triangles {
            for v in [t.x, t.y, t.z] {
                if remap[Int(v)] == .max {
                    remap[Int(v)] = UInt32(out.count)
                    out.append(SIMD3<Float>(positions[Int(v)]))
                }
                indices.append(remap[Int(v)])
            }
        }
        return (TriangleMesh(positions: out, indices: indices),
                Report(trianglesBefore: before, trianglesAfter: triangles.count, componentsRemoved: removed, capTriangles: capTriangles))
    }

    /// Triangle of a remnant: two or three of its vertices fall outside the silhouette (the vertices created by the cut are
    /// not in `carved` and count as inside).
    static func isCarved(_ t: SIMD3<UInt32>, _ carved: [Bool]) -> Bool {
        func c(_ v: UInt32) -> Int { Int(v) < carved.count && carved[Int(v)] ? 1 : 0 }
        return c(t.x) + c(t.y) + c(t.z) >= 2
    }

    /// Approximate crop of the textured OBJ (by whole triangles, without cutting): for the textured images and the viewer.
    /// The exported geometry comes from `apply`.
    public static func applyTextured(_ volume: CropVolume, to obj: OBJModel, minComponentFraction: Double = 0.03,
                                     carved: [Bool]? = nil) -> OBJModel {
        let p = obj.mesh.positions.map { SIMD3<Double>($0) }
        let n = obj.mesh.triangleCount
        var keep = [Bool](repeating: false, count: n)
        var triangles: [SIMD3<UInt32>] = []
        var original: [Int] = []
        for t in 0..<n {
            let i = SIMD3(obj.mesh.indices[3 * t], obj.mesh.indices[3 * t + 1], obj.mesh.indices[3 * t + 2])
            if let carved, carved.count == p.count, isCarved(i, carved), volume.planes.contains(where: { plane in
                guard plane.capsBase, let k = plane.millimetersPerUnit else { return false }
                return max(plane.distance(p[Int(i.x)]), plane.distance(p[Int(i.y)]), plane.distance(p[Int(i.z)])) < SilhouetteCarve.baseBandMillimeters / k
            }) { continue }
            let c = (p[Int(i.x)] + p[Int(i.y)] + p[Int(i.z)]) / 3
            guard volume.containsLaterally(c), volume.planes.allSatisfy({ $0.distance(c) >= 0 }) else { continue }
            triangles.append(i)
            original.append(t)
        }
        let candidates = triangles
        // The same flaps and remnants of sheet or table next to the foot that are removed from the mesh being printed (here
        // without moving vertices: the texture does not deform).
        for plane in volume.planes where plane.capsBase && plane.baseDrop != nil {
            if let k = plane.millimetersPerUnit {
                var scratch = p
                triangles = removeSkirt(triangles, positions: &scratch, plane: plane, millimetersPerUnit: k, carved: carved)
            }
        }
        // Each remaining triangle goes back to its position in the OBJ (the flap cleanup filters the list).
        func key(_ k: SIMD3<UInt32>) -> UInt64 { UInt64(k.x) << 42 | UInt64(k.y) << 21 | UInt64(k.z) }
        let (kept, _) = dropSmallComponents(triangles, positions: p, minFraction: minComponentFraction)
        let keptSet = Set(kept.map(key))
        for (k, t) in zip(candidates, original) where keptSet.contains(key(k)) {
            keep[t] = true
        }
        var out = obj
        var indices: [UInt32] = [], corners: [UInt32] = [], materials: [UInt16] = []
        let hasCorners = obj.cornerUVIndices.count == obj.mesh.indices.count
        let hasMaterials = obj.triangleMaterials.count == n
        for t in 0..<n where keep[t] {
            indices += obj.mesh.indices[(3 * t)..<(3 * t + 3)]
            if hasCorners { corners += obj.cornerUVIndices[(3 * t)..<(3 * t + 3)] }
            if hasMaterials { materials.append(obj.triangleMaterials[t]) }
        }
        out.mesh = TriangleMesh(positions: obj.mesh.positions, indices: indices)
        if hasCorners { out.cornerUVIndices = corners }
        if hasMaterials { out.triangleMaterials = materials }
        return out
    }

    // MARK: - Cut by a plane

    /// Sutherland–Hodgman of each triangle against the plane; the new vertices are shared per edge, so the cut edge is
    /// closed (no cracks) and can be capped.
    static func clip(_ triangles: [SIMD3<UInt32>], positions: inout [SIMD3<Double>], plane: CropVolume.Plane) -> [SIMD3<UInt32>] {
        var d = positions.map { plane.distance($0) }
        var edgeVertex: [UInt64: UInt32] = [:]
        func cut(_ a: UInt32, _ b: UInt32) -> UInt32 {
            let key = a < b ? UInt64(a) << 32 | UInt64(b) : UInt64(b) << 32 | UInt64(a)
            if let v = edgeVertex[key] { return v }
            let da = d[Int(a)], db = d[Int(b)]
            let t = da / (da - db)
            let p = positions[Int(a)] + (positions[Int(b)] - positions[Int(a)]) * t
            let v = UInt32(positions.count)
            positions.append(p)
            d.append(0)
            edgeVertex[key] = v
            return v
        }
        var out: [SIMD3<UInt32>] = []
        out.reserveCapacity(triangles.count)
        for t in triangles {
            let vs = [t.x, t.y, t.z]
            let inside = vs.map { d[Int($0)] >= 0 }
            let count = inside.filter { $0 }.count
            if count == 3 { out.append(t); continue }
            if count == 0 { continue }
            var poly: [UInt32] = []
            for i in 0..<3 {
                let a = vs[i], b = vs[(i + 1) % 3]
                let ina = inside[i], inb = inside[(i + 1) % 3]
                if ina { poly.append(a) }
                if ina != inb { poly.append(cut(a, b)) }
            }
            for k in 1..<(poly.count - 1) { out.append(SIMD3(poly[0], poly[k], poly[k + 1])) }
        }
        return out
    }

    // MARK: - Components

    static func dropSmallComponents(_ triangles: [SIMD3<UInt32>], positions: [SIMD3<Double>], minFraction: Double)
        -> ([SIMD3<UInt32>], Int) {
        guard !triangles.isEmpty else { return (triangles, 0) }
        var parent = Array(0..<positions.count)
        func find(_ x: Int) -> Int {
            var x = x
            while parent[x] != x { parent[x] = parent[parent[x]]; x = parent[x] }
            return x
        }
        func union(_ a: Int, _ b: Int) {
            let ra = find(a), rb = find(b)
            if ra != rb { parent[ra] = rb }
        }
        for t in triangles {
            union(Int(t.x), Int(t.y))
            union(Int(t.y), Int(t.z))
        }
        var area: [Int: Double] = [:]
        for t in triangles {
            let a = positions[Int(t.x)], b = positions[Int(t.y)], c = positions[Int(t.z)]
            area[find(Int(t.x)), default: 0] += simd_length(simd_cross(b - a, c - a)) / 2
        }
        let largest = area.values.max() ?? 0
        let keep = Set(area.filter { $0.value >= minFraction * largest }.keys)
        return (triangles.filter { keep.contains(find(Int($0.x))) }, area.count - keep.count)
    }

    // MARK: - Flat cap

    /// Loops of boundary edges lying in the plane → ear-clipping triangulation, facing out of the part (−plane normal).
    /// Sheet flaps stuck to the foot: triangles that rise no more than 1.5 mm above the cut and fall outside the footprint
    /// (with a 2 mm margin) of what is above 3 mm. They are removed and the edge they leave is lowered to the cut plane so
    /// the cap closes it. If there is nothing above (flat, thin part), it is left alone.
    ///
    /// With `carved` (vertices outside the part's silhouette in the photos, `SilhouetteCarve`), the remnants do not count
    /// for the footprint and are removed if they are outside it up to `SilhouetteCarve.baseBandMillimeters` above the cut;
    /// their edge is also lowered to the plane.
    static func removeSkirt(_ triangles: [SIMD3<UInt32>], positions: inout [SIMD3<Double>], plane: CropVolume.Plane,
                            millimetersPerUnit k: Double, carved: [Bool]? = nil) -> [SIMD3<UInt32>] {
        guard k > 0 else { return triangles }
        // For the footprint, one vertex outside the silhouette is enough to exclude a triangle (a remnant's edge does not
        // enlarge it); outside the footprint, far from the part, one is also enough to remove it.
        func touchesRemnant(_ t: SIMD3<UInt32>) -> Bool {
            guard let carved else { return false }
            return [t.x, t.y, t.z].contains { Int($0) < carved.count && carved[Int($0)] }
        }
        let n = simd_normalize(plane.n)
        let helper: SIMD3<Double> = abs(n.x) < 0.9 ? [1, 0, 0] : [0, 1, 0]
        let u = simd_normalize(simd_cross(helper, n)), v = simd_cross(n, u)
        let cell = 1 / k, band = 1.5 / k, upper = 3 / k
        // Only the section of the part next to the base (from 3 to 15 mm): the shadow of an overhanging portion (the head
        // of a blower, the handle of a cup) is not footprint, and the sheet left underneath is a remnant.
        let footprintTop = 15 / k
        func key(_ p: SIMD3<Double>) -> SIMD2<Int32> {
            SIMD2(Int32((simd_dot(p, u) / cell).rounded(.down)), Int32((simd_dot(p, v) / cell).rounded(.down)))
        }
        // Footprint of what rises 3 mm: the whole triangles rasterized (a decimated mesh has large faces and few vertices;
        // with only the vertices there would be holes in the footprint).
        var footprint = Set<SIMD2<Int32>>()
        for t in triangles where !touchesRemnant(t) {
            let a = positions[Int(t.x)], b = positions[Int(t.y)], c = positions[Int(t.z)]
            guard max(plane.distance(a), plane.distance(b), plane.distance(c)) > upper,
                  min(plane.distance(a), plane.distance(b), plane.distance(c)) < footprintTop else { continue }
            let longest = max(simd_distance(a, b), simd_distance(b, c), simd_distance(c, a))
            let m = min(200, max(1, Int((longest / (0.5 * cell)).rounded(.up))))
            for i in 0...m { for j in 0...(m - i) {
                let wa = Double(i) / Double(m), wb = Double(j) / Double(m)
                footprint.insert(key(a * wa + b * wb + c * (1 - wa - wb)))
            } }
        }
        guard !footprint.isEmpty else { return triangles }
        var dilated = footprint
        for c in footprint {
            for dx in Int32(-2)...2 { for dy in Int32(-2)...2 where dx * dx + dy * dy <= 4 { dilated.insert(c &+ SIMD2(dx, dy)) } }
        }
        // Vertical walls only give the outline of the section: its interior is also footprint (what cannot be reached from
        // outside without crossing the outline).
        let interior = Self.enclosed(by: dilated)
        footprint.formUnion(interior)
        dilated.formUnion(interior)
        let remnantBand = SilhouetteCarve.baseBandMillimeters / k
        var kept: [SIMD3<UInt32>] = []
        kept.reserveCapacity(triangles.count)
        var removed = 0
        // Vertices of the removed remnants: their edge can be taller than a flap and is also lowered to the plane.
        var remnantVertices = Set<UInt32>()
        for t in triangles {
            let a = positions[Int(t.x)], b = positions[Int(t.y)], c = positions[Int(t.z)]
            let centroid = key((a + b + c) / 3)
            let outside = !dilated.contains(centroid)
            if outside, max(plane.distance(a), plane.distance(b), plane.distance(c)) < band {
                removed += 1
                continue
            }
            // A remnant is already marked as outside the silhouette in the photos: being outside the footprint, without
            // margin, is enough. Only next to the base: what is left of the sheet is there, and higher up a thin part (a
            // cable) may fall outside a mask that does not capture it whole.
            if !footprint.contains(centroid), touchesRemnant(t), max(plane.distance(a), plane.distance(b), plane.distance(c)) < remnantBand {
                removed += 1
                remnantVertices.formUnion([t.x, t.y, t.z])
                continue
            }
            kept.append(t)
        }
        guard removed > 0 else { return triangles }
        var directed = Set<UInt64>()
        for t in kept { for (p, q) in [(t.x, t.y), (t.y, t.z), (t.z, t.x)] { directed.insert(UInt64(p) << 32 | UInt64(q)) } }
        for e in directed {
            let p = UInt32(e >> 32), q = UInt32(e & 0xFFFF_FFFF)
            guard !directed.contains(UInt64(q) << 32 | UInt64(p)) else { continue }
            for i in [p, q] {
                let d = plane.distance(positions[Int(i)])
                let limit = remnantVertices.contains(i) ? remnantBand : band * 1.001
                if d > 0, d < limit { positions[Int(i)] -= d * n }
            }
        }
        return kept
    }

    /// Cells surrounded by `cells` (they cannot be reached from outside their box without passing through a cell of
    /// `cells`).
    static func enclosed(by cells: Set<SIMD2<Int32>>) -> Set<SIMD2<Int32>> {
        guard let first = cells.first else { return [] }
        var lo = first, hi = first
        for c in cells { lo = simd_min(lo, c); hi = simd_max(hi, c) }
        lo &-= 1; hi &+= 1
        let w = Int(hi.x - lo.x + 1), h = Int(hi.y - lo.y + 1)
        guard w * h <= 4_000_000 else { return [] }
        var outside = [Bool](repeating: false, count: w * h)
        var stack = [SIMD2<Int32>(lo.x, lo.y)]
        outside[0] = true
        while let c = stack.popLast() {
            for d in [SIMD2<Int32>(1, 0), SIMD2(-1, 0), SIMD2(0, 1), SIMD2(0, -1)] {
                let n = c &+ d
                guard n.x >= lo.x, n.y >= lo.y, n.x <= hi.x, n.y <= hi.y else { continue }
                let i = Int(n.y - lo.y) * w + Int(n.x - lo.x)
                guard !outside[i], !cells.contains(n) else { continue }
                outside[i] = true
                stack.append(n)
            }
        }
        var inside = Set<SIMD2<Int32>>()
        for y in 0..<h { for x in 0..<w where !outside[y * w + x] {
            let c = SIMD2<Int32>(lo.x + Int32(x), lo.y + Int32(y))
            if !cells.contains(c) { inside.insert(c) }
        } }
        return inside
    }

    /// Caps the base: the edges left by the cut on the plane, as polygons with holes. A loop inside another is a through
    /// hole (it is not capped: before, the base closed the holes from below and they ended up blind); inside a hole,
    /// another island is cap again. Loops that touch at a vertex are separated.
    static func capHoles(_ triangles: [SIMD3<UInt32>], positions: inout [SIMD3<Double>], plane: CropVolume.Plane) -> [SIMD3<UInt32>] {
        // Directed boundary edges: those without an opposite twin.
        var directed = Set<UInt64>()
        for t in triangles {
            for (a, b) in [(t.x, t.y), (t.y, t.z), (t.z, t.x)] { directed.insert(UInt64(a) << 32 | UInt64(b)) }
        }
        let tolerance = Self.planeTolerance(plane)
        var outgoing: [UInt32: [UInt32]] = [:]
        for key in directed.sorted() {
            let a = UInt32(key >> 32), b = UInt32(key & 0xFFFF_FFFF)
            guard !directed.contains(UInt64(b) << 32 | UInt64(a)) else { continue }
            guard abs(plane.distance(positions[Int(a)])) <= tolerance, abs(plane.distance(positions[Int(b)])) <= tolerance else { continue }
            outgoing[a, default: []].append(b)
        }
        // Basis of the plane to go to 2D.
        let n = simd_normalize(plane.n)
        let helper: SIMD3<Double> = abs(n.x) < 0.9 ? [1, 0, 0] : [0, 1, 0]
        let u = simd_normalize(simd_cross(helper, n)), v = simd_cross(n, u)

        // Closed walks over unused edges, split into simple cycles where they repeat a vertex.
        var loops: [[UInt32]] = []
        for start in outgoing.keys.sorted() {
            while let first = outgoing[start]?.popLast() {
                var walk: [UInt32] = [start]
                var cur = first
                var steps = 0
                while cur != start, steps < 5_000_000, let nxt = outgoing[cur]?.popLast() {
                    walk.append(cur)
                    cur = nxt
                    steps += 1
                }
                guard cur == start else { continue } // open chain: cannot be capped
                var stack: [UInt32] = []
                var at: [UInt32: Int] = [:]
                for w in walk {
                    if let i = at[w] {
                        if stack.count - i >= 3 { loops.append(Array(stack[i...])) }
                        for x in stack[(i + 1)...] { at[x] = nil }
                        stack.removeSubrange((i + 1)...)
                    } else {
                        at[w] = stack.count
                        stack.append(w)
                    }
                }
                if stack.count >= 3 { loops.append(stack) }
            }
        }
        let polys = loops.map { $0.map { SIMD2(simd_dot(positions[Int($0)], u), simd_dot(positions[Int($0)], v)) } }
        let areas = polys.map { abs(signedArea($0)) }

        // Nesting: how many larger loops contain each one (even = cap, odd = hole) and which is its parent.
        var depth = [Int](repeating: 0, count: loops.count)
        var parent = [Int?](repeating: nil, count: loops.count)
        for i in loops.indices where areas[i] > 0 {
            let q = (polys[i][0] + polys[i][1]) / 2
            let containing = loops.indices.filter { $0 != i && areas[$0] > areas[i] && Self.contains(polys[$0], q) }
            depth[i] = containing.count
            parent[i] = containing.min { areas[$0] < areas[$1] }
        }

        var out: [SIMD3<UInt32>] = []
        for o in loops.indices where depth[o] % 2 == 0 && areas[o] > 0 {
            var ringIdx = loops[o], ringPts = polys[o]
            if signedArea(ringPts) < 0 { ringIdx.reverse(); ringPts.reverse() }
            let holes = loops.indices.filter { depth[$0] % 2 == 1 && parent[$0] == o && areas[$0] > 0 }
            // Huge boundaries without holes (raw meshes with millions of faces): fan from the center, linear.
            if holes.isEmpty, ringIdx.count > 6000 {
                var centroid = SIMD3<Double>.zero
                for i in ringIdx { centroid += positions[Int(i)] }
                let c = UInt32(positions.count)
                positions.append(centroid / Double(ringIdx.count))
                for k in 0..<ringIdx.count { out.append(SIMD3(c, ringIdx[(k + 1) % ringIdx.count], ringIdx[k])) }
                continue
            }
            // Each hole is joined to the outline with a "bridge" from its rightmost vertex to the nearest outline vertex
            // visible without crossing any edge; a single polygon remains that ear clipping accepts.
            var pending = holes.map { h -> (idx: [UInt32], pts: [SIMD2<Double>]) in
                var idx = loops[h], pts = polys[h]
                if signedArea(pts) > 0 { idx.reverse(); pts.reverse() }
                return (idx, pts)
            }
            pending.sort { ($0.pts.map(\.x).max() ?? 0) > ($1.pts.map(\.x).max() ?? 0) }
            for (h, hole) in pending.enumerated() {
                guard let m = hole.pts.indices.max(by: { hole.pts[$0].x < hole.pts[$1].x }) else { continue }
                let mp = hole.pts[m]
                let others = pending[(h + 1)...].map(\.pts)
                let candidates = ringPts.indices.sorted { simd_distance_squared(ringPts[$0], mp) < simd_distance_squared(ringPts[$1], mp) }
                guard let k = candidates.prefix(500).first(where: {
                    Self.segmentIsClear(mp, ringPts[$0], rings: [ringPts, hole.pts] + others)
                }) else { continue } // no possible bridge: the hole stays covered (as before)
                let hIdx = Array(hole.idx[m...] + hole.idx[..<m]), hPts = Array(hole.pts[m...] + hole.pts[..<m])
                ringIdx = Array(ringIdx[...k]) + hIdx + [hole.idx[m], ringIdx[k]] + Array(ringIdx[(k + 1)...])
                ringPts = Array(ringPts[...k]) + hPts + [mp, ringPts[k]] + Array(ringPts[(k + 1)...])
            }
            for e in earClip(ringPts) {
                // CCW in (u, v) is normal +n; the cap faces −n (out of the part, toward the table).
                out.append(SIMD3(ringIdx[e.0], ringIdx[e.2], ringIdx[e.1]))
            }
        }
        return out
    }

    static func planeTolerance(_ plane: CropVolume.Plane) -> Double { 1e-6 * max(1e-9, plane.offset.magnitude + 1) }

    /// Point inside a polygon (even-odd rule).
    static func contains(_ poly: [SIMD2<Double>], _ q: SIMD2<Double>) -> Bool {
        var inside = false
        var j = poly.count - 1
        for i in 0..<poly.count {
            let a = poly[i], b = poly[j]
            if (a.y > q.y) != (b.y > q.y), q.x < (b.x - a.x) * (q.y - a.y) / (b.y - a.y) + a.x { inside.toggle() }
            j = i
        }
        return inside
    }

    /// The segment a–b does not cross any edge (those touching a or b at an end do not count).
    static func segmentIsClear(_ a: SIMD2<Double>, _ b: SIMD2<Double>, rings: [[SIMD2<Double>]]) -> Bool {
        func orient(_ p: SIMD2<Double>, _ q: SIMD2<Double>, _ r: SIMD2<Double>) -> Double {
            (q.x - p.x) * (r.y - p.y) - (q.y - p.y) * (r.x - p.x)
        }
        for ring in rings {
            for i in 0..<ring.count {
                let c = ring[i], d = ring[(i + 1) % ring.count]
                if c == a || c == b || d == a || d == b { continue }
                let o1 = orient(a, b, c), o2 = orient(a, b, d), o3 = orient(c, d, a), o4 = orient(c, d, b)
                if (o1 > 0) != (o2 > 0), (o3 > 0) != (o4 > 0), o1 != 0, o2 != 0, o3 != 0, o4 != 0 { return false }
            }
        }
        return true
    }

    static func signedArea(_ p: [SIMD2<Double>]) -> Double {
        var s = 0.0
        for i in 0..<p.count {
            let a = p[i], b = p[(i + 1) % p.count]
            s += a.x * b.y - b.x * a.y
        }
        return s / 2
    }

    /// Ear clipping of a simple CCW polygon. Returns local indices.
    static func earClip(_ p: [SIMD2<Double>]) -> [(Int, Int, Int)] {
        var idx = Array(0..<p.count)
        var out: [(Int, Int, Int)] = []
        func cross(_ o: SIMD2<Double>, _ a: SIMD2<Double>, _ b: SIMD2<Double>) -> Double {
            (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x)
        }
        func inside(_ q: SIMD2<Double>, _ a: SIMD2<Double>, _ b: SIMD2<Double>, _ c: SIMD2<Double>) -> Bool {
            cross(a, b, q) >= 0 && cross(b, c, q) >= 0 && cross(c, a, q) >= 0
        }
        var guardCount = 0
        var i = 0
        while idx.count > 3, guardCount < idx.count * 2 + 16 {
            let n = idx.count
            let ia = idx[(i + n - 1) % n], ib = idx[i % n], ic = idx[(i + 1) % n]
            let a = p[ia], b = p[ib], c = p[ic]
            var isEar = cross(a, b, c) > 0
            if isEar {
                for k in idx where k != ia && k != ib && k != ic {
                    // Only reflex vertices can lie inside a convex ear.
                    if inside(p[k], a, b, c), p[k] != a, p[k] != b, p[k] != c { isEar = false; break }
                }
            }
            if isEar {
                out.append((ia, ib, ic))
                idx.remove(at: i % n)
                guardCount = 0
                i = max(0, (i % n) - 1)
            } else {
                i = (i + 1) % n
                guardCount += 1
            }
        }
        if idx.count == 3 {
            out.append((idx[0], idx[1], idx[2]))
        } else if idx.count > 3 {
            // Degenerate polygon (a loop that touches itself): fan with what is left, better than a hole.
            for k in 1..<(idx.count - 1) { out.append((idx[0], idx[k], idx[k + 1])) }
        }
        return out
    }
}
