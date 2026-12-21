import Foundation
import ScanCore
import simd

/// Crear, comparar, ajustar y aplicar el modelo exacto de una sesión. El borrador (`exports/exact/borrador.json`) es la
/// pieza en la que se trabaja: no cambia lo que se imprime hasta que se aplica.
public enum ModelWorkshop {
    /// Sistema del STL ahora mismo, el de todas las coordenadas que ve la IA.
    public static func stlFrame(_ folder: SessionFolder) throws -> PartFrame {
        let prepared = try PrintPart.prepare(folder: folder)
        var frame = prepared.part.frame
        frame.translation.z -= prepared.bedShift
        return frame
    }

    /// Cuánto se parece algo a las fotos, y dónde no.
    public struct Comparison: Sendable {
        public var stats: PhotoFit.Stats
        public var zones: [PhotoFit.Zone]
        public var worstPhotos: [(index: Int, median: Double, discarded: Double)]
    }

    static func anchors(_ poses: PoseFile) -> [Int: [Double]] {
        Dictionary(poses.entries.map { ($0.id, [Double($0.pose.translation.x), Double($0.pose.translation.y), Double($0.pose.translation.z)]) },
                   uniquingKeysWith: { a, _ in a })
    }

    /// Las cámaras recolocadas que haya, en el sistema de `frame`, como punto de partida.
    static func start(_ folder: SessionFolder, poses: PoseFile, frame: PartFrame) -> (cameras: [Int: PhotoFit.Move], sheet: PhotoFit.Move?) {
        guard let r = CameraRefinement.load(folder, poses: poses) else { return ([:], nil) }
        func world(_ m: CameraRefinement.Move) -> PhotoFit.Move {
            PhotoFit.Move(rotation: simd_normalize(frame.rotation * m.quaternion * frame.rotation.inverse), translation: frame.apply(m.apply(frame.inverse(.zero))),
                          lens: m.lens ?? .init())
        }
        return (r.moves.mapValues(world), r.sheet.map(world))
    }

