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
///
/// Con la malla ya reconstruida la caja de la pieza en cada foto es exacta y las siluetas las hace `BoxSegmenter`, que no
/// confunde la pieza con lo que tenga detrás. Sin malla, sin macOS 27 o si falla, `PartSegmenter`.
public enum PartMasks {
    public struct Report: Codable, Sendable, Equatable {
        public struct Shot: Codable, Sendable, Equatable {
            public var index: Int
            /// `box` (recuadro de la malla), `region` (recorte alrededor de la pieza), `focus` o `whole` (foto entera).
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
        /// Se hicieron con el recuadro de la malla (`BoxSegmenter`); `nil` en informes anteriores.
        public var fromBox: Bool?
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

    /// Con la malla recién hecha, toca rehacer las máscaras: se hicieron a ciegas o con el segmentador que se lleva lo que
    /// hay detrás de la pieza, y ahora se puede hacer mejor (`boxReady`). También si han llegado fotos desde entonces.
    static func shouldRedoWithMesh(folder: SessionFolder, manifest: SessionManifest, boxReady: Bool) -> Bool {
        if madeWithoutRegion(folder: folder, manifest: manifest) { return true }
        let masked = manifest.activeShots.filter(\.hasPartMask)
        guard boxReady, !masked.isEmpty else { return false }
        guard let report = loadReport(folder), report.fromBox == true else { return true }
        let known = Set(report.shots.map(\.index)).union(report.failed)
        return masked.contains { !known.contains($0.index) }
    }

    public static func reportURL(_ folder: SessionFolder) -> URL { folder.exportsDirectory.appending(path: "part_masks.json") }

    public static func loadReport(_ folder: SessionFolder) -> Report? {
        guard let data = try? Data(contentsOf: reportURL(folder)) else { return nil }
        return try? ScanJSON.decoder().decode(Report.self, from: data)
    }

    /// Lado largo al que se decodifica cada foto (como en el iPhone).
    public static let decodeLongSide = 2048

    /// Fotos a la vez: decodificar es CPU y segmentar, el Neural Engine; con más no va más rápido y ocupa memoria.
    static let parallelPhotos = 4

    /// Recalcula las máscaras. Con `outputDirectory` las deja ahí (`NNNN_mask.tif`) sin tocar la sesión (para comparar).
    /// `useBox: false` fuerza el segmentador anterior.
    public static func regenerate(folder: SessionFolder, useMesh: Bool = true, useBox: Bool = true, outputDirectory: URL? = nil,
                                  progress: (@Sendable (Int, Int) -> Void)? = nil) async throws -> Report {
        let start = Date()
        let manifest = try folder.readManifest()
        let shots = manifest.shots.filter { !$0.excluded }
        let boxReady = useBox && useMesh ? await BoxSegmenter.isReady() : false
        // Antes, fuera los restos de hoja que ya se ven con las máscaras que hay (basta la mayoría): con ellos la caja de la
        // pieza sale holgada y el segmentador necesita una ajustada (soplador real: 12 malas de 99 con restos, 0 sin ellos).
        // Quien llama vuelve a calcularlos después con las máscaras nuevas.
        if boxReady, outputDirectory == nil { _ = try? SilhouetteCarve.build(folder: folder) }
        let views = useMesh ? meshViews(folder: folder, manifest: manifest) : nil
        let meshRegions = views?.mapValues(\.box)
        let background = Self.backgroundPoints(folder: folder)
        var source = meshRegions == nil ? "ninguna" : "malla"
        if meshRegions == nil, manifest.guided != nil { source = "captura guiada" }
        var boxes = [Int: MeshView]()
        if boxReady, let views, let meshRegions, meshHoldsPart(folder: folder, shots: shots, regions: meshRegions) { boxes = views }

        if let outputDirectory { try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true) }
        typealias Done = (shot: ShotRecord, path: String, sha: String, method: PartSegmenter.Method, coverage: Double)
        @Sendable func make(_ shot: ShotRecord, view: MeshView?) async throws -> Done? {
            var hint = PartSegmenter.Hint(region: meshRegions?[shot.index] ?? guidedRegion(shot: shot, manifest: manifest),
                                          background: background[shot.index] ?? [])
            if hint.region == nil, hint.background.count >= 2 {
                // Sin saber dónde está la pieza pero con la hoja a la vista: está en el recuadro, entre los códigos.
                hint.focus = centroid(hint.background)
            }
            guard let image = decode(try folder.resolve(shot.frameFile)) else { return nil }
            var found: (mask: LiveObjectMask, method: PartSegmenter.Method)?
            // Un fallo suelto no estropea las demás: esa foto sale con el segmentador anterior.
            if let view, let mask = try? await BoxSegmenter.mask(image, box: view.box), view.inside(mask) >= 0.75 { found = (mask, .box) }
            try Task.checkCancellation()
            if found == nil, let r = try await PartSegmenter.segment(image, hint: hint) { found = (r.mask, r.method) }
            guard let (mask, method) = found else { return nil }
            let relative = outputDirectory == nil ? path(index: shot.index) : "\(SessionFolder.padded(shot.index))_mask.tif"
            let url = try outputDirectory?.appending(path: relative) ?? folder.resolve(relative)
            try AuxiliaryImageIO.writeMaskTIFF(values: mask.values, width: mask.width, height: mask.height, to: url)
            return (shot, relative, try FileHasher.sha256Hex(of: url), method, mask.area)
        }

