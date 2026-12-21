import CoreGraphics
import Foundation
import ImageIO
import ScanCore
import simd
import UniformTypeIdentifiers

/// Reconstrucción previa mientras se captura.
///
/// Con las fotos que el iPhone va sincronizando, el Mac reconstruye cada pocas tomas un modelo de baja resolución
/// (detalle `preview`, fotos reducidas), calcula qué zonas han visto pocas cámaras y lo convierte en avisos concretos
/// ("falta el lado +X", "8 fotos no se pudieron alinear"). Así los huecos de cobertura se descubren con la pieza
/// todavía en la mesa, no al reconstruir al día siguiente.
///
/// Todo se escribe en `exports/live/`: no toca el modelo final ni las escalas guardadas en `session.json`.
public enum LivePreview {
    public struct Options: Sendable, Equatable {
        /// Fotos como máximo; si hay más se toma una muestra repartida por toda la sesión.
        public var maxShots = 90
        /// Lado largo al que se reducen las fotos (48 MP no aportan nada a un modelo de 25 000 triángulos).
        public var maxLongSide = 1600
        /// Cada imagen que recibe el iPhone (ocupan unos 100 KB: por Wi‑Fi no se nota).
        public var renderSize = CGSize(width: 1280, height: 1280)
        /// Mínimo de fotos para intentarlo.
        public var minimumShots = 10

        public init() {}
    }

    public struct Result: Sendable {
        public var shotsUsed: Int
        public var seconds: Double
        public var objURL: URL
        public var triangles: Int
        public var coverage: CoverageReport?
        /// Tamaño de la pieza en mm si ya hay escala métrica (LiDAR u hoja de calibración).
        public var sizeMillimeters: SIMD3<Double>?
        public var scaleSource: ScaleSource
        /// Fotos de la muestra que RealityKit no pudo alinear.
        public var unalignedShots: [Int]
        /// Recomendaciones, de más a menos importante.
        public var hints: [String]
        /// JPEG del modelo con el mapa de cobertura (verde = bien visto, rojo = casi sin fotos).
        public var coverageJPEG: Data?
        /// JPEG de la pieza con los colores de las fotos.
        public var textureJPEG: Data?
        /// La malla se pudo recortar a la pieza (sin mesa ni hoja).
        public var cropped: Bool
        public var coverageImageURL: URL?
        /// Vista desde la que se renderizó el mapa.
        public var view: ViewRenderer.View
    }

    public enum PreviewError: Error, LocalizedError {
        case notEnoughPhotos(Int, Int)
        case noModel

        public var errorDescription: String? {
            switch self {
            case .notEnoughPhotos(let n, let needed): "Hay \(n) fotos; la vista previa 3D empieza con \(needed)"
            case .noModel: "La vista previa no produjo ningún modelo: faltan fotos que se solapen"
            }
        }
    }

    public static func outputDirectory(_ folder: SessionFolder) -> URL {
        folder.exportsDirectory.appending(path: "live", directoryHint: .isDirectory)
    }

    /// Muestra repartida de las fotos activas (conserva la primera y la última).
    static func sample(_ shots: [ShotRecord], max: Int) -> [ShotRecord] {
        guard shots.count > max, max > 1 else { return shots }
        let step = Double(shots.count - 1) / Double(max - 1)
        return (0..<max).map { shots[Int((Double($0) * step).rounded())] }
    }

    public static func settings(_ options: Options) -> ReconSettings {
        var s = ReconSettings()
        s.detail = .preview
        s.maxInputLongSide = options.maxLongSide
        s.useCheckpoint = false
        s.outputs.usdz = false
        s.outputs.pointCloud = false
        return s
    }

