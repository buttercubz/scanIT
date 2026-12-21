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
    /// Hasta dónde llega la pieza según las fotos (lo que cae dentro de su silueta en casi todas), a lo largo del eje
    /// del recorte: el recorte se agranda hasta aquí si la estimación del iPhone se quedó corta o fue supuesta.
    public var extent: Extent?
    /// Sin mesa ni hoja (el iPhone no la midió), o con una mesa de ARKit que las fotos desmienten (pieza por debajo),
    /// la base se corta en el punto más bajo de la pieza según las fotos.
    public var basePlane: CropVolume.Plane?

    /// Alturas a lo largo de `CropVolume.axisD` desde `axisP` y radio desde ese eje (unidades del modelo).
    public struct Extent: Codable, Sendable, Equatable {
        public var bottom: Double
        public var top: Double
        public var radius: Double
    }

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
        /// Vértices junto a la base: votos de solo las fotos en las que se ven.
        public var visible: [Int: (seen: Int, outside: Int)] = [:]
    }

    /// Cuenta los votos. `nil` si no hay poses o no hay bastantes fotos con máscara de la pieza.
    /// `poses`: otras poses que las de la sesión (las de una reconstrucción a medias, antes de pedir la malla).
    public static func votes(folder: SessionFolder, manifest: SessionManifest, mesh: TriangleMesh, tableUp: SIMD3<Double>?,
                             poses: PoseFile? = nil, options: Options = Options(),
                             band: ((SIMD3<Float>) -> Bool)? = nil) -> Votes? {
        guard let poses = poses ?? (try? Data(contentsOf: folder.posesURL)).flatMap({ try? ScanJSON.decoder().decode(PoseFile.self, from: $0) })
        else { return nil }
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
        // Junto a la base (`band`), otro recuento con solo las fotos donde el vértice no queda tapado.
        var visible: [Int: (seen: Int, outside: Int)] = [:]
        if let band, !mesh.indices.isEmpty {
            let candidates = mesh.positions.indices.filter { band(mesh.positions[$0]) }
            let blocker = RayMesh(mesh: TriangleMesh(positions: points.map { SIMD3<Float>($0) }, indices: mesh.indices))
            visible = Dictionary(uniqueKeysWithValues: zip(candidates, visibleVotes(silhouettes: silhouettes, points: points,
                                                                                    mesh: blocker, candidates: candidates)))
        }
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
        return Votes(seen: seen, outside: outside, cameras: silhouettes.count, visible: visible)
    }

    /// Votos de los vértices `candidates` contando solo las fotos en las que se ven de verdad (la malla no los tapa). Un
    /// trozo de hoja bajo un voladizo o detrás de la pieza cae «dentro» de la silueta en casi todas las fotos porque la
    /// pieza lo tapa; donde se ve, está fuera. Una base de verdad, donde se ve, está dentro.
    static func visibleVotes(silhouettes: [(camera: PartCamera, mask: Raster)], points: [SIMD3<Double>], mesh: RayMesh,
                             candidates: [Int], slack: Double = 2) -> [(seen: Int, outside: Int)] {
        var out = [(seen: Int, outside: Int)](repeating: (0, 0), count: candidates.count)
        out.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let result = buffer
            DispatchQueue.concurrentPerform(iterations: candidates.count) { n in
                let p = points[candidates[n]]
                var seen = 0, outside = 0
                for (camera, mask) in silhouettes {
                    guard let px = camera.pixel(p) else { continue }
                    let u = px.x / camera.width, v = px.y / camera.height
                    guard u >= 0, v >= 0, u < 1, v < 1 else { continue }
                    let toPoint = p - camera.center, distance = simd_length(toPoint)
                    let direction = SIMD3<Float>(toPoint / max(distance, 1e-9))
                    if let hit = mesh.intersect(origin: SIMD3<Float>(camera.center), direction: direction),
                       Double(hit.distance) < distance - slack { continue }
                    seen += 1
                    if !mask.inside(u: u, v: v) { outside += 1 }
                }
                result[n] = (seen, outside)
            }
        }
        return out
    }

    /// Qué se quita con esos votos.
    public static func decide(_ votes: Votes, options: Options = Options()) -> [Bool] {
        let minSeen = max(options.minimumViews, votes.cameras / 4)
        var remove = zip(votes.seen, votes.outside).map { seen, out in
            Int(seen) >= minSeen && Double(out) >= options.outsideFraction * Double(seen)
        }
        for (i, v) in votes.visible where v.seen >= options.minimumViews {
            remove[i] = Double(v.outside) >= options.outsideFraction * Double(v.seen)
        }
        return remove
    }

    /// Calcula, guarda y devuelve la limpieza de la reconstrucción actual. Sin máscaras de la pieza, sin poses o si
    /// quitaría demasiado de la pieza, borra la anterior y devuelve `nil` (la malla queda como la dejó el recorte).
    @discardableResult
    public static func build(folder: SessionFolder, options: Options = Options()) throws -> SilhouetteCarve? {
        try? FileManager.default.removeItem(at: url(folder))
        let manifest = try folder.readManifest()
        let loaded = try PartGeometry.load(folder: folder, applyCrop: false)
        let mesh = loaded.mesh
        let alignment = ARKitAlignmentFile.load(folder)
        guard let estimated = PartGeometry.currentCrop(folder: folder, manifest: manifest, alignment: alignment, rawMesh: mesh),
              estimated.enabled,
              let votes = votes(folder: folder, manifest: manifest, mesh: mesh, tableUp: loaded.tableUp, options: options, band: { p in
                  let q = SIMD3<Double>(p)
                  return estimated.planes.contains { plane in
                      guard plane.capsBase, let k = plane.millimetersPerUnit else { return false }
                      let d = plane.distance(q)
                      return d > -1 / k && d < baseBandMillimeters / k
                  }
              }) else { return nil }
        // mm por unidad del modelo: la hoja si se midió; si no, la escala de ARKit de la pasada principal.
        let primary = manifest.guided?.passes.first { !$0.flipped } ?? manifest.guided?.passes.first
        let k = manifest.markerScale.map { 1000 * $0.factor }
            ?? primary.flatMap { alignment?.alignment(pass: $0.id) }.map { 1000 / $0.scale }
        let (extent, basePlane) = partBounds(votes: votes, mesh: mesh, crop: estimated, millimetersPerUnit: k,
                                             singlePass: manifest.guided?.passes.contains(where: \.flipped) != true, options: options)
        let crop = estimated.extended(extent: extent, basePlane: basePlane)
        // Solo se quita junto a una base cortada por un plano con escala (ahí quedan los restos; ver `MeshCrop.removeSkirt`).
        let bases = crop.planes.compactMap { plane in plane.capsBase ? plane.millimetersPerUnit.map { (plane, $0) } : nil }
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
        if part == 0 || Double(removedPart) > options.maximumPartFraction * Double(part) {
            // Las siluetas no cuadran con la malla para quitar restos; los límites de la pieza siguen valiendo si salieron.
            removed = []
            removedPart = 0
        }
        guard !removed.isEmpty || extent != nil || basePlane != nil else { return nil }
        let carve = SilhouetteCarve(rawVertexCount: mesh.positions.count, rawTriangleCount: mesh.indices.count / 3,
                                    removedVertices: removed, partVertices: part, removedPartVertices: removedPart,
                                    cameras: votes.cameras, builtAt: Date(), extent: extent, basePlane: basePlane)
        try ScanJSON.encoder().encode(carve).write(to: url(folder), options: .atomic)
        return carve
    }

    /// Lo que cae dentro de la silueta de la pieza en casi todas las fotos en que se ve (≤ 25 % fuera) es pieza: su
    /// extensión a lo largo del eje del recorte (con 3 mm de margen) y, con una sola pasada, si no hay plano de base (sin
    /// mesa ni hoja) o la mesa de ARKit quedó por encima del pie, un corte 0,6 mm por encima de su punto más bajo, que luego
    /// se tapa y baja a ese punto.
    static func partBounds(votes: Votes, mesh: TriangleMesh, crop: CropVolume, millimetersPerUnit k: Double?, singlePass: Bool,
                           options: Options) -> (Extent?, CropVolume.Plane?) {
        let minSeen = max(options.minimumViews, votes.cameras / 4)
        let a = crop.axisP, d = simd_normalize(crop.axisD)
        var heights: [Double] = [], radii: [Double] = []
        for (i, p) in mesh.positions.enumerated() where Int(votes.seen[i]) >= minSeen && Double(votes.outside[i]) <= 0.25 * Double(votes.seen[i]) {
            let v = SIMD3<Double>(p) - a
            let h = simd_dot(v, d)
            heights.append(h)
            radii.append(simd_length(v - h * d))
        }
        guard heights.count >= 100, let k, k > 0 else { return (nil, nil) }
        heights.sort(); radii.sort()
        func pct(_ x: [Double], _ q: Double) -> Double { x[min(x.count - 1, Int(Double(x.count - 1) * q))] }
        let margin = 3 / k
        let extent = Extent(bottom: pct(heights, 0.002) - margin, top: pct(heights, 0.998) + margin, radius: pct(radii, 0.998) + margin)
        guard singlePass else { return (extent, nil) }
        let cut = 0.6 / k, lowest = pct(heights, 0.005)
        if !crop.planes.isEmpty {
            // Mesa de ARKit (sin la hoja, que es precisa): si las fotos ven pieza por debajo de ella, ARKit la puso alta y
            // el corte se comía el pie (un aerosol perdió 11 mm). Se baja al punto más bajo de la pieza, solo si es un error
            // como los de ARKit (≤ 25 mm): más abajo podría ser el reflejo de la pieza en una mesa brillante.
            guard let table = crop.planes.first(where: { $0.capsBase && $0.millimetersPerUnit == nil }),
                  abs(simd_dot(simd_normalize(table.n), d)) > 0.95 else { return (extent, nil) }
            let tableHeight = (table.offset - simd_dot(table.n, a)) / simd_dot(table.n, d)
            let below = heights.filter { $0 < tableHeight - 3 / k }.count
            guard Double(below) >= 0.02 * Double(heights.count), lowest > tableHeight - 25 / k else { return (extent, nil) }
        }
        let plane = CropVolume.Plane(pass: 1, normal: [d.x, d.y, d.z], offset: simd_dot(d, a) + lowest + cut, capsBase: true,
                                     baseDrop: cut, millimetersPerUnit: k)
        return (extent, plane)
    }

    /// Máscara rebajada y engordada, en memoria: 255 = pieza.
    struct Raster {
        var width: Int
        var height: Int
        var values: [UInt8]

        init(width: Int, height: Int, values: [UInt8]) {
            self.width = width
            self.height = height
            self.values = values
        }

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
