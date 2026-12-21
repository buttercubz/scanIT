import Foundation

/// Protocolo iPhone ↔ Mac sobre TCP (Wi‑Fi), anunciado por Bonjour.
///
/// Trama: `[UInt32 BE longitud cabecera][UInt64 BE longitud carga][cabecera JSON][carga]`.
///
/// Dos tipos de conexión, según `TransferHello.role`:
/// - `files`: hello → welcome, y por archivo: offer → offerReply(resumeFrom) → chunk… → complete → fileResult.
///   Tras cada tanda: `session.json` (offer/chunk/complete) → finish → finished. Sirve tanto para enviar una
///   sesión entera como para sincronizarla foto a foto mientras se captura.
/// - `live`: hello → welcome, y después, sin turnos: el iPhone manda `liveState` y `livePreview` (JPEG en la
///   carga) y el Mac responde cuando quiere con `liveFeedback` (JPEG opcional en la carga).
public enum TransferProtocol {
    public static let serviceType = "_scanit._tcp"
    /// v2: enlace en vivo y sincronización incremental. La v1 nunca llegó a publicarse.
    /// v3: todo va cifrado con TLS-PSK derivado del código (`PairingTLS`); el código ya no viaja en el saludo.
    /// Un equipo v2 y uno v3 no llegan a saludarse: falla el handshake TLS.
    public static let version = 3
    public static let minimumPeerVersion = 3
    public static let chunkSize = 1 << 20
    public static let maxHeaderBytes = 64 * 1024
    public static let maxPayloadBytes = 8 * 1024 * 1024
    public static let maxFileBytes: Int64 = 1 << 30
}

/// Novedades del enlace que no rompen con la versión anterior: cada equipo dice cuáles entiende al saludar y el otro solo usa esas.
/// Un mensaje desconocido corta la conexión, así que sin esto habría que actualizar las dos apps a la vez.
public enum LinkFeature: String, Sendable, CaseIterable {
    /// El Mac puede pedir fotos (`photoRequest`).
    case photos
    /// Señal de vida cada pocos segundos (`ping`/`pong`), para notar un corte enseguida.
    case heartbeat

    public static var all: [String] { allCases.map(\.rawValue) }
}

public struct TransferHello: Codable, Sendable, Equatable {
    public var protocolVersion: Int
    public var sessionID: UUID
    public var sessionName: String
    public var deviceName: String
    public var fileCount: Int
    public var totalBytes: Int64
    /// `nil` equivale a `.files`.
    public var role: Role?
    /// Lo que este equipo sabe hacer además de lo básico (`LinkFeature`); `nil` en versiones anteriores.
    public var features: [String]?
    /// Se ha conectado con el código y quiere una clave propia para las siguientes veces.
    public var wantsKey: Bool?

    public enum Role: String, Codable, Sendable {
        /// Envío o sincronización de archivos de la sesión `sessionID`.
        case files
        /// Canal en vivo (vista previa y estado); `sessionID` identifica el enlace, no una sesión.
        case live
    }

    public init(protocolVersion: Int = TransferProtocol.version, sessionID: UUID, sessionName: String, deviceName: String,
                fileCount: Int, totalBytes: Int64, role: Role? = nil, features: [String]? = LinkFeature.all, wantsKey: Bool? = nil) {
        self.protocolVersion = protocolVersion
        self.sessionID = sessionID
        self.sessionName = sessionName
        self.deviceName = deviceName
        self.fileCount = fileCount
        self.totalBytes = totalBytes
        self.role = role
        self.features = features
        self.wantsKey = wantsKey
    }

    public func supports(_ feature: LinkFeature) -> Bool { features?.contains(feature.rawValue) == true }

    public var isLive: Bool { role == .live }
}

