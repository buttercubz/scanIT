import Foundation
import ScanCore

/// What the AI connected over MCP is doing, so the app can show it live (`exports/ai_activity.json`). The MCP server is
/// another process: it writes it in the scan folder and the app reads it as soon as it changes.
public struct AIActivity: Codable, Sendable, Equatable {
    public struct Step: Codable, Sendable, Equatable, Identifiable {
        public var id: Int
        public var tool: String
        /// What it is doing, in one sentence for the user.
        public var title: String
        /// Why, if it said.
        public var reason: String?
        public var startedAt: Date
        public var finishedAt: Date?
        public var failed: Bool
        /// Progress or result, in one line.
        public var detail: String?
        public var look: AssistantToolbox.Look?
        /// Image it saw (file inside `exports/ai_activity/`).
        public var image: String?
    }

    /// Connected program ("claude-code", "codex", "gemini-cli"…).
    public var client: String
    /// Server process: if it no longer exists, whatever was left halfway does not continue.
    public var process: Int32
    public var steps: [Step]
    public var updatedAt: Date

    public static func url(_ folder: SessionFolder) -> URL { folder.exportsDirectory.appending(path: "ai_activity.json") }
    public static func imagesDirectory(_ folder: SessionFolder) -> URL { folder.exportsDirectory.appending(path: "ai_activity", directoryHint: .isDirectory) }

    public static func load(_ folder: SessionFolder) -> AIActivity? {
        guard let data = try? Data(contentsOf: url(folder)) else { return nil }
        return try? ScanJSON.decoder().decode(AIActivity.self, from: data)
    }

    /// Working right now, or a moment ago (between calls the LLM is thinking).
    public func isLive(now: Date = Date()) -> Bool {
        guard kill(process, 0) == 0 || errno == EPERM else { return false }
        return steps.last?.finishedAt == nil || now.timeIntervalSince(updatedAt) < 90
    }

    /// Display name.
    public var clientName: String { Self.displayName(client) }
    static func displayName(_ raw: String) -> String {
        let c = raw.lowercased()
        return c.contains("claude") ? "Claude" : c.contains("codex") || c.contains("openai") || c.contains("gpt") ? "Codex" : c.contains("gemini") ? "Gemini"
            : c.contains("cursor") ? "Cursor" : raw.isEmpty ? "The AI" : raw
    }

    /// The same phrase for all tools: what the user sees, without internal names.
    public static func title(_ tool: String, _ args: JSONValue) -> String {
        func photos(_ key: String) -> String { (args[key]?.array ?? []).compactMap(\.int).map { "#\($0)" }.joined(separator: ", ") }
        let explicit = args["title"]?.string.flatMap { $0.isEmpty ? nil : $0 }
        return switch tool {
        case "get_session_context", "get_diagnostics", "list_photos": "Reading the scan data"
        case "get_photos", "get_part_photos": "Looking at photos \(photos("indices"))"
        case "face_photo": "Measuring a face in the photo"
        case "zoom_photo": "Looking closely at a detail"
        case "locate_points": "Measuring points between photos"
        case "section_part": "Sectioning the part to measure it"
        case "render_view", "view_part", "render_region", "inspect_print_mesh": "Looking at the part in 3D"
        case "request_photos": "Asking for the missing photos"
        case "find_defects": "Looking for bumps and dents"
        case "inspect_topology": "Checking whether it can be printed"
        case "compare_with_photos": "Comparing the part with the photos"
        case "compare_with_depth": "Comparing the part with the depth sensor"
        case "measure_features", "check_known_dimensions": "Measuring the part"
        case "modeling_guide": "Preparing the exact model"
        case "build_model": "Drawing the exact model"
        case "edit_model": "Changing the exact model"
        case "get_model", "list_edits": "Reviewing what was done"
        case "fit_model": "Fitting the measurements to the photos"
        case "apply_model": explicit ?? "Applying the exact model"
        case "import_model": explicit ?? "Bringing in a mesh made elsewhere"
        case "use_model": "Switching versions"
        case "set_scale": "Correcting the scale"
        case "apply_print_fix", "edit_mesh", "perfect_shape": explicit ?? "Touching up the part"
        case "clean_remnants": explicit ?? "Removing sheet and table remnants"
        case "set_crop": "Changing the crop"
        case "add_known_dimension": "Saving a real measurement"
        case "undo_edit": "Undoing a change"
        case "export_part": "Preparing the file for printing"
        case "request_processing": "Asking to process again"
        case "report_findings": "Summarizing what to check"
        default: explicit ?? tool
        }
    }
}

/// Writes the activity of a scan (MCP server only).
public final class AIActivityRecorder: @unchecked Sendable {
    public var client = ""
    private let lock = NSLock()
    private var activities: [URL: AIActivity] = [:]

    public init() {}

    private func change(_ folder: SessionFolder, _ body: (inout AIActivity) -> Void) {
        lock.withLock {
            var a = activities[folder.root] ?? AIActivity.load(folder) ?? AIActivity(client: client, process: getpid(), steps: [], updatedAt: Date())
            // What another server left halfway will not finish now.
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

    /// - Parameter outcome: the result in words for the user. The tools' text is for the LLM: it is shown only if it
    ///   failed, to know why.
    public func end(_ folder: SessionFolder, _ id: Int, parts: [ContentPart], failed: Bool, look: AssistantToolbox.Look?, outcome: String? = nil) {
        let text = outcome ?? (failed ? parts.compactMap { if case .text(let t) = $0 { t } else { nil } }.first ?? "" : "")
        let image = parts.compactMap { part -> (Data, String)? in if case .image(let d, let type) = part { (d, type) } else { nil } }.first
        var name: String?
        if let image {
            let directory = AIActivity.imagesDirectory(folder)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            name = "\(id).\(image.1.hasSuffix("png") ? "png" : "jpg")"
            try? image.0.write(to: directory.appending(path: name!), options: .atomic)
            // Only the latest ones: they are for looking at, not an archive.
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