    /// El borrador (o una versión) en el sistema del STL de ahora: si la pieza cambió de escala o se volvió a reconstruir, se
    /// lleva a su sitio, y así sus coordenadas son siempre las del resto de herramientas.
    public static func current(_ id: String = ExactModel.draftID, folder: SessionFolder) throws -> ExactModel? {
        guard var exact = ExactModel.load(folder, id: id) else { return nil }
        let frame = try stlFrame(folder)
        guard let data = try? Data(contentsOf: folder.posesURL), let poses = try? ScanJSON.decoder().decode(PoseFile.self, from: data) else { throw ReconError.missingPoses }
        let own = exact.frame(like: frame), move = try exact.rebase(poses)
        // STL de entonces → modelo → reconstrucción de ahora → STL de ahora.
        var step = ShapeModel.Base(scale: 1 / own.scale, rotation: own.rotation.inverse, translation: own.rotation.inverse.act(-own.translation) / own.scale)
        if let move { step = step.then(.init(scale: move.scale, rotation: move.rotation, translation: move.translation)) }
        step = step.then(.init(scale: frame.scale, rotation: frame.rotation, translation: frame.translation))
        guard !step.isIdentity else { return exact }
        guard let mesh = exact.mesh(folder) else { throw ShapeError("falta la malla de \(id)") }
        let moved = TriangleMesh(positions: mesh.positions.map { SIMD3<Float>(step.scale * simd_quatd(ix: step.rotation[0], iy: step.rotation[1], iz: step.rotation[2], r: step.rotation[3]).act(SIMD3<Double>($0)) + SIMD3(step.translation[0], step.translation[1], step.translation[2])) },
                                 indices: mesh.indices)
        if var model = exact.model {
            let base = (model.base ?? .init(scale: 1, rotation: simd_quatd(ix: 0, iy: 0, iz: 0, r: 1), translation: .zero)).then(step)
            let still = ShapeModel.Base(scale: base.scale, rotation: simd_quatd(ix: base.rotation[0], iy: base.rotation[1], iz: base.rotation[2], r: base.rotation[3]), translation: .zero)
            if still.isIdentity {
                // Solo se movió (al apoyarla en la cama): basta con el origen, sin campos raros.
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

    /// Guarda `model` como borrador (en el sistema del STL de ahora) y dice cuánto se parece a las fotos.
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

    /// Malla rápida del borrador (la de imprimir se hace al aplicarlo).
    static func draftMesh(_ model: ShapeModel) throws -> TriangleMesh {
        let solid = try ShapeSolid(model)
        return try ShapeMesher.mesh(solid, options: .init(cell: max(0.5, solid.radius / 220), maxError: 0.02)).withoutCrumbs()
    }

    /// Compara una superficie con el contorno real en las fotos, dejando que las cámaras se acomoden a ella.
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
        guard let model = exact.model else { throw ShapeError("el borrador no es un modelo de formas") }
        let frame = exact.frame(like: try stlFrame(folder))
        return try compare(ShapeSolid(model), folder: folder, frame: frame).0
    }

    /// Lo mismo con la malla escaneada (referencia: a partir de aquí el modelo es mejor que el escaneo).
    public static func compareScan(folder: SessionFolder) throws -> Comparison {
        let part = try PrintPart.load(folder: folder)
        guard let field = MeshDistanceField(MeshRepair.repair(part.mesh).mesh) else { throw ReconError.missingModel }
        return try compare(field, folder: folder, frame: part.frame).0
    }

    /// Lo que hay que saber de la malla de un modelo antes de aplicarlo, para quien lo está escribiendo.
    public static func health(_ mesh: TriangleMesh, _ model: ShapeModel) throws -> String {
        let solid = try ShapeSolid(model), a = MeshAnalyzer.analyze(mesh), big = a.components // las migas ya se han quitado
        guard big.count > 1 else { return a.boundaryEdges == 0 ? "Malla cerrada, de una pieza." : "OJO: la malla queda abierta (\(a.boundaryEdges) aristas)." }
        let parts = big.dropFirst().prefix(4).map { c -> String in
            let m = (c.boundsMin.simd + c.boundsMax.simd) / 2, s = c.boundsMax.simd - c.boundsMin.simd, q = solid.local(m)
            // El vértice que toca una cara de su caja es suyo: dice de qué parte es.
            let inside = mesh.positions.lazy.map { SIMD3<Double>($0) }.filter { simd_reduce_min($0 - c.boundsMin.simd) > -1e-3 && simd_reduce_min(c.boundsMax.simd - $0) > -1e-3 }
            let p = inside.min { min($0.x - c.boundsMin.simd.x, c.boundsMax.simd.x - $0.x) < min($1.x - c.boundsMin.simd.x, c.boundsMax.simd.x - $1.x) } ?? m
            return String(format: "«%@» (%.1f × %.1f × %.1f mm, en %.1f, %.1f, %.1f del modelo)", solid.partName(near: p) ?? "?", s.x, s.y, s.z, q.x, q.y, q.z)
        }
        return "OJO: quedan \(big.count) piezas SEPARADAS. Sin unir: \(parts.joined(separator: ", ")). Solapa las partes ~1 mm en vez de dejarlas a tope."
    }

    public struct FitReport: Sendable {
        public var exact: ExactModel
        public var mesh: TriangleMesh
        public var result: PhotoFit.Result
        public var names: [String]
        public var before: [Double]
        /// Medidas que las fotos no determinan (no mejoran la holgura de partida).
        public var undetermined: [String]
        /// Medidas que han topado con su `min` o su `max`.
        public var atLimit: [String]
        /// Altura de la hoja bajo la pieza, en la z del modelo.
        public var sheetZ: Double?
        /// Error del borrador antes de este ajuste, si se había medido.
        public var previousError: Double?
        public var seconds: Double
    }

    /// Ajusta a las fotos los parámetros `names` del borrador (todos los que admitan ajuste si está vacío).
    public static func fit(names wanted: [String], folder: SessionFolder, iterations: Int = 40, moveCameras: Bool = true, useSheet: Bool = true, onSheet: Bool = true,
                           progress: (@Sendable (Int, PhotoFit.Stats) -> Void)? = nil) throws -> FitReport {
        guard var exact = try current(folder: folder), var model = exact.model else {
            throw ShapeError("no hay borrador: crea primero el modelo con build_model")
        }
        let unknown = wanted.filter { model.params[$0] == nil }
        guard unknown.isEmpty else { throw ShapeError("no hay parámetros \(unknown.joined(separator: ", ")) (hay \(model.params.keys.sorted().joined(separator: ", ")))") }
        let names = wanted.isEmpty ? model.fittable : wanted.sorted()
        guard names.count <= 120 else { throw ShapeError("demasiados parámetros a la vez (\(names.count)): ajusta por partes") }
        let started = Date(), frame = exact.frame(like: try stlFrame(folder))
        let s = try CameraRefinement.setup(folder: folder, frame: frame)
        // La pieza se coloca sola: el origen y los giros de su sistema también se ajustan (los que sean números; los que
        // sean un parámetro, según diga el parámetro). Si no, un origen puesto a ojo lo pagan todas las cámaras a la vez.
        let pose = try PoseSlots(&model)
        let base = model, all = model.values
        let parameters = names.map { model.params[$0]! } + pose.parameters, keys = names + pose.keys
        let initial = parameters.map(\.value), spreads = parameters.map(\.spread)
        var options = PhotoFit.Options()
        options.iterations = iterations
        options.moveCameras = moveCameras
        options.useSheet = useSheet
        options.restsOnSheet = onSheet
        let live = DispatchQueue(label: "scanit.borrador", qos: .utility)
        let limit: @Sendable ([Double]) -> [Double] = { v in zip(parameters, v).map { $0.clamped($1) } }
        let start = start(folder, poses: s.poses, frame: frame)
        let result = try PhotoFit.solve(contours: s.contours, cameras: s.cameras, sheet: s.sheet, initial: initial, spreads: spreads, limit: limit,
                                        placement: Set(names.count..<keys.count), moves: start.cameras, sheetMove: start.sheet, options: options,
                                        progress: { i, v, stats in
                                            progress?(i, stats)
                                            // Cada pocas vueltas, la pieza tal como va: el visor la enseña mientras se ajusta.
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
        live.sync {} // que una versión intermedia no llegue después de la buena
        try exact.save(folder, mesh: mesh)
        // Con la pieza mejor definida, las cámaras también quedan mejor puestas.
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

    /// Mover la pieza entera y corregir a la vez todas sus medidas a lo largo de un eje deja la misma pieza: las fotos no lo
    /// distinguen, y el ajuste se queda en cualquier punto de esa línea. Aquí se elige el que deja las medidas donde estaban
    /// y mueve la pieza: si no, en cada ajuste se deslizaban respecto a los detalles dibujados con números fijos.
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
            // ¿Qué cambio de medidas equivale a mover el origen por este eje?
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
            guard energy > 0, (energy - 2 * cross + own) / energy < 0.004 else { continue } // no equivale: este eje sí está sujeto
            var force = 0.0, stiffness = 0.0
            for i in 0..<names { let w = 1 / (spreads[i] * spreads[i]); force += c[i] * (v[i] - initial[i]) * w; stiffness += c[i] * c[i] * w }
            // La pieza puede estar en cualquier sitio: moverla no cuesta.
            guard stiffness > 1e-12 else { continue }
            let t = -force / stiffness
            for i in 0..<names { v[i] += t * c[i] }
            for k in 0..<3 { v[slots[k]] -= t * turn[axis][k] }
        }
        return v
    }

    /// Los números sueltos del sistema de la pieza (origen y giros), convertidos en parámetros mientras dura el ajuste.
    struct PoseSlots {
        var keys: [String] = []
        var parameters: [ShapeModel.Parameter] = []
        private var slots: [Int] = [] // 0–2 origen, 3 yaw, 4 pitch, 5 roll
        /// Dónde están los tres números del origen (vacío si alguno es un parámetro propio).
        var originSlots: [Int] { let s = (0..<3).compactMap { slots.firstIndex(of: $0) }; return s.count == 3 ? s : [] }

        init(_ model: inout ShapeModel) throws {
            var f = model.frame ?? .init()
            var origin = f.origin ?? [0, 0, 0]
            guard origin.count == 3 else { throw ShapeError("frame.origin: hacen falta 3 números") }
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

    /// El borrador pasa a ser una versión nueva, con su malla fina. No la activa: eso lo hace `PrintPrep.exactModel`.
    public static func publish(folder: SessionFolder, finest: Double = 0.3) throws -> (exact: ExactModel, mesh: TriangleMesh) {
        guard var exact = try current(folder: folder), let model = exact.model else {
            throw ShapeError("no hay borrador que aplicar: créalo con build_model")
        }
        let mesh = try model.printMesh(finest: finest)
        exact.id = ExactModel.nextID(folder)
        exact.date = Date()
        try exact.save(folder, mesh: mesh)
        return (exact, mesh)
    }

    /// Correcciones a mano desde la app: cambia medidas de la versión que se imprime y saca una versión nueva, con su sitio en la
    /// línea de tiempo. Una medida puesta por una persona queda fija: el próximo ajuste a las fotos no la mueve.
    @discardableResult
    public static func setMeasures(_ changes: [String: Double], folder: SessionFolder, author: String = "Tú") throws -> ExactModel {
        let old = try folder.readManifest().printPrep ?? PrintPrep()
        guard let id = old.exactModel, var exact = try current(id, folder: folder), var model = exact.model else {
            throw ShapeError("la pieza que se imprime no tiene medidas que cambiar")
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
        // También es el borrador: si la IA sigue, parte de lo que corrigió la persona.
        exact.id = ExactModel.draftID
        try exact.save(folder, mesh: mesh)
        exact.id = ExactModel.nextID(folder)
        try exact.save(folder, mesh: mesh)
        var prep = old
        prep.exactModel = exact.id
        try folder.updateManifest { $0.printPrep = prep }
        var edit = AssistantEdit(id: "E\(AssistantEditLog.load(folder).count + 1)", date: Date(), tool: "set_measures",
                                 title: notes.count == 1 ? notes[0] : "\(notes.count) medidas corregidas", reason: notes.count == 1 ? "Corregida a mano" : notes.joined(separator: " · "),
                                 previousPrep: old, previousCropEnabled: nil, previousSilhouette: nil, touchedSilhouette: false, before: before,
                                 after: try AssistantEditLog.snapshot(folder: folder).0, undone: false)
        edit.author = author
        try AssistantEditLog.append(edit, folder: folder)
        return exact
    }

    /// Una malla hecha fuera (STL u OBJ en mm, colocada en el sistema del STL de la pieza).
    public static func importMesh(_ url: URL, folder: SessionFolder) throws -> (exact: ExactModel, mesh: TriangleMesh, comparison: Comparison?) {
        let mesh: TriangleMesh
        switch url.pathExtension.lowercased() {
        case "stl": mesh = try weldedSTL(url)
        case "obj": mesh = try OBJReader.read(url: url).mesh
        default: throw ShapeError("solo se pueden importar .stl (binario) y .obj")
        }
        guard mesh.triangleCount >= 4, mesh.triangleCount <= 5_000_000 else { throw ShapeError("esa malla tiene \(mesh.triangleCount) triángulos") }
        let repaired = MeshRepair.repair(mesh)
        let frame = try stlFrame(folder), now = try PrintPart.prepare(folder: folder).part.mesh.bounds, new = repaired.mesh.bounds
        let a = simd_length(now.max - now.min), b = simd_length(new.max - new.min)
        guard b > a * 0.3, b < a * 3 else {
            throw ShapeError(String(format: "esa malla mide %.1f mm de diagonal y la pieza %.1f: tiene que venir en milímetros y en el sistema del STL de la pieza", b, a))
        }
        let shift = simd_distance((now.max + now.min) / 2, (new.max + new.min) / 2)
        guard shift < a * 0.5 else {
            throw ShapeError(String(format: "esa malla está a %.1f mm de la pieza: colócala en el mismo sitio que el STL de la pieza (exports/part_scaled_mm.stl)", shift))
        }
        guard let data = try? Data(contentsOf: folder.posesURL), let poses = try? ScanJSON.decoder().decode(PoseFile.self, from: data) else { throw ReconError.missingPoses }
        let comparison = MeshDistanceField(repaired.mesh).flatMap { try? compare($0, folder: folder, frame: frame).0 }
        let n = ExactModel.numbers(frame)
        let exact = ExactModel(id: ExactModel.nextID(folder), date: Date(), model: nil, importedFrom: url.lastPathComponent, rotation: n.rotation,
                               scale: frame.scale, translation: n.translation, anchors: anchors(poses), sigmas: [:],
                               medianError: comparison?.stats.median, scanError: nil, fittedAt: nil)
        try exact.save(folder, mesh: repaired.mesh)
        return (exact, repaired.mesh, comparison)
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