/// Lo que el iPhone le cuenta al Mac mientras se captura (canal en vivo).
public struct LiveCaptureState: Codable, Sendable, Equatable {
    public var sessionID: UUID?
    public var sessionName: String?
    public var shotCount: Int
    public var ring: CaptureRing
    /// Fotos por anillo (clave: `CaptureRing.rawValue`).
    public var ringCounts: [String: Int]
    /// Sectores de guiñada ya cubiertos por anillo.
    public var coveredSectors: [String: [Int]]
    public var sectorsPerRing: Int
    public var currentSector: Int?
    public var elevationDegrees: Double?
    public var opticsLocked: Bool
    public var captureMode: CaptureMode
    public var depthStrategy: DepthStrategy?
    public var autoShutter: Bool
    public var message: String?
    public var messageIsWarning: Bool
    /// Archivos que el iPhone aún no ha podido subir.
    public var pendingUploads: Int
    /// Captura guiada: pasada en curso (1 normal, 2 volteada…), si la cúpula es de pieza volteada y puntos ya hechos.
    public var domePass: Int?
    public var domeFlipped: Bool?
    public var domeCaptured: [Int]?
    /// El usuario descartó el escaneo en el iPhone: el Mac lo manda a la Papelera.
    public var cancelled: Bool?
    /// Fotos pedidas por el Mac: cuáles se están haciendo, cuántas van, y si se ha dicho que no a unas.
    public var photoRequest: UUID?
    public var photoRequestShots: Int?
    public var photoRequestDeclined: UUID?

    public init(sessionID: UUID? = nil, sessionName: String? = nil, shotCount: Int = 0, ring: CaptureRing = .low,
                ringCounts: [String: Int] = [:], coveredSectors: [String: [Int]] = [:], sectorsPerRing: Int = 24,
                currentSector: Int? = nil, elevationDegrees: Double? = nil, opticsLocked: Bool = false,
                captureMode: CaptureMode = .heif48, depthStrategy: DepthStrategy? = nil, autoShutter: Bool = false,
                message: String? = nil, messageIsWarning: Bool = false, pendingUploads: Int = 0,
                domePass: Int? = nil, domeFlipped: Bool? = nil, domeCaptured: [Int]? = nil, cancelled: Bool? = nil) {
        self.sessionID = sessionID
        self.sessionName = sessionName
        self.shotCount = shotCount
        self.ring = ring
        self.ringCounts = ringCounts
        self.coveredSectors = coveredSectors
        self.sectorsPerRing = sectorsPerRing
        self.currentSector = currentSector
        self.elevationDegrees = elevationDegrees
        self.opticsLocked = opticsLocked
        self.captureMode = captureMode
        self.depthStrategy = depthStrategy
        self.autoShutter = autoShutter
        self.message = message
        self.messageIsWarning = messageIsWarning
        self.pendingUploads = pendingUploads
        self.domePass = domePass
        self.domeFlipped = domeFlipped
        self.domeCaptured = domeCaptured
        self.cancelled = cancelled
    }
}

/// Lo que el Mac le devuelve al iPhone: qué ha recibido y qué ve en la reconstrucción previa.
public struct LiveFeedback: Codable, Sendable, Equatable {
    public var sessionID: UUID?
    /// Fotos de la sesión ya verificadas en el Mac.
    public var receivedShots: Int
    /// Estado en una línea ("Vista previa 3D con 40 fotos…").
    public var status: String?
    /// Recomendaciones ordenadas por importancia ("Falta la zona trasera…").
    public var hints: [String]
    /// Fotos usadas en la última reconstrucción previa.
    public var previewShots: Int?
    /// Fracción de la superficie vista por ≥ 3 cámaras con buen ángulo.
    public var coverageWellSeen: Double?
    /// Tamaño estimado de la pieza (mm) si ya hay escala métrica.
    public var sizeMillimeters: [Double]?
    /// Fotos que el Mac ve movidas o que no pudo alinear.
    public var flaggedShots: [Int]
    /// Progreso (0…1) de la reconstrucción previa en curso.
    public var previewProgress: Double?
    /// La carga lleva varias imágenes seguidas (la pieza con sus colores y el mapa de cobertura): lo que ocupa cada una. Un
    /// iPhone anterior lee solo la primera.
    public var imageSizes: [Int]?

