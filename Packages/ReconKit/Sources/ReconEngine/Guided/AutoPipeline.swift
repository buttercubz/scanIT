import Foundation
import ScanCore
import simd

/// `exports/auto.json`: lo que hizo el proceso automático y con qué resultado.
public struct AutoReport: Codable, Sendable, Equatable {
    public struct Step: Codable, Sendable, Equatable {
        public var stage: AutoPipeline.Stage
        /// `ok`, `skipped`, `failed`.
        public var status: String
        public var seconds: Double
        public var detail: String?
    }

    public struct ScaleInfo: Codable, Sendable, Equatable {
        public var source: ScaleSource
        public var factor: Double
        /// Diferencia relativa con cada otra fuente disponible (0.01 = 1 %).
        public var crossChecks: [String: Double]
    }

    public struct STLInfo: Codable, Sendable, Equatable {
        public var path: String
        public var sizeMillimeters: [Double]
        public var triangles: Int
        public var cropped: Bool
        /// `hoja`, `mesa` (vertical de ARKit) o `modelo` (Y de RealityKit).
        public var orientation: String
    }

    public var version = 1
    public var fingerprint: String
    public var startedAt: Date
    public var finishedAt: Date?
    public var settings: String
    public var steps: [Step]
    public var scale: ScaleInfo?
    public var stl: STLInfo?
    public var warnings: [String]
    public var succeeded: Bool
    public var error: String?
    /// Captura cuyo reproceso se canceló o falló conservando este resultado: no se vuelve a intentar sola.
    public var skippedFingerprint: String?
    /// Veces seguidas que se empezó sin llegar a acabar (la app se cerró a mitad).
    public var attempts: Int?

    /// La app se cerró a mitad de este proceso. Si ya pasó dos veces no se insiste: quizá es el proceso el que la cierra.
    public var shouldResume: Bool { finishedAt == nil && (attempts ?? 1) < 3 }
}

/// De las fotos al STL sin intervención: calidad y poda → reconstrucción → escalas (hoja, LiDAR, ARKit) → recorte
/// del entorno → diagnóstico → STL. Lo lanza ReconStudio al terminar una captura guiada y `scanit auto`.
public enum AutoPipeline {
    public enum Stage: String, Codable, Sendable, CaseIterable {
        case quality, reconstruct, scale, crop, diagnose, export

        public var displayName: String {
            switch self {
            case .quality: "Revisando fotos"
            case .reconstruct: "Reconstruyendo"
            case .scale: "Calculando la escala"
            case .crop: "Aislando la pieza"
            case .diagnose: "Diagnosticando"
            case .export: "Exportando STL"
            }
        }

        /// Tramo del progreso total que ocupa cada paso.
        var span: ClosedRange<Double> {
            switch self {
            case .quality: 0...0.06
            case .reconstruct: 0.06...0.82
            case .scale: 0.82...0.9
            case .crop: 0.9...0.91
            case .diagnose: 0.91...0.98
            case .export: 0.98...1
            }
        }
    }

    public struct Progress: Sendable, Equatable {
        public var stage: Stage
        /// Progreso total, 0…1.
        public var fraction: Double
        public var detail: String?
    }

    public struct Options: Sendable {
        /// Nivel de detalle forzado (`scanit auto --detail`); `nil` = según las fotos y la memoria del Mac.
        public var detail: ReconSettings.Detail?
        /// Medidas de la hoja impresa (si se midió con calibre).
        public var sheet: CalibrationSheetInfo?
        public var renderDiagnosticImages = true
        /// Recorte automático de RealityKit forzado (`scanit auto --rk-mask on|off`); `nil` = según la captura.
        public var objectMasking: Bool?

        public init(detail: ReconSettings.Detail? = nil, sheet: CalibrationSheetInfo? = nil) {
            self.detail = detail
            self.sheet = sheet
        }
    }

    public static func reportURL(_ folder: SessionFolder) -> URL { folder.exportsDirectory.appending(path: "auto.json") }

    /// Escala vigente y su diferencia con cada otra fuente disponible.
    public static func scaleInfo(_ m: SessionManifest) -> AutoReport.ScaleInfo {
        let effective = m.effectiveScale
        var checks: [String: Double] = [:]
        for other in m.availableScales where other.source != effective.source {
            checks[other.source.rawValue] = m.scaleDifference(other.source, effective.source)
        }
        return .init(source: effective.source, factor: effective.factor, crossChecks: checks)
    }

