import Foundation
#if canImport(AppKit)
import AppKit
#endif

/// Slicer conocido para abrir el 3MF/STL directamente desde scanIT.
public struct SlicerApp: Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    /// Identificadores de paquete posibles, el más habitual primero (han cambiado entre versiones).
    public var bundleIdentifiers: [String]
    /// Nombres del `.app` para buscarlo en /Applications si el identificador no coincide.
    public var appNames: [String]

    public init(id: String, name: String, bundleIdentifiers: [String], appNames: [String]) {
        self.id = id
        self.name = name
        self.bundleIdentifiers = bundleIdentifiers
        self.appNames = appNames
    }
}

public enum SlicerApps {
    /// Catálogo. Identificadores y nombres de `.app` tomados de los "casks" de Homebrew (app, `quit` y rutas de
    /// preferencias que borra `zap`); los alternativos cubren versiones que los cambiaron. Si ninguno coincide, se
    /// busca el `.app` por nombre.
    public static let all: [SlicerApp] = [
        SlicerApp(id: "bambu-studio", name: "Bambu Studio",
                  bundleIdentifiers: ["com.bambulab.bambu-studio"], appNames: ["BambuStudio.app"]),
        SlicerApp(id: "orcaslicer", name: "OrcaSlicer",
                  bundleIdentifiers: ["com.softfever3d.orca-slicer", "com.orcaslicer.OrcaSlicer", "com.softfever3d.orcaslicer"],
                  appNames: ["OrcaSlicer.app"]),
        // PrusaSlicer declara el identificador con una barra final (así lo cierra Homebrew); se prueba también sin ella.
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

    /// Slicers del catálogo instalados en este Mac, en el orden del catálogo. Sin AppKit, ninguno.
    public static func installed() -> [Installed] {
        all.compactMap { app in location(of: app).map { Installed(app: app, url: $0) } }
    }

    /// Dónde está instalado: primero por identificador (Launch Services lo encuentra esté donde esté), luego por
    /// nombre en /Applications y ~/Applications.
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
            case let .notInstalled(name): "\(name) no está instalado en este Mac."
            case .unsupportedPlatform: "Abrir un slicer solo es posible en macOS."
            }
        }
    }

    /// Abre el archivo (3MF o STL) con el slicer y lo trae al frente.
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