    public init(sessionID: UUID? = nil, receivedShots: Int = 0, status: String? = nil, hints: [String] = [],
                previewShots: Int? = nil, coverageWellSeen: Double? = nil, sizeMillimeters: [Double]? = nil,
                flaggedShots: [Int] = [], previewProgress: Double? = nil) {
        self.sessionID = sessionID
        self.receivedShots = receivedShots
        self.status = status
        self.hints = hints
        self.previewShots = previewShots
        self.coverageWellSeen = coverageWellSeen
        self.sizeMillimeters = sizeMillimeters
        self.flaggedShots = flaggedShots
        self.previewProgress = previewProgress
    }
}

extension LiveFeedback {
    /// Las imágenes de la carga, por separado.
    public func images(in payload: Data) -> [Data] {
        guard let sizes = imageSizes, !sizes.isEmpty, sizes.allSatisfy({ $0 > 0 }), sizes.reduce(0, { $0.addingReportingOverflow($1).partialValue }) == payload.count else {
            return payload.isEmpty ? [] : [payload]
        }
        var at = payload.startIndex
        return sizes.map { n in defer { at += n }; return payload.subdata(in: at..<(at + n)) }
    }
}

public enum TransferMessage: Codable, Sendable, Equatable {
    case hello(TransferHello)
    /// `features`: lo que sabe hacer el Mac (`LinkFeature`). `key`: la clave propia de este iPhone, si la pidió.
    case welcome(accepted: Bool, reason: String?, serverName: String, features: [String]? = nil, key: LinkKey? = nil)
    case offer(path: String, size: Int64, sha256: String)
    /// `resumeFrom == size` significa que el Mac ya tiene el archivo verificado.
    case offerReply(path: String, resumeFrom: Int64)
    /// Seguido de `TransferProtocol.chunkSize` bytes de carga como máximo.
    case chunk(path: String, offset: Int64)
    case complete(path: String)
    case fileResult(path: String, ok: Bool, error: String?)
    case finish
    case finished(ok: Bool, missing: [String])
    /// Canal en vivo, iPhone → Mac.
    case liveState(LiveCaptureState)
    /// Canal en vivo, iPhone → Mac: fotograma JPEG de la vista previa en la carga.
    case livePreview(sequence: Int, width: Int, height: Int)
    /// Canal en vivo, Mac → iPhone. La carga, si no está vacía, es un JPEG (render de la reconstrucción previa).
    case liveFeedback(LiveFeedback)
    /// Canal en vivo, Mac → iPhone: fotos que faltan, con una imagen por vista en la carga.
    case photoRequest(PhotoRequest, imageSizes: [Int])
    /// Canal en vivo, iPhone → Mac, y la respuesta con el mismo número.
    case ping(Int)
    case pong(Int)
}

// MARK: - Tramas

public enum TransferFraming {
    public static func encode(_ message: TransferMessage, payload: Data = Data()) throws -> Data {
        let header = try JSONEncoder().encode(message)
        var out = Data(capacity: 12 + header.count + payload.count)
        var hl = UInt32(header.count).bigEndian
        var pl = UInt64(payload.count).bigEndian
        withUnsafeBytes(of: &hl) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &pl) { out.append(contentsOf: $0) }
        out.append(header)
        out.append(payload)
        return out
    }
}

/// Decodificador incremental: acepta bytes en cualquier troceado y devuelve mensajes completos.
public struct TransferFrameDecoder: Sendable {
    private var buffer = Data()

    public init() {}

    public var bufferedByteCount: Int { buffer.count }

    public mutating func append(_ data: Data) throws -> [(TransferMessage, Data)] {
        buffer.append(data)
        var out: [(TransferMessage, Data)] = []
        while buffer.count >= 12 {
            let start = buffer.startIndex
            let headerLength = buffer.withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self))) }
            let payloadLength = buffer.withUnsafeBytes { UInt64(bigEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt64.self)) }
            guard headerLength > 0, headerLength <= TransferProtocol.maxHeaderBytes,
                  payloadLength <= UInt64(TransferProtocol.maxPayloadBytes) else {
                throw ScanCoreError.protocolViolation("trama con longitudes no válidas (\(headerLength), \(payloadLength))")
            }
            let total = 12 + headerLength + Int(payloadLength)
            guard buffer.count >= total else { break }
            let header = buffer.subdata(in: start + 12 ..< start + 12 + headerLength)
            let payload = buffer.subdata(in: start + 12 + headerLength ..< start + total)
            let message = try JSONDecoder().decode(TransferMessage.self, from: header)
            out.append((message, payload))
            buffer.removeSubrange(start ..< start + total)
        }
        return out
    }
}

