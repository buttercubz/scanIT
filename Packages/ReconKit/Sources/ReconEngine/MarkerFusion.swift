import Foundation
import ScanCore

/// Escala por la hoja de calibración: detecta los marcadores QR en las fotos, los triangula con las poses de
/// RealityKit y los alinea con su posición conocida. Funciona con cualquier iPhone (no necesita LiDAR).
public enum MarkerFusion {
    public struct Report: Sendable {
        public var result: MarkerScaleEstimator.Result
        public var framesScanned: Int
        public var framesWithMarkers: Int
    }

    public enum FusionError: Error, LocalizedError {
        case noSheetDetected

        public var errorDescription: String? {
            switch self {
            case .noSheetDetected: "No se encontró la hoja de calibración en las fotos"
            }
        }
    }

    static func cacheURL(_ folder: SessionFolder) -> URL { folder.exportsDirectory.appending(path: "markers.json") }

    /// Tomas que sirven para la hoja: activas y no de la pasada volteada (al voltear la pieza, la hoja deja de estar
    /// fija respecto a ella; además se recomienda retirarla) ni de una pasada con la pieza girada sobre la hoja quieta
    /// (en el modelo, la hoja saldría en dos sitios). Si la hoja giró con la pieza, sigue valiendo.
    public static func eligibleShots(_ manifest: SessionManifest) -> [ShotRecord] {
        let turnedOnSheet = Set((manifest.guided?.passes ?? []).filter { $0.rotationDegrees != nil && $0.sheetTurned != true }.map(\.id))
        let shots = manifest.activeShots.filter { s in
            s.ring != .flipped && !(s.arkit.map { turnedOnSheet.contains($0.pass) } ?? false)
        }
        // Fotos sumadas de otro escaneo: la pieza ya no está en el mismo sitio de la hoja, y mezclar las dos hojas estropea la
        // escala. Vale la del propio escaneo; si no tiene ni una foto suya, la del que más traiga.
        let groups = Dictionary(grouping: shots, by: \.mergedFrom)
        return groups[nil] ?? groups.values.max { $0.count < $1.count } ?? []
    }

    /// Detecta los marcadores en las tomas, reutilizando `exports/markers.json` si la foto no cambió.
    public static func detect(folder: SessionFolder, shots: [ShotRecord], force: Bool = false, concurrency: Int = 4,
                              progress: (@Sendable (Int, Int) -> Void)? = nil) async throws -> [MarkerFrame] {
        var cached: [Int: MarkerFrame] = [:]
        if !force, let data = try? Data(contentsOf: cacheURL(folder)),
           let cache = try? JSONDecoder().decode(MarkerCache.self, from: data), cache.detectorVersion == MarkerDetector.version {
            cached = Dictionary(cache.frames.map { ($0.index, $0) }, uniquingKeysWith: { a, _ in a })
        }
        var results: [Int: MarkerFrame] = [:]
        var pending: [ShotRecord] = []
        for shot in shots {
            if let c = cached[shot.index], c.sha256 == shot.sha256 { results[shot.index] = c } else { pending.append(shot) }
        }
        let total = shots.count
        var done = results.count
        progress?(done, total)
        try await withThrowingTaskGroup(of: MarkerFrame?.self) { group in
            var iterator = pending.makeIterator()
            func addNext() throws {
                guard let shot = iterator.next() else { return }
                let url = try folder.resolve(shot.frameFile)
                // Una foto que no se puede leer no aborta la detección ni tira lo ya hecho: se queda sin resultado
                // (y sin entrar en la caché, por si el fallo era pasajero).
                group.addTask { try? await MarkerDetector.detect(imageAt: url, index: shot.index, sha256: shot.sha256) }
            }
            for _ in 0..<max(1, concurrency) { try addNext() }
            while let item = try await group.next() {
                if let frame = item { results[frame.index] = frame }
                done += 1
                progress?(done, total)
                try addNext()
            }
        }
        // Se guarda la caché completa (también lo ya cacheado de otras tomas).
        var merged = cached
        for (k, v) in results { merged[k] = v }
        let cache = MarkerCache(detectorVersion: MarkerDetector.version, frames: merged.values.sorted { $0.index < $1.index })
        try? FileManager.default.createDirectory(at: folder.exportsDirectory, withIntermediateDirectories: true)
        try JSONEncoder().encode(cache).write(to: cacheURL(folder), options: .atomic)
        return shots.compactMap { results[$0.index] }
    }

