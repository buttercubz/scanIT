import Foundation
import ScanCore
import simd

/// Las cámaras recolocadas para que el modelo exacto encaje con el contorno de la pieza en cada foto
/// (`exports/camera_refine.json`).
///
/// RealityKit deja cada cámara a un milímetro o más de su sitio, y con las cámaras fijas un modelo exacto no puede encajar
/// mejor que eso. Al ajustarlas junto con el modelo quedan bien de verdad: en el soplador de prueba, sin usar la hoja en el
/// ajuste, sus esquinas pasaron de 1,50 a 0,96 mm y la coincidencia con el TrueDepth del 82 al 99 %.
/// Solo vale con un modelo exacto: contra la malla escaneada las cámaras heredan sus abolladuras (la coincidencia con el
/// TrueDepth bajaba del 82 al 66 %), y la malla ya es coherente con las cámaras originales. Por eso todo lo que trabaja con
/// el escaneo usa las poses de RealityKit, que nunca se tocan.
public struct CameraRefinement: Codable, Sendable, Equatable {
    /// Movimiento rígido en el sistema del modelo: x → R·x + t.
    public struct Move: Codable, Sendable, Equatable {
        public var rotation: [Double]
        public var translation: [Double]
        public var lens: PhotoFit.Lens?
        public var quaternion: simd_quatd { simd_quatd(ix: rotation[0], iy: rotation[1], iz: rotation[2], r: rotation[3]) }
        public func apply(_ p: SIMD3<Double>) -> SIMD3<Double> { quaternion.act(p) + SIMD3(translation[0], translation[1], translation[2]) }
    }

    /// Huella de las poses a las que corresponde.
    public var poses: String
    public var moves: [Int: Move]
    /// Lo mismo con la hoja: sin él, cada ajuste empezaba con la hoja fuera de sitio y tiraba de las cámaras.
    public var sheet: Move?
    /// Error medio contorno–pieza antes y después (mm).
    public var medianBefore: Double
    public var medianAfter: Double
    /// Error de las esquinas de la hoja, antes y después (mm).
    public var sheetBefore: Double?
    public var sheetAfter: Double?
    public var date: Date

    public static func url(_ folder: SessionFolder) -> URL { folder.exportsDirectory.appending(path: "camera_refine.json") }

