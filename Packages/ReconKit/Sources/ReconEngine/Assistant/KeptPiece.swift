import Foundation
import ScanCore
import simd

/// Processing again does not wipe out what the AI did (or what was fixed by hand).
///
/// The new reconstruction replaces the mesh, and with it went the touch-ups, the cleanup and the meshes made outside. Right
/// before replacing it, the part as it is becomes one more version (`ExactModel`), which repositions itself on the new
/// reconstruction and is the one that keeps being printed. The new scan is one click away: it is one more change, with a
/// way back.
extension AssistantEditLog {
    /// Tools they are recorded with in the timeline.
    public static let reprocessed = "reprocess", newScan = "new_scan"

    // MARK: - Is there anything to lose?

    /// When the current reconstruction finished. The date of `auto.json` will not do: it is rewritten for other reasons
    /// (scale, STL).
    static func reconstructedAt(_ folder: SessionFolder) -> Date? {
        if let data = try? Data(contentsOf: folder.exportsDirectory.appending(path: "bench.json")),
           let bench = try? ScanJSON.decoder().decode(BenchRecord.self, from: data) { return bench.startedAt.addingTimeInterval(bench.wallSeconds) }
        return AutoPipeline.loadReport(folder)?.finishedAt
    }

    /// The mesh was swapped for another after reconstructing it (made outside the app).
    public static func meshWasReplaced(_ folder: SessionFolder) -> Bool {
        guard let made = reconstructedAt(folder), let url = ReconOutputs.objURL(for: folder),
              let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date else { return false }
        return modified > made.addingTimeInterval(60)
    }

    /// The part that gets printed is not just the scan with its automatic settings: processing again would change what was
    /// done.
    public static func hasOwnShape(_ folder: SessionFolder) -> Bool {
        let prep = (try? folder.readManifest())?.printPrep
        if prep?.exactModel != nil || prep?.meshEdits.isEmpty == false || meshWasReplaced(folder) { return true }
        // Remnant cleanup is stored separately. What predates switching to the new scan no longer counts.
        let edits = load(folder), start = edits.lastIndex { !$0.undone && $0.tool == newScan }.map { $0 + 1 } ?? 0
        return edits[start...].contains { !$0.undone && $0.touchedSilhouette }
    }

    // MARK: - Keeping it

    /// Called with the new reconstruction ready and the old one still in place. Returns what has to be told, or `nil` if
    /// there was nothing to keep. If it throws an error, the mesh must not be replaced.
    static func keepPiece(_ folder: SessionFolder) throws -> String? {
        guard ReconOutputs.objURL(for: folder) != nil, hasOwnShape(folder) else { return nil }
        // A mesh made outside is the only thing the app cannot remake: it is also saved as is, with its texture.
        let outside = meshWasReplaced(folder)
        let copy = outside ? try backUpMesh(folder) : nil
        let old = try folder.readManifest().printPrep ?? PrintPrep()
        do {
            let prepared = try PrintPart.prepare(folder: folder)
            var prep = old
            if prepared.report.exactModel == nil || !old.meshEdits.isEmpty {
                keepBefore(folder) // the timeline may not have the shape of an outside mesh yet
                var shape = try current(folder, prepared: prepared)
                if let copy { shape.colors = "replaced/" + copy.lastPathComponent }
                prep = printing(try saveVersion(shape, mesh: prepared.part.mesh, folder: folder), from: old)
            }
            let snapshot = try snapshot(folder: folder).0
            var edit = AssistantEdit(id: nextID(folder), date: Date(), tool: reprocessed, title: "Processed again and the part was kept",
                                     reason: "The reconstruction is new; the previous part (\(prep.exactModel ?? "")) is still the one printed, in its place.",
                                     previousPrep: prep, previousCropEnabled: nil, previousSilhouette: nil, touchedSilhouette: false,
                                     before: snapshot, after: snapshot, undone: false)
            edit.author = "ReconStudio"
            let again = old.exactModel.flatMap { ExactModel.load(folder, id: $0) }?.kept == true
            if !outside { edit.scanPrep = again ? scanPrep(folder) : settings(of: old) }
            try folder.updateManifest { $0.printPrep = prep }
            try append(edit, folder: folder)
            return "The part that was already made is kept (version \(prep.exactModel ?? "")): it is repositioned on the new reconstruction"
        } catch {
            // Without poses it cannot be repositioned (very old reconstructions): at least, keep it from disappearing.
            if !outside { try backUpMesh(folder) }
            return "The part that was already made could not be repositioned on the new reconstruction (\(error.localizedDescription)); it is saved in exports/replaced"
        }
    }

    /// The print settings for a part kept as is: it already includes the compensation, the dimensions, the straightening
    /// and the touch-ups, and applying them again deformed it.
    private static func printing(_ version: String, from prep: PrintPrep) -> PrintPrep {
        var p = prep
        (p.exactModel, p.meshEdits, p.surface, p.fitToDimensions, p.straighten) = (version, [], .off, false, false)
        return p
    }

