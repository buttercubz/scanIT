import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Carpeta de sesión portable:
/// ```
/// session.json
/// frames/0001.heic | .dng      foto original sin recomprimir
/// masks/0001_part.tif          máscara de la pieza (vertical; `_mask.tif` en capturas antiguas: todo el primer plano)
/// depth/0001_depth.tif         profundidad LiDAR float32 en metros (vertical, opcional)
/// meta/0001.json               métricas de calidad MPS
/// exports/                     salidas de reconstrucción
/// ```
public struct SessionFolder: Sendable, Hashable {
    public static let subdirectories = ["frames", "masks", "depth", "meta", "exports"]

    public let root: URL

    public init(root: URL) {
        self.root = root.standardizedFileURL
    }

    // MARK: - Rutas

    public var manifestURL: URL { root.appending(path: SessionManifest.fileName) }
    public var framesDirectory: URL { root.appending(path: "frames", directoryHint: .isDirectory) }
    public var masksDirectory: URL { root.appending(path: "masks", directoryHint: .isDirectory) }
    public var depthDirectory: URL { root.appending(path: "depth", directoryHint: .isDirectory) }
    public var metaDirectory: URL { root.appending(path: "meta", directoryHint: .isDirectory) }
    public var exportsDirectory: URL { root.appending(path: "exports", directoryHint: .isDirectory) }
    public var checkpointDirectory: URL { exportsDirectory.appending(path: "checkpoint", directoryHint: .isDirectory) }

    public var modelUSDZURL: URL { exportsDirectory.appending(path: "model.usdz") }
    public var modelOBJDirectory: URL { exportsDirectory.appending(path: "obj", directoryHint: .isDirectory) }
    public var posesURL: URL { exportsDirectory.appending(path: "poses.json") }
    public var pointCloudURL: URL { exportsDirectory.appending(path: "sparse_cloud.ply") }
    public var scaledSTLURL: URL { exportsDirectory.appending(path: "part_scaled_mm.stl") }
    public var benchURL: URL { exportsDirectory.appending(path: "bench.json") }
    public var reconLogURL: URL { exportsDirectory.appending(path: "recon_log.jsonl") }

    public static func frameFileName(index: Int, mode: CaptureMode) -> String {
        "frames/\(padded(index)).\(mode.fileExtension)"
    }

    public static func maskFileName(index: Int) -> String { "masks/\(padded(index))_mask.tif" }
    /// Máscara de la pieza sola (no de la hoja), de `PartSegmenter`: la escriben el iPhone desde esta versión y el Mac
    /// al recalcular las antiguas.
    public static func partMaskFileName(index: Int) -> String { "masks/\(padded(index))_part.tif" }
    public static func depthFileName(index: Int) -> String { "depth/\(padded(index))_depth.tif" }
    public static func metaFileName(index: Int) -> String { "meta/\(padded(index)).json" }

    public static func padded(_ index: Int) -> String { String(format: "%04d", index) }

    /// Resuelve una ruta relativa del contrato y garantiza que quede dentro de la sesión.
    public func resolve(_ relativePath: String) throws -> URL {
        try Self.validateRelativePath(relativePath)
        return root.appending(path: relativePath)
    }