    /// Sondeo rápido sobre unas pocas tomas repartidas: evita escanear toda la sesión si no se usó la hoja.
    public static func sessionHasSheet(folder: SessionFolder, manifest: SessionManifest, samples: Int = 8) async -> Bool {
        let shots = eligibleShots(manifest)
        guard !shots.isEmpty else { return false }
        let step = max(1, shots.count / samples)
        let probe = stride(from: 0, to: shots.count, by: step).map { shots[$0] }
        let frames = (try? await detect(folder: folder, shots: probe)) ?? []
        return frames.contains { $0.sightings.count >= 2 }
    }

    /// Para medir el efecto de las esquinas (`scanit markers --corner-weight`): peso de las esquinas de los QR.
    nonisolated(unsafe) public static var cornerWeightOverride: Double?

    /// Detecta los marcadores y estima la escala contra unas poses dadas, sin tocar `session.json`.
    public static func estimate(folder: SessionFolder, manifest: SessionManifest, posesURL: URL, sheet: CalibrationSheetInfo? = nil,
                                force: Bool = false, progress: (@Sendable (Int, Int) -> Void)? = nil) async throws -> Report {
        guard let poseData = try? Data(contentsOf: posesURL) else { throw ReconError.missingPoses }
        let poses = try ScanJSON.decoder().decode(PoseFile.self, from: poseData).posesByID
        // Solo las tomas con pose: las demás no aportan y detectar marcadores en ellas cuesta tiempo.
        let shots = eligibleShots(manifest).filter { poses[$0.index] != nil }
        let frames = try await detect(folder: folder, shots: shots, force: force, progress: progress)
        let shotByIndex = Dictionary(shots.map { ($0.index, $0) }, uniquingKeysWith: { a, _ in a })

        var observations: [MarkerObservation] = []
        var focal35: [Double] = []
        for frame in frames where !frame.sightings.isEmpty {
            guard let pose = poses[frame.index], let shot = shotByIndex[frame.index] else { continue }
            observations.append(MarkerObservation(
                shotIndex: frame.index, pose: pose, imageSize: PixelSize(width: frame.width, height: frame.height),
                intrinsics: shot.intrinsics,
                centers: Dictionary(frame.sightings.map { ($0.id, $0.centerPoint) }, uniquingKeysWith: { a, _ in a }),
                corners: Dictionary(frame.sightings.filter { $0.corners.count == 4 }.map { s in (s.id, s.corners.map { SIMD2($0[0], $0[1]) }) },
                                    uniquingKeysWith: { a, _ in a })))
            if let f = frame.focal35mm, f > 0 {
                // Focal equivalente a 35 mm → focal / lado largo (la diagonal de 35 mm mide 43,27 mm).
                let diag = Double(frame.width * frame.width + frame.height * frame.height).squareRoot()
                focal35.append(f * diag / 43.27 / Double(max(frame.width, frame.height)))
            }
        }
        guard !observations.isEmpty else { throw FusionError.noSheetDetected }

        var options = MarkerScaleEstimator.Options()
        if let w = cornerWeightOverride { options.cornerWeight = w }
        if !focal35.isEmpty { options.initialFocal = focal35.sorted()[focal35.count / 2] }
        let info = sheet ?? manifest.calibrationSheet ?? manifest.markerScale?.sheet ?? CalibrationSheetInfo()
        let result = try MarkerScaleEstimator.estimate(observations: observations, sheet: info, options: options)
        return Report(result: result, framesScanned: frames.count, framesWithMarkers: observations.count)
    }

    /// Detecta, estima y guarda `markerScale` en `session.json`.
    /// - Parameter sheet: medidas de la hoja impresa; si es `nil` se reutilizan las de la sesión o se asume impresión al 100 %.
    @discardableResult
    public static func estimateAndStore(folder: SessionFolder, sheet: CalibrationSheetInfo? = nil, force: Bool = false,
                                        progress: (@Sendable (Int, Int) -> Void)? = nil) async throws -> Report {
        let manifest = try folder.readManifest()
        let report = try await estimate(folder: folder, manifest: manifest, posesURL: folder.posesURL, sheet: sheet,
                                        force: force, progress: progress)
        // Solo se tocan estos campos: el manifest pudo cambiar durante la detección (minutos con 300 fotos).
        try folder.updateManifest {
            $0.markerScale = report.result.estimate
            $0.calibrationSheet = report.result.estimate.sheet
        }
        return report
    }
}
