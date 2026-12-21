import Foundation
import ScanCore
import simd

/// Volver a procesar no se lleva por delante lo que hizo la IA (ni lo corregido a mano).
///
/// La reconstrucción nueva sustituye a la malla, y con ella se iban los retoques, la limpieza y las mallas hechas fuera. Justo
/// antes de sustituirla, la pieza tal como está pasa a ser una versión más (`ExactModel`), que se recoloca sola sobre la
/// reconstrucción nueva y es la que se sigue imprimiendo. El escaneo nuevo queda a un clic: es un cambio más, con vuelta atrás.
extension AssistantEditLog {
    /// Herramientas con las que se apuntan en la línea de tiempo.
    public static let reprocessed = "reprocess", newScan = "new_scan"

    // MARK: - ¿Hay algo que perder?

    /// Cuándo terminó la reconstrucción de ahora. No vale la fecha de `auto.json`: se reescribe por otros motivos (escala, STL).
    static func reconstructedAt(_ folder: SessionFolder) -> Date? {
        if let data = try? Data(contentsOf: folder.exportsDirectory.appending(path: "bench.json")),
           let bench = try? ScanJSON.decoder().decode(BenchRecord.self, from: data) { return bench.startedAt.addingTimeInterval(bench.wallSeconds) }
        return AutoPipeline.loadReport(folder)?.finishedAt
    }

    /// La malla se cambió por otra después de reconstruirla (hecha fuera de la app).
    public static func meshWasReplaced(_ folder: SessionFolder) -> Bool {
        guard let made = reconstructedAt(folder), let url = ReconOutputs.objURL(for: folder),
              let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date else { return false }
        return modified > made.addingTimeInterval(60)
    }

    /// La pieza que se imprime no es solo el escaneo con sus ajustes automáticos: volver a procesar cambiaría lo hecho.
    public static func hasOwnShape(_ folder: SessionFolder) -> Bool {
        let prep = (try? folder.readManifest())?.printPrep
        if prep?.exactModel != nil || prep?.meshEdits.isEmpty == false || meshWasReplaced(folder) { return true }
        // La limpieza de restos se guarda aparte. Lo de antes de pasar al escaneo nuevo ya no cuenta.
        let edits = load(folder), start = edits.lastIndex { !$0.undone && $0.tool == newScan }.map { $0 + 1 } ?? 0
        return edits[start...].contains { !$0.undone && $0.touchedSilhouette }
    }

    // MARK: - Conservarla

    /// Se llama con la reconstrucción nueva lista y la de antes aún en su sitio. Devuelve lo que hay que contar, o `nil` si no
    /// había nada que conservar. Si lanza un error, no se debe sustituir la malla.
    static func keepPiece(_ folder: SessionFolder) throws -> String? {
        guard ReconOutputs.objURL(for: folder) != nil, hasOwnShape(folder) else { return nil }
        // Una malla hecha fuera es lo único que la app no sabe rehacer: se guarda también tal cual, con su textura.
        let outside = meshWasReplaced(folder)
        let copy = outside ? try backUpMesh(folder) : nil
        let old = try folder.readManifest().printPrep ?? PrintPrep()
        do {
            let prepared = try PrintPart.prepare(folder: folder)
            var prep = old
            if prepared.report.exactModel == nil || !old.meshEdits.isEmpty {
                keepBefore(folder) // la línea de tiempo puede no tener aún la forma de una malla hecha fuera
                var shape = try current(folder, prepared: prepared)
                shape.colors = copy.map { "replaced/" + $0.lastPathComponent }
                prep = printing(try saveVersion(shape, mesh: prepared.part.mesh, folder: folder), from: old)
            }
            let snapshot = try snapshot(folder: folder).0
            var edit = AssistantEdit(id: nextID(folder), date: Date(), tool: reprocessed, title: "Se volvió a procesar y se conservó la pieza",
                                     reason: "La reconstrucción es nueva; se sigue imprimiendo la pieza de antes (\(prep.exactModel ?? "")), en su sitio.",
                                     previousPrep: prep, previousCropEnabled: nil, previousSilhouette: nil, touchedSilhouette: false,
                                     before: snapshot, after: snapshot, undone: false)
            edit.author = "ReconStudio"
            let again = old.exactModel.flatMap { ExactModel.load(folder, id: $0) }?.kept == true
            if !outside { edit.scanPrep = again ? scanPrep(folder) : settings(of: old) }
            try folder.updateManifest { $0.printPrep = prep }
            try append(edit, folder: folder)
            return "Se conserva la pieza que ya estaba hecha (versión \(prep.exactModel ?? "")): se recoloca sobre la reconstrucción nueva"
        } catch {
            // Sin poses no se puede recolocar (reconstrucciones muy antiguas): al menos, que no desaparezca.
            if !outside { try backUpMesh(folder) }
            return "La pieza que ya estaba hecha no se pudo recolocar sobre la reconstrucción nueva (\(error.localizedDescription)); queda guardada en exports/replaced"
        }
    }

