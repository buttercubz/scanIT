import Darwin
import Foundation
import RealityKit
import ScanCore

/// Evento del monitor en vivo de una reconstrucción.
public enum ReconEvent: Sendable {
    case started(sampleCount: Int, settings: ReconSettings)
    case progress(fraction: Double, stage: String?, remaining: TimeInterval?)
    case invalidSample(id: Int, reason: String)
    case skippedSample(id: Int)
    case sampleLoadFailed(id: Int, reason: String)
    /// RealityKit redujo las fotos por presión de memoria: se pierde la ventaja de los 48 MP.
    case automaticDownsampling
    case stitchingIncomplete
    case outputWritten(URL)
    case requestFailed(String)
    case log(String)
    case finished(BenchRecord)
}

/// Registro de una ejecución (`exports/bench.json`), base de los benchmarks del MVP.
public struct BenchRecord: Codable, Sendable, Equatable {
    public var label: String
    public var sessionName: String
    public var settingsSummary: String
    public var settings: ReconSettings
    public var host: HostInfo
    public var startedAt: Date
    public var wallSeconds: Double
    public var peakMemoryBytes: UInt64
    public var inputSamples: Int
    public var invalidSamples: Int
    public var skippedSamples: Int
    public var automaticDownsampling: Bool
    public var stitchingIncomplete: Bool
    public var outputBytes: Int64
    public var cancelled: Bool
    public var errors: [String]

    public struct HostInfo: Codable, Sendable, Equatable {
        public var model: String
        public var physicalMemoryBytes: UInt64
        public var osVersion: String
        public var limitsMaxImageDimension: Int?
        public var limitsMaxImages: Int?

        public static var current: HostInfo {
            var size = 0
            sysctlbyname("hw.model", nil, &size, nil, 0)
            var buf = [CChar](repeating: 0, count: max(size, 1))
            sysctlbyname("hw.model", &buf, &size, nil, 0)
            let limits = PhotogrammetrySession.limits
            let modelBytes = buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            return HostInfo(
                model: String(decoding: modelBytes, as: UTF8.self),
                physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory,
                osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
                limitsMaxImageDimension: limits.maximumInputImageDimension,
                limitsMaxImages: limits.maximumNumberOfInputImages
            )
        }
    }
}

/// Muestrea la huella física del proceso (incluye a RealityKit, que corre en el mismo proceso).
final class MemoryProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var peak: UInt64 = 0
    private var timer: DispatchSourceTimer?

    static func currentFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? info.phys_footprint : 0
    }

    func start() {
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        t.schedule(deadline: .now(), repeating: 0.5)
        t.setEventHandler { [weak self] in self?.sample() }
        t.resume()
        timer = t
    }

    func sample() {
        let f = Self.currentFootprint()
        lock.lock(); peak = max(peak, f); lock.unlock()
    }

    func stop() -> UInt64 {
        timer?.cancel()
        sample()
        lock.lock(); defer { lock.unlock() }
        return peak
    }
}

/// Ejecuta `PhotogrammetrySession` sobre una carpeta de sesión y escribe todas las salidas de una pasada:
/// `.modelFile` (USDZ y carpeta OBJ), `.pointCloud` → PLY y `.poses` → JSON.
public final class ReconRunner: @unchecked Sendable {
    public let folder: SessionFolder
    public let settings: ReconSettings
    public let outputDirectory: URL
    public let label: String
    private var session: PhotogrammetrySession?
    private let lock = NSLock()
    /// Volumen de la pieza en el sistema del modelo a partir de las poses (p. ej. con la alineación de ARKit). Si se da,
    /// la reconstrucción va en dos fases dentro de la misma sesión: primero las poses y, con ellas, la malla solo dentro
    /// de ese volumen. Así, sin el recorte automático de RealityKit (que infla la superficie), los polígonos no se
    /// gastan en la mesa y la habitación.
    /// Recibe las poses recién calculadas (archivo provisional) y la nube de puntos dispersa de RealityKit.
    public var partVolume: (@Sendable (_ posesURL: URL, _ sparsePoints: [SIMD3<Float>]) async -> PartVolume?)?

