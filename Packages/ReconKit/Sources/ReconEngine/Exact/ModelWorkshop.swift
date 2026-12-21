import Foundation
import ScanCore
import simd

/// Create, compare, fit and apply a session's exact model. The draft (`exports/exact/draft.json`) is the part being worked
/// on: it does not change what gets printed until it is applied.
public enum ModelWorkshop {
    /// STL system right now, the one for all the coordinates the AI sees.
    public static func stlFrame(_ folder: SessionFolder) throws -> PartFrame {
        let prepared = try PrintPart.prepare(folder: folder)
        var frame = prepared.part.frame
        frame.translation.z -= prepared.bedShift
        return frame
    }

    /// How much something resembles the photos, and where it does not.
    public struct Comparison: Sendable {
        public var stats: PhotoFit.Stats
        public var zones: [PhotoFit.Zone]
        public var worstPhotos: [(index: Int, median: Double, discarded: Double)]
    }

    static func anchors(_ poses: PoseFile) -> [Int: [Double]] {
        Dictionary(poses.entries.map { ($0.id, [Double($0.pose.translation.x), Double($0.pose.translation.y), Double($0.pose.translation.z)]) },
                   uniquingKeysWith: { a, _ in a })
    }

    /// Whatever repositioned cameras there are, in the `frame` system, as a starting point.
    static func start(_ folder: SessionFolder, poses: PoseFile, frame: PartFrame) -> (cameras: [Int: PhotoFit.Move], sheet: PhotoFit.Move?) {
        guard let r = CameraRefinement.load(folder, poses: poses) else { return ([:], nil) }
        func world(_ m: CameraRefinement.Move) -> PhotoFit.Move {
            PhotoFit.Move(rotation: simd_normalize(frame.rotation * m.quaternion * frame.rotation.inverse), translation: frame.apply(m.apply(frame.inverse(.zero))),
                          lens: m.lens ?? .init())
        }
        return (r.moves.mapValues(world), r.sheet.map(world))
    }

    /// The draft (or a version) in the current STL system: if the part changed scale or was reconstructed again, it is
    /// moved into place, so its coordinates are always those of the rest of the tools.
    public static func current(_ id: String = ExactModel.draftID, folder: SessionFolder) throws -> ExactModel? {
        guard var exact = ExactModel.load(folder, id: id) else { return nil }
        let frame = try stlFrame(folder)
        guard let data = try? Data(contentsOf: folder.posesURL), let poses = try? ScanJSON.decoder().decode(PoseFile.self, from: data) else { throw ReconError.missingPoses }
        let own = exact.frame(like: frame), move = try exact.rebase(poses)
        // STL of then → model → reconstruction of now → STL of now.
        var step = ShapeModel.Base(scale: 1 / own.scale, rotation: own.rotation.inverse, translation: own.rotation.inverse.act(-own.translation) / own.scale)
        if let move { step = step.then(.init(scale: move.scale, rotation: move.rotation, translation: move.translation)) }
        step = step.then(.init(scale: frame.scale, rotation: frame.rotation, translation: frame.translation))
        guard !step.isIdentity else { return exact }
        guard let mesh = exact.mesh(folder) else { throw ShapeError("the mesh of \(id) is missing") }
        let moved = TriangleMesh(positions: mesh.positions.map { SIMD3<Float>(step.scale * simd_quatd(ix: step.rotation[0], iy: step.rotation[1], iz: step.rotation[2], r: step.rotation[3]).act(SIMD3<Double>($0)) + SIMD3(step.translation[0], step.translation[1], step.translation[2])) },
                                 indices: mesh.indices)
        if var model = exact.model {
            let base = (model.base ?? .init(scale: 1, rotation: simd_quatd(ix: 0, iy: 0, iz: 0, r: 1), translation: .zero)).then(step)
            let still = ShapeModel.Base(scale: base.scale, rotation: simd_quatd(ix: base.rotation[0], iy: base.rotation[1], iz: base.rotation[2], r: base.rotation[3]), translation: .zero)
            if still.isIdentity {
                // It only moved (when resting it on the bed): the origin is enough, with no odd fields.
                var frame = model.frame ?? .init()
                frame.origin = zip(frame.origin ?? [0, 0, 0], base.translation).map { n, d in
                    switch n {
                    case .value(let v): return .value(((v + d) * 10000).rounded() / 10000)
                    case .expression(let e): return abs(d) < 1e-4 ? n : .expression("\(e) + (\(String(format: "%.4f", d)))")
                    }
                }
                model.frame = frame
                model.base = nil
            } else {
                model.base = base
            }
            exact.model = model
        }
        let n = ExactModel.numbers(frame)
        (exact.rotation, exact.scale, exact.translation, exact.anchors) = (n.rotation, frame.scale, n.translation, anchors(poses))
        if id == ExactModel.draftID { try exact.save(folder, mesh: moved) }
        return exact
    }