    /// El STL del proceso se hizo con otra escala que la vigente (hoja recalculada, calibre, otra fuente preferida).
    public static func stlScaleIsStale(_ report: AutoReport?, manifest: SessionManifest) -> Bool {
        guard let report, report.succeeded, report.stl != nil, let used = report.scale else { return false }
        let now = manifest.effectiveScale
        guard now.source != .none, now.factor > 0, used.factor > 0 else { return false }
        return now.source != used.source || abs(now.factor / used.factor - 1) > 1e-6
    }

    /// Rehace el STL con la escala vigente (no reconstruye: es lo que tarda un segundo) y lo anota en `auto.json`.
    @discardableResult
    public static func refreshSTL(folder: SessionFolder) throws -> AutoReport {
        try refreshSTLReturningMesh(folder: folder).report
    }

    /// Igual, devolviendo también la malla exportada (para comprobarla sin volver a prepararla).
    public static func refreshSTLReturningMesh(folder: SessionFolder) throws -> (report: AutoReport, mesh: TriangleMesh) {
        let export = try STLExport.export(folder: folder)
        let manifest = try folder.readManifest()
        guard var report = loadReport(folder) else { throw ReconError.missingModel }
        let size = export.summary.size
        report.scale = scaleInfo(manifest)
        report.stl = .init(path: export.url.path, sizeMillimeters: [Double(size.x), Double(size.y), Double(size.z)],
                           triangles: export.summary.triangleCount, cropped: export.crop != nil,
                           orientation: export.alignedToSheet ? "hoja" : export.alignedToTable ? "mesa" : "modelo")
        try ScanJSON.encoder().encode(report).write(to: reportURL(folder), options: .atomic)
        return (report, export.mesh)
    }

    public static func loadReport(_ folder: SessionFolder) -> AutoReport? {
        guard let data = try? Data(contentsOf: reportURL(folder)) else { return nil }
        return try? ScanJSON.decoder().decode(AutoReport.self, from: data)
    }

    static func previousReportURL(_ folder: SessionFolder) -> URL { folder.exportsDirectory.appending(path: "auto.previous.json") }

    /// Un escaneo, un proceso: dos a la vez se pisan los archivos y la memoria. El sistema suelta el cerrojo si la app se cierra.
    /// Devuelve el descriptor (hay que cerrarlo al acabar), o `nil` si otro lo tiene.
    static func lock(_ folder: SessionFolder) -> Int32? {
        let fd = open(folder.exportsDirectory.appending(path: ".processing.lock").path, O_RDWR | O_CREAT, 0o644)
        guard fd >= 0 else { return nil }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { return fd }
        close(fd)
        return nil
    }

    public static func isRunning(_ folder: SessionFolder) -> Bool {
        guard FileManager.default.fileExists(atPath: folder.exportsDirectory.appending(path: ".processing.lock").path) else { return false }
        guard let fd = lock(folder) else { return true }
        close(fd)
        return false
    }

    struct AlreadyRunning: LocalizedError { var errorDescription: String? { "este escaneo ya se está procesando en otra ventana o programa" } }

    /// Un proceso que se quedó a medias (la app se cerró) y que no se va a repetir: vuelve a valer el resultado anterior, si su
    /// STL sigue ahí.
    public static func restorePrevious(_ folder: SessionFolder) {
        let url = previousReportURL(folder)
        guard let data = try? Data(contentsOf: url), var previous = try? ScanJSON.decoder().decode(AutoReport.self, from: data) else { return }
        defer { try? FileManager.default.removeItem(at: url) }
        guard FileManager.default.fileExists(atPath: folder.scaledSTLURL.path) else { return }
        previous.skippedFingerprint = loadReport(folder)?.fingerprint
        try? ScanJSON.encoder().encode(previous).write(to: reportURL(folder), options: .atomic)
    }

    /// Huella de la captura: fotos (índice y contenido) y fin de captura. La poda no la cambia.
    public static func fingerprint(_ manifest: SessionManifest) -> String {
        var text = manifest.shots.map { "\($0.index):\($0.sha256)" }.joined(separator: ",")
        if let done = manifest.captureFinishedAt { text += "|\(done.timeIntervalSince1970)" }
        return FileHasher.sha256Hex(of: Data(text.utf8))
    }

    /// Ya se procesó esta misma captura y el STL sigue ahí.
    public static func isUpToDate(_ folder: SessionFolder) -> Bool {
        guard let report = loadReport(folder), report.succeeded, let manifest = try? folder.readManifest(),
              report.fingerprint == fingerprint(manifest), FileManager.default.fileExists(atPath: folder.scaledSTLURL.path) else { return false }
        return true
    }