    /// - Parameter progress: fracción 0…1 y etapa.
    public static func run(folder: SessionFolder, options: Options = Options(),
                           progress: (@Sendable (Double, String?) -> Void)? = nil) async throws -> Result {
        let manifest = try folder.readManifest()
        let active = manifest.activeShots
        guard active.count >= options.minimumShots else { throw PreviewError.notEnoughPhotos(active.count, options.minimumShots) }
        let shots = sample(active, max: options.maxShots)
        let out = outputDirectory(folder)
        let started = Date()

        let runner = ReconRunner(folder: folder, settings: settings(options), outputDirectory: out, label: "vista previa",
                                 shotIndices: Set(shots.map(\.index)))
        try await withTaskCancellationHandler {
            for try await event in runner.run() {
                if case .progress(let fraction, let stage, _) = event { progress?(fraction * 0.85, stage) }
            }
        } onCancel: {
            runner.cancel()
        }
        try Task.checkCancellation()
        guard let objURL = ReconOutputs.objURL(in: out) else { throw PreviewError.noModel }
        progress?(0.88, "Cobertura")
        let obj = try OBJReader.read(url: objURL, includeTexturing: true)
        guard obj.mesh.triangleCount > 0 else { throw PreviewError.noModel }

        // Escala métrica de esta malla, sin guardarla: LiDAR si la sesión tiene profundidad; si no, la hoja.
        var scaled = manifest
        scaled.depthScale = nil
        scaled.markerScale = nil
        scaled.calibration = nil
        scaled.preferredScaleSource = nil
        let posesURL = runner.posesURL
        if manifest.hasDepth,
           let report = try? DepthFusion.estimate(folder: folder, manifest: manifest, objURL: objURL, posesURL: posesURL, maxShots: 24) {
            scaled.depthScale = report.result.estimate
        }
        // La hoja da la escala si no hay profundidad y, en el modo manual, además dónde acaba la mesa.
        var sheet: MarkerScaleEstimate?
        if scaled.depthScale == nil || manifest.guided == nil, await MarkerFusion.sessionHasSheet(folder: folder, manifest: manifest),
           let report = try? await MarkerFusion.estimate(folder: folder, manifest: manifest, posesURL: posesURL) {
            sheet = report.result.estimate
            if scaled.depthScale == nil { scaled.markerScale = sheet }
        }
        let poses = (try? Data(contentsOf: posesURL)).flatMap { try? ScanJSON.decoder().decode(PoseFile.self, from: $0) }
        // Solo la pieza: con la mesa entera, en el iPhone salía diminuta en medio, su tamaño era el de la mesa y la cobertura
        // «completa» medía sobre todo mesa.
        let isolated = table(manifest: manifest, sheet: sheet, poses: poses).flatMap { plane in
            poses.flatMap { piece(of: obj, above: plane.normal, offset: plane.offset, lookingAt: focus($0)) }
        }
        let frame = PartFrame.make(manifest: scaled, mesh: isolated?.mesh ?? obj.mesh)
        let part = frame.transform(isolated?.mesh ?? obj.mesh)

        var coverage: CoverageAnalyzer.Result?
        var unaligned: [Int] = []
        if let poses {
            let aligned = Set(poses.entries.map(\.id))
            unaligned = shots.map(\.index).filter { !aligned.contains($0) }
            let (cameras, focalSource) = Diagnostics.cameras(folder: folder, manifest: scaled, poses: poses, frame: frame)
            if !cameras.isEmpty { coverage = CoverageAnalyzer.analyze(partMesh: part, cameras: cameras, focalSource: focalSource) }
        }
        try Task.checkCancellation()

        // El render mira hacia la zona peor cubierta (sin contar la base, que no se ve con la pieza apoyada).
        progress?(0.95, "Render")
        let worst = coverage?.report.regions.first { !isBase($0) }
        let view = worst.map { self.view(facing: $0.normal.simd) } ?? .iso
        let scene = ViewRenderer.Scene(mesh: part, textured: isolated ?? obj, frame: frame, triangleViews: coverage?.triangleViews)
        let texture = (try? ViewRenderer.render(scene, view: .iso, mode: .texture, size: options.renderSize)).flatMap { encodeJPEG($0) }
        try? texture?.write(to: out.appending(path: "piece.jpg"), options: .atomic)
        var jpeg: Data?
        var imageURL: URL?
        if let image = try? ViewRenderer.render(scene, view: view, mode: coverage == nil ? .shaded : .coverage, size: options.renderSize) {
            jpeg = encodeJPEG(image)
            if let jpeg {
                let url = out.appending(path: "coverage.jpg")
                try? jpeg.write(to: url, options: .atomic)
                imageURL = url
            }
        }

        var size: SIMD3<Double>?
        if frame.source != .none {
            let b = part.bounds
            size = SIMD3<Double>(b.max - b.min)
        }
        progress?(1, nil)
        return Result(
            shotsUsed: shots.count, seconds: Date().timeIntervalSince(started), objURL: objURL, triangles: obj.mesh.triangleCount,
            coverage: coverage?.report, sizeMillimeters: size, scaleSource: frame.source, unalignedShots: unaligned,
            hints: hints(manifest: manifest, used: shots.count, unaligned: unaligned, coverage: coverage?.report),
            coverageJPEG: jpeg, textureJPEG: texture, cropped: isolated != nil, coverageImageURL: imageURL, view: view)
    }