    /// Los ajustes para imprimir una pieza conservada tal cual: ya lleva dentro la compensación, las cotas, el enderezado y los
    /// retoques, y aplicarlos otra vez la deformaba.
    private static func printing(_ version: String, from prep: PrintPrep) -> PrintPrep {
        var p = prep
        (p.exactModel, p.meshEdits, p.surface, p.fitToDimensions, p.straighten) = (version, [], .off, false, false)
        return p
    }

    /// Los ajustes que valen para cualquier escaneo.
    private static func settings(of prep: PrintPrep) -> PrintPrep {
        var p = prep
        (p.exactModel, p.meshEdits) = (nil, [])
        return p
    }

    static func nextID(_ folder: SessionFolder) -> String { "E\(load(folder).count + 1)" }

    /// La pieza que se imprime ahora, con su sitio respecto a las cámaras.
    static func current(_ folder: SessionFolder, prepared: PrintPart.Prepared) throws -> ExactModel {
        guard let data = try? Data(contentsOf: folder.posesURL), let poses = try? ScanJSON.decoder().decode(PoseFile.self, from: data) else {
            throw ReconError.missingPoses
        }
        var frame = prepared.part.frame
        frame.translation.z -= prepared.bedShift
        let n = ExactModel.numbers(frame)
        return ExactModel(id: "", date: Date(), model: nil, importedFrom: nil, rotation: n.rotation, scale: frame.scale, translation: n.translation,
                          anchors: ModelWorkshop.anchors(poses), sigmas: [:], medianError: nil, scanError: nil, fittedAt: nil)
    }

    private static func saveVersion(_ shape: ExactModel, mesh: TriangleMesh, folder: SessionFolder) throws -> String {
        var version = shape
        (version.id, version.date, version.model, version.kept) = (ExactModel.nextID(folder), Date(), nil, true)
        try version.save(folder, mesh: mesh)
        return version.id
    }

    /// Copia de la malla, el STL y las poses en `exports/replaced/`. Son clones: en el disco del Mac casi no ocupan.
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

    /// La malla con textura de la que salió una versión conservada, en el sistema de la reconstrucción de ahora.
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

    // MARK: - Pasar al escaneo nuevo

    /// Hay un escaneo más nuevo que la pieza que se imprime.
    public static func newerScan(_ edits: [AssistantEdit]) -> Bool { edits.last { !$0.undone }?.tool == reprocessed }

    /// Los ajustes con los que se imprimiría el escaneo tal cual (los que tenía antes de conservar la pieza, sin sus retoques).
    static func scanPrep(_ folder: SessionFolder) -> PrintPrep {
        load(folder).last { !$0.undone && $0.tool == reprocessed }?.scanPrep ?? PrintPrep()
    }