    /// Volumen a reconstruir, recién calculadas las poses: el cilindro de la captura guiada (el mismo del recorte) con
    /// margen. Se probó acotar a la pieza medida en la nube dispersa más una franja de hoja: en el hub del usuario la
    /// nube casi no tenía puntos en el cable (fino y liso) y la caja lo cortaba. Con el cilindro la pieza sale entera.
    static func partVolume(folder: SessionFolder, manifest: SessionManifest, posesURL: URL,
                           points: [SIMD3<Float>]) async -> ReconRunner.PartVolume? {
        guard let data = try? Data(contentsOf: posesURL), let poses = try? ScanJSON.decoder().decode(PoseFile.self, from: data),
              let crop = arkitCrop(manifest: manifest, poses: poses) else { return nil }
        return arkitVolume(crop)
    }

    /// Caja de la pieza según las máscaras del iPhone: los puntos de la nube dispersa de RealityKit que caen dentro de la
    /// silueta en casi todas las fotos donde se ven (casco visual), con un margen del 5 % de la diagonal. Para cuando
    /// RealityKit no pudo reconstruir con las máscaras y se repite sin ellas: sin esta caja salía la escena entera
    /// (mesa, hoja, lo de alrededor). `nil` si no hay bastantes fotos con máscara o puntos dentro.
    static func maskVolume(folder: SessionFolder, manifest: SessionManifest, posesURL: URL,
                           points: [SIMD3<Float>]) -> ReconRunner.PartVolume? {
        guard points.count >= 50, let data = try? Data(contentsOf: posesURL),
              let poses = try? ScanJSON.decoder().decode(PoseFile.self, from: data),
              let votes = SilhouetteCarve.votes(folder: folder, manifest: manifest, mesh: TriangleMesh(positions: points, indices: []),
                                                tableUp: nil, poses: poses) else { return nil }
        let minimumViews = max(3, votes.cameras / 6)
        let kept = points.indices.filter { i in
            Int(votes.seen[i]) >= minimumViews && Double(votes.outside[i]) <= 0.15 * Double(votes.seen[i])
        }.map { points[$0] }
        guard kept.count >= 30 else { return nil }
        // Percentiles 1–99 % por eje: unos pocos puntos sueltos no agrandan la caja.
        func range(_ axis: Int) -> (Float, Float) {
            let v = kept.map { $0[axis] }.sorted()
            return (v[v.count / 100], v[(v.count - 1) * 99 / 100])
        }
        let (x, y, z) = (range(0), range(1), range(2))
        var lo = SIMD3(x.0, y.0, z.0), hi = SIMD3(x.1, y.1, z.1)
        // Donde la pieza es lisa o brillante no hay puntos: un aerosol de 207 mm se quedó en 166 porque la tapa no tenía. Las
        // siluetas sí la ven entera: se añade lo que cae dentro de ellas en casi todas las fotos.
        if let hull = maskHull(folder: folder, manifest: manifest, poses: poses, around: (lo, hi)) {
            lo = simd_min(lo, hull.lo)
            hi = simd_max(hi, hull.hi)
        }
        let margin = simd_length(hi - lo) * 0.05
        lo -= SIMD3(repeating: margin)
        hi += SIMD3(repeating: margin)
        var corners: [SIMD3<Float>] = []
        for cx in [lo.x, hi.x] { for cy in [lo.y, hi.y] { for cz in [lo.z, hi.z] { corners.append(SIMD3(cx, cy, cz)) } } }
        return .init(corners: corners, source: "máscaras")
    }

    /// Caja del casco visual: los centros de una rejilla alrededor de `around` que caen dentro de la silueta en casi todas
    /// las fotos que los ven. Una silueta que se lleva algo del fondo no la agranda: en las demás fotos queda fuera.
    static func maskHull(folder: SessionFolder, manifest: SessionManifest, poses: PoseFile,
                         around: (lo: SIMD3<Float>, hi: SIMD3<Float>)) -> (lo: SIMD3<Float>, hi: SIMD3<Float>)? {
        let size = around.hi - around.lo, center = (around.lo + around.hi) / 2
        // Hasta el doble de la dimensión mayor en cada sentido: lo que falta puede ser casi toda la pieza.
        let half = simd_max(size, SIMD3(repeating: size.max() * 0.5)) * 1.25
        let n = 36, cell = half * 2 / Float(n)
        var points: [SIMD3<Float>] = []
        points.reserveCapacity(n * n * n)
        for i in 0..<n { for j in 0..<n { for k in 0..<n {
            points.append(center - half + cell * (SIMD3(Float(i), Float(j), Float(k)) + 0.5))
        } } }
        guard let votes = SilhouetteCarve.votes(folder: folder, manifest: manifest, mesh: TriangleMesh(positions: points, indices: []),
                                                tableUp: nil, poses: poses) else { return nil }
        let needed = max(3, votes.cameras / 2)
        var lo = SIMD3<Float>(repeating: .infinity), hi = -lo
        for i in points.indices where Int(votes.seen[i]) >= needed && Double(votes.outside[i]) <= 0.1 * Double(votes.seen[i]) {
            lo = simd_min(lo, points[i] - cell / 2)
            hi = simd_max(hi, points[i] + cell / 2)
        }
        return lo.x.isFinite ? (lo, hi) : nil
    }