// MARK: - Receptor (Mac)

/// Recuerda qué archivos ya se verificaron (tamaño, fecha y SHA-256) para no volver a leerlos enteros.
/// Sin esto, sincronizar una sesión foto a foto obligaría a recalcular el SHA-256 de todas las fotos en cada tanda.
public final class VerifiedFileCache: @unchecked Sendable {
    private struct Entry {
        var sha256: String
        var size: Int64
        var modified: Date
    }

    private var entries: [String: Entry] = [:]
    private let lock = NSLock()

    public init() {}

    private static func stamp(_ url: URL) -> (size: Int64, modified: Date)? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value,
              let modified = attrs[.modificationDate] as? Date else { return nil }
        return (size, modified)
    }

    public func record(_ url: URL, sha256: String) {
        guard let s = Self.stamp(url) else { return }
        lock.withLock { entries[url.path] = Entry(sha256: sha256, size: s.size, modified: s.modified) }
    }

    /// SHA-256 del archivo: del caché si no ha cambiado desde que se verificó; si no, se calcula y se recuerda.
    public func sha256(of url: URL) throws -> String {
        if let s = Self.stamp(url), let e = lock.withLock({ entries[url.path] }), e.size == s.size, e.modified == s.modified {
            return e.sha256
        }
        let sha = try FileHasher.sha256Hex(of: url)
        record(url, sha256: sha)
        return sha
    }

    public func forget(_ url: URL) {
        lock.withLock { entries[url.path] = nil }
    }
}

/// Frena los intentos de adivinar el código de emparejamiento en línea: tras varios handshakes TLS fallidos
/// seguidos, `TransferServer` corta toda conexión nueva antes del handshake durante un rato (incluso con el
/// código bueno, para no confirmar un acierto). Con 6 dígitos y sin freno, probarlos todos lleva minutos.
public final class PairingGate: @unchecked Sendable {
    public static let maxFailures = 5
    public static let window: TimeInterval = 60
    public static let lockout: TimeInterval = 30

    private var failures: [Date] = []
    private var lockedUntil = Date.distantPast
    private var announcedLockout = Date.distantPast
    private let lock = NSLock()

    public init() {}

    public func isLocked(now: Date = Date()) -> Bool { lock.withLock { now < lockedUntil } }

    /// `true` solo la primera vez que se pregunta en cada pausa: el iPhone reintenta cada pocos segundos y no hace
    /// falta anotarlo cada vez.
    public func shouldAnnounceLockout(now: Date = Date()) -> Bool {
        lock.withLock {
            guard now < lockedUntil, announcedLockout != lockedUntil else { return false }
            announcedLockout = lockedUntil
            return true
        }
    }

    public func recordFailure(now: Date = Date()) {
        lock.withLock {
            failures = failures.filter { now.timeIntervalSince($0) < Self.window } + [now]
            if failures.count >= Self.maxFailures {
                lockedUntil = now.addingTimeInterval(Self.lockout)
                failures = []
            }
        }
    }
}

/// Máquina de estados del receptor para una conexión. No toca la red: recibe un mensaje y devuelve las respuestas.
/// Escribe en `<sessionsRoot>/<sessionID>/` usando archivos `.part` reanudables y solo los publica tras verificar SHA-256.
public final class TransferReceiver {
    public struct Event: Sendable {
        public enum Kind: Sendable {
            case accepted(TransferHello)
            case rejected(String)
            case fileStored(path: String, bytes: Int64)
            case fileFailed(path: String, reason: String)
            case chunk(bytes: Int)
            /// La sesión está completa y verificada (al terminar un envío o una tanda de sincronización).
            case sessionCompleted(SessionFolder)
            case liveState(LiveCaptureState)
            case livePreview(jpeg: Data, width: Int, height: Int)
            /// La conexión terminó (solo la emite `TransferServer`).
            case disconnected(TransferHello?)
        }