    /// The settings that are valid for any scan.
    private static func settings(of prep: PrintPrep) -> PrintPrep {
        var p = prep
        (p.exactModel, p.meshEdits) = (nil, [])
        return p
    }

    static func nextID(_ folder: SessionFolder) -> String { "E\(load(folder).count + 1)" }

    /// The part that is printed now, with its position relative to the cameras.
    static func current(_ folder: SessionFolder, prepared: PrintPart.Prepared) throws -> ExactModel {
        guard let data = try? Data(contentsOf: folder.posesURL), let poses = try? ScanJSON.decoder().decode(PoseFile.self, from: data) else {
            throw ReconError.missingPoses
        }
        var frame = prepared.part.frame
        frame.translation.z -= prepared.bedShift
        let n = ExactModel.numbers(frame)
        var shape = ExactModel(id: "", date: Date(), model: nil, importedFrom: nil, rotation: n.rotation, scale: frame.scale, translation: n.translation,
                               anchors: ModelWorkshop.anchors(poses), sigmas: [:], medianError: nil, scanError: nil, fittedAt: nil)
        shape.colors = prepared.report.exactModel.flatMap { ExactModel.load(folder, id: $0)?.colors }
        return shape
    }

    private static func saveVersion(_ shape: ExactModel, mesh: TriangleMesh, folder: SessionFolder) throws -> String {
        var version = shape
        (version.id, version.date, version.model, version.kept) = (ExactModel.nextID(folder), Date(), nil, true)
        try version.save(folder, mesh: mesh)
        return version.id
    }

    /// Copy of the mesh, the STL and the poses in `exports/replaced/`. They are clones: they take up almost no space on the
    /// Mac's disk.
    @discardableResult
    static func backUpMesh(_ folder: SessionFolder, date: Date = Date()) throws -> URL {
        let fm = FileManager.default, stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let copy = folder.exportsDirectory.appending(path: "replaced/\(stamp.string(from: date))", directoryHint: .isDirectory)
        try fm.createDirectory(at: copy, withIntermediateDirectories: true)
        for name in ["obj", "poses.json", folder.scaledSTLURL.lastPathComponent] {
            let from = folder.exportsDirectory.appending(path: name)
            if fm.fileExists(atPath: from.path) { try fm.copyItem(at: from, to: copy.appending(path: name)) }
        }
        return copy
    }

    /// The textured mesh a kept or imported version came from, in the current reconstruction's coordinate system.
    static func colors(of id: String?, folder: SessionFolder) -> OBJModel? {
        guard let id, let name = ExactModel.load(folder, id: id)?.colors, !name.contains("..") else { return nil }
        let copy = folder.exportsDirectory.appending(path: name, directoryHint: .isDirectory)
        func poses(_ url: URL) -> PoseFile? { (try? Data(contentsOf: url)).flatMap { try? ScanJSON.decoder().decode(PoseFile.self, from: $0) } }
        guard let files = try? FileManager.default.contentsOfDirectory(at: copy.appending(path: "obj"), includingPropertiesForKeys: nil),
              let url = files.first(where: { $0.pathExtension.lowercased() == "obj" }), var obj = try? OBJReader.read(url: url, includeTexturing: true), !obj.uvs.isEmpty,
              let move = ReconstructionMove(from: poses(copy.appending(path: "poses.json")), to: poses(folder.posesURL)) else { return nil }
        obj.mesh.positions = obj.mesh.positions.map { move(Vector3($0)).simdFloat }
        return obj
    }

    // MARK: - Switching to the new scan

    /// There is a scan newer than the part that gets printed.
    public static func newerScan(_ edits: [AssistantEdit]) -> Bool { edits.last { !$0.undone }?.tool == reprocessed }

    /// The settings the scan would be printed with as is (the ones it had before the part was kept, without its touch-ups).
    static func scanPrep(_ folder: SessionFolder) -> PrintPrep {
        load(folder).last { !$0.undone && $0.tool == reprocessed }?.scanPrep ?? PrintPrep()
    }

    /// Print the new reconstruction instead of the kept part. It is one more change: "Return here" brings it back.
    public static func useNewScan(_ folder: SessionFolder, author: String) throws {
        let old = try folder.readManifest().printPrep ?? PrintPrep()
        guard old.exactModel != nil else { return }
        let before = try snapshot(folder: folder).0, prep = scanPrep(folder)
        try folder.updateManifest { $0.printPrep = prep }
        do {
            var edit = AssistantEdit(id: nextID(folder), date: Date(), tool: newScan, title: "Use the new scan", reason: "", previousPrep: old,
                                     previousCropEnabled: nil, previousSilhouette: nil, touchedSilhouette: false, before: before,
                                     after: try snapshot(folder: folder).0, undone: false)
            edit.author = author
            try append(edit, folder: folder)
        } catch {
            try? folder.updateManifest { $0.printPrep = old }
            throw error
        }
    }