    /// Fecha del archivo (para cachés).
    public static func stamp(_ folder: SessionFolder) -> String {
        let date = (try? url(folder).resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        return date.map { String($0.timeIntervalSince1970) } ?? "-"
    }

    static func digest(_ poses: PoseFile) -> String {
        var hash: UInt64 = 1469598103934665603
        func mix(_ v: UInt64) { hash = (hash ^ v) &* 1099511628211 }
        for e in poses.entries.sorted(by: { $0.id < $1.id }) {
            mix(UInt64(bitPattern: Int64(e.id)))
            for v in [e.pose.translation.x, e.pose.translation.y, e.pose.translation.z] { mix(UInt64(v.bitPattern)) }
        }
        return String(hash, radix: 16)
    }

    /// `nil` si no hay o es de otra reconstrucción.
    public static func load(_ folder: SessionFolder, poses: PoseFile) -> CameraRefinement? {
        guard let data = try? Data(contentsOf: url(folder)), let r = try? ScanJSON.decoder().decode(CameraRefinement.self, from: data),
              r.poses == digest(poses), r.moves.values.allSatisfy({ $0.rotation.count == 4 && $0.translation.count == 3 }) else { return nil }
        return r
    }

    public func save(_ folder: SessionFolder) throws { try ScanJSON.encoder().encode(self).write(to: Self.url(folder), options: .atomic) }

    /// Del sistema del STL (mm) al del modelo.
    static func toModel(_ m: PhotoFit.Move, _ frame: PartFrame) -> Move {
        let q = simd_normalize(frame.rotation.inverse * m.rotation * frame.rotation)
        let t = frame.inverse(m.rotation.act(frame.apply(SIMD3<Double>.zero)) + m.translation)
        return Move(rotation: [q.imag.x, q.imag.y, q.imag.z, q.real], translation: [t.x, t.y, t.z], lens: m.lens)
    }

    // MARK: - Datos para ajustar a las fotos

    /// Datos de la sesión para cualquier ajuste a las fotos, en el sistema de `frame`.
    struct Setup {
        var manifest: SessionManifest
        var poses: PoseFile
        var cameras: [PartCamera]
        var contours: [PhotoContour]
        var sheet: PhotoFit.Sheet?
    }

    /// - Parameter original: las cámaras tal como las dejó RealityKit, sin recolocar.
    static func setup(folder: SessionFolder, frame: PartFrame, original: Bool = true) throws -> Setup {
        let manifest = try folder.readManifest()
        guard let data = try? Data(contentsOf: folder.posesURL), let poses = try? ScanJSON.decoder().decode(PoseFile.self, from: data) else {
            throw ShapeError("faltan las poses de las cámaras (exports/poses.json): vuelve a procesar la pieza")
        }
        let (cameras, _) = Diagnostics.cameras(folder: folder, manifest: manifest, poses: poses, frame: frame, refined: !original)
        let contours = PhotoContour.load(folder: folder, manifest: manifest, indices: Set(cameras.map(\.shotIndex)))
        guard contours.count >= 4 else {
            throw ShapeError("solo \(contours.count) fotos tienen la pieza recortada: clean_remnants las genera")
        }
        return Setup(manifest: manifest, poses: poses, cameras: cameras, contours: contours, sheet: sheet(folder: folder, manifest: manifest, frame: frame))
    }

    /// Las esquinas de los códigos que ya se detectaron al calcular la escala.
    static func sheet(folder: SessionFolder, manifest: SessionManifest, frame: PartFrame) -> PhotoFit.Sheet? {
        guard let e = manifest.markerScale, e.sheetTranslationMillimeters.count == 3,
              let data = try? Data(contentsOf: MarkerFusion.cacheURL(folder)), let cache = try? JSONDecoder().decode(MarkerCache.self, from: data) else { return nil }
        let eligible = Set(MarkerFusion.eligibleShots(manifest).map(\.index)), corners = e.sheet.corners
        let sizes = Dictionary(manifest.shots.compactMap { s in s.imageSize.map { (s.index, $0) } }, uniquingKeysWith: { a, _ in a })
        let views = cache.frames.compactMap { f -> PhotoFit.SheetView? in
            guard eligible.contains(f.index), !f.sightings.isEmpty else { return nil }
            let scale = sizes[f.index].map { Double($0.width) / Double(f.width) } ?? 1
            let seen = f.sightings.flatMap { s -> [(sheet: SIMD2<Double>, pixel: SIMD2<Double>)] in
                guard let c = corners[s.id], s.corners.count == 4 else { return [] }
                return zip(c, s.corners).map { ($0, SIMD2($1[0], $1[1]) * scale) }
            }
            return seen.isEmpty ? nil : PhotoFit.SheetView(index: f.index, corners: seen)
        }
        // p_hoja = R·(1000·f·p_modelo) + t  →  STL
        let k = 1000 * e.factor, inverse = e.rotation.inverse
        let t = SIMD3(e.sheetTranslationMillimeters[0], e.sheetTranslationMillimeters[1], e.sheetTranslationMillimeters[2])
        let origin = frame.apply(inverse.act(-t) / k)
        return PhotoFit.Sheet(rotation: simd_normalize(frame.rotation * inverse), translation: origin, views: views)
    }

    /// Cuánto se aparta la hoja de donde la ven las cámaras (mm), ajustando solo la hoja: comprobación independiente.
    public static func sheetError(folder: SessionFolder, refined: Bool) throws -> Double? {
        let part = try PrintPart.load(folder: folder)
        let s = try setup(folder: folder, frame: part.frame, original: !refined)
        guard let field = MeshDistanceField(MeshRepair.repair(part.mesh).mesh, resolution: 60), s.sheet != nil else { return nil }
        var options = PhotoFit.Options()
        options.moveCameras = false
        options.startTolerance = 8
        return try PhotoFit.solve(contours: s.contours, cameras: s.cameras, sheet: s.sheet, options: options) { _ in RigidSurface(field) }.after.sheet
    }
}
