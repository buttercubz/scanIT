import Foundation
import ScanCore

/// Locates the outputs of a reconstruction.
public enum ReconOutputs {
    public static func objURL(in exports: URL) -> URL? {
        let dir = exports.appending(path: "obj", directoryHint: .isDirectory)
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return files.first { $0.pathExtension.lowercased() == "obj" }
    }

    public static func objURL(for folder: SessionFolder) -> URL? { objURL(in: folder.exportsDirectory) }
}

/// LiDAR ↔ mesh fusion: automatic metric scale and residual error (see `DepthScaleEstimator`).
public enum DepthFusion {
    public struct Report: Sendable {
        public var result: DepthScaleEstimator.Result
        public var shotsWithDepth: Int
        public var shotsWithPose: Int
    }

    /// Estimates the LiDAR scale of a reconstruction (mesh + poses) without touching `session.json`.
    /// - Parameter maxShots: if there are more shots with depth, a spread sample is used (live preview).
    public static func estimate(folder: SessionFolder, manifest: SessionManifest, objURL: URL, posesURL: URL,
                                options: DepthScaleEstimator.Options = .init(), maxShots: Int? = nil,
                                include: ((ShotRecord) -> Bool)? = nil) throws -> Report {
        guard let poseData = try? Data(contentsOf: posesURL) else { throw ReconError.missingPoses }
        let poses = try ScanJSON.decoder().decode(PoseFile.self, from: poseData).posesByID
        let mesh = RayMesh(mesh: try OBJReader.read(url: objURL).mesh)

        // By default, the depth in meters (LiDAR or TrueDepth) of each shot.
        let depthShots = manifest.shots.filter { !$0.excluded && $0.depthFile != nil && (include?($0) ?? manifest.hasMetricDepth($0)) }
        var usable = depthShots.filter { poses[$0.index] != nil && $0.intrinsics != nil }
        if let maxShots, usable.count > maxShots {
            let step = Double(usable.count) / Double(maxShots)
            usable = (0..<maxShots).map { usable[Int(Double($0) * step)] }
        }
        var observations: [DepthObservation] = []
        // TrueDepth may come as disparity (1/m) even though it says depth: it is decided by looking at the part in each
        // shot.
        let trueDepth = usable.contains { $0.depthSource == .truedepth }
            ? DepthEncodingCheck.trueDepthEncoding(folder: folder, manifest: manifest).encoding : .meters
        for shot in usable {
            // An unreadable depth map is skipped; it does not invalidate the scale of the others.
            guard let pose = poses[shot.index], let k = shot.intrinsics, let file = shot.depthFile, let url = try? folder.resolve(file),
                  let (values, w, h) = try? AuxiliaryImageIO.readDepthMeters(
                    from: url, encoding: DepthEncodingCheck.encoding(of: shot, trueDepth: trueDepth)) else { continue }
            observations.append(DepthObservation(shotIndex: shot.index, pose: pose, intrinsics: k, depth: values, width: w, height: h))
        }
        let result = try DepthScaleEstimator.estimate(mesh: mesh, observations: observations, options: options)
        return Report(result: result, shotsWithDepth: depthShots.count, shotsWithPose: observations.count)
    }

    /// Scale from the dual camera's stereo depth (iPhone without LiDAR), only with the shots the camera reported as metric.
    /// Saved separately (`stereoScale`) as a check: it does not change the current scale. Returns the report or why it
    /// could not be done.
    public static func estimateStereoAndStore(folder: SessionFolder) throws -> (report: Report?, note: String) {
        let manifest = try folder.readManifest()
        guard manifest.hasStereoDepth, let objURL = ReconOutputs.objURL(for: folder) else { return (nil, "no stereo depth") }
        func stereo(_ s: ShotRecord) -> Bool { manifest.depthSource(of: s) == .stereo && s.depthAccuracy == "absolute" }
        let metric = manifest.shots.filter { stereo($0) && !$0.excluded }
        guard metric.count >= 3 else {
            return (nil, "the dual camera gave relative depth (no scale) in \(manifest.shots.filter { manifest.depthSource(of: $0) == .stereo }.count) photos: not usable for checking the scale")
        }
        let report = try estimate(folder: folder, manifest: manifest, objURL: objURL, posesURL: folder.posesURL, include: stereo)
        try folder.updateManifest { $0.stereoScale = report.result.estimate }
        let e = report.result.estimate
        var note = String(format: "stereo ×%.5f (spread %.1f%%, %d photos)", e.factor, e.relativeMAD * 100, e.shotsUsed)
        let current = manifest.effectiveScale
        if current.source != .none, current.factor > 0 {
            note += String(format: " · differs %+.1f%% from the current scale", (e.factor / current.factor - 1) * 100)
        }
        return (report, note)
    }

