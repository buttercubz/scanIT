import Foundation
import ScanCore
import simd

/// Part mesh as used by the STL and the diagnosis: the reconstructed OBJ, cropped with the guided capture volume (if it
/// exists and is enabled) and with the table's real vertical measured by ARKit.
public enum PartGeometry {
    public struct Loaded: @unchecked Sendable {
        /// Geometry to export and analyze (exact cut and capped base).
        public var mesh: TriangleMesh
        /// Textured OBJ (cropped by whole triangles), if requested.
        public var textured: OBJModel?
        public var crop: CropVolume?
        public var cropReport: MeshCrop.Report?
        /// Vertical of the table in the model system (main pass of the guided capture).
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
        // Bits of sheet stuck to the part that fall outside its silhouette in the photos (if they were computed for this
        // mesh).
        let carved = SilhouetteCarve.load(folder).flatMap { $0.matches(obj.mesh) ? $0.removalMask(count: obj.mesh.positions.count) : nil }
        let (mesh, report) = MeshCrop.apply(crop, to: obj.mesh, carved: carved)
        // A crop that takes away almost everything is a badly measured volume: better the whole mesh than a mutilated part.
        guard report.trianglesAfter >= max(100, report.trianglesBefore / 20) else { return loaded }
        loaded.mesh = mesh
        loaded.crop = crop
        loaded.cropReport = report
        if includeTexturing { loaded.textured = MeshCrop.applyTextured(crop, to: obj, carved: carved) }
        return loaded
    }

    /// The volume saved in `exports/crop.json` if it corresponds to the current reconstruction; otherwise, a new one from
    /// the guided capture and the alignment (keeping whether the user disabled it).
    public static func currentCrop(folder: SessionFolder, manifest: SessionManifest?, alignment: ARKitAlignmentFile?,
                                   rawMesh: TriangleMesh? = nil) -> CropVolume? {
        let saved = CropVolume.load(folder)
        let paper = manifest?.markerScale == nil ? nil : SurfaceBias.measure(folder: folder, rawMesh: rawMesh)
        let underside = manifest.map { Underside.evidence(folder: folder, manifest: $0, alignment: alignment).isSeen } ?? false
        let raised = manifest?.raisedMillimeters ?? 0
        var made: CropVolume?
        if let guided = manifest?.guided, let alignment {
            made = CropVolume.make(guided: guided, alignments: alignment, sheet: manifest?.markerScale, paper: paper, underside: underside, raised: raised)
        } else if manifest?.guided == nil, let manifest, let sheet = manifest.markerScale,
                  let mesh = rawMesh ?? ReconOutputs.objURL(for: folder).flatMap({ try? OBJReader.read(url: $0).mesh }) {
            // Manual mode with the sheet: the sheet's plane acts as the table.
            made = CropVolume.make(sheet: sheet, mesh: mesh, paper: paper, multiPass: underside, raised: raised)
        }
        guard var fresh = made else { return nil }
        // It is redone if something it depends on changed (alignment, sheet measured later…), not only by date; the user's
        // switch is preserved.
        var crop = fresh
        if let saved, saved.hasSameGeometry(as: fresh) {
            crop = saved
        } else {
            fresh.enabled = saved?.enabled ?? true
            try? fresh.save(folder)
            crop = fresh
        }
        // With the mesh at hand: enlarged to as far as the part reaches in the photos (if the iPhone estimated it short or
        // assumed it).
        if let rawMesh, let carve = SilhouetteCarve.load(folder), carve.matches(rawMesh) {
            crop = crop.extended(extent: carve.extent, basePlane: carve.basePlane)
        }
        return crop
    }

    /// Enables or disables a session's crop (remembered in `exports/crop.json`).
    public static func setCropEnabled(_ enabled: Bool, folder: SessionFolder) throws {
        let manifest = try? folder.readManifest()
        guard var crop = currentCrop(folder: folder, manifest: manifest, alignment: ARKitAlignmentFile.load(folder)) else { return }
        crop.enabled = enabled
        try crop.save(folder)
    }
}
