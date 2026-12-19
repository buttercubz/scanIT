import CoreImage
import Foundation
import ScanCore
import simd

/// Restos de entorno pegados a la pieza (un trozo de hoja junto a la base, una solapa de papel): lo que, visto desde
/// las fotos, cae fuera de la silueta de la pieza en la mayoría de ellas.
///
/// Un punto de la pieza se proyecta dentro de su silueta en todas las fotos (da igual que esté tapado: la silueta es la
/// de la pieza entera). Un trozo de hoja pegado al pie solo cae dentro cuando queda delante o detrás de la pieza. Con
/// las máscaras de la pieza (`masks/NNNN_part.tif`) y las poses de RealityKit se cuenta, por vértice, en cuántas fotos
/// se ve y en cuántas cae fuera; se quitan los que caen fuera en la mayoría. El resultado se guarda aparte
/// (`exports/silhouette.json`) y lo aplica el recorte (`MeshCrop`) a la malla reconstruida.
public struct SilhouetteCarve: Codable, Sendable, Equatable {
    /// Malla a la que se refiere (la reconstrucción cambia → no vale).
    public var rawVertexCount: Int
    public var rawTriangleCount: Int
    /// Vértices de la malla reconstruida, junto a la base, que caen fuera de la silueta de la pieza en la mayoría de las fotos.
    public var removedVertices: [UInt32]
    /// Vértices de la pieza (dentro del volumen de recorte) y cuántos de ellos se quitan.
    public var partVertices: Int
    public var removedPartVertices: Int
    /// Fotos con máscara de la pieza y pose que se usaron.
    public var cameras: Int
    public var builtAt: Date

    /// Solo se quita lo que está hasta esta altura sobre el corte de la base: ahí quedan los trozos de hoja, y más
    /// arriba una pieza fina (un cable) puede caer fuera de una máscara que no la recoge entera.
    public static let baseBandMillimeters = 8.0

    public static func url(_ folder: SessionFolder) -> URL { folder.exportsDirectory.appending(path: "silhouette.json") }

    public static func load(_ folder: SessionFolder) -> SilhouetteCarve? {
        guard let data = try? Data(contentsOf: url(folder)) else { return nil }
        return try? ScanJSON.decoder().decode(SilhouetteCarve.self, from: data)
    }

    public func matches(_ mesh: TriangleMesh) -> Bool {
        mesh.positions.count == rawVertexCount && mesh.indices.count / 3 == rawTriangleCount
    }

    /// Marca por vértice (para `MeshCrop`).
    public func removalMask(count: Int) -> [Bool] {
        var m = [Bool](repeating: false, count: count)
        for v in removedVertices where Int(v) < count { m[Int(v)] = true }
        return m
    }

    // MARK: - Reglas

    public struct Options: Sendable {
        /// Lado largo al que se rebajan las máscaras para votar.
        public var maskLongSide = 640
        /// Margen de la silueta (fracción del lado largo): absorbe el error de pose y de máscara en el borde.
        public var maskDilation = 0.004
        /// Se quita si cae fuera en al menos esta fracción de las fotos en las que se ve (un cable que la máscara no recoge
        /// entero cae fuera en la mitad)…
        public var outsideFraction = 0.6
        /// …y se ve en al menos este número de fotos (y una cuarta parte de las que hay).
        public var minimumViews = 4
        /// Si quitaría más que esto de la pieza, algo no cuadra (máscaras o poses malas): no se quita nada.
        public var maximumPartFraction = 0.2
        /// Hacen falta al menos estas fotos con máscara de la pieza y pose.
        public var minimumCameras = 6

        public init() {}
    }

    /// Votos por vértice: en cuántas fotos se ve dentro del encuadre y en cuántas cae fuera de la silueta.
    public struct Votes: Sendable {
        public var seen: [UInt16]
        public var outside: [UInt16]
        public var cameras: Int
    }

