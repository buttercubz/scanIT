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

    public init(folder: SessionFolder, settings: ReconSettings, outputDirectory: URL? = nil, label: String = "default") {
        self.folder = folder
        self.settings = settings
        self.outputDirectory = outputDirectory ?? folder.exportsDirectory
        self.label = label
    }

    public var usdzURL: URL { outputDirectory.appending(path: "model.usdz") }
    public var objDirectory: URL { outputDirectory.appending(path: "obj", directoryHint: .isDirectory) }
    public var posesURL: URL { outputDirectory.appending(path: "poses.json") }
    public var pointCloudURL: URL { outputDirectory.appending(path: "sparse_cloud.ply") }
    public var benchURL: URL { outputDirectory.appending(path: "bench.json") }

    public func cancel() {
        lock.withLock { session }?.cancel()
    }

    private func setSession(_ s: PhotogrammetrySession) {
        lock.withLock { session = s }
    }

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

    private func execute(_ emit: @escaping @Sendable (ReconEvent) -> Void) async throws {
        guard PhotogrammetrySession.isSupported else {
            throw ReconError.unsupported
        }
        let manifest = try folder.readManifest()
        let shots = manifest.activeShots
        guard shots.count >= 3 else { throw ReconError.notEnoughPhotos(shots.count) }
        let fm = FileManager.default
        // RealityKit no sobrescribe salidas existentes (`invalidOutput`): se borran las de la ejecución anterior.
        // El checkpoint se conserva para reaprovechar la alineación.
        for url in [usdzURL, posesURL, pointCloudURL, benchURL] { try? fm.removeItem(at: url) }
        try? fm.removeItem(at: objDirectory)
        try fm.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        try fm.createDirectory(at: objDirectory, withIntermediateDirectories: true)
        if outputDirectory.standardizedFileURL == folder.exportsDirectory.standardizedFileURL,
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
        try settings.save(to: outputDirectory.appending(path: "recon_settings.json"))

        let checkpoint = settings.useCheckpoint ? outputDirectory.appending(path: "checkpoint", directoryHint: .isDirectory) : nil
        if let checkpoint { try fm.createDirectory(at: checkpoint, withIntermediateDirectories: true) }

        var options = SampleFactory.Options(settings: settings)
        options.useDepth = settings.useLiDARDepth && manifest.hasDepth
        let factory = try SampleFactory(folder: folder, options: options)
        let samples = LazySampleSequence(factory: factory, shots: shots) { id, error in
            emit(.sampleLoadFailed(id: id, reason: error.localizedDescription))
        }

        let session: PhotogrammetrySession
        do {
            session = try PhotogrammetrySession(input: samples, configuration: settings.configuration(checkpointDirectory: checkpoint))
        } catch let e as PhotogrammetrySession.Error {
            throw ReconError.photogrammetry(Self.describe(e))
        }
        setSession(session)

        let probe = MemoryProbe()
        probe.start()
        let started = Date()
        let log = ReconLog(url: outputDirectory.appending(path: "recon_log.jsonl"))
        emit(.started(sampleCount: shots.count, settings: settings))
        log.write("started", ["samples": shots.count, "settings": settings.summary])

        var requests: [PhotogrammetrySession.Request] = []
        if settings.outputs.usdz { requests.append(.modelFile(url: usdzURL, detail: settings.requestDetail)) }
        if settings.outputs.obj { requests.append(.modelFile(url: objDirectory, detail: settings.requestDetail)) }
        if settings.outputs.pointCloud { requests.append(.pointCloud) }
        if settings.outputs.poses { requests.append(.poses) }
        guard !requests.isEmpty else { throw ReconError.noOutputs }

        var invalid = 0, skipped = 0, downsampled = false, stitching = false, cancelled = false
        var errors: [String] = []
        var fractions: [String: Double] = [:]

        do {
            try session.process(requests: requests)
        } catch let e as PhotogrammetrySession.Error {
            throw ReconError.photogrammetry(Self.describe(e))
        }
        for try await output in session.outputs {
            switch output {
            case .requestProgress(let request, let fraction):
                fractions[Self.key(request)] = fraction
                emit(.progress(fraction: fractions.values.reduce(0, +) / Double(requests.count), stage: nil, remaining: nil))
            case .requestProgressInfo(let request, let info):
                emit(.progress(fraction: (fractions.values.reduce(0, +)) / Double(requests.count),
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
                do {
                    let urls = try write(result)
                    urls.forEach { emit(.outputWritten($0)) }
                    log.write("requestComplete", ["request": Self.key(request), "files": urls.map(\.lastPathComponent)])
                } catch {
                    errors.append(error.localizedDescription)
                    emit(.requestFailed(error.localizedDescription))
                }
            case .requestError(let request, let error):
                let msg = "\(Self.key(request)): \(error.localizedDescription)"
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
            if case .processingComplete = output { break }
            if case .processingCancelled = output { break }
        }

        let record = BenchRecord(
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
            outputBytes: Self.directorySize(outputDirectory),
            cancelled: cancelled,
            errors: errors
        )
        try ScanJSON.encoder().encode(record).write(to: benchURL, options: .atomic)
        log.write("finished", ["wallSeconds": record.wallSeconds, "peakMemoryGB": Double(record.peakMemoryBytes) / 1e9])
        emit(.finished(record))
    }

    private func write(_ result: PhotogrammetrySession.Result) throws -> [URL] {
        switch result {
        case .modelFile(let url):
            return [url]
        case .pointCloud(let cloud):
            try PLYWriter.write(points: cloud.points.map { ($0.position, $0.color) }, to: pointCloudURL)
            return [pointCloudURL]
        case .poses(let poses):
            let urls = poses.urlsBySample
            let entries = poses.posesBySample.map { id, pose in
                PoseFile.Entry(id: id, pose: CameraPose(translation: pose.translation, rotation: pose.rotation),
                               imageFile: urls[id]?.lastPathComponent)
            }
            try ScanJSON.encoder().encode(PoseFile(entries: entries)).write(to: posesURL, options: .atomic)
            return [posesURL]
        case .bounds, .modelEntity:
            return []
        @unknown default:
            return []
        }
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
        case .notEnoughPhotos(let n): "Solo hay \(n) fotos activas; hacen falta al menos 3 (recomendado 150–200)"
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
