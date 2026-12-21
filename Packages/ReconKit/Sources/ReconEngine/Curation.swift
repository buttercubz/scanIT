import Foundation
import ScanCore

/// Puntuación por lote con el grafo MPS y caché en `meta/NNNN.json`.
public enum QualityAnalyzer {
    public struct Progress: Sendable {
        public var done: Int
        public var total: Int
        public var index: Int
    }

    /// Analiza todas las fotos (reutiliza `meta/` si coincide el SHA-256 y la versión del algoritmo)
    /// y actualiza `metaFile` en el manifest. Devuelve la calidad por índice.
    @discardableResult
    public static func analyze(
        folder: SessionFolder,
        analysisLongSide: Int = 2048,
        force: Bool = false,
        progress: (@Sendable (Progress) -> Void)? = nil
    ) throws -> [Int: FrameQuality] {
        let shots = try folder.readManifest().shots
        guard !shots.isEmpty else { return [:] }
        let scorer = try SharpnessScorer(analysisLongSide: analysisLongSide)
        let state = AnalysisState(total: shots.count, progress: progress)
        // Varias fotos a la vez: la decodificación (lo lento) va en paralelo y solo el tramo de GPU se serializa.
        // No más de 4: cada foto de 48 MP ocupa ~200 MB mientras se decodifica.
        let workers = min(4, max(1, ProcessInfo.processInfo.activeProcessorCount / 2), shots.count)
        DispatchQueue.concurrentPerform(iterations: workers) { _ in
            while let n = state.next(), !Task.isCancelled {
                let shot = shots[n]
                defer { state.finished(shot.index) }
                if !force, let cached = folder.readMeta(index: shot.index),
                   cached.scorerVersion == SharpnessScorer.version, cached.frameSHA256 == shot.sha256,
                   let q = cached.quality, q.analysisSize.width * q.analysisSize.height > 0,
                   // Las puntuaciones solo son comparables al mismo tamaño de análisis.
                   cached.analysisLongSide == analysisLongSide {
                    state.store(shot, quality: q, written: false)
                    continue
                }
                do {
                    let quality = try autoreleasepool { try scorer.score(imageAt: try folder.resolve(shot.frameFile)) }
                    let pitch = shot.cameraGravity.map { pitchDegrees(gravity: $0) }
                    try folder.writeMeta(FrameMeta(index: shot.index, quality: quality, estimatedPitchDegrees: pitch,
                                                   scorerVersion: SharpnessScorer.version, frameSHA256: shot.sha256,
                                                   analysisLongSide: analysisLongSide))
                    state.store(shot, quality: quality, written: true)
                } catch {
                    // Una foto ilegible no tumba el análisis de las demás.
                    state.fail(shot.index, error.localizedDescription)
                }
            }
        }
        try Task.checkCancellation()
        let (result, analyzed, failures) = state.snapshot()
        if result.isEmpty, let first = failures.first { throw ScanCoreError.imageDecodingFailed("#\(first.key): \(first.value)") }
        // Se actualiza solo `metaFile`, sobre el manifest actual: durante el análisis el usuario pudo excluir fotos
        // o el iPhone pudo sincronizar otras nuevas.
        if !analyzed.isEmpty {
            try folder.updateManifest { m in
                for i in m.shots.indices where analyzed[m.shots[i].index] == m.shots[i].sha256 {
                    m.shots[i].metaFile = SessionFolder.metaFileName(index: m.shots[i].index)
                }
            }
        }
        return result
    }

    /// Estado compartido del análisis en paralelo.
    private final class AnalysisState: @unchecked Sendable {
        private let lock = NSLock()
        private let total: Int
        private let progress: (@Sendable (Progress) -> Void)?
        private var cursor = 0
        private var done = 0
        private var result: [Int: FrameQuality] = [:]
        private var analyzed: [Int: String] = [:]
        private var failures: [Int: String] = [:]

        init(total: Int, progress: (@Sendable (Progress) -> Void)?) {
            self.total = total
            self.progress = progress
        }

        func next() -> Int? {
            lock.withLock {
                guard cursor < total else { return nil }
                defer { cursor += 1 }
                return cursor
            }
        }

        func store(_ shot: ShotRecord, quality: FrameQuality, written: Bool) {
            lock.withLock {
                result[shot.index] = quality
                if written { analyzed[shot.index] = shot.sha256 }
            }
        }

