import Foundation

/// Which sessions have to be uploaded to the Mac over the live link, and in what order.
///
/// Rules (the iPhone applies them with a single task that uploads one at a time):
/// - asking for an upload never cuts the one in progress: it only notes that the session has something new;
/// - a session leaves the queue when the Mac has it whole and it has not changed since, except the open one, which stays in
///   it while being photographed;
/// - a session that fails goes to the back, so as not to block the others (e.g. a finished scan waiting while another one
///   starts).
public struct SyncQueue: Sendable, Equatable {
    /// In upload order.
    public private(set) var folders: [SessionFolder] = []
    /// With changes the Mac has not seen yet (by path: the same folder may arrive with or without a trailing "/").
    private var dirty: Set<String> = []

    private static func key(_ f: SessionFolder) -> String { f.root.standardizedFileURL.path }
    private func index(of folder: SessionFolder) -> Int? { folders.firstIndex { Self.key($0) == Self.key(folder) } }

    public init(folders: [SessionFolder] = []) {
        for f in folders { request(f) }
    }

    public var isEmpty: Bool { folders.isEmpty }
    public var hasWork: Bool { !dirty.isEmpty }

    public func contains(_ folder: SessionFolder) -> Bool { index(of: folder) != nil }

    /// There is something new in the session (a photo, the manifest): it has to be uploaded.
    public mutating func request(_ folder: SessionFolder) {
        if index(of: folder) == nil { folders.append(folder) }
        dirty.insert(Self.key(folder))
    }

    /// After reconnecting: the Mac may have lost something, so all are reviewed.
    public mutating func requestAll() {
        dirty = Set(folders.map(Self.key))
    }

    /// The next session to upload; it stays "seen" until something new marks it again.
    public mutating func next() -> SessionFolder? {
        guard let folder = folders.first(where: { dirty.contains(Self.key($0)) }) else { return nil }
        dirty.remove(Self.key(folder))
        return folder
    }

    /// The upload finished. If the Mac has it whole, it did not change in the meantime and it is not the open session, it
    /// leaves the queue. If the Mac is missing something, it is repeated.
    public mutating func finished(_ folder: SessionFolder, complete: Bool, isOpen: Bool) {
        guard let i = index(of: folder) else { return }
        if !complete {
            dirty.insert(Self.key(folder))
        } else if !isOpen, !dirty.contains(Self.key(folder)) {
            folders.remove(at: i)
        }
    }

    /// The upload failed: it is retried, but behind the others.
    public mutating func failed(_ folder: SessionFolder) {
        guard let i = index(of: folder) else { return }
        folders.append(folders.remove(at: i))
        dirty.insert(Self.key(folder))
    }

    /// Scan discarded or deleted: nothing more of it is uploaded.
    public mutating func remove(_ folder: SessionFolder) {
        if let i = index(of: folder) { folders.remove(at: i) }
        dirty.remove(Self.key(folder))
    }

    /// The session is no longer the open one: if the Mac has it whole and nothing is pending, it leaves the queue.
    public mutating func closed(_ folder: SessionFolder, complete: Bool) {
        if complete, !dirty.contains(Self.key(folder)), let i = index(of: folder) { folders.remove(at: i) }
    }

    // MARK: - Between launches

    /// Folder names (not paths: the app container changes path when the app is updated).
    public var persistedNames: [String] { folders.map(\.root.lastPathComponent) }

    /// Rebuilds the queue from the saved names; discards those that no longer exist.
    public static func restore(names: [String], in root: URL) -> SyncQueue {
        let fm = FileManager.default
        let folders = names.map { SessionFolder(root: root.appending(path: $0, directoryHint: .isDirectory)) }
            .filter { fm.fileExists(atPath: $0.manifestURL.path) }
        return SyncQueue(folders: folders)
    }
}
