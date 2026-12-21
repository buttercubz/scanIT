import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Portable session folder:
/// ```
/// session.json
/// frames/0001.heic | .dng      original photo, not recompressed
/// masks/0001_part.tif          part mask (upright; `_mask.tif` in old captures: the whole foreground)
/// depth/0001_depth.tif         LiDAR depth float32 in meters (upright, optional)
/// meta/0001.json               MPS quality metrics
/// exports/                     reconstruction outputs
/// ```
public struct SessionFolder: Sendable, Hashable {
    public static let subdirectories = ["frames", "masks", "depth", "meta", "exports"]

    public let root: URL

    public init(root: URL) {
        self.root = root.standardizedFileURL
    }

    // MARK: - Paths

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
    /// Mask of the part alone (not of the sheet), from `PartSegmenter`: written by the iPhone from this version on, and by
    /// the Mac when recomputing old ones.
    public static func partMaskFileName(index: Int) -> String { "masks/\(padded(index))_part.tif" }
    public static func depthFileName(index: Int) -> String { "depth/\(padded(index))_depth.tif" }
    public static func metaFileName(index: Int) -> String { "meta/\(padded(index)).json" }

    public static func padded(_ index: Int) -> String { String(format: "%04d", index) }

    /// Resolves a relative path from the contract and guarantees that it stays inside the session.
    public func resolve(_ relativePath: String) throws -> URL {
        try Self.validateRelativePath(relativePath)
        return root.appending(path: relativePath)
    }

    /// Only `session.json` and plain files inside the known subfolders are accepted. Protects the Wi-Fi receiver from paths
    /// like `../../.zshrc`.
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

    /// Paths the Wi‑Fi receiver accepts from the network: `session.json` and capture files. `exports/` belongs to the Mac:
    /// an iPhone must never be able to replace the reconstructed model.
    public static func validateIncomingPath(_ path: String) throws {
        try validateRelativePath(path)
        guard path == SessionManifest.fileName || !path.hasPrefix("exports/") else { throw ScanCoreError.invalidPath(path) }
    }

    // MARK: - Creation and manifest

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

    /// Atomic write: an interruption halfway through writing never leaves a truncated `session.json`.
    public func writeManifest(_ manifest: SessionManifest) throws {
        let data = try ScanJSON.encoder().encode(manifest)
        try data.write(to: manifestURL, options: .atomic)
    }

    /// Serializes within the process all changes to `session.json` made with `updateManifest`.
    private static let manifestLock = NSLock()

    /// Reads, modifies and writes the manifest as a single operation.
    ///
    /// It is the right way to save the result of a long job (QA, scales, sync with the iPhone): the closure receives the
    /// manifest as it is NOW on disk and changes only its own fields. Writing a copy read minutes earlier would erase what
    /// others have saved in the meantime. Do not nest calls (the lock is not recursive).
    public func updateManifest(_ body: (inout SessionManifest) throws -> Void) throws {
        try Self.manifestLock.withLock {
            try Self.exclusively(root) {
                var manifest = try readManifest()
                try body(&manifest)
                try writeManifest(manifest)
            }
        }
    }

    /// Only one process at a time: the Mac app and the AI's MCP server change the same files, and an in-memory lock does
    /// not see the other one. The system releases it on its own only if the process dies. Do not nest on the same folder.
    ///
    /// With a time limit: saving takes milliseconds, so whoever holds it for more than `patience` seconds is stopped (an AI
    /// suspended halfway). Waiting for it forever would leave the app hung, since it saves from the main thread.
    public static func exclusively<T>(_ directory: URL, patience: TimeInterval = 4, _ body: () throws -> T) rethrows -> T {
        let fd = open(directory.path, O_RDONLY)
        guard fd >= 0 else { return try body() }
        defer { close(fd) }
        let limit = Date().addingTimeInterval(patience)
        while true {
            let taken = flock(fd, LOCK_EX | LOCK_NB) == 0, reason = errno
            // A disk that does not support locks is not going to support them by waiting. With any other response, keep
            // trying: `errno` can change in between, and giving up too early would mean trampling the other one.
            if taken || reason == ENOTSUP || reason == EINVAL || Date() >= limit { break }
            usleep(2000)
        }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }

    // MARK: - Per-photo meta

    public func readMeta(index: Int) -> FrameMeta? {
        guard let url = try? resolve(Self.metaFileName(index: index)),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? ScanJSON.decoder().decode(FrameMeta.self, from: data)
    }

    public func writeMeta(_ meta: FrameMeta) throws {
        let url = try resolve(Self.metaFileName(index: meta.index))
        try ScanJSON.encoder().encode(meta).write(to: url, options: .atomic)
    }

    // MARK: - Integrity

    public struct IntegrityIssue: Sendable, Equatable, CustomStringConvertible {
        public var index: Int
        public var file: String
        public var problem: String
        public var description: String { "#\(index) \(file): \(problem)" }
    }

    /// Recomputes the SHA-256 of every photo, mask and depth map declared in the manifest. With `cache`, files already
    /// verified that have not changed are not read again.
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
                        issues.append(.init(index: shot.index, file: file, problem: "does not exist"))
                        continue
                    }
                    if let expected {
                        let actual = try cache?.sha256(of: url) ?? FileHasher.sha256Hex(of: url)
                        if actual != expected {
                            issues.append(.init(index: shot.index, file: file, problem: "SHA-256 mismatch"))
                        }
                    }
                } catch {
                    issues.append(.init(index: shot.index, file: file, problem: error.localizedDescription))
                }
            }
        }
        return issues
    }

    // MARK: - Import loose photos (AirDrop / Camera app)

    public static let importableExtensions: Set<String> = ["heic", "heif", "jpg", "jpeg", "png", "dng", "tif", "tiff"]

    /// Copies a folder of loose photos into a new session, numbering them by name (date) order. Useful for testing the Mac
    /// before having CaptureApp, or with photos from another camera.
    @discardableResult
    public static func importLooseImages(from source: URL, into destination: URL, name: String? = nil) throws -> SessionFolder {
        let fm = FileManager.default
        let files = try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
            .filter { importableExtensions.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        guard !files.isEmpty else { throw ScanCoreError.missingFile("images in \(source.path)") }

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

    /// Opens a folder as a session; if it has no `session.json` but does have photos, it adopts it in place.
    public static func openOrAdopt(_ url: URL) throws -> (SessionFolder, SessionManifest) {
        let folder = SessionFolder(root: url)
        if folder.hasManifest { return (folder, try folder.readManifest()) }
        // Flat folder of photos already imported before: the session created then is opened instead of importing it again
        // (which would give it another identifier and lose exclusions, calibration and scales).
        let nested = SessionFolder(root: url.appending(path: "session", directoryHint: .isDirectory))
        if nested.hasManifest { return (nested, try nested.readManifest()) }
        if FileManager.default.fileExists(atPath: folder.framesDirectory.path) {
            // Folder with frames/ but no manifest: the manifest is rebuilt from frames/.
            let adopted = try importLooseImagesInPlace(folder)
            return (folder, adopted)
        }
        // Flat folder of photos: the structure is created inside <url>/session.
        let created = try importLooseImages(from: url, into: nested.root)
        return (created, try created.readManifest())
    }

    /// Instant of the shot according to EXIF (`DateTimeOriginal` with subseconds and time zone if present). The file date
    /// is no good: when copying or adopting a folder all photos share almost the same instant.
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