    /// Saves `model` as the draft (in the current STL system) and reports how much it resembles the photos.
    @discardableResult
    public static func setDraft(_ model: ShapeModel, folder: SessionFolder) throws -> (exact: ExactModel, mesh: TriangleMesh) {
        let frame = try stlFrame(folder)
        guard let data = try? Data(contentsOf: folder.posesURL), let poses = try? ScanJSON.decoder().decode(PoseFile.self, from: data) else {
            throw ReconError.missingPoses
        }
        let n = ExactModel.numbers(frame)
        let exact = ExactModel(id: ExactModel.draftID, date: Date(), model: model, importedFrom: nil, rotation: n.rotation, scale: frame.scale,
                               translation: n.translation, anchors: anchors(poses), sigmas: [:], medianError: nil, scanError: nil, fittedAt: nil)
        let mesh = try draftMesh(model)
        try exact.save(folder, mesh: mesh)
        return (exact, mesh)
    }

    /// Quick mesh of the draft (the printing one is made when it is applied).
    static func draftMesh(_ model: ShapeModel) throws -> TriangleMesh {
        let solid = try ShapeSolid(model)
        return try ShapeMesher.mesh(solid, options: .init(cell: max(0.5, solid.radius / 220), maxError: 0.02)).withoutCrumbs()
    }

    /// Compares a surface with the real outline in the photos, letting the cameras settle to it.
    static func compare<F: DistanceField>(_ field: F, folder: SessionFolder, frame: PartFrame) throws -> (Comparison, PhotoFit.Result, CameraRefinement.Setup) {
        let s = try CameraRefinement.setup(folder: folder, frame: frame)
        var options = PhotoFit.Options()
        options.endTolerance = 1.5
        options.iterations = 10
        let start = start(folder, poses: s.poses, frame: frame)
        let r = try PhotoFit.solve(contours: s.contours, cameras: s.cameras, sheet: s.sheet, moves: start.cameras, sheetMove: start.sheet,
                                   options: options) { _ in RigidSurface(field) }
        return (Comparison(stats: r.after, zones: r.zones, worstPhotos: r.worstPhotos), r, s)
    }

    public static func compareDraft(_ exact: ExactModel, folder: SessionFolder) throws -> Comparison {
        guard let model = exact.model else { throw ShapeError("the draft is not a shape model") }
        let frame = exact.frame(like: try stlFrame(folder))
        return try compare(ShapeSolid(model), folder: folder, frame: frame).0
    }

    /// The same with the scanned mesh (reference: from here on, the model is better than the scan).
    public static func compareScan(folder: SessionFolder) throws -> Comparison {
        let part = try PrintPart.load(folder: folder)
        guard let field = MeshDistanceField(MeshRepair.repair(part.mesh).mesh) else { throw ReconError.missingModel }
        return try compare(field, folder: folder, frame: part.frame).0
    }

    /// What there is to know about a model's mesh before applying it, for whoever is writing it.
    public static func health(_ mesh: TriangleMesh, _ model: ShapeModel) throws -> String {
        let solid = try ShapeSolid(model), a = MeshAnalyzer.analyze(mesh), big = a.components // the crumbs have already been removed
        guard big.count > 1 else { return a.boundaryEdges == 0 ? "Closed mesh, in one piece." : "WARNING: the mesh is left open (\(a.boundaryEdges) edges)." }
        let parts = big.dropFirst().prefix(4).map { c -> String in
            let m = (c.boundsMin.simd + c.boundsMax.simd) / 2, s = c.boundsMax.simd - c.boundsMin.simd, q = solid.local(m)
            // The vertex touching a face of its box is its own: it says which part it belongs to.
            let inside = mesh.positions.lazy.map { SIMD3<Double>($0) }.filter { simd_reduce_min($0 - c.boundsMin.simd) > -1e-3 && simd_reduce_min(c.boundsMax.simd - $0) > -1e-3 }
            let p = inside.min { min($0.x - c.boundsMin.simd.x, c.boundsMax.simd.x - $0.x) < min($1.x - c.boundsMin.simd.x, c.boundsMax.simd.x - $1.x) } ?? m
            return String(format: "“%@” (%.1f × %.1f × %.1f mm, at %.1f, %.1f, %.1f of the model)", solid.partName(near: p) ?? "?", s.x, s.y, s.z, q.x, q.y, q.z)
        }
        return "WARNING: \(big.count) SEPARATE pieces remain. Not joined: \(parts.joined(separator: ", ")). Overlap the parts by ~1 mm instead of leaving them flush."
    }