    /// Volumen a reconstruir, en el sistema del modelo: las esquinas de una caja (orientada como sea).
    public struct PartVolume: Sendable, Equatable {
        public var corners: [SIMD3<Float>]
        /// "hoja" (pieza medida en la nube de puntos sobre el papel) o "arkit" (cilindro de la captura guiada).
        public var source: String

        public init(corners: [SIMD3<Float>], source: String) {
            self.corners = corners
            self.source = source
        }

        /// Caja orientada: centro, eje vertical y medidas (ancho, alto, fondo).
        public init(center: SIMD3<Float>, up: SIMD3<Float>, extents: SIMD3<Float>, source: String = "arkit") {
            let rotation = simd_quatf(from: [0, 1, 0], to: simd_normalize(up))
            var corners: [SIMD3<Float>] = []
            for sx in [-0.5, 0.5] as [Float] { for sy in [-0.5, 0.5] as [Float] { for sz in [-0.5, 0.5] as [Float] {
                corners.append(center + rotation.act(extents * SIMD3(sx, sy, sz)))
            } } }
            self.init(corners: corners, source: source)
        }

        public var center: SIMD3<Float> { corners.reduce(.zero, +) / Float(max(1, corners.count)) }
        public var extents: SIMD3<Float> {
            corners.reduce(SIMD3(repeating: -Float.infinity), simd_max) - corners.reduce(SIMD3(repeating: Float.infinity), simd_min)
        }

        /// Caja alineada con los ejes del modelo que contiene las esquinas. Sin `transform`: en `Geometry` esa
        /// transformación mueve el modelo de salida (y dejaría de casar con las poses), no la caja.
        var geometry: PhotogrammetrySession.Request.Geometry {
            var lo = SIMD3<Float>(repeating: .infinity), hi = -lo
            for c in corners {
                lo = simd_min(lo, c)
                hi = simd_max(hi, c)
            }
            return .init(bounds: BoundingBox(min: lo, max: hi))
        }
    }

    /// Si no es `nil`, solo se usan estas fotos (la vista previa en vivo reconstruye un subconjunto).
    public let shotIndices: Set<Int>?

    public init(folder: SessionFolder, settings: ReconSettings, outputDirectory: URL? = nil, label: String = "default",
                shotIndices: Set<Int>? = nil) {
        self.folder = folder
        self.settings = settings
        self.outputDirectory = outputDirectory ?? folder.exportsDirectory
        self.label = label
        self.shotIndices = shotIndices
    }

    public var usdzURL: URL { outputDirectory.appending(path: "model.usdz") }
    public var objDirectory: URL { outputDirectory.appending(path: "obj", directoryHint: .isDirectory) }
    public var posesURL: URL { outputDirectory.appending(path: "poses.json") }
    public var pointCloudURL: URL { outputDirectory.appending(path: "sparse_cloud.ply") }
    public var benchURL: URL { outputDirectory.appending(path: "bench.json") }

    private var cancelRequested = false

    /// Cancela la reconstrucción. Vale aunque aún no haya empezado: se recuerda y se aplica en cuanto exista la sesión.
    public func cancel() {
        let current: PhotogrammetrySession? = lock.withLock {
            cancelRequested = true
            return session
        }
        current?.cancel()
    }

    private var wasCancelRequested: Bool { lock.withLock { cancelRequested } }