        public var kind: Kind
    }

    public let sessionsRoot: URL
    public let serverName: String
    public private(set) var hello: TransferHello?
    private var offers: [String: (size: Int64, sha256: String)] = [:]
    private var openHandles: [String: FileHandle] = [:]
    /// Archivos cuya escritura falló (p. ej. disco lleno) con el motivo que se devuelve en `fileResult`.
    private var failedFiles: [String: String] = [:]
    /// Ofrecidos que no hacen falta: se conserva la versión de este Mac.
    private var keptFiles: Set<String> = []
    private var directoriesReady = false
    private let verified: VerifiedFileCache
    private let issueKey: @Sendable () -> LinkKey?
    private let onEvent: @Sendable (Event) -> Void

    /// Archivos abiertos a la vez por conexión (un cliente legítimo envía de uno en uno).
    static let maxOpenFiles = 8
    /// Margen que debe quedar libre en el disco del Mac tras recibir la sesión.
    static let freeSpaceReserve: Int64 = 500 * 1024 * 1024

    /// El receptor no conoce el código: cuando le llega un mensaje, el handshake TLS ya demostró que el iPhone
    /// lo tiene (ver `TransferServer`).
    public init(sessionsRoot: URL, serverName: String, verified: VerifiedFileCache = VerifiedFileCache(),
                issueKey: @escaping @Sendable () -> LinkKey? = { nil }, onEvent: @escaping @Sendable (Event) -> Void = { _ in }) {
        self.sessionsRoot = sessionsRoot
        self.serverName = serverName
        self.verified = verified
        self.issueKey = issueKey
        self.onEvent = onEvent
    }

    deinit {
        for h in openHandles.values { try? h.close() }
    }

    public var sessionFolder: SessionFolder? {
        guard let hello, !hello.isLive else { return nil }
        return SessionFolder(root: sessionsRoot.appending(path: hello.sessionID.uuidString, directoryHint: .isDirectory))
    }

