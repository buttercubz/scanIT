import Foundation
import ScanCore

/// Localiza las salidas de una reconstrucción.
public enum ReconOutputs {
    public static func objURL(in exports: URL) -> URL? {
        let dir = exports.appending(path: "obj", directoryHint: .isDirectory)
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return files.first { $0.pathExtension.lowercased() == "obj" }
    }

    public static func objURL(for folder: SessionFolder) -> URL? { objURL(in: folder.exportsDirectory) }
}

/// Fusión LiDAR ↔ malla: escala métrica automática y error residual (ver `DepthScaleEstimator`).
public enum DepthFusion {
    public struct Report: Sendable {
        public var result: DepthScaleEstimator.Result
        public var shotsWithDepth: Int
        public var shotsWithPose: Int
    }

    /// Estima la escala LiDAR de una reconstrucción (malla + poses) sin tocar `session.json`.
    /// - Parameter maxShots: si hay más tomas con profundidad, se usa una muestra repartida (vista previa en vivo).
    public static func estimate(folder: SessionFolder, manifest: SessionManifest, objURL: URL, posesURL: URL,
                                options: DepthScaleEstimator.Options = .init(), maxShots: Int? = nil,
                                include: ((ShotRecord) -> Bool)? = nil) throws -> Report {
        guard let poseData = try? Data(contentsOf: posesURL) else { throw ReconError.missingPoses }
        let poses = try ScanJSON.decoder().decode(PoseFile.self, from: poseData).posesByID
        let mesh = RayMesh(mesh: try OBJReader.read(url: objURL).mesh)

        // Por defecto, la profundidad en metros (LiDAR o TrueDepth) de cada toma.
        let depthShots = manifest.shots.filter { !$0.excluded && $0.depthFile != nil && (include?($0) ?? manifest.hasMetricDepth($0)) }
        var usable = depthShots.filter { poses[$0.index] != nil && $0.intrinsics != nil }
        if let maxShots, usable.count > maxShots {
            let step = Double(usable.count) / Double(maxShots)
            usable = (0..<maxShots).map { usable[Int(Double($0) * step)] }
        }
        var observations: [DepthObservation] = []
        // La TrueDepth puede venir en disparidad (1/m) aunque diga profundidad: se decide mirando la pieza en cada toma.
        let trueDepth = usable.contains { $0.depthSource == .truedepth }
            ? DepthEncodingCheck.trueDepthEncoding(folder: folder, manifest: manifest).encoding : .meters
        for shot in usable {
            // Un mapa de profundidad ilegible se salta; no invalida la escala de los demás.
            guard let pose = poses[shot.index], let k = shot.intrinsics, let file = shot.depthFile, let url = try? folder.resolve(file),
                  let (values, w, h) = try? AuxiliaryImageIO.readDepthMeters(
                    from: url, encoding: DepthEncodingCheck.encoding(of: shot, trueDepth: trueDepth)) else { continue }
            observations.append(DepthObservation(shotIndex: shot.index, pose: pose, intrinsics: k, depth: values, width: w, height: h))
        }
        let result = try DepthScaleEstimator.estimate(mesh: mesh, observations: observations, options: options)
        return Report(result: result, shotsWithDepth: depthShots.count, shotsWithPose: observations.count)
    }

    /// Escala con la profundidad estéreo de la cámara doble (iPhone sin LiDAR), solo con las tomas que la cámara dio
    /// como métricas. Se guarda aparte (`stereoScale`) como comprobación: no cambia la escala vigente. Devuelve el informe
    /// o por qué no se pudo.
    public static func estimateStereoAndStore(folder: SessionFolder) throws -> (report: Report?, note: String) {
        let manifest = try folder.readManifest()
        guard manifest.hasStereoDepth, let objURL = ReconOutputs.objURL(for: folder) else { return (nil, "sin profundidad estéreo") }
        func stereo(_ s: ShotRecord) -> Bool { manifest.depthSource(of: s) == .stereo && s.depthAccuracy == "absolute" }
        let metric = manifest.shots.filter { stereo($0) && !$0.excluded }
        guard metric.count >= 3 else {
            return (nil, "la cámara doble dio profundidad relativa (sin escala) en \(manifest.shots.filter { manifest.depthSource(of: $0) == .stereo }.count) fotos: no sirve para comprobar la escala")
        }
        let report = try estimate(folder: folder, manifest: manifest, objURL: objURL, posesURL: folder.posesURL, include: stereo)
        try folder.updateManifest { $0.stereoScale = report.result.estimate }
        let e = report.result.estimate
        var note = String(format: "estéreo ×%.5f (dispersión %.1f %%, %d fotos)", e.factor, e.relativeMAD * 100, e.shotsUsed)
        let current = manifest.effectiveScale
        if current.source != .none, current.factor > 0 {
            note += String(format: " · difiere %+.1f %% de la escala vigente", (e.factor / current.factor - 1) * 100)
        }
        return (report, note)
    }

