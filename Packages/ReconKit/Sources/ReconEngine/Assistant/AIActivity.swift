import Foundation
import ScanCore

/// Lo que está haciendo la IA conectada por MCP, para que la app lo enseñe en vivo (`exports/ai_activity.json`). El
/// servidor MCP es otro proceso: lo escribe en la carpeta del escaneo y la app lo lee en cuanto cambia.
public struct AIActivity: Codable, Sendable, Equatable {
    public struct Step: Codable, Sendable, Equatable, Identifiable {
        public var id: Int
        public var tool: String
        /// Qué hace, en una frase para el usuario.
        public var title: String
        /// Por qué, si lo dijo.
        public var reason: String?
        public var startedAt: Date
        public var finishedAt: Date?
        public var failed: Bool
        /// Avance o resultado, en una línea.
        public var detail: String?
        public var look: AssistantToolbox.Look?
        /// Imagen que vio (archivo dentro de `exports/ai_activity/`).
        public var image: String?
    }

    /// Programa conectado ("claude-code", "codex", "gemini-cli"…).
    public var client: String
    /// Proceso del servidor: si ya no existe, lo que quedara a medias no sigue.
    public var process: Int32
    public var steps: [Step]
    public var updatedAt: Date

    public static func url(_ folder: SessionFolder) -> URL { folder.exportsDirectory.appending(path: "ai_activity.json") }
    public static func imagesDirectory(_ folder: SessionFolder) -> URL { folder.exportsDirectory.appending(path: "ai_activity", directoryHint: .isDirectory) }

    public static func load(_ folder: SessionFolder) -> AIActivity? {
        guard let data = try? Data(contentsOf: url(folder)) else { return nil }
        return try? ScanJSON.decoder().decode(AIActivity.self, from: data)
    }

    /// Trabajando ahora mismo, o hace un momento (entre llamada y llamada el LLM piensa).
    public func isLive(now: Date = Date()) -> Bool {
        guard kill(process, 0) == 0 || errno == EPERM else { return false }
        return steps.last?.finishedAt == nil || now.timeIntervalSince(updatedAt) < 90
    }

    /// Nombre para enseñar.
    public var clientName: String { Self.displayName(client) }
    static func displayName(_ raw: String) -> String {
        let c = raw.lowercased()
        return c.contains("claude") ? "Claude" : c.contains("codex") || c.contains("openai") || c.contains("gpt") ? "Codex" : c.contains("gemini") ? "Gemini"
            : c.contains("cursor") ? "Cursor" : raw.isEmpty ? "La IA" : raw
    }

    /// La misma frase para todas las herramientas: lo que ve el usuario, sin nombres internos.
    public static func title(_ tool: String, _ args: JSONValue) -> String {
        func photos(_ key: String) -> String { (args[key]?.array ?? []).compactMap(\.int).map { "#\($0)" }.joined(separator: ", ") }
        let explicit = args["title"]?.string.flatMap { $0.isEmpty ? nil : $0 }
        return switch tool {
        case "get_session_context", "get_diagnostics", "list_photos": "Leyendo los datos del escaneo"
        case "get_photos", "get_part_photos": "Mirando las fotos \(photos("indices"))"
        case "face_photo": "Midiendo una cara en la foto"
        case "zoom_photo": "Mirando un detalle de cerca"
        case "locate_points": "Midiendo puntos entre fotos"
        case "section_part": "Cortando la pieza para medirla"
        case "render_view", "view_part", "render_region", "inspect_print_mesh": "Mirando la pieza en 3D"
        case "request_photos": "Pidiendo las fotos que faltan"
        case "find_defects": "Buscando bultos y hoyos"
        case "inspect_topology": "Comprobando si se puede imprimir"
        case "compare_with_photos": "Comparando la pieza con las fotos"
        case "compare_with_depth": "Comparando la pieza con el sensor de profundidad"
        case "measure_features", "check_known_dimensions": "Midiendo la pieza"
        case "modeling_guide": "Preparando el modelo exacto"
        case "build_model": "Dibujando el modelo exacto"
        case "edit_model": "Cambiando el modelo exacto"
        case "get_model", "list_edits": "Repasando lo hecho"
        case "fit_model": "Ajustando las medidas a las fotos"
        case "apply_model": explicit ?? "Aplicando el modelo exacto"
        case "import_model": explicit ?? "Trayendo una malla hecha fuera"
        case "use_model": "Cambiando de versión"
        case "set_scale": "Corrigiendo la escala"
        case "apply_print_fix", "edit_mesh", "perfect_shape": explicit ?? "Retocando la pieza"
        case "clean_remnants": explicit ?? "Quitando restos de hoja y mesa"
        case "set_crop": "Cambiando el recorte"
        case "add_known_dimension": "Guardando una medida real"
        case "undo_edit": "Deshaciendo un cambio"
        case "export_part": "Preparando el archivo para imprimir"
        case "request_processing": "Pidiendo volver a procesar"
        case "report_findings": "Resumiendo qué hay que revisar"
        default: explicit ?? tool
        }
    }
}