        var done: [Done] = [], failed: [Int] = []
        progress?(0, shots.count)
        try await withThrowingTaskGroup(of: (Int, Done?).self) { group in
            var next = 0
            func add() {
                guard next < shots.count else { return }
                let shot = shots[next], view = boxes[shot.index]
                next += 1
                group.addTask { (shot.index, try await make(shot, view: view)) }
            }
            for _ in 0..<parallelPhotos { add() }
            while let (index, result) = try await group.next() {
                try Task.checkCancellation()
                if let result { done.append(result) } else { failed.append(index) }
                progress?(done.count + failed.count, shots.count)
                add()
            }
        }
        done.sort { $0.shot.index < $1.shot.index }
        failed.sort()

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
                            failed: failed, seconds: Date().timeIntervalSince(start), fromBox: !boxes.isEmpty)
        if outputDirectory == nil {
            try ScanJSON.encoder().encode(report).write(to: reportURL(folder), options: .atomic)
        }
        return report
    }

    // MARK: - Dónde está la pieza

    /// La caja de la malla sirve de recuadro si la pieza cabe en ella. Si a la malla le falta un trozo (un cable que no se
    /// reconstruyó, un recorte que quedó corto), las siluetas se salen de la caja en casi todas las fotos: con ese
    /// recuadro el segmentador escondería justo lo que falta. Cuando lo que se sale es algo de detrás de la pieza, solo pasa
    /// en las fotos en que coincide (soplador real, máscaras del iPhone: 1 de cada 3).
    static func meshHoldsPart(folder: SessionFolder, shots: [ShotRecord], regions: [Int: CGRect]) -> Bool {
        let masked = shots.filter { $0.hasPartMask && regions[$0.index] != nil }
        let step = max(1, masked.count / 24)
        let outside = stride(from: 0, to: masked.count, by: step).compactMap { i -> Double? in
            guard let file = masked[i].maskFile, let url = try? folder.resolve(file), let mask = smallMask(url), let region = regions[masked[i].index] else { return nil }
            return outsideFraction(mask, of: region)
        }
        return holdsPart(outside)
    }

    static func holdsPart(_ outside: [Double]) -> Bool {
        outside.count < 4 || Double(outside.filter { $0 > 0.03 }.count) < 0.6 * Double(outside.count)
    }

    /// Fracción de la silueta que cae fuera de la caja (con un 5 % de holgura).
    static func outsideFraction(_ mask: LiveObjectMask, of box: CGRect) -> Double {
        let loose = box.insetBy(dx: -box.width * 0.05, dy: -box.height * 0.05)
        var all = 0, out = 0
        for y in 0..<mask.height { for x in 0..<mask.width where mask.contains(x: x, y: y) {
            all += 1
            if !loose.contains(CGPoint(x: (Double(x) + 0.5) / Double(mask.width), y: (Double(y) + 0.5) / Double(mask.height))) { out += 1 }
        } }
        return all == 0 ? 0 : Double(out) / Double(all)
    }

    private static func smallMask(_ url: URL) -> LiveObjectMask? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 256,
              ] as CFDictionary) else { return nil }
        var values = [UInt8](repeating: 0, count: image.width * image.height)
        let ok = values.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        return ok ? LiveObjectMask(width: image.width, height: image.height, values: values) : nil
    }

    /// La pieza reconstruida vista desde una foto (normalizado, origen arriba a la izquierda).
    struct MeshView: Sendable {
        var box: CGRect
        /// Unos cientos de puntos de la malla, los que caen dentro de la foto.
        var points: [CGPoint]

        /// Fracción de la pieza que queda dentro de la silueta. Una silueta buena la contiene casi entera; la de otra cosa
        /// (la hoja, lo de detrás) que ocupe el mismo recuadro, no.
        func inside(_ mask: LiveObjectMask) -> Double {
            points.isEmpty ? 0 : Double(points.filter { mask.contains(normalized: $0) }.count) / Double(points.count)
        }
    }

    /// Caja de la pieza reconstruida (ya recortada) proyectada en cada foto con las poses de RealityKit.
    static func meshRegions(folder: SessionFolder, manifest: SessionManifest) -> [Int: CGRect]? {
        meshViews(folder: folder, manifest: manifest)?.mapValues(\.box)
    }

    static func meshViews(folder: SessionFolder, manifest: SessionManifest) -> [Int: MeshView]? {
        guard let data = try? Data(contentsOf: folder.posesURL), let poses = try? ScanJSON.decoder().decode(PoseFile.self, from: data),
              let loaded = try? PartGeometry.load(folder: folder), loaded.crop != nil else { return nil }
        // Sin recorte la malla incluye mesa y hoja: su caja no dice dónde está la pieza.
        let frame = PartFrame.make(manifest: manifest, mesh: loaded.mesh, tableUp: loaded.tableUp)
        let (cameras, _) = Diagnostics.cameras(folder: folder, manifest: manifest, poses: poses, frame: frame)
        let all = loaded.mesh.positions
        let step = max(1, all.count / 3000)
        let points = stride(from: 0, to: all.count, by: step).map { frame.apply(all[$0]) }
        var views: [Int: MeshView] = [:]
        for camera in cameras {
            let px = points.compactMap { camera.pixel($0) }
            guard px.count > points.count / 2, let minX = px.map(\.x).min(), let maxX = px.map(\.x).max(),
                  let minY = px.map(\.y).min(), let maxY = px.map(\.y).max() else { continue }
            let box = CGRect(x: minX / camera.width, y: minY / camera.height,
                             width: (maxX - minX) / camera.width, height: (maxY - minY) / camera.height)
            let visible = box.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            guard !visible.isNull, visible.width > 0.005, visible.height > 0.005 else { continue }
            let sample = stride(from: 0, to: px.count, by: max(1, px.count / 400)).map { CGPoint(x: px[$0].x / camera.width, y: px[$0].y / camera.height) }
            views[camera.shotIndex] = MeshView(box: visible, points: sample.filter { visible.contains($0) })
        }
        return views.isEmpty ? nil : views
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
