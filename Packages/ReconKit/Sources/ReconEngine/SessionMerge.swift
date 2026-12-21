import Foundation
import ScanCore

/// Combinar dos escaneos de la misma pieza: las fotos (con su máscara y su profundidad) de uno pasan al otro y se
/// reconstruye todo junto. Pensado para el escaneo normal con la cámara trasera (cúpula guiada, fotos buenas) más un
/// escaneo con el TrueDepth de la cámara frontal (profundidad infrarroja en metros): RealityKit une las fotos de las dos
/// cámaras porque ven la misma pieza, y la profundidad da la escala y ayuda a la forma.
///
/// Las tomas que llegan no traen su pose de ARKit (es de otro mundo de ARKit): la escala y el recorte por ARKit siguen
/// saliendo de las del escaneo de destino.
public enum SessionMerge {
    public struct Report: Sendable, Equatable {
        public var added: Int
        public var withDepth: Int
        public var withMask: Int
        public var depthSources: [DepthSource]
        public var text: String {
            "\(added) fotos añadidas" + (withDepth > 0 ? " · \(withDepth) con profundidad " + depthSources.map(\.displayName).joined(separator: "/") : "")
                + (withMask > 0 ? " · \(withMask) con máscara" : "")
        }
    }

    public enum MergeError: Error, LocalizedError, Equatable {
        case sameSession
        case nothingToAdd
        case alreadyMerged

        public var errorDescription: String? {
            switch self {
            case .sameSession: "No se puede combinar un escaneo consigo mismo."
            case .nothingToAdd: "El otro escaneo no tiene fotos."
            case .alreadyMerged: "Ese escaneo ya está combinado con este."
            }
        }
    }

    static let firstMergedIndex = 1001

    /// Copia las fotos activas de `source` en `destination` (no toca `source`). El destino queda pendiente de procesar.
    @discardableResult
    public static func merge(into destination: SessionFolder, from source: SessionFolder) throws -> Report {
        guard destination.root != source.root else { throw MergeError.sameSession }
        let src = try source.readManifest()
        let shots = src.activeShots
        guard !shots.isEmpty else { throw MergeError.nothingToAdd }
        let fm = FileManager.default
        let dest = try destination.readManifest()
        let marker = "Combinado con «\(src.name)» (\(src.sessionID.uuidString))"
        guard !(dest.notes ?? "").contains(src.sessionID.uuidString) else { throw MergeError.alreadyMerged }
        for dir in [destination.framesDirectory, destination.masksDirectory, destination.depthDirectory, destination.metaDirectory] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        // Numeradas aparte: si el iPhone sigue añadiendo fotos a este escaneo, sus números no pisan estas.
        var next = max(dest.nextShotIndex, firstMergedIndex)
        var added: [ShotRecord] = []
        var copied: [URL] = []
        do {
            for shot in shots {
                let index = next
                next += 1
                func copy(_ path: String?, as newPath: (Int) -> String) throws -> String? {
                    guard let path, let from = try? source.resolve(path), fm.fileExists(atPath: from.path) else { return nil }
                    let relative = newPath(index)
                    let to = try destination.resolve(relative)
                    try? fm.removeItem(at: to)
                    try fm.copyItem(at: from, to: to)
                    copied.append(to)
                    return relative
                }
                let ext = (shot.frameFile as NSString).pathExtension
                guard let frame = try copy(shot.frameFile, as: { "frames/\(SessionFolder.padded($0)).\(ext)" }) else { continue }
                var record = shot
                record.index = index
                record.frameFile = frame
                record.maskFile = try copy(shot.maskFile, as: { shot.hasPartMask ? SessionFolder.partMaskFileName(index: $0) : SessionFolder.maskFileName(index: $0) })
                if record.maskFile == nil { record.maskSHA256 = nil }
                record.depthFile = try copy(shot.depthFile, as: SessionFolder.depthFileName(index:))
                if record.depthFile == nil {
                    record.depthSHA256 = nil
                    record.depthAccuracy = nil
                    record.depthSource = nil
                } else {
                    // En el destino hay fotos de otras fuentes: cada una dice la suya.
                    record.depthSource = src.depthSource(of: shot)
                }
                record.metaFile = try copy(shot.metaFile, as: SessionFolder.metaFileName(index:))
                // Su pose de ARKit es de otro mundo y su punto de la cúpula, de otra cúpula.
                record.arkit = nil
                record.domeTarget = nil
                record.mergedFrom = src.sessionID
                if src.complements != nil { record.requested = true }
                added.append(record)
            }
        } catch {
            for url in copied { try? fm.removeItem(at: url) }
            throw error
        }
        guard !added.isEmpty else { throw MergeError.nothingToAdd }
        try destination.updateManifest { m in
            m.shots += added
            m.notes = [m.notes, marker].compactMap { $0 }.joined(separator: "\n")
            // La sesión pasa a tener profundidad aunque antes no tuviera (cada toma dice de dónde viene).
            if m.depthSource == .none, let first = added.compactMap({ $0.depthSource }).first { m.depthSource = first }
        }
        let depth = added.filter { $0.depthFile != nil }
        return Report(added: added.count, withDepth: depth.count, withMask: added.filter { $0.maskFile != nil }.count,
                      depthSources: DepthSource.allCases.filter { s in depth.contains { $0.depthSource == s } })
    }
}