    /// Imprimir la reconstrucción nueva en lugar de la pieza conservada. Es un cambio más: «Volver aquí» la recupera.
    public static func useNewScan(_ folder: SessionFolder, author: String) throws {
        let old = try folder.readManifest().printPrep ?? PrintPrep()
        guard old.exactModel != nil else { return }
        let before = try snapshot(folder: folder).0, prep = scanPrep(folder)
        try folder.updateManifest { $0.printPrep = prep }
        do {
            var edit = AssistantEdit(id: nextID(folder), date: Date(), tool: newScan, title: "Usar el escaneo nuevo", reason: "", previousPrep: old,
                                     previousCropEnabled: nil, previousSilhouette: nil, touchedSilhouette: false, before: before,
                                     after: try snapshot(folder: folder).0, undone: false)
            edit.author = author
            try append(edit, folder: folder)
        } catch {
            try? folder.updateManifest { $0.printPrep = old }
            throw error
        }
    }

    // MARK: - Volver atrás más allá de un reprocesado

    /// Los ajustes de entonces, aplicados a la malla de ahora, no dan la pieza de entonces: se recupera su forma guardada.
    static func restoreShape(of id: String, folder: SessionFolder) throws {
        let prep = try folder.readManifest().printPrep ?? PrintPrep()
        // Una versión exacta sin retoques ya se recoloca sola.
        guard prep.exactModel == nil || !prep.meshEdits.isEmpty,
              let shape = ExactModel.load(folder, id: id, in: .history), let mesh = shape.mesh(folder, in: .history) else { return }
        let version = try saveVersion(shape, mesh: mesh, folder: folder)
        try folder.updateManifest { $0.printPrep = printing(version, from: prep) }
    }
}

// MARK: - De una reconstrucción a otra

/// La semejanza que lleva el sistema de una reconstrucción al de otra, por las cámaras que tienen en común.
struct ReconstructionMove {
    var scale: Double, rotation: simd_quatd, translation: SIMD3<Double>

    init(scale: Double, rotation: simd_quatd, translation: SIMD3<Double>) {
        (self.scale, self.rotation, self.translation) = (scale, rotation, translation)
    }

    /// `nil` si no hay bastantes fotos en común.
    init?(from old: PoseFile?, to new: PoseFile?) {
        guard let old, let new else { return nil }
        let probe = ExactModel(id: "", date: Date(), model: nil, importedFrom: nil, rotation: [0, 0, 0, 1], scale: 1, translation: [0, 0, 0],
                               anchors: ModelWorkshop.anchors(old), sigmas: [:], medianError: nil, scanError: nil, fittedAt: nil)
        do {
            guard let m = try probe.rebase(new) else { self.init(scale: 1, rotation: simd_quatd(ix: 0, iy: 0, iz: 0, r: 1), translation: .zero); return }
            self.init(scale: m.scale, rotation: m.rotation, translation: m.translation)
        } catch { return nil }
    }

    /// Las escalas guardadas se refieren al sistema de coordenadas de la malla anterior: ya no valen y se vuelven a calcular. Lo que
    /// se midió en la pieza real sí vale: sus puntos se llevan a la nueva. Devuelve lo que hay que contar.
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
        return "La nueva malla tiene otro sistema de coordenadas: la hoja y la profundidad se vuelven a calcular"
            + (!measured ? "" : move == nil ? "; la medida con calibre y los puntos de las cotas hay que repetirlos (no hay bastantes fotos en común)" : "; la medida con calibre y las cotas se han trasladado")
    }

    private static func carry(_ dims: [KnownDimension], _ move: ReconstructionMove?) -> [KnownDimension] {
        dims.map { d in
            var d = d
            d.anchors = move.map { m in d.anchors.map { m($0) } } ?? []
            return d
        }
    }

    /// Lo que guarda la línea de tiempo para deshacer también estaba en el sistema de la malla anterior.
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

    /// La medida real que se dio (con calibre, o la IA con `set_scale`) entre dos puntos, sobre la reconstrucción nueva.
    func callAsFunction(_ c: ScaleCalibration) -> ScaleCalibration {
        ScaleCalibration(pointA: self(c.pointA), pointB: self(c.pointB), measuredMillimeters: c.measuredMillimeters, factor: c.factor / scale, calibratedAt: c.calibratedAt)
    }
}