    /// Cuenta los votos. `nil` si no hay poses o no hay bastantes fotos con máscara de la pieza.
    public static func votes(folder: SessionFolder, manifest: SessionManifest, mesh: TriangleMesh, tableUp: SIMD3<Double>?,
                             options: Options = Options()) -> Votes? {
        guard let data = try? Data(contentsOf: folder.posesURL), let poses = try? ScanJSON.decoder().decode(PoseFile.self, from: data) else { return nil }
        let shots = Dictionary(manifest.activeShots.map { ($0.index, $0) }, uniquingKeysWith: { a, _ in a })
        let frame = PartFrame.make(manifest: manifest, mesh: mesh, tableUp: tableUp)
        let (cameras, _) = Diagnostics.cameras(folder: folder, manifest: manifest, poses: poses, frame: frame)
        let context = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])
        var silhouettes: [(camera: PartCamera, mask: Raster)] = []
        for camera in cameras {
            guard let shot = shots[camera.shotIndex], shot.hasPartMask, let path = shot.maskFile, let url = try? folder.resolve(path),
                  let raster = Raster(url: url, longSide: options.maskLongSide, dilation: options.maskDilation, context: context) else { continue }
            silhouettes.append((camera, raster))
        }
        guard silhouettes.count >= options.minimumCameras, silhouettes.count * 2 >= cameras.count else { return nil }

        let points = mesh.positions.map { frame.apply($0) }
        var seen = [UInt16](repeating: 0, count: points.count), outside = [UInt16](repeating: 0, count: points.count)
        for (camera, mask) in silhouettes {
            let w = camera.width, h = camera.height
            for (i, p) in points.enumerated() {
                guard let px = camera.pixel(p) else { continue }
                let u = px.x / w, v = px.y / h
                guard u >= 0, v >= 0, u < 1, v < 1 else { continue }
                seen[i] += 1
                if !mask.inside(u: u, v: v) { outside[i] += 1 }
            }
        }
        return Votes(seen: seen, outside: outside, cameras: silhouettes.count)
    }

    /// Qué se quita con esos votos.
    public static func decide(_ votes: Votes, options: Options = Options()) -> [Bool] {
        let minSeen = max(options.minimumViews, votes.cameras / 4)
        return zip(votes.seen, votes.outside).map { seen, out in
            Int(seen) >= minSeen && Double(out) >= options.outsideFraction * Double(seen)
        }
    }

    /// Calcula, guarda y devuelve la limpieza de la reconstrucción actual. Sin máscaras de la pieza, sin poses o si
    /// quitaría demasiado de la pieza, borra la anterior y devuelve `nil` (la malla queda como la dejó el recorte).
    @discardableResult
    public static func build(folder: SessionFolder, options: Options = Options()) throws -> SilhouetteCarve? {
        try? FileManager.default.removeItem(at: url(folder))
        let manifest = try folder.readManifest()
        let loaded = try PartGeometry.load(folder: folder, applyCrop: false)
        let mesh = loaded.mesh
        guard let crop = PartGeometry.currentCrop(folder: folder, manifest: manifest, alignment: ARKitAlignmentFile.load(folder),
                                                  rawMesh: mesh), crop.enabled,
              let votes = votes(folder: folder, manifest: manifest, mesh: mesh, tableUp: loaded.tableUp, options: options) else { return nil }
        // Solo se aplica junto a una base cortada por el plano de la hoja (ahí quedan sus restos; ver `MeshCrop.removeSkirt`).
        let bases = crop.planes.compactMap { plane in plane.capsBase ? plane.millimetersPerUnit.map { (plane, $0) } : nil }
        guard !bases.isEmpty else { return nil }
        let remove = decide(votes, options: options)
        var part = 0, removedPart = 0
        var removed: [UInt32] = []
        for (i, p) in mesh.positions.enumerated() {
            let q = SIMD3<Double>(p)
            let inPart = crop.containsLaterally(q) && crop.planes.allSatisfy { $0.distance(q) >= 0 }
            if inPart { part += 1 }
            guard remove[i], bases.contains(where: { $0.0.distance(q) < baseBandMillimeters / $0.1 }) else { continue }
            removed.append(UInt32(i))
            if inPart { removedPart += 1 }
        }
        guard part > 0, Double(removedPart) <= options.maximumPartFraction * Double(part) else { return nil }
        let carve = SilhouetteCarve(rawVertexCount: mesh.positions.count, rawTriangleCount: mesh.indices.count / 3,
                                    removedVertices: removed, partVertices: part, removedPartVertices: removedPart,
                                    cameras: votes.cameras, builtAt: Date())
        try ScanJSON.encoder().encode(carve).write(to: url(folder), options: .atomic)
        return carve
    }

    /// Máscara rebajada y engordada, en memoria: 255 = pieza.
    struct Raster {
        var width: Int
        var height: Int
        var values: [UInt8]

        init?(url: URL, longSide: Int, dilation: Double, context: CIContext) {
            guard var image = CIImage(contentsOf: url), image.extent.width > 0, image.extent.height > 0 else { return nil }
            let s = Double(longSide) / Double(max(image.extent.width, image.extent.height))
            image = image.transformed(by: CGAffineTransform(scaleX: s, y: s))
            let w = Int(image.extent.width.rounded()), h = Int(image.extent.height.rounded())
            guard w > 0, h > 0 else { return nil }
            if dilation > 0 {
                image = image.clampedToExtent().applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: dilation * Double(longSide)])
            }
            // Vía CGImage y un contexto de mapa de bits: filas de arriba abajo, como las coordenadas de las fotos.
            let cropped = image.cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
            guard let cg = context.createCGImage(cropped, from: cropped.extent, format: .L8,
                                                 colorSpace: CGColorSpace(name: CGColorSpace.linearGray)) else { return nil }
            var values = [UInt8](repeating: 0, count: w * h)
            let drawn = values.withUnsafeMutableBytes { buffer -> Bool in
                guard let bitmap = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                             space: CGColorSpace(name: CGColorSpace.linearGray)!,
                                             bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
                bitmap.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
                return true
            }
            guard drawn else { return nil }
            self.width = w
            self.height = h
            self.values = values
        }

        func inside(u: Double, v: Double) -> Bool {
            let x = min(width - 1, max(0, Int(u * Double(width)))), y = min(height - 1, max(0, Int(v * Double(height))))
            return values[y * width + x] > 127
        }
    }
}
