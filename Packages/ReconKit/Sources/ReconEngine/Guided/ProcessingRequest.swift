import Foundation
import ScanCore

/// Petición de volver a procesar una sesión que deja otro programa (Claude Code por `scanit mcp`) para que la haga
/// ReconStudio: el proceso usa RealityKit y tarda minutos, así que lo lleva la app, con su cola y su progreso.
/// `exports/processing_request.json`. La app solo la atiende si el usuario permite que el asistente cambie la pieza.
public struct ProcessingRequest: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable {
        /// Escrita, la app aún no la ha visto (o no está abierta).
        case pending
        /// La app la puso en cola (y excluyó las fotos pedidas).
        case accepted
        /// La app no la hizo (el usuario no permite cambios del asistente, o ya se estaba procesando otra cosa).
        case rejected
    }

    public var date: Date
    /// `reduced | medium | full | raw`, o `nil` para el de siempre.
    public var detail: String?
    public var excludePhotos: [Int]
    public var reason: String
    public var status: Status
    public var message: String?
    /// Reconstrucción que había al pedirlo (para saber cuándo hay una nueva).
    public var reconstructionBefore: String?

    public init(detail: String?, excludePhotos: [Int], reason: String, reconstructionBefore: String?) {
        self.date = Date()
        self.detail = detail
        self.excludePhotos = excludePhotos
        self.reason = reason
        self.status = .pending
        self.reconstructionBefore = reconstructionBefore
    }

    public static func url(_ folder: SessionFolder) -> URL { folder.exportsDirectory.appending(path: "processing_request.json") }

    public static func load(_ folder: SessionFolder) -> ProcessingRequest? {
        guard let data = try? Data(contentsOf: url(folder)) else { return nil }
        return try? ScanJSON.decoder().decode(ProcessingRequest.self, from: data)
    }

    public func save(_ folder: SessionFolder) throws {
        try ScanJSON.encoder().encode(self).write(to: Self.url(folder), options: .atomic)
    }
}