    public func handle(_ message: TransferMessage, payload: Data) throws -> [TransferMessage] {
        switch message {
        case .hello(let h):
            guard (TransferProtocol.minimumPeerVersion...TransferProtocol.version).contains(h.protocolVersion) else {
                onEvent(.init(kind: .rejected("versión de protocolo \(h.protocolVersion)")))
                let which = h.protocolVersion > TransferProtocol.version ? "ReconStudio en el Mac" : "scanIT en el iPhone"
                return [.welcome(accepted: false, reason: "Versiones incompatibles: actualiza \(which)", serverName: serverName)]
            }
            if !h.isLive, h.totalBytes > 0, let shortfall = missingDiskSpace(for: h) {
                let text = ByteCountFormatter.string(fromByteCount: shortfall, countStyle: .file)
                onEvent(.init(kind: .rejected("no hay espacio para «\(h.sessionName)» (faltan \(text))")))
                return [.welcome(accepted: false, reason: "No hay espacio en el Mac: faltan \(text)", serverName: serverName)]
            }
            hello = h
            onEvent(.init(kind: .accepted(h)))
            return [.welcome(accepted: true, reason: nil, serverName: serverName, features: LinkFeature.all,
                             key: h.isLive && h.wantsKey == true ? issueKey() : nil)]

        case .offer(let path, let size, let sha):
            let folder = try requireSession()
            guard size >= 0, size <= TransferProtocol.maxFileBytes else {
                throw ScanCoreError.protocolViolation("tamaño no permitido para \(path)")
            }
            try SessionFolder.validateIncomingPath(path)
            let final = try folder.resolve(path)
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: final.path, isDirectory: &isDirectory), isDirectory.boolValue {
                throw ScanCoreError.invalidPath(path)
            }
            guard openHandles.count < Self.maxOpenFiles else {
                throw ScanCoreError.protocolViolation("demasiados archivos abiertos a la vez")
            }
            failedFiles[path] = nil
            // La carpeta se crea con el primer archivo, no con el hello: una conexión que se corta
            // nada más saludar no deja carpetas vacías.
            if !directoriesReady {
                try folder.ensureDirectories()
                directoriesReady = true
            }
            let part = partURL(for: final)
            if let stale = openHandles.removeValue(forKey: path) { try? stale.close() }
            offers[path] = (size, sha)
            if FileManager.default.fileExists(atPath: final.path), (try? verified.sha256(of: final)) == sha {
                try? FileManager.default.removeItem(at: part)
                return [.offerReply(path: path, resumeFrom: size)]
            }
            // La máscara que rehízo el Mac vale más que la que llega (y sustituirla a mitad de una reconstrucción la estropea).
            if keepsOwnMask(path, in: folder) {
                keptFiles.insert(path)
                try? FileManager.default.removeItem(at: part)
                return [.offerReply(path: path, resumeFrom: size)]
            }
            var resume: Int64 = 0
            if let attrs = try? FileManager.default.attributesOfItem(atPath: part.path),
               let partSize = (attrs[.size] as? NSNumber)?.int64Value, partSize <= size {
                resume = partSize
            } else {
                try? FileManager.default.removeItem(at: part)
            }
            return [.offerReply(path: path, resumeFrom: resume)]

        case .chunk(let path, let offset):
            let folder = try requireSession()
            guard let offer = offers[path] else { throw ScanCoreError.protocolViolation("chunk sin offer: \(path)") }
            if failedFiles[path] != nil { return [] } // ya falló: el motivo se da al llegar `complete`
            let part = partURL(for: try folder.resolve(path))
            let handle = try openHandle(for: path, part: part)
            let current = try handle.seekToEnd()
            guard offset >= 0, UInt64(offset) == current else {
                throw ScanCoreError.protocolViolation("offset \(offset) ≠ \(current) en \(path)")
            }
            guard offset + Int64(payload.count) <= offer.size else {
                throw ScanCoreError.protocolViolation("\(path) excede el tamaño anunciado")
            }
            do {
                try handle.write(contentsOf: payload)
            } catch {
                // Disco lleno o desaparecido: no se corta la conexión; el iPhone recibe el motivo en `fileResult`.
                if let h = openHandles.removeValue(forKey: path) { try? h.close() }
                try? FileManager.default.removeItem(at: part)
                let nsError = error as NSError
                let full = nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOSPC)
                    || nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileWriteOutOfSpaceError
                failedFiles[path] = full ? "El Mac se quedó sin espacio en disco" : "El Mac no pudo escribir: \(error.localizedDescription)"
                return []
            }
            onEvent(.init(kind: .chunk(bytes: payload.count)))
            return []

