import CoreGraphics
import Foundation
import ImageIO
import ScanCore
import simd

/// Máscaras de la pieza (no de la hoja) para cada foto, recalculadas en el Mac.
///
/// Vision, mirando la foto entera, toma la hoja de calibración con la pieza encima por un único objeto: las máscaras
/// del iPhone anteriores a esta versión recortaban la hoja entera. Aquí se recorta cada foto alrededor de donde está la
/// pieza (proyectando la malla ya reconstruida o, si no la hay, el cilindro que midió el iPhone) y se segmenta solo eso.
/// Se guardan aparte (`masks/NNNN_part.tif`); las del iPhone no se borran.
public enum PartMasks {
    public struct Report: Codable, Sendable, Equatable {
        public struct Shot: Codable, Sendable, Equatable {
            public var index: Int
            /// `region` (recorte alrededor de la pieza), `focus` o `whole` (foto entera).
            public var method: String
            /// Fracción de la foto que ocupa la máscara.
            public var coverage: Double
        }

        public var generatedAt: Date
        /// De dónde salió dónde está la pieza en cada foto: «malla», «captura guiada» o «ninguna».
        public var regionSource: String
        public var shots: [Shot]
        /// Fotos en las que no salió nada parecido a la pieza: conservan la máscara que tuvieran.
        public var failed: [Int]
        public var seconds: Double
    }

    public static func path(index: Int) -> String { SessionFolder.partMaskFileName(index: index) }

    /// Captura sobre la hoja o guiada a la que le faltan máscaras de la pieza (tiene las antiguas, de la hoja entera, o
    /// ninguna): merece recalcularlas antes de reconstruir.
    public static func shouldRegenerate(_ manifest: SessionManifest) -> Bool {
        guard manifest.guided != nil || manifest.calibrationSheet != nil else { return false }
        return manifest.activeShots.contains { !$0.hasPartMask }
    }
    /// Las máscaras se hicieron con la foto entera, sin saber dónde estaba la pieza: el modo manual antes de tener malla
    /// (las del iPhone, o las recalculadas aquí con la región «ninguna»).
    public static func madeWithoutRegion(folder: SessionFolder, manifest: SessionManifest) -> Bool {
        guard manifest.guided == nil, manifest.activeShots.contains(where: \.hasPartMask) else { return false }
        return loadReport(folder).map { $0.regionSource == "ninguna" } ?? true
    }
    public static func reportURL(_ folder: SessionFolder) -> URL { folder.exportsDirectory.appending(path: "part_masks.json") }

    public static func loadReport(_ folder: SessionFolder) -> Report? {
        guard let data = try? Data(contentsOf: reportURL(folder)) else { return nil }
        return try? ScanJSON.decoder().decode(Report.self, from: data)
    }

    /// Lado largo al que se decodifica cada foto (como en el iPhone).
    public static let decodeLongSide = 2048

    /// Recalcula las máscaras. Con `outputDirectory` las deja ahí (`NNNN_mask.tif`) sin tocar la sesión (para comparar).
    public static func regenerate(folder: SessionFolder, useMesh: Bool = true, outputDirectory: URL? = nil,
                                  progress: (@Sendable (Int, Int) -> Void)? = nil) async throws -> Report {
        let start = Date()
        let manifest = try folder.readManifest()
        let shots = manifest.shots.filter { !$0.excluded }
        let meshRegions = useMesh ? Self.meshRegions(folder: folder, manifest: manifest) : nil
        let background = Self.backgroundPoints(folder: folder)
        var source = meshRegions == nil ? "ninguna" : "malla"
        if meshRegions == nil, manifest.guided != nil { source = "captura guiada" }

        var done: [(shot: ShotRecord, path: String, sha: String, method: PartSegmenter.Method, coverage: Double)] = []
        var failed: [Int] = []
        if let outputDirectory { try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true) }
        for (n, shot) in shots.enumerated() {
            try Task.checkCancellation()
            progress?(n, shots.count)
            var hint = PartSegmenter.Hint(region: meshRegions?[shot.index] ?? guidedRegion(shot: shot, manifest: manifest),
                                          background: background[shot.index] ?? [])
            if hint.region == nil, hint.background.count >= 2 {
                // Sin saber dónde está la pieza pero con la hoja a la vista: está en el recuadro, entre los códigos.
                hint.focus = centroid(hint.background)
            }
            guard let image = decode(try folder.resolve(shot.frameFile)),
                  let result = try await PartSegmenter.segment(image, hint: hint) else {
                failed.append(shot.index)
                continue
            }
            let mask = result.mask
            let relative = outputDirectory == nil ? path(index: shot.index) : "\(SessionFolder.padded(shot.index))_mask.tif"
            let url = try outputDirectory?.appending(path: relative) ?? folder.resolve(relative)
            try AuxiliaryImageIO.writeMaskTIFF(values: mask.values, width: mask.width, height: mask.height, to: url)
            done.append((shot, relative, try FileHasher.sha256Hex(of: url), result.method, mask.area))
        }
        progress?(shots.count, shots.count)

