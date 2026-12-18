import AppKit
import UniformTypeIdentifiers
import Foundation
import Observation
import ReconEngine
import ScanCore

/// Estado de ReconStudio: biblioteca de sesiones, receptor Wi‑Fi, QA, cola de reconstrucción y escala.
@MainActor
@Observable
public final class StudioModel {
    public struct SessionItem: Identifiable, Hashable {
        public var id: URL { folder.root }
        public var folder: SessionFolder
        public var manifest: SessionManifest

        public static func == (a: SessionItem, b: SessionItem) -> Bool { a.id == b.id && a.manifest == b.manifest }
        public func hash(into h: inout Hasher) { h.combine(id) }
    }

    public enum ReconPhase: Equatable {
        case idle
        case running(label: String)
        case finished
        case failed(String)
    }

    public struct LogLine: Identifiable {
        public enum Kind { case info, warning, error, output }
        public let id = UUID()
        public var time = Date()
        public var kind: Kind
        public var text: String
    }

    // MARK: Biblioteca

    public var sessionsRoot: URL
    public var sessions: [SessionItem] = []
    public var selectedID: URL?
    public var selected: SessionItem? { sessions.first { $0.id == selectedID } }
    public var banner: String?

    // MARK: Receptor Wi‑Fi

    public var pairingCode: String
    public var serviceName: String
    public var isServerRunning = false
    public var serverStatus = "Detenido"
    public var transferLog: [String] = []
    public var receivedBytes: Int64 = 0
    private var server: TransferServer?

    // MARK: QA

    public var quality: [Int: FrameQuality] = [:]
    public var qaProgress: Double?

    // MARK: Reconstrucción

    public var settings = ReconSettings.defaults()
    public var phase: ReconPhase = .idle
    public var progress: Double = 0
    public var stage: String?
    public var remaining: TimeInterval?
    public var downsamplingAlert = false
    public var log: [LogLine] = []
    public var lastBench: BenchRecord?
    public var queue: [URL] = []
    private var runner: ReconRunner?
    private var runningSessionID: URL?

    public let memoryTier = ReconSettings.memoryTier()

    /// Diagnóstico y asistente con LLM de la sesión seleccionada.
    public let assistant = AssistantModel()

    // MARK: Hoja de calibración

    /// Medidas de la hoja impresa con el calibre (se recuerdan entre sesiones: es la misma hoja).
    public var sheetMeasuredHorizontal = UserDefaults.standard.string(forKey: "sheetMeasuredHorizontal") ?? "" {
        didSet { UserDefaults.standard.set(sheetMeasuredHorizontal, forKey: "sheetMeasuredHorizontal") }
    }
    public var sheetMeasuredVertical = UserDefaults.standard.string(forKey: "sheetMeasuredVertical") ?? "" {
        didSet { UserDefaults.standard.set(sheetMeasuredVertical, forKey: "sheetMeasuredVertical") }
    }
    public var markerProgress: Double?
    public var alignToSheet = true