        case .complete(let path):
            let folder = try requireSession()
            guard let offer = offers.removeValue(forKey: path) else { throw ScanCoreError.protocolViolation("complete sin offer: \(path)") }
            if let h = openHandles.removeValue(forKey: path) { try h.close() }
            let final = try folder.resolve(path)
            let part = partURL(for: final)
            let fm = FileManager.default
            if let reason = failedFiles.removeValue(forKey: path) {
                try? fm.removeItem(at: part)
                onEvent(.init(kind: .fileFailed(path: path, reason: reason)))
                return [.fileResult(path: path, ok: false, error: reason)]
            }
            if keptFiles.remove(path) != nil { return [.fileResult(path: path, ok: true, error: nil)] }
            if fm.fileExists(atPath: final.path), !fm.fileExists(atPath: part.path),
               (try? verified.sha256(of: final)) == offer.sha256 {
                return [.fileResult(path: path, ok: true, error: nil)] // ya estaba (offerReply == size)
            }
            // Un archivo vacío no manda ningún chunk: su `.part` aún no existe.
            if offer.size == 0, !fm.fileExists(atPath: part.path) { fm.createFile(atPath: part.path, contents: nil) }
            let actual = (try? FileHasher.sha256Hex(of: part)) ?? ""
            guard actual == offer.sha256 else {
                try? fm.removeItem(at: part)
                onEvent(.init(kind: .fileFailed(path: path, reason: "SHA-256 distinto")))
                return [.fileResult(path: path, ok: false, error: "SHA-256 distinto")]
            }
            if path == SessionManifest.fileName {
                // Se comprueba que este Mac sabe leerlo ANTES de publicarlo: un manifest de una versión más nueva
                // dejaría la sesión invisible en la biblioteca con gigas de fotos ya subidas.
                let remote: SessionManifest
                do {
                    remote = try ScanJSON.decoder().decode(SessionManifest.self, from: Data(contentsOf: part))
                } catch {
                    try? fm.removeItem(at: part)
                    let reason = "ReconStudio no puede leer session.json (\(error.localizedDescription)): actualiza la app del Mac"
                    onEvent(.init(kind: .fileFailed(path: path, reason: reason)))
                    return [.fileResult(path: path, ok: false, error: reason)]
                }
                if fm.fileExists(atPath: final.path), (try? folder.readManifest()) != nil {
                    // El Mac ya tenía esta sesión: se conservan su calibración, cotas y fotos excluidas.
                    try folder.updateManifest { $0 = $0.mergingCapture(from: remote) }
                    try? fm.removeItem(at: part)
                } else {
                    if fm.fileExists(atPath: final.path) { try fm.removeItem(at: final) }
                    try fm.moveItem(at: part, to: final)
                }
            } else {
                if fm.fileExists(atPath: final.path) { try fm.removeItem(at: final) }
                try fm.moveItem(at: part, to: final)
                verified.record(final, sha256: offer.sha256)
            }
            onEvent(.init(kind: .fileStored(path: path, bytes: offer.size)))
            return [.fileResult(path: path, ok: true, error: nil)]

        case .finish:
            let folder = try requireSession()
            guard let manifest = try? folder.readManifest() else {
                return [.finished(ok: false, missing: [SessionManifest.fileName])]
            }
            let missing = folder.verifyIntegrity(manifest, cache: verified).map(\.file)
            if missing.isEmpty { onEvent(.init(kind: .sessionCompleted(folder))) }
            return [.finished(ok: missing.isEmpty, missing: missing)]

        case .liveState(let state):
            guard hello?.isLive == true else { throw ScanCoreError.protocolViolation("liveState fuera del canal en vivo") }
            onEvent(.init(kind: .liveState(state)))
            return []

        case .livePreview(_, let width, let height):
            guard hello?.isLive == true else { throw ScanCoreError.protocolViolation("livePreview fuera del canal en vivo") }
            if !payload.isEmpty { onEvent(.init(kind: .livePreview(jpeg: payload, width: width, height: height))) }
            return []

        case .ping(let n):
            guard hello?.isLive == true else { throw ScanCoreError.protocolViolation("ping fuera del canal en vivo") }
            return [.pong(n)]

        case .welcome, .offerReply, .fileResult, .finished, .liveFeedback, .photoRequest, .pong:
            throw ScanCoreError.protocolViolation("mensaje inesperado en el receptor")
        }
    }

    /// Bytes que faltan en el disco para recibir la sesión anunciada (descontando lo que ya esté recibido); `nil` si cabe.
    /// `path` es la máscara de una foto que no ha cambiado, y la que hay aquí es la que dice el manifest del Mac.
    private func keepsOwnMask(_ path: String, in folder: SessionFolder) -> Bool {
        guard path.hasPrefix("masks/"), let shot = (try? folder.readManifest())?.shots.first(where: { $0.maskFile == path && $0.hasPartMask }),
              let sha = shot.maskSHA256, let mask = try? folder.resolve(path), (try? verified.sha256(of: mask)) == sha,
              let frame = try? folder.resolve(shot.frameFile), (try? verified.sha256(of: frame)) == shot.sha256 else { return false }
        return true
    }

    private func missingDiskSpace(for hello: TransferHello) -> Int64? {
        let fm = FileManager.default
        guard let values = try? sessionsRoot.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let free = values.volumeAvailableCapacityForImportantUsage else { return nil }
        let folder = sessionsRoot.appending(path: hello.sessionID.uuidString, directoryHint: .isDirectory)
        var existing: Int64 = 0
        if let e = fm.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey]) {
            for case let url as URL in e { existing += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        }
        let needed = max(0, hello.totalBytes - existing) + Self.freeSpaceReserve
        return needed > free ? needed - free : nil
    }

    private func requireSession() throws -> SessionFolder {
        guard hello != nil else { throw ScanCoreError.protocolViolation("falta hello") }
        guard let folder = sessionFolder else { throw ScanCoreError.protocolViolation("el canal en vivo no admite archivos") }
        return folder
    }

    private func partURL(for final: URL) -> URL {
        final.deletingLastPathComponent().appending(path: "." + final.lastPathComponent + ".part")
    }

    private func openHandle(for path: String, part: URL) throws -> FileHandle {
        if let h = openHandles[path] { return h }
        if !FileManager.default.fileExists(atPath: part.path) {
            FileManager.default.createFile(atPath: part.path, contents: nil)
        }
        let h = try FileHandle(forWritingTo: part)
        openHandles[path] = h
        return h
    }
}