/// Escribe la actividad de un escaneo (solo el servidor MCP).
public final class AIActivityRecorder: @unchecked Sendable {
    public var client = ""
    private let lock = NSLock()
    private var activities: [URL: AIActivity] = [:]

    public init() {}

    private func change(_ folder: SessionFolder, _ body: (inout AIActivity) -> Void) {
        lock.withLock {
            var a = activities[folder.root] ?? AIActivity.load(folder) ?? AIActivity(client: client, process: getpid(), steps: [], updatedAt: Date())
            // Lo que otro servidor dejó a medias ya no va a terminar.
            if a.process != getpid() { for i in a.steps.indices where a.steps[i].finishedAt == nil { a.steps[i].finishedAt = a.updatedAt } }
            (a.client, a.process) = (client, getpid())
            body(&a)
            a.updatedAt = Date()
            if a.steps.count > 80 { a.steps.removeFirst(a.steps.count - 80) }
            activities[folder.root] = a
            try? ScanJSON.encoder().encode(a).write(to: AIActivity.url(folder), options: .atomic)
        }
    }

    public func begin(_ folder: SessionFolder, tool: String, args: JSONValue) -> Int {
        var id = 0
        change(folder) { a in
            id = (a.steps.last?.id ?? 0) + 1
            a.steps.append(.init(id: id, tool: tool, title: AIActivity.title(tool, args), reason: args["reason"]?.string, startedAt: Date(),
                                 finishedAt: nil, failed: false, detail: nil, look: nil, image: nil))
        }
        return id
    }

    public func progress(_ folder: SessionFolder, _ id: Int, _ text: String) {
        change(folder) { a in if let i = a.steps.lastIndex(where: { $0.id == id }) { a.steps[i].detail = text } }
    }

    /// - Parameter outcome: el resultado en palabras para el usuario. El texto de las herramientas es para el LLM: solo se
    ///   enseña si falló, para saber por qué.
    public func end(_ folder: SessionFolder, _ id: Int, parts: [ContentPart], failed: Bool, look: AssistantToolbox.Look?, outcome: String? = nil) {
        let text = outcome ?? (failed ? parts.compactMap { if case .text(let t) = $0 { t } else { nil } }.first ?? "" : "")
        let image = parts.compactMap { part -> (Data, String)? in if case .image(let d, let type) = part { (d, type) } else { nil } }.first
        var name: String?
        if let image {
            let directory = AIActivity.imagesDirectory(folder)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            name = "\(id).\(image.1.hasSuffix("png") ? "png" : "jpg")"
            try? image.0.write(to: directory.appending(path: name!), options: .atomic)
            // Solo las últimas: son para mirar, no un archivo.
            let files = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
                .compactMap { u in Int(u.deletingPathExtension().lastPathComponent).map { (u, $0) } }.sorted { $0.1 > $1.1 }
            for f in files.dropFirst(24) { try? FileManager.default.removeItem(at: f.0) }
        }
        change(folder) { a in
            guard let i = a.steps.lastIndex(where: { $0.id == id }) else { return }
            a.steps[i].finishedAt = Date()
            a.steps[i].failed = failed
            a.steps[i].detail = String(text.split(separator: "\n").first.map(String.init)?.prefix(220) ?? "")
            a.steps[i].look = look
            a.steps[i].image = name
        }
    }
}