    public struct FitReport: Sendable {
        public var exact: ExactModel
        public var mesh: TriangleMesh
        public var result: PhotoFit.Result
        public var names: [String]
        public var before: [Double]
        /// Dimensions the photos do not determine (they do not improve on the starting slack).
        public var undetermined: [String]
        /// Dimensions that have hit their `min` or their `max`.
        public var atLimit: [String]
        /// Height of the sheet under the part, in the model's z.
        public var sheetZ: Double?
        /// Error of the draft before this fit, if it had been measured.
        public var previousError: Double?
        public var seconds: Double
    }

    /// Fits the draft's parameters `names` to the photos (all those that allow fitting if empty).
    public static func fit(names wanted: [String], folder: SessionFolder, iterations: Int = 40, moveCameras: Bool = true, useSheet: Bool = true, onSheet: Bool = true,
                           progress: (@Sendable (Int, PhotoFit.Stats) -> Void)? = nil) throws -> FitReport {
        guard var exact = try current(folder: folder), var model = exact.model else {
            throw ShapeError("there is no draft: create the model first with build_model")
        }
        let unknown = wanted.filter { model.params[$0] == nil }
        guard unknown.isEmpty else { throw ShapeError("there are no parameters \(unknown.joined(separator: ", ")) (there are \(model.params.keys.sorted().joined(separator: ", ")))") }
        let names = wanted.isEmpty ? model.fittable : wanted.sorted()
        guard names.count <= 120 else { throw ShapeError("too many parameters at once (\(names.count)): fit in stages") }
        let started = Date(), frame = exact.frame(like: try stlFrame(folder))
        let s = try CameraRefinement.setup(folder: folder, frame: frame)
        // The part places itself: the origin and rotations of its system are also fitted (those that are numbers; those
        // that are a parameter, as the parameter says). Otherwise, an origin set by eye is paid for by all the cameras at
        // once.
        let pose = try PoseSlots(&model)
        let base = model, all = model.values
        let parameters = names.map { model.params[$0]! } + pose.parameters, keys = names + pose.keys
        let initial = parameters.map(\.value), spreads = parameters.map(\.spread)
        var options = PhotoFit.Options()
        options.iterations = iterations
        options.moveCameras = moveCameras
        options.useSheet = useSheet
        options.restsOnSheet = onSheet
        let live = DispatchQueue(label: "scanit.draft", qos: .utility)
        let limit: @Sendable ([Double]) -> [Double] = { v in zip(parameters, v).map { $0.clamped($1) } }
        let start = start(folder, poses: s.poses, frame: frame)
        let result = try PhotoFit.solve(contours: s.contours, cameras: s.cameras, sheet: s.sheet, initial: initial, spreads: spreads, limit: limit,
                                        placement: Set(names.count..<keys.count), moves: start.cameras, sheetMove: start.sheet, options: options,
                                        progress: { i, v, stats in
                                            progress?(i, stats)
                                            // Every few iterations, the part as it stands: the viewer shows it while it is
                                            // being fitted.
                                            guard i % 3 == 0 else { return }
                                            live.async {
                                                var values = all
                                                for (n, x) in zip(keys, v) { values[n] = x }
                                                guard let solid = try? ShapeSolid(base, parameters: values),
                                                      let mesh = try? ShapeMesher.mesh(solid, options: .init(cell: max(0.8, solid.radius / 130), maxError: 0.03)) else { return }
                                                try? ExactModel.write(mesh, to: ExactModel.meshURL(folder, ExactModel.draftID))
                                            }
                                        }) { v in
            try Task.checkCancellation()
            var values = all
            for (n, x) in zip(keys, v) { values[n] = x }
            return try ModelSurface(base, names: keys, values: values)
        }
        let values = try settle(result, names: names.count, pose: pose, base: base, all: all, keys: keys, initial: initial, spreads: spreads)
        for (i, n) in names.enumerated() {
            model.params[n]!.value = (values[i] * 1000).rounded() / 1000
            exact.sigmas[n] = result.sigmas[i]
        }
        pose.finish(&model, Array(values.dropFirst(names.count)))
        exact.model = model
        let previousError = exact.medianError
        exact.medianError = result.after.median
        exact.date = Date()
        exact.fittedAt = Date()
        let mesh = try draftMesh(model)
        live.sync {} // so that an intermediate version does not arrive after the final one
        try exact.save(folder, mesh: mesh)
        // With the part better defined, the cameras also end up better placed.
        let current = CameraRefinement.load(folder, poses: s.poses)
        if result.after.median < (current?.medianAfter ?? .infinity) + 0.05 {
            try CameraRefinement(poses: CameraRefinement.digest(s.poses), moves: result.moves.mapValues { CameraRefinement.toModel($0, frame) },
                                 sheet: result.sheetMove.map { CameraRefinement.toModel($0, frame) },
                                 medianBefore: current?.medianBefore ?? result.before.median, medianAfter: result.after.median,
                                 sheetBefore: current?.sheetBefore ?? result.before.sheet, sheetAfter: result.after.sheet, date: Date()).save(folder)
        }
        let loose = zip(names, zip(result.sigmas, spreads)).filter { $1.0 > 0.5 * $1.1 }.map(\.0)
        let limits = names.enumerated().filter { i, n in
            let p = parameters[i], v = values[i], near = 1e-3 * max(1, p.spread)
            return p.min.map { v - $0 < near } == true || p.max.map { $0 - v < near } == true
        }.map(\.element)
        let sheetZ = try result.sheetHeight.map { h -> Double in
            let solid = try ShapeSolid(model)
            return solid.local(SIMD3(solid.center.x, solid.center.y, h)).z
        }
        return FitReport(exact: exact, mesh: mesh, result: result, names: names, before: initial, undetermined: loose, atLimit: limits, sheetZ: sheetZ,
                         previousError: previousError, seconds: Date().timeIntervalSince(started))
    }