    public func run() -> AsyncThrowingStream<ReconEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task.detached { [self] in
                do {
                    try await self.execute { continuation.yield($0) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { [weak self] _ in
                task.cancel()
                self?.cancel()
            }
        }
    }

    // MARK: - Carpeta de trabajo de RealityKit

    /// RealityKit trabaja en `$TMPDIR/com.apple.coreoc.Photogrammetry/<UUID>/` y no la borra nunca: cada reconstrucción
    /// dejaba ahí de cientos de MB a varios GB (y con la vista previa en vivo, una carpeta por pasada).
    static var workRoot: URL {
        FileManager.default.temporaryDirectory.appending(path: "com.apple.coreoc.Photogrammetry", directoryHint: .isDirectory)
    }

    private static let workLock = NSLock()
    nonisolated(unsafe) private static var activeRuns = 0
    nonisolated(unsafe) private static var workBaseline: Set<String> = []

    private static func workFolders() -> Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: workRoot.path)) ?? [])
    }

    private static func runStarted() {
        workLock.withLock {
            if activeRuns == 0 { workBaseline = workFolders() }
            activeRuns += 1
        }
    }

    /// Al terminar la última reconstrucción en marcha de este proceso se borran las carpetas creadas desde que empezó
    /// la primera. (Otro proceso reconstruyendo a la vez podría perder la suya: es un caso que no se da en uso normal.)
    private static func runEnded() {
        workLock.withLock {
            activeRuns -= 1
            guard activeRuns == 0 else { return }
            for name in workFolders().subtracting(workBaseline) {
                try? FileManager.default.removeItem(at: workRoot.appending(path: name))
            }
        }
    }

    /// Borra carpetas de trabajo abandonadas (de ejecuciones que se cerraron a medias). Llamar al arrancar.
    public static func sweepStaleWorkFolders(olderThan age: TimeInterval = 6 * 3600) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: workRoot, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for url in items {
            guard let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  Date().timeIntervalSince(modified) > age else { continue }
            try? fm.removeItem(at: url)
        }
    }

    // MARK: - Ejecución

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func increment() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
    }

    private func execute(_ emit: @escaping @Sendable (ReconEvent) -> Void) async throws {
        guard PhotogrammetrySession.isSupported else {
            throw ReconError.unsupported
        }
        let manifest = try folder.readManifest()
        let shots = manifest.activeShots.filter { shotIndices?.contains($0.index) ?? true }
        guard shots.count >= 3 else { throw ReconError.notEnoughPhotos(shots.count) }
        guard settings.outputs.usdz || settings.outputs.obj || settings.outputs.pointCloud || settings.outputs.poses else {
            throw ReconError.noOutputs
        }
        try Task.checkCancellation()
        if wasCancelRequested { throw CancellationError() }

        // Todo se escribe primero en una carpeta provisional. El modelo, las poses y las escalas anteriores solo se
        // sustituyen si esta ejecución termina bien: cancelar o fallar no destruye nada.
        let fm = FileManager.default
        try fm.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        for stale in (try? fm.contentsOfDirectory(at: outputDirectory, includingPropertiesForKeys: nil,
                                                  options: [])) ?? [] where stale.lastPathComponent.hasPrefix(".run-") {
            try? fm.removeItem(at: stale) // restos de una ejecución que se cerró a medias
        }
        let staging = outputDirectory.appending(path: ".run-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        let stagedOBJ = staging.appending(path: "obj", directoryHint: .isDirectory)
        try fm.createDirectory(at: stagedOBJ, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        try settings.save(to: outputDirectory.appending(path: "recon_settings.json"))

        var options = SampleFactory.Options(settings: settings)
        options.useDepth = settings.useLiDARDepth && manifest.hasDepth
        // Solo la profundidad en metros (LiDAR, TrueDepth): la estéreo o relativa no entra en la reconstrucción.
        options.depthShots = Set(manifest.shots.filter { manifest.hasMetricDepth($0) }.map(\.index))
        if manifest.shots.contains(where: { $0.depthSource == .truedepth }) {
            options.trueDepthEncoding = DepthEncodingCheck.trueDepthEncoding(folder: folder, manifest: manifest).encoding
            if options.trueDepthEncoding == .inverseMeters {
                emit(.log("Profundidad TrueDepth guardada como disparidad (1/m): se pasa a metros"))
            }
        }
        let factory = try SampleFactory(folder: folder, options: options)
        factory.onAuxiliaryFailure = { id, reason in emit(.log("Foto #\(id): \(reason); se usa sin ese dato")) }
        let loaded = Counter()
        let samples = LazySampleSequence(factory: factory, shots: shots, onLoaded: { _ in loaded.increment() }) { id, error in
            emit(.sampleLoadFailed(id: id, reason: error.localizedDescription))
        }

        // El Mac no entra en reposo a mitad de una reconstrucción de una hora.
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled],
                                                             reason: "Reconstrucción de scanIT")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        Self.runStarted()
        defer {
            lock.withLock { session = nil }
            Self.runEnded()
        }

        let session: PhotogrammetrySession
        do {
            // Con una secuencia de muestras como entrada RealityKit no usa `checkpointDirectory` (comprobado): no se pasa.
            session = try PhotogrammetrySession(input: samples, configuration: settings.configuration(checkpointDirectory: nil))
        } catch let e as PhotogrammetrySession.Error {
            throw ReconError.photogrammetry(Self.describe(e))
        }
        let cancelledEarly: Bool = lock.withLock {
            self.session = session
            return cancelRequested
        }
        if cancelledEarly { throw CancellationError() }

        let probe = MemoryProbe()
        probe.start()
        let started = Date()
        let log = ReconLog(url: outputDirectory.appending(path: "recon_log.jsonl"))
        emit(.started(sampleCount: shots.count, settings: settings))
        log.write("started", ["samples": shots.count, "settings": settings.summary])

        var requests: [PhotogrammetrySession.Request] = []
        var modelKeys: [String] = []
        func modelRequests(_ geometry: PhotogrammetrySession.Request.Geometry?) -> [PhotogrammetrySession.Request] {
            var out: [PhotogrammetrySession.Request] = []
            if settings.outputs.usdz {
                out.append(.modelFile(url: staging.appending(path: "model.usdz"), detail: settings.requestDetail, geometry: geometry))
            }
            if settings.outputs.obj { out.append(.modelFile(url: stagedOBJ, detail: settings.requestDetail, geometry: geometry)) }
            return out
        }
        // Dos fases si hay que acotar la malla al volumen de la pieza (hace falta conocer antes las poses).
        let volumeProvider = settings.outputs.poses ? partVolume : nil
        var deferredModels = volumeProvider != nil
        let firstModels = modelRequests(nil)
        modelKeys = firstModels.map(Self.key)
        if !deferredModels { requests += firstModels }
        if settings.outputs.pointCloud { requests.append(.pointCloud) }
        if settings.outputs.poses { requests.append(.poses) }
        var modelsDone = 0
        var sparsePoints: [SIMD3<Float>]?
        var posesDone = false
        func issueModels(_ volume: PartVolume?) throws {
            guard deferredModels else { return }
            deferredModels = false
            if let volume {
                emit(.log(String(format: "Malla acotada a la pieza (%@): %.3f × %.3f × %.3f", volume.source,
                                 volume.extents.x, volume.extents.y, volume.extents.z)))
                log.write("partVolume", ["source": volume.source,
                                         "extents": [volume.extents.x, volume.extents.y, volume.extents.z].map(Double.init)])
            }
            try session.process(requests: modelRequests(volume?.geometry))
        }

        var invalid = 0, skipped = 0, downsampled = false, stitching = false, cancelled = false
        var errors: [String] = []
        var fractions: [String: Double] = [:]
        var staged: [String] = [] // nombres de salida ya escritos en la carpeta provisional
        /// El primer modelo hace casi todo el trabajo (alineación y malla); los demás reutilizan lo ya calculado.
        /// Con la media simple de todas las peticiones la barra marcaba un 13 % a dos tercios del tiempo real.
        func overall() -> Double {
            guard let first = modelKeys.first else {
                return fractions.values.reduce(0, +) / Double(max(1, requests.count))
            }
            let rest = modelKeys.dropFirst().map { fractions[$0] ?? 0 }
            let tail = rest.isEmpty ? (fractions[first] ?? 0) : rest.reduce(0, +) / Double(rest.count)
            return 0.85 * (fractions[first] ?? 0) + 0.15 * tail
        }

        do {
            try session.process(requests: requests)
        } catch let e as PhotogrammetrySession.Error {
            throw ReconError.photogrammetry(Self.describe(e))
        }
        for try await output in session.outputs {
            switch output {
            case .requestProgress(let request, let fraction):
                fractions[Self.key(request)] = fraction
                emit(.progress(fraction: overall(), stage: nil, remaining: nil))
            case .requestProgressInfo(let request, let info):
                emit(.progress(fraction: overall(),
                               stage: info.processingStage.map(Self.stageName) ?? Self.key(request),
                               remaining: info.estimatedRemainingTime))
            case .invalidSample(let id, let reason):
                invalid += 1
                emit(.invalidSample(id: id, reason: reason))
                log.write("invalidSample", ["id": id, "reason": reason])
            case .skippedSample(let id):
                skipped += 1
                emit(.skippedSample(id: id))
                log.write("skippedSample", ["id": id])
            case .automaticDownsampling:
                downsampled = true
                emit(.automaticDownsampling)
                log.write("automaticDownsampling", [:])
            case .stitchingIncomplete:
                stitching = true
                emit(.stitchingIncomplete)
                log.write("stitchingIncomplete", [:])
            case .requestComplete(let request, let result):
                fractions[Self.key(request)] = 1
                if modelKeys.contains(Self.key(request)) { modelsDone += 1 }
                do {
                    let names = try write(result, into: staging)
                    staged += names
                    log.write("requestComplete", ["request": Self.key(request), "files": names])
                } catch {
                    errors.append(error.localizedDescription)
                    emit(.requestFailed(error.localizedDescription))
                }
                if case .pointCloud(let cloud) = result { sparsePoints = cloud.points.map(\.position) }
                if case .poses = result { posesDone = true }
                // Con las poses (y la nube de puntos, si se pidió) se sabe dónde está la pieza: se pide la malla acotada.
                if deferredModels, posesDone, sparsePoints != nil || !settings.outputs.pointCloud, let volumeProvider {
                    emit(.progress(fraction: overall(), stage: "Localizando la pieza", remaining: nil))
                    let volume = await volumeProvider(staging.appending(path: "poses.json"), sparsePoints ?? [])
                    do { try issueModels(volume) } catch let e as PhotogrammetrySession.Error {
                        throw ReconError.photogrammetry(Self.describe(e))
                    }
                }
            case .requestError(let request, let error):
                // Tras una cancelación RealityKit informa un error por petición: no son fallos.
                if wasCancelRequested || Task.isCancelled { break }
                let msg = "\(Self.key(request)): \(Self.describe(error))"
                errors.append(msg)
                emit(.requestFailed(msg))
                log.write("requestError", ["message": msg])
            case .inputComplete:
                emit(.log("Entrada completa: RealityKit ya tiene todas las fotos"))
            case .processingCancelled:
                cancelled = true
                emit(.log("Cancelado"))
            case .processingComplete:
                emit(.log("Procesamiento completo"))
            @unknown default:
                emit(.log("Salida desconocida: \(output)"))
            }
            if case .processingCancelled = output { break }
            if case .processingComplete = output {
                // Primera fase terminada sin poses (o sin volumen): la malla, sin acotar.
                if deferredModels, !cancelled, !wasCancelRequested {
                    do { try issueModels(nil) } catch let e as PhotogrammetrySession.Error { throw ReconError.photogrammetry(Self.describe(e)) }
                    continue
                }
                // Con la malla pedida en una segunda fase, RealityKit puede avisar de «completo» entre las dos.
                if modelsDone < modelKeys.count, errors.isEmpty, !cancelled { continue }
                break
            }
        }
        // Si la tarea que consume los eventos se canceló, el bucle anterior termina sin avisar: hay que parar a RealityKit.
        if !cancelled, Task.isCancelled || wasCancelRequested {
            session.cancel()
            cancelled = true
        }

        let hasModel = fm.fileExists(atPath: staging.appending(path: "model.usdz").path) || ReconOutputs.objURL(in: staging) != nil
        var record = BenchRecord(
            label: label,
            sessionName: manifest.name,
            settingsSummary: settings.summary,
            settings: settings,
            host: .current,
            startedAt: started,
            wallSeconds: Date().timeIntervalSince(started),
            peakMemoryBytes: probe.stop(),
            inputSamples: shots.count,
            invalidSamples: invalid,
            skippedSamples: skipped,
            automaticDownsampling: downsampled,
            stitchingIncomplete: stitching,
            outputBytes: Self.directorySize(staging),
            cancelled: cancelled,
            errors: errors
        )
        log.write("finished", ["wallSeconds": record.wallSeconds, "peakMemoryGB": Double(record.peakMemoryBytes) / 1e9,
                               "cancelled": cancelled, "errors": errors.count])
        if cancelled {
            emit(.finished(record))
            return
        }
        if !modelKeys.isEmpty, !hasModel {
            let reason = loaded.count < 3
                ? "solo se pudieron leer \(loaded.count) de \(shots.count) fotos"
                : (errors.first ?? "RealityKit no produjo ningún modelo")
            throw ReconError.photogrammetry("No se pudo reconstruir: \(reason). Se conserva lo que había antes.")
        }

        // Éxito: se sustituyen las salidas anteriores por las nuevas, todas a la vez.
        let isMainOutput = outputDirectory.standardizedFileURL == folder.exportsDirectory.standardizedFileURL
        var stale = ["model.usdz", "obj", "poses.json", "sparse_cloud.ply"]
        if isMainOutput {
            // El diagnóstico, el informe del asistente y el STL describen la malla anterior.
            stale += ["diagnostics.json", "diagnostics", "assistant_report.json", "part_scaled_mm.stl"]
        }
        for name in stale { try? fm.removeItem(at: outputDirectory.appending(path: name)) }
        for name in Set(staged).sorted() {
            try fm.moveItem(at: staging.appending(path: name), to: outputDirectory.appending(path: name))
            emit(.outputWritten(outputDirectory.appending(path: name)))
        }
        if isMainOutput,
           manifest.markerScale != nil || manifest.depthScale != nil || manifest.calibration != nil
           || manifest.knownDimensions.contains(where: { !$0.anchors.isEmpty }) {
            // Las escalas guardadas se refieren al sistema de coordenadas de la malla anterior: ya no valen.
            try folder.updateManifest {
                $0.markerScale = nil
                $0.depthScale = nil
                $0.calibration = nil
                // Las cotas conservan nombre, nominal y tolerancia, pero sus puntos eran de la malla anterior.
                for i in $0.knownDimensions.indices { $0.knownDimensions[i].anchors = [] }
            }
            emit(.log("Escalas anteriores descartadas: la nueva malla tiene otro sistema de coordenadas (la hoja y el LiDAR se recalculan; el calibre hay que repetirlo)"))
        }
        record.outputBytes = Self.directorySize(outputDirectory)
        try ScanJSON.encoder().encode(record).write(to: benchURL, options: .atomic)
        emit(.finished(record))
    }

    /// Escribe una salida en la carpeta provisional y devuelve su nombre (relativo a la carpeta de salidas).
    private func write(_ result: PhotogrammetrySession.Result, into staging: URL) throws -> [String] {
        switch result {
        case .modelFile(let url):
            return [url.lastPathComponent]
        case .pointCloud(let cloud):
            try PLYWriter.write(points: cloud.points.map { ($0.position, $0.color) }, to: staging.appending(path: "sparse_cloud.ply"))
            return ["sparse_cloud.ply"]
        case .poses(let poses):
            let urls = poses.urlsBySample
            let entries = poses.posesBySample.map { id, pose in
                PoseFile.Entry(id: id, pose: CameraPose(translation: pose.translation, rotation: pose.rotation),
                               imageFile: urls[id]?.lastPathComponent)
            }
            try ScanJSON.encoder().encode(PoseFile(entries: entries)).write(to: staging.appending(path: "poses.json"), options: .atomic)
            return ["poses.json"]
        case .bounds, .modelEntity:
            return []
        @unknown default:
            return []
        }
    }

    /// Los errores de una petición llegan como un tipo interno de RealityKit cuya descripción localizada no dice nada
    /// ("The operation couldn't be completed… error 6"): se muestra el caso y una pista.
    static func describe(_ error: any Error) -> String {
        if let e = error as? PhotogrammetrySession.Error { return describe(e) }
        let name = String(describing: error)
        let hint = name.contains("processError")
            ? " (RealityKit no pudo reconstruir: suele ser por pocas fotos válidas o por falta de solapamiento entre ellas)" : ""
        return name + hint
    }

    static func describe(_ e: PhotogrammetrySession.Error) -> String {
        switch e {
        case .invalidImages(let url): "RealityKit no acepta las imágenes de \(url.lastPathComponent)"
        case .invalidOutput(let url): "RealityKit no puede escribir en \(url.path) (¿ya existe o no hay permiso?)"
        case .insufficientStorage(let bytes):
            "Falta espacio en disco: RealityKit necesita \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))"
        @unknown default: "Error de RealityKit: \(e)"
        }
    }

    static func key(_ request: PhotogrammetrySession.Request) -> String {
        switch request {
        case .modelFile(let url, _, _): url.pathExtension.isEmpty ? "obj" : url.pathExtension
        case .modelEntity: "entity"
        case .bounds: "bounds"
        case .pointCloud: "pointCloud"
        case .poses: "poses"
        @unknown default: "request"
        }
    }

    static func stageName(_ stage: PhotogrammetrySession.Output.ProcessingStage) -> String {
        switch stage {
        case .preProcessing: "Preprocesado"
        case .imageAlignment: "Alineación de imágenes"
        case .pointCloudGeneration: "Nube de puntos"
        case .meshGeneration: "Malla"
        case .textureMapping: "Texturas"
        case .optimization: "Optimización"
        @unknown default: "Procesando"
        }
    }

    static func directorySize(_ url: URL) -> Int64 {
        guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { return 0 }
        var total: Int64 = 0
        for case let f as URL in e {
            if f.path.contains("/checkpoint/") { continue }
            total += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }
}