    /// Solo se aceptan `session.json` y archivos simples dentro de las subcarpetas conocidas.
    /// Protege al receptor Wi-Fi de rutas como `../../.zshrc`.
    public static func validateRelativePath(_ path: String) throws {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\"), !path.contains("\0") else {
            throw ScanCoreError.invalidPath(path)
        }
        if path == SessionManifest.fileName { return }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2,
              subdirectories.contains(String(parts[0])),
              let name = parts.last, !name.isEmpty, name != ".", name != "..", !name.hasPrefix(".")
        else {
            throw ScanCoreError.invalidPath(path)
        }
    }

    /// Rutas que el receptor Wi‑Fi acepta de la red: `session.json` y archivos de captura. `exports/` es del Mac:
    /// un iPhone nunca debe poder sustituir el modelo reconstruido.
    public static func validateIncomingPath(_ path: String) throws {
        try validateRelativePath(path)
        guard path == SessionManifest.fileName || !path.hasPrefix("exports/") else { throw ScanCoreError.invalidPath(path) }
    }

    // MARK: - Creación y manifest

    @discardableResult
    public static func create(at root: URL, manifest: SessionManifest) throws -> SessionFolder {
        let folder = SessionFolder(root: root)
        try folder.ensureDirectories()
        try folder.writeManifest(manifest)
        return folder
    }

    public func ensureDirectories() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        for sub in Self.subdirectories {
            try fm.createDirectory(at: root.appending(path: sub, directoryHint: .isDirectory), withIntermediateDirectories: true)
        }
    }

    public var hasManifest: Bool { FileManager.default.fileExists(atPath: manifestURL.path) }

    public func readManifest() throws -> SessionManifest {
        guard hasManifest else { throw ScanCoreError.missingFile(SessionManifest.fileName) }
        let data = try Data(contentsOf: manifestURL)
        return try ScanJSON.decoder().decode(SessionManifest.self, from: data)
    }

    /// Escritura atómica: un corte a mitad de escritura nunca deja un `session.json` truncado.
    public func writeManifest(_ manifest: SessionManifest) throws {
        let data = try ScanJSON.encoder().encode(manifest)
        try data.write(to: manifestURL, options: .atomic)
    }

    /// Serializa dentro del proceso todas las modificaciones de `session.json` hechas con `updateManifest`.
    private static let manifestLock = NSLock()

    /// Lee, modifica y escribe el manifest como una sola operación.
    ///
    /// Es la forma correcta de guardar el resultado de un trabajo largo (QA, escalas, sincronización con el iPhone):
    /// el cierre recibe el manifest tal como está AHORA en disco y cambia solo sus campos. Escribir una copia leída
    /// minutos antes borraría lo que otros hayan guardado mientras tanto. No anidar llamadas (el cerrojo no es recursivo).
    public func updateManifest(_ body: (inout SessionManifest) throws -> Void) throws {
        try Self.manifestLock.withLock {
            try Self.exclusively(root) {
                var manifest = try readManifest()
                try body(&manifest)
                try writeManifest(manifest)
            }
        }
    }

    /// Un solo proceso a la vez: la app del Mac y el servidor MCP de la IA cambian los mismos archivos, y un cerrojo en memoria no
    /// ve al otro. El sistema lo suelta solo si el proceso muere. No anidar sobre la misma carpeta.
    ///
    /// Con tope: guardar tarda milisegundos, así que quien lo retenga más de `patience` segundos está parado (una IA suspendida a
    /// mitad). Esperarle para siempre dejaría colgada la app, que guarda desde el hilo principal.
    public static func exclusively<T>(_ directory: URL, patience: TimeInterval = 4, _ body: () throws -> T) rethrows -> T {
        let fd = open(directory.path, O_RDONLY)
        guard fd >= 0 else { return try body() }
        defer { close(fd) }
        let limit = Date().addingTimeInterval(patience)
        while true {
            let taken = flock(fd, LOCK_EX | LOCK_NB) == 0, reason = errno
            // Un disco que no admite cerrojos no los va a admitir por esperar. Con cualquier otra respuesta se insiste: `errno` puede
            // cambiar entre medias, y rendirse antes de tiempo sería pisar al otro.
            if taken || reason == ENOTSUP || reason == EINVAL || Date() >= limit { break }
            usleep(2000)
        }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }

    // MARK: - Meta por foto

    public func readMeta(index: Int) -> FrameMeta? {
        guard let url = try? resolve(Self.metaFileName(index: index)),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? ScanJSON.decoder().decode(FrameMeta.self, from: data)
    }

    public func writeMeta(_ meta: FrameMeta) throws {
        let url = try resolve(Self.metaFileName(index: meta.index))
        try ScanJSON.encoder().encode(meta).write(to: url, options: .atomic)
    }

    // MARK: - Integridad

    public struct IntegrityIssue: Sendable, Equatable, CustomStringConvertible {
        public var index: Int
        public var file: String
        public var problem: String
        public var description: String { "#\(index) \(file): \(problem)" }
    }

    /// Recalcula el SHA-256 de cada foto, máscara y mapa de profundidad declarados en el manifest.
    /// Con `cache`, los archivos ya verificados que no han cambiado no se vuelven a leer.
    public func verifyIntegrity(_ manifest: SessionManifest, cache: VerifiedFileCache? = nil) -> [IntegrityIssue] {
        var issues: [IntegrityIssue] = []
        for shot in manifest.shots {
            var checks: [(String, String?)] = [(shot.frameFile, shot.sha256)]
            if let m = shot.maskFile { checks.append((m, shot.maskSHA256)) }
            if let d = shot.depthFile { checks.append((d, shot.depthSHA256)) }
            for (file, expected) in checks {
                do {
                    let url = try resolve(file)
                    guard FileManager.default.fileExists(atPath: url.path) else {
                        issues.append(.init(index: shot.index, file: file, problem: "no existe"))
                        continue
                    }
                    if let expected {
                        let actual = try cache?.sha256(of: url) ?? FileHasher.sha256Hex(of: url)
                        if actual != expected {
                            issues.append(.init(index: shot.index, file: file, problem: "SHA-256 distinto"))
                        }
                    }
                } catch {
                    issues.append(.init(index: shot.index, file: file, problem: error.localizedDescription))
                }
            }
        }
        return issues
    }

    // MARK: - Importar fotos sueltas (AirDrop / app Cámara)

    public static let importableExtensions: Set<String> = ["heic", "heif", "jpg", "jpeg", "png", "dng", "tif", "tiff"]

    /// Copia una carpeta de fotos sueltas a una sesión nueva, numerándolas por fecha de nombre.
    /// Útil para probar el Mac antes de tener CaptureApp, o con fotos de otra cámara.
    @discardableResult
    public static func importLooseImages(from source: URL, into destination: URL, name: String? = nil) throws -> SessionFolder {
        let fm = FileManager.default
        let files = try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
            .filter { importableExtensions.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        guard !files.isEmpty else { throw ScanCoreError.missingFile("imágenes en \(source.path)") }

        let rawCount = files.filter { $0.pathExtension.lowercased() == "dng" }.count
        let mode: CaptureMode = rawCount * 2 > files.count ? .bayerRaw12 : .heif48
        var manifest = SessionManifest(
            name: name ?? source.lastPathComponent,
            captureMode: mode,
            source: "import"
        )
        let folder = SessionFolder(root: destination)
        try folder.ensureDirectories()

        for (offset, file) in files.enumerated() {
            let index = offset + 1
            let ext = file.pathExtension.lowercased()
            let relative = "frames/\(padded(index)).\(ext)"
            let target = try folder.resolve(relative)
            if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
            try fm.copyItem(at: file, to: target)
            let attrs = try fm.attributesOfItem(atPath: target.path)
            manifest.shots.append(ShotRecord(
                index: index,
                frameFile: relative,
                sha256: try FileHasher.sha256Hex(of: target),
                byteCount: (attrs[.size] as? NSNumber)?.int64Value ?? 0,
                ring: .detail,
                capturedAt: Self.captureDate(of: target) ?? (attrs[.creationDate] as? Date) ?? Date()
            ))
        }
        try folder.writeManifest(manifest)
        return folder
    }

    /// Abre una carpeta como sesión; si no tiene `session.json` pero sí fotos, la adopta en su sitio.
    public static func openOrAdopt(_ url: URL) throws -> (SessionFolder, SessionManifest) {
        let folder = SessionFolder(root: url)
        if folder.hasManifest { return (folder, try folder.readManifest()) }
        // Carpeta plana de fotos ya importada antes: se abre la sesión creada entonces en vez de volver a importarla
        // (lo que le daría otro identificador y perdería exclusiones, calibración y escalas).
        let nested = SessionFolder(root: url.appending(path: "session", directoryHint: .isDirectory))
        if nested.hasManifest { return (nested, try nested.readManifest()) }
        if FileManager.default.fileExists(atPath: folder.framesDirectory.path) {
            // Carpeta con frames/ pero sin manifest: se reconstruye el manifest a partir de frames/.
            let adopted = try importLooseImagesInPlace(folder)
            return (folder, adopted)
        }
        // Carpeta plana de fotos: se crea la estructura dentro de <url>/session.
        let created = try importLooseImages(from: url, into: nested.root)
        return (created, try created.readManifest())
    }

    /// Instante del disparo según el EXIF (`DateTimeOriginal` con subsegundos y huso si los hay).
    /// La fecha del archivo no sirve: al copiar o adoptar una carpeta todas las fotos comparten casi el mismo instante.
    static func captureDate(of url: URL) -> Date? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any],
              let text = exif[kCGImagePropertyExifDateTimeOriginal] as? String else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        if let offset = exif[kCGImagePropertyExifOffsetTimeOriginal] as? String, offset.count >= 6,
           let hours = Int(offset.dropFirst().prefix(2)), let minutes = Int(offset.suffix(2)) {
            let seconds = (hours * 3600 + minutes * 60) * (offset.hasPrefix("-") ? -1 : 1)
            formatter.timeZone = TimeZone(secondsFromGMT: seconds)
        }
        guard var date = formatter.date(from: text) else { return nil }
        if let subsec = exif[kCGImagePropertyExifSubsecTimeOriginal] as? String, let fraction = Double("0." + subsec) {
            date.addTimeInterval(fraction)
        }
        return date
    }

    private static func importLooseImagesInPlace(_ folder: SessionFolder) throws -> SessionManifest {
        let fm = FileManager.default
        let files = try fm.contentsOfDirectory(at: folder.framesDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            .filter { importableExtensions.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        var manifest = SessionManifest(name: folder.root.lastPathComponent, captureMode: .heif48, source: "adopt")
        try folder.ensureDirectories()
        for (offset, file) in files.enumerated() {
            let attrs = try fm.attributesOfItem(atPath: file.path)
            manifest.shots.append(ShotRecord(
                index: offset + 1,
                frameFile: "frames/\(file.lastPathComponent)",
                sha256: try FileHasher.sha256Hex(of: file),
                byteCount: (attrs[.size] as? NSNumber)?.int64Value ?? 0,
                ring: .detail,
                capturedAt: Self.captureDate(of: file) ?? (attrs[.creationDate] as? Date) ?? Date()
            ))
        }
        try folder.writeManifest(manifest)
        return manifest
    }
}