    /// Moving the whole part and correcting all its dimensions along one axis at the same time leaves the same part: the
    /// photos cannot tell them apart, and the fit ends up anywhere along that line. Here the choice is the one that leaves
    /// the dimensions where they were and moves the part: otherwise, on every fit they slid relative to the details drawn
    /// with fixed numbers.
    static func settle(_ result: PhotoFit.Result, names: Int, pose: PoseSlots, base: ShapeModel, all: [String: Double], keys: [String],
                       initial: [Double], spreads: [Double]) throws -> [Double] {
        var v = result.values
        let n = v.count, slots = pose.originSlots.map { names + $0 }
        guard names > 0, slots.count == 3 else { return v }
        for axis in 0..<3 {
            var resolved = all
            for (k, x) in zip(keys, v) { resolved[k] = x }
            let turn = try ShapePlacement(base.frame, values: resolved).rotation
            func m(_ i: Int, _ j: Int) -> Double { result.information[i * n + j] }
            // Which change in dimensions is equivalent to moving the origin along this axis?
            var A = [Double](repeating: 0, count: names * names), b = [Double](repeating: 0, count: names)
            for i in 0..<names {
                for j in 0..<names { A[i * names + j] = m(i, j) }
                A[i * names + i] += 0.01 / (spreads[i] * spreads[i])
                for k in 0..<3 { b[i] += m(i, slots[k]) * turn[axis][k] }
            }
            guard let c = Cholesky.solve(A, b, names) else { continue }
            var energy = 0.0, cross = 0.0, own = 0.0
            for k in 0..<3 { for l in 0..<3 { energy += turn[axis][k] * m(slots[k], slots[l]) * turn[axis][l] } }
            for i in 0..<names { cross += c[i] * b[i]; for j in 0..<names { own += c[i] * m(i, j) * c[j] } }
            guard energy > 0, (energy - 2 * cross + own) / energy < 0.004 else { continue } // not equivalent: this axis is indeed constrained
            var force = 0.0, stiffness = 0.0
            for i in 0..<names { let w = 1 / (spreads[i] * spreads[i]); force += c[i] * (v[i] - initial[i]) * w; stiffness += c[i] * c[i] * w }
            // The part can be anywhere: moving it costs nothing.
            guard stiffness > 1e-12 else { continue }
            let t = -force / stiffness
            for i in 0..<names { v[i] += t * c[i] }
            for k in 0..<3 { v[slots[k]] -= t * turn[axis][k] }
        }
        return v
    }