    // MARK: - Going back past a reprocessing

    /// The settings from back then, applied to the current mesh, do not give the part from back then: its saved shape is
    /// restored.
    static func restoreShape(of id: String, folder: SessionFolder) throws {
        let prep = try folder.readManifest().printPrep ?? PrintPrep()
        // An exact version without touch-ups already repositions itself.
        guard prep.exactModel == nil || !prep.meshEdits.isEmpty,
              let shape = ExactModel.load(folder, id: id, in: .history), let mesh = shape.mesh(folder, in: .history) else { return }
        let version = try saveVersion(shape, mesh: mesh, folder: folder)
        try folder.updateManifest { $0.printPrep = printing(version, from: prep) }
    }
}

// MARK: - From one reconstruction to another

/// The similarity transform that takes one reconstruction's coordinate system to another's, through the cameras they have
/// in common.
struct ReconstructionMove {
    var scale: Double, rotation: simd_quatd, translation: SIMD3<Double>

    init(scale: Double, rotation: simd_quatd, translation: SIMD3<Double>) {
        (self.scale, self.rotation, self.translation) = (scale, rotation, translation)
    }

    /// `nil` if there are not enough photos in common.
    init?(from old: PoseFile?, to new: PoseFile?) {
        guard let old, let new else { return nil }
        let probe = ExactModel(id: "", date: Date(), model: nil, importedFrom: nil, rotation: [0, 0, 0, 1], scale: 1, translation: [0, 0, 0],
                               anchors: ModelWorkshop.anchors(old), sigmas: [:], medianError: nil, scanError: nil, fittedAt: nil)
        do {
            guard let m = try probe.rebase(new) else { self.init(scale: 1, rotation: simd_quatd(ix: 0, iy: 0, iz: 0, r: 1), translation: .zero); return }
            self.init(scale: m.scale, rotation: m.rotation, translation: m.translation)
        } catch { return nil }
    }

    /// The saved scales refer to the previous mesh's coordinate system: they are no longer valid and are computed again.
    /// What was measured on the real part is still valid: its points are carried over to the new one. Returns what has to
    /// be told.
    static func carryMeasures(_ folder: SessionFolder, from old: PoseFile?, to new: PoseFile?) throws -> String? {
        let move = ReconstructionMove(from: old, to: new)
        try carryLog(folder, move: move)
        let m = try folder.readManifest(), measured = m.calibration != nil || m.knownDimensions.contains { !$0.anchors.isEmpty }
        guard measured || m.markerScale != nil || m.depthScale != nil || m.arkitScale != nil || m.stereoScale != nil else { return nil }
        try folder.updateManifest { m in
            (m.markerScale, m.depthScale, m.arkitScale, m.stereoScale) = (nil, nil, nil, nil)
            m.calibration = m.calibration.flatMap { c in move.map { $0(c) } }
            m.knownDimensions = carry(m.knownDimensions, move)
        }
        return "The new mesh has a different coordinate system: the sheet and the depth are computed again"
            + (!measured ? "" : move == nil ? "; the caliper measurement and the dimension points have to be redone (there are not enough photos in common)" : "; the caliper measurement and the dimensions have been carried over")
    }

    private static func carry(_ dims: [KnownDimension], _ move: ReconstructionMove?) -> [KnownDimension] {
        dims.map { d in
            var d = d
            d.anchors = move.map { m in d.anchors.map { m($0) } } ?? []
            return d
        }
    }

    /// What the timeline keeps for undoing was also in the previous mesh's coordinate system.
    private static func carryLog(_ folder: SessionFolder, move: ReconstructionMove?) throws {
        guard AssistantEditLog.load(folder).contains(where: { $0.previousScale?.calibration != nil || $0.previousDimensions?.isEmpty == false }) else { return }
        try SessionFolder.exclusively(folder.exportsDirectory) {
            var edits = AssistantEditLog.load(folder)
            for i in edits.indices {
                let calibration = edits[i].previousScale?.calibration
                edits[i].previousScale?.calibration = calibration.flatMap { c in move.map { $0(c) } }
                edits[i].previousDimensions = edits[i].previousDimensions.map { carry($0, move) }
            }
            try AssistantEditLog.save(edits, folder: folder)
        }
    }

    func callAsFunction(_ v: Vector3) -> Vector3 {
        let p = scale * rotation.act(SIMD3(v.x, v.y, v.z)) + translation
        return Vector3(x: p.x, y: p.y, z: p.z)
    }

    /// The real measurement that was given (with calipers, or by the AI with `set_scale`) between two points, on the new
    /// reconstruction.
    func callAsFunction(_ c: ScaleCalibration) -> ScaleCalibration {
        ScaleCalibration(pointA: self(c.pointA), pointB: self(c.pointB), measuredMillimeters: c.measuredMillimeters, factor: c.factor / scale, calibratedAt: c.calibratedAt)
    }
}