    /// Plano por el que separar la pieza de la mesa en el borrador (unidades del modelo): 5 mm por encima de la hoja o de la
    /// mesa que midió el iPhone. La malla rápida deja el papel varios milímetros por encima de donde está; perder un poco de
    /// base no importa en una vista de paso.
    static func table(manifest: SessionManifest, sheet: MarkerScaleEstimate?, poses: PoseFile?) -> (normal: SIMD3<Double>, offset: Double)? {
        if let sheet, let (n, offsetMM, k) = CropVolume.sheetPlane(sheet) { return (n, (offsetMM + 5) / k) }
        guard let guided = manifest.guided, let pass = guided.passes.first(where: { !$0.flipped }) ?? guided.passes.first, let height = pass.tableHeight,
              let poses, let result = try? ARKitScale.estimate(manifest: manifest, poses: poses),
              let a = ARKitAlignmentFile(passes: result.alignments, posesFingerprint: "", estimatedAt: Date()).alignment(pass: pass.id) else { return nil }
        let n = a.upInModel
        return (n, simd_dot(n, a.toModel(SIMD3(pass.center.x, height, pass.center.z))) + 0.005 * a.scale)
    }

    /// El punto al que apuntan todas las cámaras: ahí está la pieza, la haya situado bien el iPhone o no.
    static func focus(_ poses: PoseFile) -> SIMD3<Double> {
        var A = simd_double3x3(), b = SIMD3<Double>.zero
        for e in poses.entries {
            let c = SIMD3<Double>(e.pose.translation), d = simd_normalize(SIMD3<Double>(e.pose.quaternion.act([0, 0, -1])))
            let m = matrix_identity_double3x3 - simd_double3x3(columns: (d * d.x, d * d.y, d * d.z))
            A += m
            b += m * c
        }
        return abs(A.determinant) > 1e-9 ? A.inverse * b : poses.entries.map { SIMD3<Double>($0.pose.translation) }.reduce(.zero, +) / Double(max(1, poses.entries.count))
    }