public enum ReconError: Error, LocalizedError {
    case unsupported
    case notEnoughPhotos(Int)
    case noOutputs
    case missingModel
    case missingPoses
    case photogrammetry(String)

    public var errorDescription: String? {
        switch self {
        case .unsupported: "PhotogrammetrySession no es compatible con este equipo"
        case .notEnoughPhotos(let n): "Solo hay \(n) fotos activas; hacen falta al menos 3 (recomendado 60 o más, bien repartidas)"
        case .noOutputs: "No se pidió ninguna salida"
        case .missingModel: "No hay modelo OBJ reconstruido en exports/obj"
        case .missingPoses: "No hay poses (exports/poses.json): reconstruye con la salida de poses activada"
        case .photogrammetry(let m): m
        }
    }
}

/// Registro JSON por líneas para auditar sesiones largas.
final class ReconLog: @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()

    init(url: URL) {
        self.url = url
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
    }

    func write(_ event: String, _ fields: [String: Any]) {
        var obj = fields
        obj["event"] = event
        obj["time"] = ISO8601DateFormatter().string(from: Date())
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return }
        lock.lock(); defer { lock.unlock() }
        if let h = try? FileHandle(forWritingTo: url) {
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: data + Data("\n".utf8))
            try? h.close()
        }
    }
}

/// PLY binario little-endian con color.
public enum PLYWriter {
    public static func write(points: [(SIMD3<Float>, SIMD4<UInt8>)], to url: URL) throws {
        var data = Data("""
        ply
        format binary_little_endian 1.0
        element vertex \(points.count)
        property float x
        property float y
        property float z
        property uchar red
        property uchar green
        property uchar blue
        end_header

        """.utf8)
        data.reserveCapacity(data.count + points.count * 15)
        for (p, c) in points {
            for f in [p.x, p.y, p.z] {
                var le = f.bitPattern.littleEndian
                withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
            }
            data.append(contentsOf: [c.x, c.y, c.z])
        }
        try data.write(to: url, options: .atomic)
    }
}