// MARK: - Lista de envío (iPhone)

public struct TransferFile: Sendable, Equatable {
    public var path: String
    public var size: Int64
    public var sha256: String
}

/// Lo que hay que enviar de una sesión: la lista de archivos y los bytes exactos de `session.json`.
public struct PreparedSession: Sendable {
    public var manifest: SessionManifest
    /// Contenido de `session.json` que se envía (leído una sola vez; coherente con `files`).
    public var manifestData: Data
    public var files: [TransferFile]
}

public enum TransferPlan {
    /// Lee `session.json` una sola vez y prepara la lista de archivos (sin el manifest, que va al final).
    ///
    /// Si una máscara, un mapa de profundidad o un meta figuran en el manifest pero ya no están en el iPhone, se
    /// quita esa referencia del manifest que se envía: son opcionales, y dejarla haría que el Mac la echara en
    /// falta para siempre. Una foto que falta sí es un error.
    public static func prepare(_ folder: SessionFolder) throws -> PreparedSession {
        var data = try Data(contentsOf: folder.manifestURL)
        var manifest = try ScanJSON.decoder().decode(SessionManifest.self, from: data)
        var files: [TransferFile] = []
        var changed = false
        let fm = FileManager.default
        func size(_ path: String) -> Int64? {
            guard let url = try? folder.resolve(path), let attrs = try? fm.attributesOfItem(atPath: url.path) else { return nil }
            return (attrs[.size] as? NSNumber)?.int64Value
        }
        for i in manifest.shots.indices {
            let shot = manifest.shots[i]
            guard size(shot.frameFile) != nil else { throw ScanCoreError.missingFile(shot.frameFile) }
            files.append(TransferFile(path: shot.frameFile, size: shot.byteCount, sha256: shot.sha256))
            if let path = shot.maskFile {
                if let bytes = size(path) {
                    files.append(TransferFile(path: path, size: bytes, sha256: try shot.maskSHA256 ?? FileHasher.sha256Hex(of: try folder.resolve(path))))
                } else {
                    manifest.shots[i].maskFile = nil
                    manifest.shots[i].maskSHA256 = nil
                    changed = true
                }
            }
            if let path = shot.depthFile {
                if let bytes = size(path) {
                    files.append(TransferFile(path: path, size: bytes, sha256: try shot.depthSHA256 ?? FileHasher.sha256Hex(of: try folder.resolve(path))))
                } else {
                    manifest.shots[i].depthFile = nil
                    manifest.shots[i].depthSHA256 = nil
                    changed = true
                }
            }
            if let path = shot.metaFile {
                if let bytes = size(path) {
                    files.append(TransferFile(path: path, size: bytes, sha256: try FileHasher.sha256Hex(of: try folder.resolve(path))))
                } else {
                    manifest.shots[i].metaFile = nil
                    changed = true
                }
            }
        }
        if changed { data = try ScanJSON.encoder().encode(manifest) }
        return PreparedSession(manifest: manifest, manifestData: data, files: files)
    }
}