    /// Lo que queda por encima del plano y pertenece a la pieza: el trozo que está donde miran las cámaras y los que tiene justo
    /// encima. `nil` si no queda casi nada.
    static func piece(of obj: OBJModel, above n: SIMD3<Double>, offset: Double, lookingAt focus: SIMD3<Double>) -> OBJModel? {
        let p = obj.mesh.positions.map { SIMD3<Double>($0) }, count = obj.mesh.triangleCount
        // Los vértices repetidos en las costuras de la textura son el mismo punto.
        var first: [SIMD3<Float>: Int] = [:], parent = Array(p.indices)
        for (i, v) in obj.mesh.positions.enumerated() { if let k = first[v] { parent[i] = k } else { first[v] = i } }
        func root(_ x: Int) -> Int { var x = x; while parent[x] != x { parent[x] = parent[parent[x]]; x = parent[x] }; return x }
        let kept = (0..<count).filter { t in (0..<3).allSatisfy { simd_dot(n, p[Int(obj.mesh.indices[3 * t + $0])]) > offset } }
        guard kept.count >= 100 else { return nil }
        for t in kept { let a = root(Int(obj.mesh.indices[3 * t])); for k in 1..<3 { parent[root(Int(obj.mesh.indices[3 * t + k]))] = a } }
        // Cada trozo: cuántos triángulos y a qué distancia pasa del eje vertical por el punto de mira.
        let up = simd_normalize(n)
        func across(_ v: SIMD3<Double>) -> SIMD3<Double> { v - simd_dot(v, up) * up }
        struct Group { var triangles = 0; var nearest = Double.infinity; var sum = SIMD3<Double>.zero }
        var groups: [Int: Group] = [:]
        for t in kept {
            let c = (0..<3).map { p[Int(obj.mesh.indices[3 * t + $0])] }.reduce(.zero, +) / 3
            var g = groups[root(Int(obj.mesh.indices[3 * t]))] ?? Group()
            g.triangles += 1
            g.nearest = min(g.nearest, simd_distance(c, focus))
            g.sum += c
            groups[root(Int(obj.mesh.indices[3 * t]))] = g
        }
        let big = groups.filter { $0.value.triangles >= max(30, kept.count / 50) }
        guard let main = big.min(by: { $0.value.nearest < $1.value.nearest })?.key else { return nil }
        let center = across(groups[main]!.sum / Double(groups[main]!.triangles))
        let reach = kept.filter { root(Int(obj.mesh.indices[3 * $0])) == main }.map { simd_distance(across(p[Int(obj.mesh.indices[3 * $0])]), center) }.max() ?? 0
        let ids = Set(groups.filter { simd_distance(across($0.value.sum / Double($0.value.triangles)), center) < 0.7 * reach || $0.key == main }.keys)
        let mine = kept.filter { ids.contains(root(Int(obj.mesh.indices[3 * $0]))) }
        guard mine.count >= 100 else { return nil }
        var out = obj
        out.mesh = TriangleMesh(positions: obj.mesh.positions, indices: mine.flatMap { t in (0..<3).map { obj.mesh.indices[3 * t + $0] } })
        if obj.cornerUVIndices.count == 3 * count { out.cornerUVIndices = mine.flatMap { t in (0..<3).map { obj.cornerUVIndices[3 * t + $0] } } }
        if obj.triangleMaterials.count == count { out.triangleMaterials = mine.map { obj.triangleMaterials[$0] } }
        // Sin vértices sueltos: la caja (tamaño y encuadre) sale de ellos.
        var remap = [UInt32](repeating: .max, count: p.count), positions: [SIMD3<Float>] = []
        for k in out.mesh.indices.indices {
            let i = Int(out.mesh.indices[k])
            if remap[i] == .max { remap[i] = UInt32(positions.count); positions.append(obj.mesh.positions[i]) }
            out.mesh.indices[k] = remap[i]
        }
        out.mesh.positions = positions
        return out
    }

    // MARK: - Avisos

    static func isBase(_ region: CoverageReport.Region) -> Bool { region.normal.z < -0.7 }

    /// Vista canónica que mira de frente a una normal del sistema de la pieza.
    static func view(facing normal: SIMD3<Double>) -> ViewRenderer.View {
        let candidates: [(ViewRenderer.View, SIMD3<Double>)] = [
            (.top, [0, 0, 1]), (.bottom, [0, 0, -1]), (.front, [0, -1, 0]), (.back, [0, 1, 0]), (.left, [-1, 0, 0]), (.right, [1, 0, 0]),
        ]
        return candidates.max { simd_dot($0.1, normal) < simd_dot($1.1, normal) }?.0 ?? .iso
    }