    /// Acotar la reconstrucción al cilindro del iPhone solo si es de fiar y hace falta. Con máscaras de la pieza en casi
    /// todas las fotos RealityKit ya reconstruye solo la pieza, y el cilindro solo podía cortarla si la estimación salió
    /// corta; sin mesa (ni hoja) el iPhone no localizó la pieza y la supuso a 30 cm: un aerosol de 18 cm salió de 13.
    static func shouldBoundReconstruction(_ manifest: SessionManifest) -> Bool {
        guard let guided = manifest.guided, let primary = guided.passes.first(where: { !$0.flipped }) ?? guided.passes.first else { return false }
        let active = manifest.activeShots
        if !active.isEmpty, Double(active.filter(\.hasPartMask).count) >= 0.8 * Double(active.count) { return false }
        return primary.tableHeight != nil
    }

    /// Cilindro de la captura guiada (el mismo del recorte), alineado con ARKit con las poses recién calculadas.
    static func arkitCrop(manifest: SessionManifest, poses: PoseFile) -> CropVolume? {
        guard let guided = manifest.guided, let result = try? ARKitScale.estimate(manifest: manifest, poses: poses) else { return nil }
        let file = ARKitAlignmentFile(passes: result.alignments, posesFingerprint: "", estimatedAt: Date())
        return CropVolume.make(guided: guided, alignments: file)
    }

    /// Ese cilindro con un 15 % de margen.
    static func arkitVolume(_ crop: CropVolume) -> ReconRunner.PartVolume? {
        let up = crop.axisD
        let center = crop.axisP + up * (crop.bottom + crop.top) / 2
        let margin = 1.15
        let width = 2 * crop.radius * margin, height = (crop.top - crop.bottom) * margin
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        return .init(center: SIMD3<Float>(center), up: SIMD3<Float>(simd_normalize(up)),
                     extents: SIMD3<Float>(Float(width), Float(height), Float(width)))
    }

    /// Fotos con pose tras reconstruir (`exports/poses.json`).
    static func alignedPhotos(_ folder: SessionFolder) -> Int? {
        guard let data = try? Data(contentsOf: folder.exportsDirectory.appending(path: "poses.json")),
              let poses = try? ScanJSON.decoder().decode(PoseFile.self, from: data) else { return nil }
        return poses.entries.count
    }