        func fail(_ index: Int, _ reason: String) { lock.withLock { failures[index] = reason } }

        func finished(_ index: Int) {
            let n = lock.withLock { () -> Int in done += 1; return done }
            progress?(Progress(done: n, total: total, index: index))
        }

        func snapshot() -> ([Int: FrameQuality], [Int: String], [Int: String]) { lock.withLock { (result, analyzed, failures) } }
    }

    /// Elevación de la cámara trasera sobre el horizonte, en grados (negativo = picado hacia la pieza).
    ///
    /// En el marco del dispositivo la cámara trasera mira hacia c = (0, 0, −1) y "arriba" es −g/|g|,
    /// así que sin(elevación) = c · (−g/|g|) = g.z/|g|.
    public static func pitchDegrees(gravity g: Vector3) -> Double {
        let n = max(1e-9, sqrt(g.x * g.x + g.y * g.y + g.z * g.z))
        return asin(max(-1, min(1, g.z / n))) * 180 / .pi
    }
}

/// Poda automática antes de reconstruir.
public enum Curation {
    public struct Options: Sendable, Equatable {
        /// Fotos por debajo de esta fracción de la mediana de nitidez se descartan (movidas o desenfocadas).
        public var relativeSharpnessFloor = 0.35
        /// Lo mismo para las fotos que faltaban (`PhotoRequest`).
        public var requestedSharpnessFloor = 0.15
        public var maxClippedHighFraction = 0.25
        public var maxClippedLowFraction = 0.45
        /// Una ráfaga son tomas casi idénticas (doble toque): todas a menos de este tiempo de la primera…
        public var burstWindowSeconds = 0.8
        /// …y a menos de este ángulo de guiñada de la primera. Sin rumbo conocido no se considera ráfaga.
        public var burstYawToleranceDegrees = 2.0
        /// Nunca dejar menos fotos que esto: se recuperan las mejores descartadas.
        public var minimumKept = 20

        public init() {}
    }

    public struct Decision: Sendable, Equatable {
        public var index: Int
        public var keep: Bool
        public var reason: String?
    }