    /// Avisos accionables para quien está capturando. Pura: se prueba sin reconstruir nada.
    public static func hints(manifest: SessionManifest, used: Int, unaligned: [Int], coverage: CoverageReport?) -> [String] {
        var out: [String] = []
        if !unaligned.isEmpty, used > 0 {
            let list = unaligned.prefix(6).map { "#\($0)" }.joined(separator: ", ") + (unaligned.count > 6 ? "…" : "")
            if Double(unaligned.count) > 0.3 * Double(used) {
                out.append("\(unaligned.count) de \(used) fotos no se pudieron alinear (\(list)): solapa más entre tomas (≥ 70 %) y evita fondos que cambien")
            } else {
                out.append("Sin alinear: \(list). Repite esa zona con más solapamiento")
            }
        }
        var baseHint: String?
        if let c = coverage {
            // Varias zonas del mismo lado se cuentan juntas: un aviso por dirección.
            var areaByDirection: [String: Double] = [:], viewsByDirection: [String: Int] = [:], order: [String] = []
            var baseArea = 0.0, topArea = 0.0, topViews = 0
            for region in c.regions {
                if isBase(region) {
                    baseArea += region.areaSquareCentimeters
                } else if region.normal.z > 0.7 {
                    topArea += region.areaSquareCentimeters
                    topViews = max(topViews, region.maxViews)
                } else {
                    if areaByDirection[region.direction] == nil { order.append(region.direction) }
                    areaByDirection[region.direction, default: 0] += region.areaSquareCentimeters
                    viewsByDirection[region.direction] = max(viewsByDirection[region.direction] ?? 0, region.maxViews)
                }
            }
            if topArea > 0 {
                out.append(String(format: "Falta la parte de arriba (%.0f cm², máx. %d fotos): haz el anillo «Superior»", topArea, topViews))
            }
            for direction in order.sorted(by: { areaByDirection[$0]! > areaByDirection[$1]! }).prefix(3) {
                out.append(String(format: "Zona poco vista: %@ (%.0f cm², máx. %d fotos). Añade fotos desde ese lado",
                                  direction, areaByDirection[direction]!, viewsByDirection[direction] ?? 0))
            }
            if baseArea > 0 {
                baseHint = String(format: "La base no se ve (%.0f cm²): si la necesitas, voltea la pieza y haz la pasada «Volteada»", baseArea)
            }
            if topArea == 0, order.isEmpty, c.fractionWellSeen >= 0.85, unaligned.isEmpty {
                out.append(String(format: "Cobertura completa de lo visible (%.0f %% con 3 cámaras o más)", c.fractionWellSeen * 100))
            }
        }
        // Anillos sin empezar: aviso barato que no depende de la reconstrucción.
        let rings = Set(manifest.activeShots.map(\.ring))
        if rings == [.low] { out.append("Solo hay anillo bajo: añade el de 45° para ver las caras superiores") }
        // La base va al final: con la pieza apoyada nunca se ve y no es lo primero que hay que corregir.
        if let baseHint { out.append(baseHint) }
        return out
    }

    static func encodeJPEG(_ image: CGImage, quality: Double = 0.8) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }
}

