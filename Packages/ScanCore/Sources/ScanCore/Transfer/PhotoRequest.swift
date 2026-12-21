import Foundation

/// Missing photos of an already scanned part. The Mac requests them (the AI when reviewing the part, or the user from the
/// diagnosis), they reach the iPhone over the live link with an image of how each one should look, and they come back as a
/// short scan (`SessionManifest.complements`) that the Mac adds to the original and processes.
///
/// Saved in the scan's `exports/photo_request.json`; the images, in `exports/photo_request/`.
public struct PhotoRequest: Codable, Sendable, Equatable, Identifiable {
    public struct View: Codable, Sendable, Equatable, Identifiable {
        public var id: Int
        /// What is seen, in a few words: "The base", "The connector, from the front".
        public var title: String
        /// How to take it, if not obvious: "Lay it on one side".
        public var how: String?
        /// From where (degrees, STL coordinate system): 0° from the front, 90° from +X; elevation 90° from above.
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
        /// Requested: waiting for them to be taken.
        case waiting
        /// They were taken and are already in the scan.
        case received
        /// The user said no.
        case declined
        case cancelled
    }

    /// Several of each view are needed, moving a little: with just one, depth cannot be measured.
    public static let shotsPerView = 3
    public static let maximumViews = 6

    public var id: UUID
    /// Scan they are added to.
    public var sessionID: UUID
    public var sessionName: String
    public var date: Date
    /// Who requests them: "Claude", or empty if it was the user.
    public var author: String
    public var reason: String
    public var views: [View]
    public var status: Status
    /// Photos taken so far (the iPhone reports it).
    public var shotsDone: Int?
    /// When it reached an iPhone.
    public var sentAt: Date?
    public var receivedAt: Date?
    /// Photos added to the scan.
    public var added: Int?

    public init(sessionID: UUID, sessionName: String, author: String, reason: String, views: [View], date: Date = Date()) {
        id = UUID()
        self.sessionID = sessionID
        self.sessionName = sessionName
        // The date identifies the request and is saved with milliseconds.
        self.date = Date(timeIntervalSince1970: (date.timeIntervalSince1970 * 1000).rounded() / 1000)
        self.author = author
        self.reason = reason
        self.views = views
        status = .waiting
    }

    public var shotsWanted: Int { views.count * Self.shotsPerView }

    // MARK: - On the Mac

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

    /// Changes the saved request if it is still this one and is still waiting.
    @discardableResult
    public static func update(_ folder: SessionFolder, id: UUID, _ change: (inout PhotoRequest) -> Void) -> PhotoRequest? {
        guard var r = load(folder), r.id == id, r.status == .waiting else { return nil }
        let before = r
        change(&r)
        if r != before { try? r.save(folder) }
        return r
    }

    /// One image (JPEG) per view, in order.
    public func images(_ folder: SessionFolder) -> [Data] {
        views.map { (try? Data(contentsOf: Self.imagesDirectory(folder).appending(path: "\($0.id).jpg"))) ?? Data() }
    }

    // MARK: - Over the link

    /// The images go back to back in the payload; `sizes` says how much each one takes.
    public static func split(_ payload: Data, sizes: [Int]) -> [Data]? {
        guard sizes.allSatisfy({ $0 >= 0 }), sizes.reduce(0, { $0.addingReportingOverflow($1).partialValue }) == payload.count else { return nil }
        var at = payload.startIndex
        return sizes.map { n in defer { at += n }; return payload.subdata(in: at..<(at + n)) }
    }
}