    /// The bare numbers of the part system (origin and rotations), turned into parameters for the duration of the fit.
    struct PoseSlots {
        var keys: [String] = []
        var parameters: [ShapeModel.Parameter] = []
        private var slots: [Int] = [] // 0–2 origin, 3 yaw, 4 pitch, 5 roll
        /// Where the three numbers of the origin are (empty if any of them is a parameter of its own).
        var originSlots: [Int] { let s = (0..<3).compactMap { slots.firstIndex(of: $0) }; return s.count == 3 ? s : [] }

        init(_ model: inout ShapeModel) throws {
            var f = model.frame ?? .init()
            var origin = f.origin ?? [0, 0, 0]
            guard origin.count == 3 else { throw ShapeError("frame.origin: 3 numbers are required") }
            func take(_ n: ShapeNumber?, _ slot: Int, _ sigma: Double) -> ShapeNumber? {
                guard case .value(let v) = n ?? 0 else { return n }
                let key = "_pose\(slot)"
                keys.append(key); slots.append(slot)
                parameters.append(.init(v, sigma: sigma))
                return .expression(key)
            }
            for a in 0..<3 { origin[a] = take(origin[a], a, 6)! }
            f.origin = origin
            f.yaw = take(f.yaw, 3, 4); f.pitch = take(f.pitch, 4, 1.5); f.roll = take(f.roll, 5, 1.5)
            model.frame = f
            for (k, p) in zip(keys, parameters) { model.params[k] = p }
        }

        func finish(_ model: inout ShapeModel, _ values: [Double]) {
            var f = model.frame!
            for ((key, slot), v) in zip(zip(keys, slots), values) {
                let n = ShapeNumber.value((v * 10000).rounded() / 10000)
                switch slot {
                case 0...2: f.origin![slot] = n
                case 3: f.yaw = n
                case 4: f.pitch = n
                default: f.roll = n
                }
                model.params[key] = nil
            }
            model.frame = f
        }
    }

    /// The draft becomes a new version, with its fine mesh. It does not activate it: `PrintPrep.exactModel` does that.
    public static func publish(folder: SessionFolder, finest: Double = 0.3) throws -> (exact: ExactModel, mesh: TriangleMesh) {
        guard var exact = try current(folder: folder), let model = exact.model else {
            throw ShapeError("there is no draft to apply: create it with build_model")
        }
        let mesh = try model.printMesh(finest: finest)
        exact.id = ExactModel.nextID(folder)
        exact.date = Date()
        try exact.save(folder, mesh: mesh)
        return (exact, mesh)
    }

    /// Manual corrections from the app: changes dimensions of the version being printed and produces a new version, with
    /// its place on the timeline. A dimension set by a person stays fixed: the next fit to the photos does not move it.
    @discardableResult
    public static func setMeasures(_ changes: [String: Double], folder: SessionFolder, author: String = "You") throws -> ExactModel {
        let old = try folder.readManifest().printPrep ?? PrintPrep()
        guard let id = old.exactModel, var exact = try current(id, folder: folder), var model = exact.model else {
            throw ShapeError("the part being printed has no dimensions to change")
        }
        AssistantEditLog.keepBefore(folder)
        let (before, _) = try AssistantEditLog.snapshot(folder: folder)
        var notes: [String] = []
        for (name, value) in changes.sorted(by: { $0.key < $1.key }) {
            guard let p = model.params[name], value.isFinite, value != p.value else { continue }
            notes.append(String(format: "%@ %.2f → %.2f", p.note ?? name, p.value, value))
            model.params[name]!.value = value
            model.params[name]!.fit = false
            exact.sigmas[name] = nil
        }
        guard !notes.isEmpty else { return exact }
        let mesh = try model.printMesh()
        exact.model = model
        exact.date = Date()
        // It is also the draft: if the AI continues, it starts from what the person corrected.
        exact.id = ExactModel.draftID
        try exact.save(folder, mesh: mesh)
        exact.id = ExactModel.nextID(folder)
        try exact.save(folder, mesh: mesh)
        var prep = old
        prep.exactModel = exact.id
        try folder.updateManifest { $0.printPrep = prep }
        var edit = AssistantEdit(id: "E\(AssistantEditLog.load(folder).count + 1)", date: Date(), tool: "set_measures",
                                 title: notes.count == 1 ? notes[0] : "\(notes.count) dimensions corrected", reason: notes.count == 1 ? "Corrected by hand" : notes.joined(separator: " · "),
                                 previousPrep: old, previousCropEnabled: nil, previousSilhouette: nil, touchedSilhouette: false, before: before,
                                 after: try AssistantEditLog.snapshot(folder: folder).0, undone: false)
        edit.author = author
        try AssistantEditLog.append(edit, folder: folder)
        return exact
    }

