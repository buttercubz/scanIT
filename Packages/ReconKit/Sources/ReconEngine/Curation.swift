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
        var manifest = try folder.readManifest()
        let scorer = try SharpnessScorer(analysisLongSide: analysisLongSide)
        var result: [Int: FrameQuality] = [:]
        for (n, shot) in manifest.shots.enumerated() {
            defer { progress?(Progress(done: n + 1, total: manifest.shots.count, index: shot.index)) }
            if !force, let cached = folder.readMeta(index: shot.index),
               cached.scorerVersion == SharpnessScorer.version, cached.frameSHA256 == shot.sha256,
               let q = cached.quality, q.analysisSize.width * q.analysisSize.height > 0,
               max(q.analysisSize.width, q.analysisSize.height) <= analysisLongSide {
                result[shot.index] = q
                continue
            }
            let quality = try autoreleasepool { try scorer.score(imageAt: try folder.resolve(shot.frameFile)) }
            result[shot.index] = quality
            let pitch = shot.gravity.map { pitchDegrees(gravity: $0) }
            try folder.writeMeta(FrameMeta(index: shot.index, quality: quality, estimatedPitchDegrees: pitch,
                                           scorerVersion: SharpnessScorer.version, frameSHA256: shot.sha256))
            if let i = manifest.shots.firstIndex(where: { $0.index == shot.index }) {
                manifest.shots[i].metaFile = SessionFolder.metaFileName(index: shot.index)
            }
        }
        try folder.writeManifest(manifest)
        return result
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
        public var maxClippedHighFraction = 0.25
        public var maxClippedLowFraction = 0.45
        /// Dos tomas consecutivas forman ráfaga si están a menos de este tiempo…
        public var burstWindowSeconds = 1.5
        /// …y a menos de este ángulo de guiñada (si se conoce).
        public var burstYawToleranceDegrees = 6.0
        /// Nunca dejar menos fotos que esto: se recuperan las mejores descartadas.
        public var minimumKept = 20

        public init() {}
    }

    public struct Decision: Sendable, Equatable {
        public var index: Int
        public var keep: Bool
        public var reason: String?
    }

    public static func prune(shots: [ShotRecord], quality: [Int: FrameQuality], options: Options = Options()) -> [Decision] {
        var decisions: [Int: Decision] = Dictionary(uniqueKeysWithValues: shots.map { ($0.index, Decision(index: $0.index, keep: true, reason: nil)) })
        let scored = shots.compactMap { quality[$0.index]?.laplacianVariance }.sorted()
        let median = scored.isEmpty ? 0 : scored[scored.count / 2]

        // 1. Exposición y nitidez absolutas respecto a la sesión.
        for shot in shots {
            guard let q = quality[shot.index] else { continue }
            if q.clippedHighFraction > options.maxClippedHighFraction {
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
            if let last = group.last, belongsToBurst(shot, after: last, options: options) {
                group.append(shot)
            } else {
                flush()
                group = [shot]
            }
        }
        flush()

        // 3. Suelo de seguridad.
        var kept = decisions.values.filter(\.keep).count
        if kept < min(options.minimumKept, shots.count) {
            let recoverable = shots
                .filter { decisions[$0.index]?.keep == false }
                .sorted { (quality[$0.index]?.laplacianVariance ?? 0) > (quality[$1.index]?.laplacianVariance ?? 0) }
            for s in recoverable where kept < options.minimumKept {
                decisions[s.index] = .init(index: s.index, keep: true, reason: "Recuperada para no bajar de \(options.minimumKept) fotos")
                kept += 1
            }
        }
        return shots.map { decisions[$0.index]! }
    }

    static func belongsToBurst(_ shot: ShotRecord, after previous: ShotRecord, options: Options) -> Bool {
        guard shot.ring == previous.ring,
              (shot.depthFile != nil) == (previous.depthFile != nil),
              shot.imageSize == previous.imageSize,
              shot.capturedAt.timeIntervalSince(previous.capturedAt) <= options.burstWindowSeconds
        else { return false }
        if let a = shot.yawDegrees, let b = previous.yawDegrees {
            let d = abs(a - b).truncatingRemainder(dividingBy: 360)
            return min(d, 360 - d) <= options.burstYawToleranceDegrees
        }
        return true
    }

    /// Aplica las decisiones al manifest (respeta exclusiones manuales previas solo si `keepManual`).
    public static func apply(_ decisions: [Decision], to manifest: inout SessionManifest) {
        let byIndex = Dictionary(uniqueKeysWithValues: decisions.map { ($0.index, $0) })
        for i in manifest.shots.indices {
            guard let d = byIndex[manifest.shots[i].index] else { continue }
            manifest.shots[i].excluded = !d.keep
            manifest.shots[i].exclusionReason = d.keep ? nil : d.reason
        }
    }
}
