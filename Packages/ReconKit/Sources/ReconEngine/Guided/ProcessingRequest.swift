import Foundation
import ScanCore

/// A request to reprocess a session, left by another program (an AI connected over MCP) for ReconStudio to carry out:
/// processing uses RealityKit and takes minutes, so the app runs it, with its queue and progress.
/// `exports/processing_request.json`. The app only honors it if the user allows the AI to change the part.
public struct ProcessingRequest: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable {
        /// Written; the app has not seen it yet (or is not open).
        case pending
        /// The app queued it (and excluded the requested photos).
        case accepted
        /// The app did not do it (the user does not allow AI changes, or something else was already processing).
        case rejected
    }

    public var date: Date
    /// `reduced | medium | full | raw`, or `nil` for the usual one.
    public var detail: String?
    public var excludePhotos: [Int]
    public var reason: String
    public var status: Status
    public var message: String?
    /// The reconstruction that existed when it was requested (to know when there is a new one).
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