    /// A mesh made elsewhere (STL or OBJ in mm, placed in the part's STL system). With `ownColors`, those the OBJ brings;
    /// otherwise, or without them, it is painted with those of the photos. `colors` says which.
    public static func importMesh(_ url: URL, folder: SessionFolder, ownColors: Bool = true) throws
        -> (exact: ExactModel, mesh: TriangleMesh, comparison: Comparison?, colors: String) {
        let mesh: TriangleMesh
        var painted: OBJModel?
        switch url.pathExtension.lowercased() {
        case "stl": mesh = try weldedSTL(url)
        case "obj":
            let obj = try OBJReader.read(url: url, includeTexturing: ownColors)
            mesh = obj.mesh
            if ownColors { painted = obj }
        default: throw ShapeError("only .stl (binary) and .obj can be imported")
        }
        guard mesh.triangleCount >= 4, mesh.triangleCount <= 5_000_000 else { throw ShapeError("that mesh has \(mesh.triangleCount) triangles") }
        let repaired = MeshRepair.repair(mesh)
        let frame = try stlFrame(folder), now = try PrintPart.prepare(folder: folder).part.mesh.bounds, new = repaired.mesh.bounds
        let a = simd_length(now.max - now.min), b = simd_length(new.max - new.min)
        guard b > a * 0.3, b < a * 3 else {
            throw ShapeError(String(format: "that mesh measures %.1f mm diagonally and the part %.1f: it has to be in millimeters and in the part's STL system", b, a))
        }
        let shift = simd_distance((now.max + now.min) / 2, (new.max + new.min) / 2)
        guard shift < a * 0.5 else {
            throw ShapeError(String(format: "that mesh is %.1f mm away from the part: place it in the same spot as the part's STL (exports/part_scaled_mm.stl)", shift))
        }
        guard let data = try? Data(contentsOf: folder.posesURL), let poses = try? ScanJSON.decoder().decode(PoseFile.self, from: data) else { throw ReconError.missingPoses }
        let comparison = MeshDistanceField(repaired.mesh).flatMap { try? compare($0, folder: folder, frame: frame).0 }
        let n = ExactModel.numbers(frame)
        var exact = ExactModel(id: ExactModel.nextID(folder), date: Date(), model: nil, importedFrom: url.lastPathComponent, rotation: n.rotation,
                               scale: frame.scale, translation: n.translation, anchors: anchors(poses), sigmas: [:],
                               medianError: comparison?.stats.median, scanError: nil, fittedAt: nil)
        let colors = try painted.map { try ImportedColors.save($0, id: exact.id, folder: folder, frame: frame) }
        exact.colors = colors?.folder
        try exact.save(folder, mesh: repaired.mesh)
        return (exact, repaired.mesh, comparison, colors.map(\.note) ?? "It is seen with the colors of the photos.")
    }

    static func weldedSTL(_ url: URL) throws -> TriangleMesh {
        let (triangles, _) = try STLReader.readBinary(url: url)
        var index: [SIMD3<Float>: UInt32] = [:], points: [SIMD3<Float>] = [], indices: [UInt32] = []
        indices.reserveCapacity(triangles.count * 3)
        for t in triangles { for p in [t.0, t.1, t.2] {
            if let i = index[p] { indices.append(i) } else {
                index[p] = UInt32(points.count)
                indices.append(UInt32(points.count))
                points.append(p)
            }
        } }
        let mesh = TriangleMesh(positions: points, indices: indices)
        try mesh.validate()
        return mesh
    }
}