/// Decide cuándo rehacer la vista previa de la sesión que se está capturando y redacta lo que se le cuenta al iPhone.
/// Lo usan ReconStudio y `scanit serve`; no depende de la interfaz.
public actor LiveCoordinator {
    public struct Policy: Sendable, Equatable {
        /// Primera vista previa al llegar a estas fotos…
        public var firstAt = 12
        /// …y después cada vez que haya al menos estas fotos nuevas (o un 25 % más, lo que sea mayor).
        public var every = 8

        public init() {}
    }

    public struct Update: Sendable {
        public var folder: SessionFolder
        public var feedback: LiveFeedback
        /// Imágenes para el iPhone (`feedback.imageSizes` dice cómo se reparten), solo cuando acaba de terminar una vista previa.
        public var image: Data?
        public var result: LivePreview.Result?
        public var isRunning: Bool
    }

    private let options: LivePreview.Options
    private let policy: Policy
    private let isBusy: @Sendable () -> Bool
    private let onUpdate: @Sendable (Update) -> Void
    private var folder: SessionFolder?
    private var task: Task<Void, Never>?
    private var lastResult: LivePreview.Result?
    private var lastPreviewShots = 0
    private var lastError: String?
    private var lastProgressSent = Date.distantPast
    private var lastProgress = 0.0

    /// - Parameter isBusy: si devuelve `true` (p. ej. hay una reconstrucción completa en marcha) no se lanza la vista previa.
    public init(options: LivePreview.Options = .init(), policy: Policy = .init(), isBusy: @escaping @Sendable () -> Bool = { false },
                onUpdate: @escaping @Sendable (Update) -> Void) {
        self.options = options
        self.policy = policy
        self.isBusy = isBusy
        self.onUpdate = onUpdate
    }

    public var isRunning: Bool { task != nil }

    /// Una sesión acaba de sincronizar una tanda de archivos.
    public func sessionSynced(_ synced: SessionFolder) {
        if folder != synced {
            task?.cancel()
            task = nil
            folder = synced
            lastResult = nil
            lastPreviewShots = 0
            lastError = nil
        }
        guard let manifest = try? synced.readManifest() else { return }
        emit(manifest: manifest, progress: nil, image: nil, fresh: nil)
        startIfNeeded(manifest: manifest)
    }

    /// Fuerza una vista previa ahora (botón de la interfaz).
    public func refresh() {
        guard let folder, let manifest = try? folder.readManifest(), task == nil else { return }
        lastPreviewShots = 0
        startIfNeeded(manifest: manifest, force: true)
    }

    public func cancel() {
        task?.cancel()
        task = nil
    }

    private func due(_ active: Int) -> Bool {
        guard active >= max(policy.firstAt, options.minimumShots) else { return false }
        if lastPreviewShots == 0 { return true }
        return active - lastPreviewShots >= max(policy.every, lastPreviewShots / 4)
    }

    private func startIfNeeded(manifest: SessionManifest, force: Bool = false) {
        let active = manifest.activeShots.count
        guard task == nil, let folder, force || due(active), active >= options.minimumShots, !isBusy() else { return }
        lastPreviewShots = active
        lastError = nil
        lastProgress = 0
        emit(manifest: manifest, progress: 0, image: nil, fresh: nil)
        let options = options
        // La tarea retiene al coordinador solo mientras dura la vista previa.
        task = Task {
            do {
                let result = try await LivePreview.run(folder: folder, options: options) { fraction, _ in
                    Task { await self.progress(fraction, folder: folder) }
                }
                self.finished(folder: folder, result: .success(result))
            } catch {
                self.finished(folder: folder, result: .failure(error))
            }
        }
    }

    private func progress(_ fraction: Double, folder: SessionFolder) {
        guard self.folder == folder, task != nil, Date().timeIntervalSince(lastProgressSent) > 0.5,
              let manifest = try? folder.readManifest() else { return }
        lastProgressSent = Date()
        lastProgress = fraction
        emit(manifest: manifest, progress: fraction, image: nil, fresh: nil)
    }

    private func finished(folder: SessionFolder, result: Result<LivePreview.Result, any Error>) {
        guard self.folder == folder else { return }
        task = nil
        var image: Data?
        var fresh: LivePreview.Result?
        switch result {
        case .success(let r):
            lastResult = r
            image = [r.textureJPEG, r.coverageJPEG].compactMap { $0 }.reduce(into: Data()) { $0.append($1) }
            fresh = r
        case .failure(let error):
            if !(error is CancellationError) { lastError = error.localizedDescription }
        }
        guard let manifest = try? folder.readManifest() else { return }
        emit(manifest: manifest, progress: nil, image: image, fresh: fresh)
        // Mientras se reconstruía pueden haber llegado suficientes fotos para otra pasada.
        startIfNeeded(manifest: manifest)
    }

    private func emit(manifest: SessionManifest, progress: Double?, image: Data?, fresh: LivePreview.Result?) {
        guard let folder else { return }
        let active = manifest.activeShots.count
        var feedback = LiveFeedback(sessionID: manifest.sessionID, receivedShots: manifest.shots.count)
        feedback.previewProgress = progress
        if let r = lastResult {
            feedback.previewShots = r.shotsUsed
            feedback.coverageWellSeen = r.coverage?.fractionWellSeen
            feedback.sizeMillimeters = r.sizeMillimeters.map { [$0.x, $0.y, $0.z] }
            feedback.flaggedShots = r.unalignedShots
            feedback.hints = r.hints
        }
        if image != nil, let fresh { feedback.imageSizes = [fresh.textureJPEG, fresh.coverageJPEG].compactMap { $0?.count } }
        if progress != nil || task != nil {
            feedback.status = "Reconstruyendo la vista previa 3D con \(min(lastPreviewShots, options.maxShots)) fotos…"
            feedback.previewProgress = progress ?? lastProgress
        } else if let lastError {
            feedback.status = "Vista previa 3D: \(lastError)"
        } else if let r = lastResult {
            feedback.status = String(format: "Vista previa 3D con %d fotos (%.0f s)", r.shotsUsed, r.seconds)
        } else {
            let needed = max(policy.firstAt, options.minimumShots)
            feedback.status = active < needed ? "La vista previa 3D empieza con \(needed) fotos (van \(active))" : nil
        }
        onUpdate(Update(folder: folder, feedback: feedback, image: image, result: fresh, isRunning: task != nil))
    }
}