    public var sheetInfo: CalibrationSheetInfo {
        func parse(_ s: String) -> Double? { Double(s.replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: .whitespaces)) }
        return CalibrationSheetInfo(measuredHorizontalMillimeters: parse(sheetMeasuredHorizontal),
                                    measuredVerticalMillimeters: parse(sheetMeasuredVertical))
    }

    public init(sessionsRoot: URL? = nil) {
        let defaults = UserDefaults.standard
        let root = sessionsRoot
            ?? defaults.string(forKey: "sessionsRoot").map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appending(path: "ReconStudio/Sessions", directoryHint: .isDirectory)
        self.sessionsRoot = root
        let code = defaults.string(forKey: "pairingCode") ?? TransferServer.makePairingCode()
        defaults.set(code, forKey: "pairingCode")
        pairingCode = code
        serviceName = "ReconStudio · \(Host.current().localizedName ?? "Mac")"
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        reload()
    }

    // MARK: - Biblioteca

    public func reload() {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: sessionsRoot, includingPropertiesForKeys: [.isDirectoryKey],
                                                                 options: [.skipsHiddenFiles])) ?? []
        sessions = dirs.compactMap { url in
            let folder = SessionFolder(root: url)
            guard let m = try? folder.readManifest() else { return nil }
            return SessionItem(folder: folder, manifest: m)
        }
        .sorted { $0.manifest.createdAt > $1.manifest.createdAt }
        if selectedID == nil || selected == nil {
            select(sessions.first?.id) // carga también sus ajustes guardados
        } else {
            loadCachedQuality()
        }
    }

    public func select(_ id: URL?) {
        selectedID = id
        loadCachedQuality()
        if let s = selected, let saved = ReconSettings.load(from: s.folder.exportsDirectory.appending(path: "recon_settings.json")) {
            settings = saved
        }
    }

    func refreshSelected() {
        guard let i = sessions.firstIndex(where: { $0.id == selectedID }),
              let m = try? sessions[i].folder.readManifest() else { return }
        sessions[i].manifest = m
    }

    private func loadCachedQuality() {
        guard let s = selected else { quality = [:]; return }
        var q: [Int: FrameQuality] = [:]
        for shot in s.manifest.shots {
            if let meta = s.folder.readMeta(index: shot.index), meta.frameSHA256 == shot.sha256, let quality = meta.quality {
                q[shot.index] = quality
            }
        }
        quality = q
    }

    /// Importa una carpeta: una sesión completa (con `session.json`) o fotos sueltas (AirDrop, app Cámara).
    public func importFolder(_ url: URL) {
        let fm = FileManager.default
        let source = SessionFolder(root: url)
        let destination = sessionsRoot.appending(path: "\(url.lastPathComponent)-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        do {
            if source.hasManifest {
                try fm.copyItem(at: url, to: destination)
            } else {
                try SessionFolder.importLooseImages(from: url, into: destination, name: url.lastPathComponent)
            }
            reload()
            selectedID = destination.standardizedFileURL
            banner = "Importada «\(url.lastPathComponent)»"
        } catch {
            banner = "No se pudo importar: \(error.localizedDescription)"
        }
    }

    public func reveal(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    // MARK: - Receptor Wi‑Fi

    public func startServer() {
        guard server == nil else { return }
        let server = TransferServer(sessionsRoot: sessionsRoot, serviceName: serviceName, pairingCode: pairingCode)
        do {
            try server.start { [weak self] event in
                Task { @MainActor in self?.handle(event) }
            }
            self.server = server
            isServerRunning = true
            serverStatus = "Iniciando…"
        } catch {
            serverStatus = "Error: \(error.localizedDescription)"
        }
    }

    public func stopServer() {
        server?.stop()
        server = nil
        isServerRunning = false
        serverStatus = "Detenido"
    }

    public func regeneratePairingCode() {
        pairingCode = TransferServer.makePairingCode()
        UserDefaults.standard.set(pairingCode, forKey: "pairingCode")
        if isServerRunning { stopServer(); startServer() }
    }

    private func handle(_ event: TransferServer.Event) {
        switch event {
        case .listening(let port):
            serverStatus = "Escuchando por Bonjour" + (port.map { " (puerto \($0))" } ?? "")
        case .stopped(let error):
            isServerRunning = false
            server = nil
            serverStatus = error.map { "Detenido: \($0)" } ?? "Detenido"
        case .connectionError(let m):
            appendTransfer("✗ \(m)")
        case .receiver(let e, let peer):
            switch e.kind {
            case .accepted(let hello):
                appendTransfer("↓ \(hello.deviceName): «\(hello.sessionName)» (\(hello.fileCount) archivos, \(ByteCountFormatter.string(fromByteCount: hello.totalBytes, countStyle: .file)))")
            case .rejected(let reason):
                appendTransfer("✗ Rechazado \(peer): \(reason)")
            case .chunk(let bytes):
                receivedBytes += Int64(bytes)
            case .fileStored:
                break
            case .fileFailed(let path, let reason):
                appendTransfer("✗ \(path): \(reason)")
            case .sessionCompleted(let folder):
                appendTransfer("✓ Sesión completa: \(folder.root.lastPathComponent)")
                reload()
                selectedID = folder.root
                banner = "Sesión recibida del iPhone"
            }
        }
    }

    private func appendTransfer(_ s: String) {
        transferLog.insert(s, at: 0)
        if transferLog.count > 50 { transferLog.removeLast() }
    }

    // MARK: - QA y poda

    public func runQA(prune: Bool) {
        guard let s = selected else { return }
        qaProgress = 0
        let folder = s.folder
        let report: @Sendable (QualityAnalyzer.Progress) -> Void = { [weak self] p in
            Task { @MainActor in self?.qaProgress = Double(p.done) / Double(max(1, p.total)) }
        }
        Task {
            do {
                let q = try await Task.detached(priority: .userInitiated) {
                    try QualityAnalyzer.analyze(folder: folder, progress: report)
                }.value
                quality = q
                if prune {
                    var m = try folder.readManifest()
                    let decisions = Curation.prune(shots: m.shots, quality: q)
                    Curation.apply(decisions, to: &m)
                    try folder.writeManifest(m)
                    banner = "Poda automática: se quedan \(decisions.filter(\.keep).count) de \(decisions.count) fotos"
                }
                refreshSelected()
            } catch {
                banner = "QA falló: \(error.localizedDescription)"
            }
            qaProgress = nil
        }
    }

    public func toggleExcluded(_ index: Int) {
        guard let s = selected else { return }
        try? s.folder.updateManifest { m in
            guard let i = m.shots.firstIndex(where: { $0.index == index }) else { return }
            m.shots[i].excluded.toggle()
            m.shots[i].exclusionReason = m.shots[i].excluded ? "Excluida a mano" : nil
        }
        refreshSelected()
    }

    public func includeAll() {
        guard let s = selected else { return }
        try? s.folder.updateManifest { m in
            for i in m.shots.indices { m.shots[i].excluded = false; m.shots[i].exclusionReason = nil }
        }
        refreshSelected()
    }

    // MARK: - Cola de reconstrucción

    public var isReconstructing: Bool { if case .running = phase { true } else { false } }

    public func enqueueRecon() {
        guard let s = selected else { return }
        try? settings.save(to: s.folder.exportsDirectory.appending(path: "recon_settings.json"))
        if !queue.contains(s.id), runningSessionID != s.id { queue.append(s.id) }
        startNextIfIdle()
    }

    public func cancelRecon() {
        runner?.cancel()
    }

    private func startNextIfIdle() {
        guard !isReconstructing, !queue.isEmpty else { return }
        let id = queue.removeFirst()
        guard let item = sessions.first(where: { $0.id == id }) else { startNextIfIdle(); return }
        let settings = ReconSettings.load(from: item.folder.exportsDirectory.appending(path: "recon_settings.json")) ?? self.settings
        let runner = ReconRunner(folder: item.folder, settings: settings, label: item.manifest.name)
        self.runner = runner
        runningSessionID = id
        phase = .running(label: item.manifest.name)
        progress = 0
        stage = nil
        remaining = nil
        downsamplingAlert = false
        log = [LogLine(kind: .info, text: "«\(item.manifest.name)»: \(settings.summary)")]

        Task {
            do {
                for try await event in runner.run() { apply(event) }
                if item.manifest.hasDepth, settings.outputs.poses, settings.outputs.obj {
                    estimateLiDARScale(for: item.folder, quiet: true)
                }
                if settings.outputs.poses, await MarkerFusion.sessionHasSheet(folder: item.folder, manifest: item.manifest) {
                    estimateMarkerScale(for: item.folder, quiet: true)
                }
                phase = .finished
            } catch {
                phase = .failed(error.localizedDescription)
                log.append(LogLine(kind: .error, text: error.localizedDescription))
            }
            self.runner = nil
            runningSessionID = nil
            reload()
            startNextIfIdle()
        }
    }

    private func apply(_ event: ReconEvent) {
        switch event {
        case .started(let n, _):
            log.append(LogLine(kind: .info, text: "\(n) fotos activas"))
        case .progress(let f, let s, let r):
            progress = f
            if let s { stage = s }
            remaining = r
        case .invalidSample(let id, let reason):
            log.append(LogLine(kind: .warning, text: "Foto #\(id) no válida: \(reason)"))
        case .skippedSample(let id):
            log.append(LogLine(kind: .warning, text: "Foto #\(id) omitida"))
        case .sampleLoadFailed(let id, let reason):
            log.append(LogLine(kind: .warning, text: "No se pudo cargar #\(id): \(reason)"))
        case .automaticDownsampling:
            downsamplingAlert = true
            log.append(LogLine(kind: .error, text: "RealityKit redujo las fotos por presión de memoria"))
        case .stitchingIncomplete:
            log.append(LogLine(kind: .warning, text: "Unión incompleta: faltan fotos que conecten partes del objeto"))
        case .outputWritten(let url):
            log.append(LogLine(kind: .output, text: url.lastPathComponent))
        case .requestFailed(let m):
            log.append(LogLine(kind: .error, text: m))
        case .log(let m):
            log.append(LogLine(kind: .info, text: m))
        case .finished(let record):
            lastBench = record
            log.append(LogLine(kind: .info, text: String(format: "Terminado en %.0f s · memoria pico %.1f GB",
                                                         record.wallSeconds, Double(record.peakMemoryBytes) / 1_073_741_824)))
        }
    }

    // MARK: - Escala y exportación

    public func estimateLiDARScale(for folder: SessionFolder? = nil, quiet: Bool = false) {
        guard let folder = folder ?? selected?.folder else { return }
        Task {
            do {
                let report = try await Task.detached { try DepthFusion.estimateAndStore(folder: folder) }.value
                let e = report.result.estimate
                let text = String(format: "Escala LiDAR ×%.4f · residuo RMS %.2f mm (P90 %.2f mm) · %d tomas",
                                  e.factor, e.residualRMSMillimeters, e.residualP90Millimeters, e.shotsUsed)
                log.append(LogLine(kind: .info, text: text))
                if !quiet { banner = text }
                reload()
            } catch {
                log.append(LogLine(kind: .warning, text: "Escala LiDAR: \(error.localizedDescription)"))
                if !quiet { banner = "Escala LiDAR: \(error.localizedDescription)" }
            }
        }
    }

    public func estimateMarkerScale(for folder: SessionFolder? = nil, quiet: Bool = false) {
        guard let folder = folder ?? selected?.folder else { return }
        // Sin medidas tecleadas aquí, se usan las guardadas en la sesión (si las hay).
        let sheet: CalibrationSheetInfo? = sheetInfo.isMeasured ? sheetInfo : nil
        markerProgress = 0
        let report: @Sendable (Int, Int) -> Void = { [weak self] done, total in
            Task { @MainActor in self?.markerProgress = Double(done) / Double(max(1, total)) }
        }
        Task {
            do {
                let r = try await MarkerFusion.estimateAndStore(folder: folder, sheet: sheet, progress: report)
                let e = r.result.estimate
                let text = String(format: "Escala por hoja ×%.5f · residuo %.2f mm · %d marcadores en %d fotos",
                                  e.factor, e.residualRMSMillimeters, e.markersUsed, r.framesWithMarkers)
                log.append(LogLine(kind: .info, text: text))
                if !quiet { banner = text }
                reload()
            } catch {
                log.append(LogLine(kind: .warning, text: "Hoja de calibración: \(error.localizedDescription)"))
                if !quiet { banner = "Hoja de calibración: \(error.localizedDescription)" }
            }
            markerProgress = nil
        }
    }

    public func saveSheetPDF(paper: CalibrationSheet.Paper) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "scanIT-hoja-calibracion-\(paper.rawValue).pdf"
        panel.allowedContentTypes = [.pdf]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try CalibrationSheet.writePDF(to: url, paper: paper)
            NSWorkspace.shared.open(url)
            banner = "Imprime la hoja al 100 % (tamaño real) y mide A–B y C–D"
        } catch {
            banner = "No se pudo guardar el PDF: \(error.localizedDescription)"
        }
    }

    public func calibrate(a: SIMD3<Float>, b: SIMD3<Float>, millimeters: Double) {
        guard let s = selected else { return }
        do {
            let cal = try Calibration.make(pointA: a, pointB: b, measuredMillimeters: millimeters)
            try s.folder.updateManifest { $0.calibration = cal }
            refreshSelected()
            let m = selected!.manifest
            banner = String(format: "Calibre: ×%.5f", cal.factor)
                + (m.scaleDiscrepancy.map { String(format: " · diferencia con LiDAR %.2f %%", $0 * 100) } ?? "")
        } catch {
            banner = error.localizedDescription
        }
    }

    // MARK: - Cotas conocidas

    public func addKnownDimension(name: String, kind: KnownDimension.Kind, nominal: String, tolerance: String,
                                  anchors: [SIMD3<Float>], axis: String?) {
        guard let s = selected, let value = Double(nominal.replacingOccurrences(of: ",", with: ".")) else { return }
        let tol = Double(tolerance.replacingOccurrences(of: ",", with: ".")) ?? 0.2
        try? s.folder.updateManifest { m in
            m.knownDimensions.append(KnownDimension(id: m.nextDimensionID, name: name, kind: kind, nominalMillimeters: value,
                                                    toleranceMillimeters: tol, anchors: anchors.map { Vector3($0) }, axis: axis))
        }
        refreshSelected()
        banner = "Cota añadida: genera el diagnóstico para comprobarla"
    }

    public func deleteKnownDimension(_ id: String) {
        guard let s = selected else { return }
        try? s.folder.updateManifest { $0.knownDimensions.removeAll { $0.id == id } }
        refreshSelected()
    }

    public func setPreferredScale(_ source: ScaleSource?) {
        guard let s = selected else { return }
        try? s.folder.updateManifest { $0.preferredScaleSource = source }
        refreshSelected()
    }

    public func exportSTL() {
        guard let s = selected else { return }
        let folder = s.folder
        Task {
            do {
                let align = alignToSheet
                let r = try await Task.detached { try STLExport.export(folder: folder, alignToSheet: align) }.value
                banner = String(format: "STL %.1f × %.1f × %.1f mm (escala %@)", r.summary.size.x, r.summary.size.y, r.summary.size.z,
                                r.source.rawValue)
                reveal(r.url)
            } catch {
                banner = "STL: \(error.localizedDescription)"
            }
        }
    }
}
