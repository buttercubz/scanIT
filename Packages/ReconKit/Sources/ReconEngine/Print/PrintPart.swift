import Foundation
import ScanCore

/// La pieza de una sesión lista para imprimir: la misma malla que el STL exportado (recortada, a escala, en mm,
/// Z arriba, centrada y apoyada en la cama). Es el punto de partida de `PrintAdjust`, `PrintEstimate` y
/// `ThreeMFWriter`, para que el 3MF y el STL salgan siempre idénticos.
public enum PrintPart {
    public struct Loaded: Sendable {
        /// Malla en mm en el sistema del STL.
        public var mesh: TriangleMesh
        /// Transformación modelo → mm usada (escala, orientación y apoyo).
        public var frame: PartFrame
        /// Nombre del escaneo (para el objeto del 3MF y la cabecera del STL).
        public var name: String
        /// Recorte con el volumen de la captura guiada, si se aplicó.
        public var cropReport: MeshCrop.Report?
    }

    /// Carga la pieza en mm. Los parámetros son los de `STLExport.export`, que usa esta misma función.
    public static func load(folder: SessionFolder, factorOverride: Double? = nil, alignToSheet: Bool? = nil,
                            convertYUpToZUp: Bool = true, placeOnBed: Bool = true) throws -> Loaded {
        let manifest = try folder.readManifest()
        // Recortada con el volumen de la captura guiada (mesa, suelo y restos fuera) y orientada con la mesa real.
        let part = try PartGeometry.load(folder: folder)
        // Mismo sistema que el diagnóstico (`PartFrame`): mm, Z arriba, apoyada en la cama.
        let frame = PartFrame.make(manifest: manifest, mesh: part.mesh, factorOverride: factorOverride, alignToSheet: alignToSheet,
                                   convertYUpToZUp: convertYUpToZUp, placeOnBed: placeOnBed, tableUp: part.tableUp)
        return Loaded(mesh: frame.transform(part.mesh), frame: frame, name: manifest.name, cropReport: part.cropReport)
    }

    /// Ruta por defecto del 3MF, junto al STL (`exports/part_scaled_mm.3mf`).
    public static func threeMFURL(for folder: SessionFolder) -> URL {
        folder.scaledSTLURL.deletingPathExtension().appendingPathExtension("3mf")
    }

    /// Atajo de la interfaz: carga, ajusta para imprimir y escribe el 3MF (por defecto en `threeMFURL(for:)`).
    /// - Parameter bedCenter: ver `ThreeMFWriter.write(mesh:name:to:bedCenter:)`.
    @discardableResult
    public static func export3MF(folder: SessionFolder, adjust: PrintAdjust.Options = .none, factorOverride: Double? = nil,
                                 bedCenter: SIMD2<Double>? = nil, to destination: URL? = nil) throws -> ThreeMFWriter.Summary {
        let part = try prepare(folder: folder, factorOverride: factorOverride).part
        let mesh = adjust.isIdentity ? part.mesh : PrintAdjust.apply(part.mesh, options: adjust)
        return try ThreeMFWriter.write(mesh: mesh, name: part.name, to: destination ?? threeMFURL(for: folder), bedCenter: bedCenter)
    }
}
