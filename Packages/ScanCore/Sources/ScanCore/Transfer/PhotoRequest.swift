import Foundation

/// Fotos que faltan de una pieza ya escaneada. Las pide el Mac (la IA al revisar la pieza, o el usuario desde el diagnóstico),
/// llegan al iPhone por el enlace en vivo con una imagen de cómo se tiene que ver cada una, y vuelven como un escaneo corto
/// (`SessionManifest.complements`) que el Mac suma al original y procesa.
///
/// Se guarda en `exports/photo_request.json` del escaneo; las imágenes, en `exports/photo_request/`.
public struct PhotoRequest: Codable, Sendable, Equatable, Identifiable {
    public struct View: Codable, Sendable, Equatable, Identifiable {
        public var id: Int
        /// Qué se ve, en pocas palabras: «La base», «El conector, de frente».
        public var title: String
        /// Cómo hacerla, si no es evidente: «Túmbala sobre un lado».
        public var how: String?
        /// Desde dónde (grados, sistema del STL): 0° de frente, 90° desde +X; elevación 90° desde arriba.
        public var azimuthDegrees: Double
        public var elevationDegrees: Double

        public init(id: Int, title: String, how: String? = nil, azimuthDegrees: Double, elevationDegrees: Double) {
            self.id = id
            self.title = title
            self.how = how
            self.azimuthDegrees = azimuthDegrees
            self.elevationDegrees = elevationDegrees
        }
    }

    public enum Status: String, Codable, Sendable {
        /// Pedidas: esperando a que se hagan.
        case waiting
        /// Se hicieron y ya están en el escaneo.
        case received
        /// El usuario ha dicho que no.
        case declined
        case cancelled
    }

    /// De cada vista hacen falta varias, moviéndose un poco: con una sola no se puede medir la profundidad.
    public static let shotsPerView = 3
    public static let maximumViews = 6

    public var id: UUID
    /// Escaneo al que se suman.
    public var sessionID: UUID
    public var sessionName: String
    public var date: Date
    /// Quién las pide: «Claude», o vacío si fue el usuario.
    public var author: String
    public var reason: String
    public var views: [View]
    public var status: Status
    /// Fotos hechas hasta ahora (lo va diciendo el iPhone).
    public var shotsDone: Int?
    /// Cuándo llegó a un iPhone.
    public var sentAt: Date?
    public var receivedAt: Date?
    /// Fotos sumadas al escaneo.
    public var added: Int?

    public init(sessionID: UUID, sessionName: String, author: String, reason: String, views: [View], date: Date = Date()) {
        id = UUID()
        self.sessionID = sessionID
        self.sessionName = sessionName
        // La fecha identifica la petición y se guarda con milisegundos.
        self.date = Date(timeIntervalSince1970: (date.timeIntervalSince1970 * 1000).rounded() / 1000)
        self.author = author
        self.reason = reason
        self.views = views
        status = .waiting
    }

    public var shotsWanted: Int { views.count * Self.shotsPerView }

    // MARK: - En el Mac

    public static func url(_ folder: SessionFolder) -> URL { folder.exportsDirectory.appending(path: "photo_request.json") }
    public static func imagesDirectory(_ folder: SessionFolder) -> URL { folder.exportsDirectory.appending(path: "photo_request", directoryHint: .isDirectory) }

    public static func load(_ folder: SessionFolder) -> PhotoRequest? {
        guard let data = try? Data(contentsOf: url(folder)) else { return nil }
        return try? ScanJSON.decoder().decode(PhotoRequest.self, from: data)
    }

    public func save(_ folder: SessionFolder) throws {
        try FileManager.default.createDirectory(at: folder.exportsDirectory, withIntermediateDirectories: true)
        try ScanJSON.encoder().encode(self).write(to: Self.url(folder), options: .atomic)
    }

    /// Cambia la petición guardada si sigue siendo esta y sigue esperando.
    @discardableResult
    public static func update(_ folder: SessionFolder, id: UUID, _ change: (inout PhotoRequest) -> Void) -> PhotoRequest? {
        guard var r = load(folder), r.id == id, r.status == .waiting else { return nil }
        let before = r
        change(&r)
        if r != before { try? r.save(folder) }
        return r
    }

    /// Una imagen (JPEG) por vista, en orden.
    public func images(_ folder: SessionFolder) -> [Data] {
        views.map { (try? Data(contentsOf: Self.imagesDirectory(folder).appending(path: "\($0.id).jpg"))) ?? Data() }
    }

    // MARK: - Por el enlace

    /// Las imágenes van seguidas en la carga; `sizes` dice lo que ocupa cada una.
    public static func split(_ payload: Data, sizes: [Int]) -> [Data]? {
        guard sizes.allSatisfy({ $0 >= 0 }), sizes.reduce(0, { $0.addingReportingOverflow($1).partialValue }) == payload.count else { return nil }
        var at = payload.startIndex
        return sizes.map { n in defer { at += n }; return payload.subdata(in: at..<(at + n)) }
    }
}
