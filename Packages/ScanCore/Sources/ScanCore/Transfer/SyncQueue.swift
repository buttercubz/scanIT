import Foundation

/// Qué sesiones hay que subir al Mac por el enlace en vivo, y en qué orden.
///
/// Reglas (el iPhone las aplica con una sola tarea que sube de una en una):
/// - pedir una subida nunca corta la que está en marcha: solo anota que esa sesión tiene algo nuevo;
/// - una sesión sale de la cola cuando el Mac la tiene entera y no ha cambiado desde entonces, salvo la abierta,
///   que sigue en ella mientras se fotografía;
/// - una sesión que falla pasa al final, para no bloquear a las demás (p. ej. un escaneo terminado que espera
///   mientras empieza otro).
public struct SyncQueue: Sendable, Equatable {
    /// En orden de subida.
    public private(set) var folders: [SessionFolder] = []
    /// Con cambios que el Mac aún no ha visto (por ruta: la misma carpeta puede llegar con o sin «/» final).
    private var dirty: Set<String> = []

    private static func key(_ f: SessionFolder) -> String { f.root.standardizedFileURL.path }
    private func index(of folder: SessionFolder) -> Int? { folders.firstIndex { Self.key($0) == Self.key(folder) } }

    public init(folders: [SessionFolder] = []) {
        for f in folders { request(f) }
    }

    public var isEmpty: Bool { folders.isEmpty }
    public var hasWork: Bool { !dirty.isEmpty }

    public func contains(_ folder: SessionFolder) -> Bool { index(of: folder) != nil }

    /// Hay algo nuevo en la sesión (una foto, el manifest): hay que subirla.
    public mutating func request(_ folder: SessionFolder) {
        if index(of: folder) == nil { folders.append(folder) }
        dirty.insert(Self.key(folder))
    }

    /// Tras reconectar: el Mac puede haber perdido algo, se repasan todas.
    public mutating func requestAll() {
        dirty = Set(folders.map(Self.key))
    }

    /// La siguiente sesión a subir; queda como «vista» hasta que algo nuevo la vuelva a marcar.
    public mutating func next() -> SessionFolder? {
        guard let folder = folders.first(where: { dirty.contains(Self.key($0)) }) else { return nil }
        dirty.remove(Self.key(folder))
        return folder
    }

    /// La subida terminó. Si el Mac la tiene entera, no cambió mientras tanto y no es la sesión abierta, sale de la
    /// cola. Si el Mac echa algo en falta, se repite.
    public mutating func finished(_ folder: SessionFolder, complete: Bool, isOpen: Bool) {
        guard let i = index(of: folder) else { return }
        if !complete {
            dirty.insert(Self.key(folder))
        } else if !isOpen, !dirty.contains(Self.key(folder)) {
            folders.remove(at: i)
        }
    }

    /// La subida falló: se reintenta, pero detrás de las demás.
    public mutating func failed(_ folder: SessionFolder) {
        guard let i = index(of: folder) else { return }
        folders.append(folders.remove(at: i))
        dirty.insert(Self.key(folder))
    }

    /// Escaneo descartado o borrado: no se sube nada más de él.
    public mutating func remove(_ folder: SessionFolder) {
        if let i = index(of: folder) { folders.remove(at: i) }
        dirty.remove(Self.key(folder))
    }

    /// La sesión ya no es la abierta: si el Mac la tiene entera y no hay nada pendiente, sale de la cola.
    public mutating func closed(_ folder: SessionFolder, complete: Bool) {
        if complete, !dirty.contains(Self.key(folder)), let i = index(of: folder) { folders.remove(at: i) }
    }

    // MARK: - Entre arranques

    /// Nombres de carpeta (no rutas: el contenedor de la app cambia de ruta al actualizarla).
    public var persistedNames: [String] { folders.map(\.root.lastPathComponent) }

    /// Reconstruye la cola desde los nombres guardados; descarta los que ya no existan.
    public static func restore(names: [String], in root: URL) -> SyncQueue {
        let fm = FileManager.default
        let folders = names.map { SessionFolder(root: root.appending(path: $0, directoryHint: .isDirectory)) }
            .filter { fm.fileExists(atPath: $0.manifestURL.path) }
        return SyncQueue(folders: folders)
    }
}