    /// Reads the session's poses, mesh and depth maps, estimates the scale and saves it in `session.json`.
    @discardableResult
    public static func estimateAndStore(folder: SessionFolder, options: DepthScaleEstimator.Options = .init()) throws -> Report {
        let manifest = try folder.readManifest()
        guard let objURL = ReconOutputs.objURL(for: folder) else { throw ReconError.missingModel }
        let report = try estimate(folder: folder, manifest: manifest, objURL: objURL, posesURL: folder.posesURL, options: options)
        // Only this field is touched: the manifest may have changed during the computation.
        try folder.updateManifest { $0.depthScale = report.result.estimate }
        return report
    }
}

/// Reconstructed OBJ → `part_scaled_mm.stl` with the current scale (sheet, LiDAR or calipers).
public enum STLExport {
    public struct Report: Sendable {
        public var url: URL
        public var summary: STLWriter.Summary
        public var factor: Double
        public var source: ScaleSource
        /// The part was oriented with the sheet plane: it rests on the bed as it did during the capture.
        public var alignedToSheet: Bool
        /// Oriented with the table vertical that ARKit measured (guided capture).
        public var alignedToTable: Bool
        /// Crop with the guided capture volume, if it was applied.
        public var crop: MeshCrop.Report?
        /// What was done for printing (repair, compensate, dimensions, straighten).
        public var prep: PrintPrepReport
        /// The written mesh (mm), so as not to load it again.
        public var mesh: TriangleMesh
    }

    /// - Parameter alignToSheet: `nil` = automatic (align if there is a sheet scale). If not aligned, it goes from Y up
    ///   (RealityKit) to Z up (slicers).
    @discardableResult
    public static func export(folder: SessionFolder, factorOverride: Double? = nil, alignToSheet: Bool? = nil,
                              convertYUpToZUp: Bool = true, placeOnBed: Bool = true,
                              to destination: URL? = nil) throws -> Report {
        // Same mesh in mm as the 3MF (`PrintPart`): cropped, to scale, Z up, resting on the bed and prepared for printing
        // as the session says (repaired, compensated, fitted to the dimensions…).
        let prepared = try PrintPart.prepare(folder: folder, factorOverride: factorOverride, alignToSheet: alignToSheet,
                                             convertYUpToZUp: convertYUpToZUp, placeOnBed: placeOnBed)
        let part = prepared.part
        let frame = part.frame
        if destination == nil {
            try? ScanJSON.encoder().encode(prepared.report).write(to: PrintPrepReport.url(for: folder), options: .atomic)
        }
        var options = STLWriter.Options(scale: 1, convertYUpToZUp: false, placeOnBed: false)
        options.header = "scanIT \(part.name) scale=\(String(format: "%.5f", frame.factor)) (\(frame.source.rawValue)) mm"
            + (frame.alignedToSheet ? " sheet" : frame.alignedToTable ? " table" : "") + (part.cropReport != nil ? " cropped" : "")
        let url = destination ?? folder.scaledSTLURL
        let summary = try STLWriter.writeBinary(mesh: part.mesh, to: url, options: options)
        return Report(url: url, summary: summary, factor: frame.factor, source: frame.source, alignedToSheet: frame.alignedToSheet,
                      alignedToTable: frame.alignedToTable, crop: part.cropReport, prep: prepared.report, mesh: part.mesh)
    }
}