    /// Lee poses, malla y mapas de profundidad de la sesión, estima la escala y la guarda en `session.json`.
    @discardableResult
    public static func estimateAndStore(folder: SessionFolder, options: DepthScaleEstimator.Options = .init()) throws -> Report {
        let manifest = try folder.readManifest()
        guard let objURL = ReconOutputs.objURL(for: folder) else { throw ReconError.missingModel }
        let report = try estimate(folder: folder, manifest: manifest, objURL: objURL, posesURL: folder.posesURL, options: options)
        // Solo se toca este campo: el manifest pudo cambiar durante el cálculo.
        try folder.updateManifest { $0.depthScale = report.result.estimate }
        return report
    }
}

/// OBJ reconstruido → `part_scaled_mm.stl` con la escala vigente (hoja, LiDAR o calibre).
public enum STLExport {
    public struct Report: Sendable {
        public var url: URL
        public var summary: STLWriter.Summary
        public var factor: Double
        public var source: ScaleSource
        /// La pieza se orientó con el plano de la hoja: queda apoyada en la cama como estaba durante la captura.
        public var alignedToSheet: Bool
        /// Orientada con la vertical de la mesa que midió ARKit (captura guiada).
        public var alignedToTable: Bool
        /// Recorte con el volumen de la captura guiada, si se aplicó.
        public var crop: MeshCrop.Report?
        /// Lo que se hizo para imprimir (reparar, compensar, cotas, enderezar).
        public var prep: PrintPrepReport
        /// La malla escrita (mm), para no volver a cargarla.
        public var mesh: TriangleMesh
    }

    /// - Parameter alignToSheet: `nil` = automático (alinear si hay escala por hoja). Si no se alinea,
    ///   se pasa de Y arriba (RealityKit) a Z arriba (slicers).
    @discardableResult
    public static func export(folder: SessionFolder, factorOverride: Double? = nil, alignToSheet: Bool? = nil,
                              convertYUpToZUp: Bool = true, placeOnBed: Bool = true,
                              to destination: URL? = nil) throws -> Report {
        // Misma malla en mm que el 3MF (`PrintPart`): recortada, a escala, Z arriba, apoyada en la cama y preparada para
        // imprimir como diga la sesión (reparada, compensada, ajustada a las cotas…).
        let prepared = try PrintPart.prepare(folder: folder, factorOverride: factorOverride, alignToSheet: alignToSheet,
                                             convertYUpToZUp: convertYUpToZUp, placeOnBed: placeOnBed)
        let part = prepared.part
        let frame = part.frame
        if destination == nil {
            try? ScanJSON.encoder().encode(prepared.report).write(to: PrintPrepReport.url(for: folder), options: .atomic)
        }
        var options = STLWriter.Options(scale: 1, convertYUpToZUp: false, placeOnBed: false)
        options.header = "scanIT \(part.name) escala=\(String(format: "%.5f", frame.factor)) (\(frame.source.rawValue)) mm"
            + (frame.alignedToSheet ? " hoja" : frame.alignedToTable ? " mesa" : "") + (part.cropReport != nil ? " recortada" : "")
        let url = destination ?? folder.scaledSTLURL
        let summary = try STLWriter.writeBinary(mesh: part.mesh, to: url, options: options)
        return Report(url: url, summary: summary, factor: frame.factor, source: frame.source, alignedToSheet: frame.alignedToSheet,
                      alignedToTable: frame.alignedToTable, crop: part.cropReport, prep: prepared.report, mesh: part.mesh)
    }
}