        if outputDirectory == nil, !done.isEmpty {
            // Sobre la sesión actual: mientras tanto pudo cambiar (fotos excluidas, otra sincronización).
            try folder.updateManifest { current in
                for d in done {
                    guard let i = current.shots.firstIndex(where: { $0.index == d.shot.index && $0.sha256 == d.shot.sha256 }) else { continue }
                    current.shots[i].maskFile = d.path
                    current.shots[i].maskSHA256 = d.sha
                }
            }
        }
        let report = Report(generatedAt: Date(), regionSource: source,
                            shots: done.map { .init(index: $0.shot.index, method: $0.method.rawValue, coverage: $0.coverage) },
                            failed: failed, seconds: Date().timeIntervalSince(start))
        if outputDirectory == nil {
            try ScanJSON.encoder().encode(report).write(to: reportURL(folder), options: .atomic)
        }
        return report
    }

    // MARK: - Dónde está la pieza

    /// Caja de la pieza reconstruida (ya recortada) proyectada en cada foto con las poses de RealityKit.
    static func meshRegions(folder: SessionFolder, manifest: SessionManifest) -> [Int: CGRect]? {
        guard let data = try? Data(contentsOf: folder.posesURL), let poses = try? ScanJSON.decoder().decode(PoseFile.self, from: data),
              let loaded = try? PartGeometry.load(folder: folder), loaded.crop != nil else { return nil }
        // Sin recorte la malla incluye mesa y hoja: su caja no dice dónde está la pieza.
        let frame = PartFrame.make(manifest: manifest, mesh: loaded.mesh, tableUp: loaded.tableUp)
        let (cameras, _) = Diagnostics.cameras(folder: folder, manifest: manifest, poses: poses, frame: frame)
        let all = loaded.mesh.positions
        let step = max(1, all.count / 3000)
        let points = stride(from: 0, to: all.count, by: step).map { frame.apply(all[$0]) }
        var regions: [Int: CGRect] = [:]
        for camera in cameras {
            let px = points.compactMap { camera.pixel($0) }
            guard px.count > points.count / 2, let minX = px.map(\.x).min(), let maxX = px.map(\.x).max(),
                  let minY = px.map(\.y).min(), let maxY = px.map(\.y).max() else { continue }
            let box = CGRect(x: minX / camera.width, y: minY / camera.height,
                             width: (maxX - minX) / camera.width, height: (maxY - minY) / camera.height)
            let visible = box.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            if !visible.isNull, visible.width > 0.005, visible.height > 0.005 { regions[camera.shotIndex] = visible }
        }
        return regions.isEmpty ? nil : regions
    }

    /// El cilindro que midió el iPhone al empezar la pasada, proyectado con la pose de ARKit de la foto.
    static func guidedRegion(shot: ShotRecord, manifest: SessionManifest) -> CGRect? {
        guard let pose = shot.arkit, let pass = manifest.guided?.passes.first(where: { $0.id == pose.pass }),
              let camera = ShotCamera(shot: shot) else { return nil }
        return camera.region(for: pass)
    }

    /// Centros de los códigos de la hoja en cada foto (normalizados), de `exports/markers.json`.
    static func backgroundPoints(folder: SessionFolder) -> [Int: [CGPoint]] {
        guard let data = try? Data(contentsOf: MarkerFusion.cacheURL(folder)),
              let cache = try? JSONDecoder().decode(MarkerCache.self, from: data) else { return [:] }
        var out: [Int: [CGPoint]] = [:]
        for f in cache.frames where f.width > 0 && f.height > 0 {
            out[f.index] = f.sightings.map { CGPoint(x: $0.center[0] / Double(f.width), y: $0.center[1] / Double(f.height)) }
        }
        return out
    }

    static func centroid(_ points: [CGPoint]) -> CGPoint {
        let n = Double(max(1, points.count))
        return CGPoint(x: points.map(\.x).reduce(0, +) / n, y: points.map(\.y).reduce(0, +) / n)
    }

    static func decode(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: decodeLongSide,
        ] as CFDictionary)
    }
}