    /// Ajustes de reconstrucción para el proceso automático.
    public static func settings(for manifest: SessionManifest, base: ReconSettings? = nil, detail: ReconSettings.Detail? = nil,
                                objectMasking: Bool? = nil,
                                physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> ReconSettings {
        var s = base ?? ReconSettings.defaults(physicalMemory: physicalMemory)
        let pixels = manifest.activeShots.compactMap { $0.imageSize.map { $0.width * $0.height } }.max() ?? 0
        if let detail {
            s.detail = detail
        } else if pixels > 0, pixels <= 25_000_000 {
            // Fotos de ARKit (~12 MP) o de 24 MP: `full` a resolución completa cabe en cualquier Mac.
            s.detail = .full
            s.maxInputLongSide = nil
        } else if base == nil, Double(physicalMemory) / 1_073_741_824 >= 30 {
            s.detail = .full
        }
        s.useCaptureMasks = manifest.shots.contains { $0.maskFile != nil }
        // El recorte automático de RealityKit infla la superficie: +0,4…0,8 mm en los laterales con escenas sintéticas
        // con verdad (sin él, ±0,05 mm). Con captura guiada recortamos nosotros (volumen de ARKit y plano de la hoja),
        // así que se desactiva; en el modo manual no hay otra forma de quitar el entorno y se mantiene.
        // Excepción: si la pieza se movió entre pasadas (volteada o girada), el entorno ya no casa con ella y RealityKit
        // necesita aislarla en cada foto para unir las pasadas.
        // Las fotos que faltaban se hicieron con la pieza en otro sitio de la mesa: como si se hubiera movido.
        s.objectMasking = objectMasking ?? (manifest.guided == nil || manifest.guided?.passes.contains(where: \.movedPart) == true
            || manifest.activeShots.contains { $0.requested == true })
        s.outputs.obj = true
        s.outputs.poses = true
        // RealityKit calcula entero cada modelo que se le pide: con USDZ y OBJ la malla y las texturas se hacían dos veces
        // (76 s + 76 s de 188 s con 100 fotos). Nada de ReconStudio usa el USDZ; en «Reconstruir» sigue siendo opcional.
        s.outputs.usdz = false
        return s
    }

    /// Una ejecución cancelable.
    public final class Run: @unchecked Sendable {
        public let folder: SessionFolder
        public let options: Options
        private let lock = NSLock()
        private var runner: ReconRunner?
        private var cancelled = false

        public init(folder: SessionFolder, options: Options = Options()) {
            self.folder = folder
            self.options = options
        }

        public func cancel() {
            let r: ReconRunner? = lock.withLock {
                cancelled = true
                return runner
            }
            r?.cancel()
        }

        private var isCancelled: Bool { lock.withLock { cancelled } || Task.isCancelled }

        private func checkCancelled() throws { if isCancelled { throw CancellationError() } }

        /// Ejecuta todo y escribe `exports/auto.json` (también si falla o se cancela).
        @discardableResult
        public func run(progress: @escaping @Sendable (Progress) -> Void = { _ in },
                        reconEvents: (@Sendable (ReconEvent) -> Void)? = nil) async throws -> AutoReport {
            let manifest = try folder.readManifest()
            try FileManager.default.createDirectory(at: folder.exportsDirectory, withIntermediateDirectories: true)
            guard let running = AutoPipeline.lock(folder) else { throw AlreadyRunning() }
            defer { close(running) }
            let settingsURL = folder.exportsDirectory.appending(path: "recon_settings.json")
            var settings = AutoPipeline.settings(for: manifest, base: nil, detail: options.detail, objectMasking: options.objectMasking)
            var report = AutoReport(fingerprint: AutoPipeline.fingerprint(manifest), startedAt: Date(), settings: settings.summary,
                                    steps: [], warnings: [], succeeded: false)
            // Hasta que no haya malla nueva, el resultado que vale es el de antes: se guarda aparte y vuelve si esto no llega.
            let before = AutoPipeline.loadReport(folder), backupURL = AutoPipeline.previousReportURL(folder)
            let meshBefore = AssistantEditLog.reconstructionStamp(folder)
            report.attempts = before.map { $0.finishedAt == nil ? ($0.attempts ?? 1) + 1 : 1 } ?? 1
            if let before, before.succeeded { try? ScanJSON.encoder().encode(before).write(to: backupURL, options: .atomic) }
            defer { try? FileManager.default.removeItem(at: backupURL) }
            func save() { try? ScanJSON.encoder().encode(report).write(to: AutoPipeline.reportURL(folder), options: .atomic) }
            func step(_ stage: Stage, _ body: () async throws -> String?) async throws {
                try checkCancelled()
                progress(Progress(stage: stage, fraction: stage.span.lowerBound, detail: nil))
                let start = Date()
                do {
                    let detail = try await body()
                    report.steps.append(.init(stage: stage, status: "ok", seconds: Date().timeIntervalSince(start), detail: detail))
                } catch let skip as Skip {
                    report.steps.append(.init(stage: stage, status: "skipped", seconds: Date().timeIntervalSince(start), detail: skip.reason))
                }
                save()
            }

            do {
                try await step(.quality) {
                    let span = Stage.quality.span
                    let q = try QualityAnalyzer.analyze(folder: folder) { p in
                        progress(Progress(stage: .quality, fraction: span.lowerBound + (span.upperBound - span.lowerBound) * Double(p.done) / Double(max(1, p.total)),
                                          detail: "\(p.done)/\(p.total) fotos"))
                    }
                    var kept = 0, total = 0, skipped = 0
                    try folder.updateManifest { m in
                        // Sin nadie mirando, la poda es prudente: un fondo o una hoja blancos no son fotos quemadas
                        // (RealityKit los ignora) y, si quisiera tirar más de un 30 %, algo no cuadra: se usan todas.
                        var o = Curation.Options()
                        o.maxClippedHighFraction = 0.6
                        o.maxClippedLowFraction = 0.75
                        let decisions = Curation.prune(shots: m.shots, quality: q, options: o)
                        let candidates = m.shots.filter { !($0.excluded && $0.exclusionReason == Curation.manualExclusionReason) }.count
                        let dropping = decisions.filter { !$0.keep && $0.reason != Curation.manualExclusionReason }.count
                        if Double(dropping) <= 0.3 * Double(candidates) {
                            Curation.apply(decisions, to: &m)
                        } else {
                            skipped = dropping
                        }
                        total = m.shots.count
                        kept = m.activeShots.count
                    }
                    if skipped > 0 {
                        report.warnings.append("La poda automática quería descartar \(skipped) fotos; se usan todas (revísalas en Fotos)")
                    }
                    // Capturas sobre la hoja sin máscaras de la pieza (las del iPhone anterior recortaban la hoja entera):
                    // se recalculan antes de reconstruir. RealityKit sale igual de preciso, sin restos de hoja pegados y
                    // más rápido. Si falla, se reconstruye con lo que hubiera.
                    var masks = ""
                    if let current = try? folder.readManifest(), PartMasks.shouldRegenerate(current) {
                        progress(Progress(stage: .quality, fraction: span.upperBound, detail: "Aislando la pieza en cada foto"))
                        do {
                            let r = try await PartMasks.regenerate(folder: folder)
                            masks = " · pieza aislada en \(r.shots.count) de \(r.shots.count + r.failed.count) fotos"
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            report.warnings.append("No se pudieron recalcular las máscaras de la pieza (\(error.localizedDescription)); se usan las del iPhone")
                        }
                    }
                    return "se quedan \(kept) de \(total) fotos" + masks
                }

                // El modelo de las siluetas se descarga y se prepara mientras RealityKit reconstruye: al llegar a él ya está.
                Task.detached(priority: .utility) { _ = await BoxSegmenter.isReady() }

                try await step(.reconstruct) {
                    // Las máscaras pudieron recalcularse al revisar las fotos (o aparecer donde no había).
                    if let current = try? folder.readManifest() {
                        settings.useCaptureMasks = current.activeShots.contains { $0.maskFile != nil }
                        report.settings = settings.summary
                    }
                    var attempt = settings
                    var retried: (before: Int, total: Int)?
                    var withoutMasks = false
                    while true {
                        try attempt.save(to: settingsURL)
                        let runner = ReconRunner(folder: folder, settings: attempt, label: manifest.name)
                        if !attempt.objectMasking, AutoPipeline.shouldBoundReconstruction((try? folder.readManifest()) ?? manifest) {
                            let sessionFolder = folder
                            runner.partVolume = { posesURL, points in
                                await AutoPipeline.partVolume(folder: sessionFolder, manifest: manifest, posesURL: posesURL, points: points)
                            }
                        } else if withoutMasks {
                            // Sin las máscaras RealityKit reconstruye la escena entera: se acota a la pieza con ellas.
                            let sessionFolder = folder
                            let current = (try? folder.readManifest()) ?? manifest
                            runner.partVolume = { posesURL, points in
                                AutoPipeline.maskVolume(folder: sessionFolder, manifest: current, posesURL: posesURL, points: points)
                            }
                        }
                        lock.withLock { self.runner = runner }
                        try checkCancelled()
                        // El reintento ocupa la segunda mitad de la barra.
                        let full = Stage.reconstruct.span
                        let half = (full.upperBound - full.lowerBound) / 2
                        let span = retried == nil && !withoutMasks ? full : (full.lowerBound + half)...full.upperBound
                        var record: BenchRecord?
                        var incomplete = false
                        do {
                        for try await event in runner.run() {
                            reconEvents?(event)
                            switch event {
                            case .progress(let f, let s, _):
                                progress(Progress(stage: .reconstruct, fraction: span.lowerBound + (span.upperBound - span.lowerBound) * f,
                                                  detail: retried != nil ? "Sensibilidad alta · " + (s ?? "")
                                                      : withoutMasks ? "Sin las máscaras · " + (s ?? "") : s))
                            case .automaticDownsampling:
                                report.warnings.append("RealityKit redujo las fotos por presión de memoria")
                            case .stitchingIncomplete:
                                incomplete = true
                            case .finished(let r): record = r
                            default: break
                            }
                        }
                        } catch let error as ReconError {
                            lock.withLock { self.runner = nil }
                            // Pieza oscura o lisa: con las máscaras del iPhone RealityKit solo ve la pieza, sin la hoja ni la
                            // mesa de donde saca los puntos para orientar las fotos, y falla en segundos (escaneo TrueDepth
                            // real: «processError» con máscaras, bien sin ellas). Se repite una vez sin ellas; RealityKit
                            // sigue aislando la pieza (`objectMasking`) y el recorte posterior usa igual las máscaras.
                            guard case .photogrammetry = error, attempt.useCaptureMasks, !withoutMasks else { throw error }
                            try checkCancelled()
                            withoutMasks = true
                            attempt.useCaptureMasks = false
                            report.warnings.append("RealityKit no pudo con las máscaras de la pieza (\(error.localizedDescription)): "
                                                   + "se repitió sin ellas, con la hoja y la mesa como referencia.")
                            continue
                        }
                        lock.withLock { self.runner = nil }
                        if record?.cancelled == true { throw CancellationError() }
                        guard ReconOutputs.objURL(for: folder) != nil else { throw ReconError.missingModel }
                        let total = record?.inputSamples ?? manifest.activeShots.count
                        let aligned = AutoPipeline.alignedPhotos(folder) ?? total
                        // Pieza lisa o con poca textura: RealityKit no encuentra bastantes puntos y deja fotos sin alinear.
                        // `featureSensitivity = .high` es su modo para esos objetos (más lento): se repite una vez.
                        if retried == nil, attempt.featureSensitivity == .normal, total >= 12,
                           incomplete || Double(aligned) < 0.75 * Double(total) {
                            retried = (aligned, total)
                            attempt.featureSensitivity = .high
                            continue
                        }
                        if incomplete { report.warnings.append("Unión incompleta: faltan fotos que conecten partes de la pieza") }
                        if let retried {
                            report.warnings.append("Solo se alinearon \(retried.before) de \(retried.total) fotos: se repitió con sensibilidad alta "
                                                   + "(pieza con poca textura) → \(aligned) de \(total).")
                        }
                        if let errors = record?.errors, !errors.isEmpty { report.warnings += errors }
                        return record.map { String(format: "%.0f s · %d de %d fotos alineadas · %@", $0.wallSeconds, aligned, $0.inputSamples,
                                                   attempt.summary) }
                    }
                }

                try await step(.scale) {
                    var done: [String] = []
                    let current = try folder.readManifest()
                    if current.hasDepth {
                        let metric = current.depthSourcesUsed.filter(\.isMetric)
                        let name = metric.map(\.displayName).joined(separator: " + ")
                        do { _ = try DepthFusion.estimateAndStore(folder: folder); done.append(name.isEmpty ? "profundidad" : name) }
                        catch { report.warnings.append("Escala \(name.isEmpty ? "por profundidad" : name): \(error.localizedDescription)") }
                    }
                    try checkCancelled()
                    if current.hasStereoDepth {
                        do {
                            let stereo = try DepthFusion.estimateStereoAndStore(folder: folder)
                            done.append("comprobación " + stereo.note)
                        } catch { report.warnings.append("Escala estéreo: \(error.localizedDescription)") }
                    }
                    if current.shots.contains(where: { $0.arkit != nil }) {
                        do {
                            _ = try ARKitScale.estimateAndStore(folder: folder)
                            // La precisión de ARKit (±1,5 % como poco, la de la IMU), no la dispersión de su trayectoria.
                            let precision = ScalePrecision.uncertainty(of: .arkit, in: try folder.readManifest())?.relative ?? 0.015
                            done.append("ARKit ±" + ScalePrecision.percent(precision))
                        } catch {
                            report.warnings.append("Escala ARKit: \(error.localizedDescription)")
                        }
                    }
                    try checkCancelled()
                    if await MarkerFusion.sessionHasSheet(folder: folder, manifest: current) {
                        do {
                            let r = try await MarkerFusion.estimateAndStore(folder: folder, sheet: options.sheet)
                            done.append("hoja" + (r.result.estimate.checks.map { String(format: " (comprobada ±%.2f %%)", $0.scaleRMS * 100) } ?? ""))
                        }
                        catch { report.warnings.append("Hoja de calibración: \(error.localizedDescription)") }
                    }
                    let m = try folder.readManifest()
                    report.scale = AutoPipeline.scaleInfo(m)
                    if m.effectiveScale.source == .none {
                        report.warnings.append("Sin escala métrica: usa la hoja de calibración, el LiDAR o el calibre")
                        throw Skip(reason: "ninguna fuente de escala disponible")
                    }
                    // Mismo criterio que el inspector: solo si se apartan más de lo que explican las dos fuentes
                    // (ARKit a un 2,5 % de la hoja es normal; LiDAR a un 1,5 %, no).
                    if let precision = ScalePrecision.estimate(m), precision.sourcesDisagree {
                        report.warnings.append("Las fuentes de escala difieren un \(ScalePrecision.percent(precision.disagreement ?? 0)), más de lo esperable: revisa la hoja o mide con calibre")
                    }
                    return done.joined(separator: " · ")
                }

                try await step(.crop) {
                    let m = try folder.readManifest()
                    guard m.guided != nil || m.markerScale != nil else { throw Skip(reason: "captura manual sin hoja de calibración") }
                    guard let crop = PartGeometry.currentCrop(folder: folder, manifest: m, alignment: ARKitAlignmentFile.load(folder)) else {
                        throw Skip(reason: m.guided == nil ? "no se pudo situar la pieza sobre la hoja" : "sin alineación de ARKit")
                    }
                    guard crop.enabled else { return "desactivado por el usuario" }
                    // Escaneo manual, primera vez: las máscaras se hicieron sin saber dónde estaba la pieza y en parte de las
                    // fotos cogían la hoja o lo que hubiera detrás (soplador real: 23 de 91). Con la malla ya se sabe: se
                    // rehacen antes de usarlas para quitar restos y ajustar la forma (2 de 99). Las hechas con el segmentador
                    // anterior también, una vez: con una pieza negra delante de algo negro se llevaba lo de detrás.
                    var redone = ""
                    if PartMasks.shouldRedoWithMesh(folder: folder, manifest: m, boxReady: await BoxSegmenter.isReady()) {
                        do {
                            let masks = try await PartMasks.regenerate(folder: folder) { n, total in
                                progress(Progress(stage: .crop, fraction: Stage.crop.span.lowerBound, detail: "Máscaras de la pieza \(n)/\(total)"))
                            }
                            redone = " · máscaras rehechas con la malla (\(m.activeShots.count - masks.failed.count) de \(m.activeShots.count))"
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            report.warnings.append("No se pudieron rehacer las máscaras con la malla (\(error.localizedDescription))")
                        }
                        try checkCancelled()
                    }
                    // Restos de hoja pegados a la base que caen fuera de la silueta de la pieza en las fotos.
                    if let carve = try? SilhouetteCarve.build(folder: folder), carve.removedPartVertices > 0 {
                        return "volumen de la pieza listo\(redone) · restos de hoja fuera de la silueta quitados (\(carve.removedPartVertices) vértices)"
                    }
                    return "volumen de la pieza listo\(redone)"
                }

                try await step(.diagnose) {
                    let render = options.renderDiagnosticImages
                    let context = try Diagnostics.run(folder: folder, renderImages: render) { text in
                        progress(Progress(stage: .diagnose, fraction: Stage.diagnose.span.lowerBound, detail: text))
                    }
                    let r = context.report
                    let blockers = r.issues.filter { $0.severity == .critical }.count
                    if blockers > 0 { report.warnings.append("\(blockers) problema(s) importantes en el diagnóstico") }
                    return "\(r.issues.count) avisos" + (r.coverage.map { String(format: " · cobertura %.0f %%", $0.fractionWellSeen * 100) } ?? "")
                }

                try await step(.export) {
                    let r = try STLExport.export(folder: folder)
                    let size = r.summary.size
                    report.stl = .init(path: r.url.path, sizeMillimeters: [Double(size.x), Double(size.y), Double(size.z)],
                                       triangles: r.summary.triangleCount, cropped: r.crop != nil,
                                       orientation: r.alignedToSheet ? "hoja" : r.alignedToTable ? "mesa" : "modelo")
                    // Comprobación para imprimir (huecos, sueltas, paredes finas): la usan el panel Exportar y la IA.
                    let (_, check) = MeshRepair.printCheck(r.mesh)
                    try? ScanJSON.encoder().encode(check).write(to: folder.exportsDirectory.appending(path: "print_check.json"), options: .atomic)
                    if !check.isPrintReady { report.warnings.append("No está lista para imprimir: " + (check.issues.first?.message ?? "")) }
                    report.warnings += r.prep.notes
                    return String(format: "%.1f × %.1f × %.1f mm", size.x, size.y, size.z)
                }
                report.succeeded = true
            } catch {
                lock.withLock { self.runner = nil }
                report.error = error is CancellationError ? "Cancelado" : error.localizedDescription
                // El paso que falló no llegó a anotarse.
                if let failed = Stage.allCases.first(where: { s in !report.steps.contains { $0.stage == s } }) {
                    report.steps.append(.init(stage: failed, status: error is CancellationError ? "cancelled" : "failed", seconds: 0,
                                              detail: report.error))
                }
                report.finishedAt = Date()
                if meshBefore != nil, AssistantEditLog.reconstructionStamp(folder) == meshBefore, FileManager.default.fileExists(atPath: folder.scaledSTLURL.path),
                   let data = try? Data(contentsOf: backupURL), var previous = try? ScanJSON.decoder().decode(AutoReport.self, from: data) {
                    // La malla y el STL de antes siguen ahí. Con el informe de «cancelado» encima, el STL dejaba de seguir a la escala.
                    previous.skippedFingerprint = report.fingerprint
                    report = previous
                }
                save()
                throw error
            }
            report.finishedAt = Date()
            save()
            progress(Progress(stage: .export, fraction: 1, detail: report.stl.map {
                String(format: "%.1f × %.1f × %.1f mm", $0.sizeMillimeters[0], $0.sizeMillimeters[1], $0.sizeMillimeters[2])
            }))
            return report
        }
    }

    struct Skip: Error { var reason: String }
}
