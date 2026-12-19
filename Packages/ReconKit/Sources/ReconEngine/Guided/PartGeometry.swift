import Foundation
import ScanCore
import simd

/// Malla de la pieza tal como la usan el STL y el diagnóstico: el OBJ reconstruido, recortado con el volumen de la
/// captura guiada (si existe y está activo) y con la vertical real de la mesa medida por ARKit.
public enum PartGeometry {
    public struct Loaded: @unchecked Sendable {
        /// Geometría para exportar y analizar (corte exacto y base tapada).
        public var mesh: TriangleMesh
        /// OBJ texturizado (recortado por triángulos enteros), si se pidió.
        public var textured: OBJModel?
        public var crop: CropVolume?
        public var cropReport: MeshCrop.Report?
        /// Vertical de la mesa en el sistema del modelo (pasada principal de la captura guiada).
        public var tableUp: SIMD3<Double>?
    }

    public static func load(folder: SessionFolder, includeTexturing: Bool = false, applyCrop: Bool = true) throws -> Loaded {
        guard let objURL = ReconOutputs.objURL(for: folder) else { throw ReconError.missingModel }
        let obj = try OBJReader.read(url: objURL, includeTexturing: includeTexturing)
        let manifest = try? folder.readManifest()
        let alignment = ARKitAlignmentFile.load(folder)
        let primary = manifest?.guided?.passes.first { !$0.flipped } ?? manifest?.guided?.passes.first
        let tableUp = primary.flatMap { alignment?.alignment(pass: $0.id)?.upInModel }

        var loaded = Loaded(mesh: obj.mesh, textured: includeTexturing ? obj : nil, crop: nil, cropReport: nil, tableUp: tableUp)
        guard applyCrop, let crop = currentCrop(folder: folder, manifest: manifest, alignment: alignment, rawMesh: obj.mesh),
              crop.enabled else {
            return loaded
        }
        // Restos de hoja pegados a la pieza que caen fuera de su silueta en las fotos (si se calcularon para esta malla).
        let carved = SilhouetteCarve.load(folder).flatMap { $0.matches(obj.mesh) ? $0.removalMask(count: obj.mesh.positions.count) : nil }
        let (mesh, report) = MeshCrop.apply(crop, to: obj.mesh, carved: carved)
        // Un recorte que se lleva casi todo es un volumen mal medido: mejor la malla entera que una pieza mutilada.
        guard report.trianglesAfter >= max(100, report.trianglesBefore / 20) else { return loaded }
        loaded.mesh = mesh
        loaded.crop = crop
        loaded.cropReport = report
        if includeTexturing { loaded.textured = MeshCrop.applyTextured(crop, to: obj, carved: carved) }
        return loaded
    }

    /// El volumen guardado en `exports/crop.json` si corresponde a la reconstrucción actual; si no, uno nuevo a partir
    /// de la captura guiada y la alineación (conservando si el usuario lo desactivó).
    public static func currentCrop(folder: SessionFolder, manifest: SessionManifest?, alignment: ARKitAlignmentFile?,
                                   rawMesh: TriangleMesh? = nil) -> CropVolume? {
        let saved = CropVolume.load(folder)
        let paper = manifest?.markerScale == nil ? nil : SurfaceBias.measure(folder: folder, rawMesh: rawMesh)
        var made: CropVolume?
        if let guided = manifest?.guided, let alignment {
            made = CropVolume.make(guided: guided, alignments: alignment, sheet: manifest?.markerScale, paper: paper)
        } else if manifest?.guided == nil, let manifest, let sheet = manifest.markerScale,
                  let mesh = rawMesh ?? ReconOutputs.objURL(for: folder).flatMap({ try? OBJReader.read(url: $0).mesh }) {
            // Modo manual con la hoja: el plano de la hoja hace de mesa.
            made = CropVolume.make(sheet: sheet, mesh: mesh, paper: paper,
                                   multiPass: manifest.activeShots.contains { $0.ring == .flipped })
        }
        guard var fresh = made else { return nil }
        // Se rehace si cambió algo de lo que depende (alineación, hoja medida después…), no solo por fecha; el
        // interruptor del usuario se conserva.
        var crop = fresh
        if let saved, saved.hasSameGeometry(as: fresh) {
            crop = saved
        } else {
            fresh.enabled = saved?.enabled ?? true
            try? fresh.save(folder)
            crop = fresh
        }
        // Con la malla a mano: agrandado hasta donde llega la pieza en las fotos (si el iPhone la estimó corta o la supuso).
        if let rawMesh, let carve = SilhouetteCarve.load(folder), carve.matches(rawMesh) {
            crop = crop.extended(extent: carve.extent, basePlane: carve.basePlane)
        }
        return crop
    }

    /// Activa o desactiva el recorte de una sesión (se recuerda en `exports/crop.json`).
    public static func setCropEnabled(_ enabled: Bool, folder: SessionFolder) throws {
        let manifest = try? folder.readManifest()
        guard var crop = currentCrop(folder: folder, manifest: manifest, alignment: ARKitAlignmentFile.load(folder)) else { return }
        crop.enabled = enabled
        try crop.save(folder)
    }
}
