import Foundation
#if canImport(AppKit)
import AppKit
#endif

/// Known slicer for opening the 3MF/STL directly from scanIT.
public struct SlicerApp: Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    /// Possible bundle identifiers, the most common first (they have changed between versions).
    public var bundleIdentifiers: [String]
    /// Names of the `.app` to look for in /Applications if the identifier does not match.
    public var appNames: [String]

    public init(id: String, name: String, bundleIdentifiers: [String], appNames: [String]) {
        self.id = id
        self.name = name
        self.bundleIdentifiers = bundleIdentifiers
        self.appNames = appNames
    }
}

public enum SlicerApps {
    /// Catalog. Identifiers and `.app` names taken from the Homebrew casks (app, `quit` and the preference paths that `zap`
    /// deletes); the alternatives cover versions that changed them. If none matches, the `.app` is searched by name.
    public static let all: [SlicerApp] = [
        SlicerApp(id: "bambu-studio", name: "Bambu Studio",
                  bundleIdentifiers: ["com.bambulab.bambu-studio"], appNames: ["BambuStudio.app"]),
        SlicerApp(id: "orcaslicer", name: "OrcaSlicer",
                  bundleIdentifiers: ["com.softfever3d.orca-slicer", "com.orcaslicer.OrcaSlicer", "com.softfever3d.orcaslicer"],
                  appNames: ["OrcaSlicer.app"]),
        // PrusaSlicer declares the identifier with a trailing slash (that is how Homebrew closes it); it is also tried
        // without it.
        SlicerApp(id: "prusaslicer", name: "PrusaSlicer",
                  bundleIdentifiers: ["com.prusa3d.slic3r/", "com.prusa3d.slic3r"], appNames: ["PrusaSlicer.app"]),
        SlicerApp(id: "cura", name: "UltiMaker Cura",
                  bundleIdentifiers: ["nl.ultimaker.cura.dmg", "nl.ultimaker.cura"],
                  appNames: ["UltiMaker Cura.app", "Ultimaker Cura.app"]),
    ]

    public struct Installed: Sendable, Hashable, Identifiable {
        public var app: SlicerApp
        public var url: URL
        public var id: String { app.id }
    }

    /// Catalog slicers installed on this Mac, in catalog order. Without AppKit, none.
    public static func installed() -> [Installed] {
        all.compactMap { app in location(of: app).map { Installed(app: app, url: $0) } }
    }

    /// Where it is installed: first by identifier (Launch Services finds it wherever it is), then by name in /Applications
    /// and ~/Applications.
    public static func location(of app: SlicerApp) -> URL? {
        #if canImport(AppKit)
        for id in app.bundleIdentifiers {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) { return url }
        }
        #endif
        let fm = FileManager.default
        let roots = [URL(filePath: "/Applications", directoryHint: .isDirectory),
                     fm.homeDirectoryForCurrentUser.appending(path: "Applications", directoryHint: .isDirectory)]
        for root in roots {
            for name in app.appNames {
                let url = root.appending(path: name, directoryHint: .isDirectory)
                if fm.fileExists(atPath: url.path) { return url }
            }
        }
        return nil
    }

    public enum OpenError: Error, LocalizedError, Equatable {
        case notInstalled(String)
        case unsupportedPlatform

        public var errorDescription: String? {
            switch self {
            case let .notInstalled(name): "\(name) is not installed on this Mac."
            case .unsupportedPlatform: "Opening a slicer is only possible on macOS."
            }
        }
    }

    /// Opens the file (3MF or STL) with the slicer and brings it to the front.
    @MainActor
    public static func open(_ fileURL: URL, with app: SlicerApp) async throws {
        #if canImport(AppKit)
        guard let appURL = location(of: app) else { throw OpenError.notInstalled(app.name) }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        _ = try await NSWorkspace.shared.open([fileURL], withApplicationAt: appURL, configuration: configuration)
        #else
        throw OpenError.unsupportedPlatform
        #endif
    }
}