    public static func prune(shots allShots: [ShotRecord], quality: [Int: FrameQuality], options: Options = Options()) -> [Decision] {
        // Lo que el usuario excluyó a mano no compite: si ganara una ráfaga, se perderían las demás por una foto
        // que de todos modos no se va a usar.
        func isManual(_ s: ShotRecord) -> Bool { isDecided(s) }
        let shots = allShots.filter { !isManual($0) }
        var decisions: [Int: Decision] = Dictionary(shots.map { ($0.index, Decision(index: $0.index, keep: true, reason: nil)) },
                                                    uniquingKeysWith: { a, _ in a })
        for s in allShots where isManual(s) { decisions[s.index] = Decision(index: s.index, keep: false, reason: s.exclusionReason) }
        // Cada tanda con la suya: las fotos sumadas de otro escaneo son de otra cámara, otra distancia u otra resolución, y su nitidez no
        // se puede comparar con la de estas.
        let medians = Dictionary(grouping: shots, by: \.mergedFrom).mapValues { group -> Double in
            let scored = group.compactMap { quality[$0.index]?.laplacianVariance }.sorted()
            return scored.isEmpty ? 0 : scored[scored.count / 2]
        }

        // 1. Exposición y nitidez absolutas respecto a la sesión.
        for shot in shots {
            guard let q = quality[shot.index] else { continue }
            let median = medians[shot.mergedFrom] ?? 0
            if shot.requested == true {
                // Alguien se ha levantado a hacer justo esta foto, y el iPhone ya rechaza las movidas: solo se tira la que no vale nada.
                if median > 0, q.laplacianVariance < options.requestedSharpnessFloor * median {
                    decisions[shot.index] = .init(index: shot.index, keep: false, reason: String(format: "Desenfocada o movida (%.0f %% de la mediana)", q.laplacianVariance / median * 100))
                }
            } else if q.clippedHighFraction > options.maxClippedHighFraction {
                decisions[shot.index] = .init(index: shot.index, keep: false, reason: String(format: "Quemada (%.0f %% de píxeles)", q.clippedHighFraction * 100))
            } else if q.clippedLowFraction > options.maxClippedLowFraction {
                decisions[shot.index] = .init(index: shot.index, keep: false, reason: String(format: "Subexpuesta (%.0f %% negro)", q.clippedLowFraction * 100))
            } else if median > 0, q.laplacianVariance < options.relativeSharpnessFloor * median {
                decisions[shot.index] = .init(index: shot.index, keep: false,
                                              reason: String(format: "Desenfocada o movida (%.0f %% de la mediana)", q.laplacianVariance / median * 100))
            }
        }

        // 2. Ráfagas: en cada grupo de tomas casi idénticas se queda la más nítida.
        // Las tomas con profundidad LiDAR no compiten con las de 48 MP (en modo alternado se hacen juntas a propósito).
        let ordered = shots.sorted { $0.capturedAt < $1.capturedAt }
        var group: [ShotRecord] = []
        func flush() {
            defer { group.removeAll() }
            guard group.count > 1 else { return }
            let alive = group.filter { decisions[$0.index]?.keep == true }
            guard alive.count > 1,
                  let best = alive.max(by: { (quality[$0.index]?.laplacianVariance ?? 0) < (quality[$1.index]?.laplacianVariance ?? 0) })
            else { return }
            for s in alive where s.index != best.index {
                decisions[s.index] = .init(index: s.index, keep: false, reason: "Repetida en ráfaga (se queda #\(best.index))")
            }
        }
        for shot in ordered {
            // Se compara con la PRIMERA toma del grupo: comparando con la anterior, una vuelta entera a ritmo constante
            // se encadenaba en una sola "ráfaga" y la sesión se quedaba en 20 fotos.
            if let first = group.first, belongsToBurst(shot, after: first, options: options) {
                group.append(shot)
            } else {
                flush()
                group = [shot]
            }
        }
        flush()

        // 3. Suelo de seguridad.
        var kept = shots.filter { decisions[$0.index]?.keep == true }.count
        if kept < min(options.minimumKept, shots.count) {
            let recoverable = shots
                .filter { decisions[$0.index]?.keep == false }
                .sorted { (quality[$0.index]?.laplacianVariance ?? 0) > (quality[$1.index]?.laplacianVariance ?? 0) }
            for s in recoverable where kept < options.minimumKept {
                decisions[s.index] = .init(index: s.index, keep: true, reason: "Recuperada para no bajar de \(options.minimumKept) fotos")
                kept += 1
            }
        }
        return allShots.compactMap { decisions[$0.index] }
    }

    static func belongsToBurst(_ shot: ShotRecord, after previous: ShotRecord, options: Options) -> Bool {
        guard shot.ring == previous.ring,
              (shot.depthFile != nil) == (previous.depthFile != nil),
              shot.imageSize == previous.imageSize,
              shot.requested != true,
              shot.capturedAt.timeIntervalSince(previous.capturedAt) <= options.burstWindowSeconds
        else { return false }
        // Sin rumbo (fotos importadas, otra cámara) no se puede saber si dos tomas son la misma: no se poda.
        guard let a = shot.yawDegrees, let b = previous.yawDegrees else { return false }
        let d = abs(a - b).truncatingRemainder(dividingBy: 360)
        return min(d, 360 - d) <= options.burstYawToleranceDegrees
    }

    /// Motivo con el que la interfaz marca una foto excluida a mano.
    public static let manualExclusionReason = "Excluida a mano"

    /// La descartó una persona: a mano en el Mac, o repitiéndola en el iPhone por salir movida.
    static func isDecided(_ s: ShotRecord) -> Bool {
        s.excluded && (s.exclusionReason == manualExclusionReason || s.exclusionReason == ShotRecord.repeatedReason)
    }

    /// Aplica las decisiones al manifest. Las fotos que el usuario excluyó a mano siguen excluidas:
    /// la poda automática no deshace una decisión suya.
    public static func apply(_ decisions: [Decision], to manifest: inout SessionManifest) {
        let byIndex = Dictionary(decisions.map { ($0.index, $0) }, uniquingKeysWith: { a, _ in a })
        for i in manifest.shots.indices {
            guard let d = byIndex[manifest.shots[i].index] else { continue }
            if isDecided(manifest.shots[i]) { continue }
            manifest.shots[i].excluded = !d.keep
            manifest.shots[i].exclusionReason = d.keep ? nil : d.reason
        }
    }
}
