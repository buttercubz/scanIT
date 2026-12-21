import Foundation
import ScanCore

/// A session's part ready to print: the same mesh as the exported STL (cropped, to scale, in mm, Z up, centered and resting
/// on the bed). It is the starting point for `PrintAdjust`, `PrintEstimate` and `ThreeMFWriter`, so that the 3MF and the
/// STL always come out identical.
public enum PrintPart {
    public struct Loaded: Sendable {
        /// Mesh in mm in the STL frame.
        public var mesh: TriangleMesh
        /// Model → mm transform used (scale, orientation and resting).
        public var frame: PartFrame
        /// Scan name (for the 3MF object and the STL header).
        public var name: String
        /// Crop with the guided capture volume, if it was applied.
        public var cropReport: MeshCrop.Report?
    }

    /// Loads the part in mm. The parameters are those of `STLExport.export`, which uses this same function.
    public static func load(folder: SessionFolder, factorOverride: Double? = nil, alignToSheet: Bool? = nil,
                            convertYUpToZUp: Bool = true, placeOnBed: Bool = true) throws -> Loaded {
        let manifest = try folder.readManifest()
        // Cropped with the guided capture volume (table, floor and remnants removed) and oriented with the real table.
        let part = try PartGeometry.load(folder: folder)
        // Same system as the diagnosis (`PartFrame`): mm, Z up, resting on the bed.
        let frame = PartFrame.make(manifest: manifest, mesh: part.mesh, factorOverride: factorOverride, alignToSheet: alignToSheet,
                                   convertYUpToZUp: convertYUpToZUp, placeOnBed: placeOnBed, tableUp: part.tableUp)
        return Loaded(mesh: frame.transform(part.mesh), frame: frame, name: manifest.name, cropReport: part.cropReport)
    }

    /// Default 3MF path, next to the STL (`exports/part_scaled_mm.3mf`).
    public static func threeMFURL(for folder: SessionFolder) -> URL {
        folder.scaledSTLURL.deletingPathExtension().appendingPathExtension("3mf")
    }

    /// Interface shortcut: loads, adjusts for printing and writes the 3MF (by default to `threeMFURL(for:)`).
    /// - Parameter bedCenter: see `ThreeMFWriter.write(mesh:name:to:bedCenter:)`.
    @discardableResult
    public static func export3MF(folder: SessionFolder, adjust: PrintAdjust.Options = .none, factorOverride: Double? = nil,
                                 bedCenter: SIMD2<Double>? = nil, to destination: URL? = nil) throws -> ThreeMFWriter.Summary {
        let part = try prepare(folder: folder, factorOverride: factorOverride).part
        let mesh = adjust.isIdentity ? part.mesh : PrintAdjust.apply(part.mesh, options: adjust)
        return try ThreeMFWriter.write(mesh: mesh, name: part.name, to: destination ?? threeMFURL(for: folder), bedCenter: bedCenter)
    }
}
