import Foundation
import ScanCore

/// MCP server (JSON-RPC 2.0 over stdio, one message per line) with all the AI tools. It is the only way in: any program
/// that speaks MCP (Claude, Codex, Gemini…) looks at, measures, repairs and remakes the parts in the library with the
/// user's account; scanIT stores no keys and talks to no provider. It is started by `ReconStudio mcp` (or `scanit mcp`). It
/// only changes print preparation, the crop and remnant cleanup (never the reconstruction), signs every change in
/// `exports/assistant_edits.json`, rebuilds the STL and leaves in `exports/ai_activity.json` what it is doing so the app
/// can show it live. Only stdout carries the protocol; nothing else is written to it.
///
/// It speaks both eras of the protocol: 2026-07-28 (no handshake: every request states its version and what the program
/// supports) and the earlier ones (`initialize`). Reading and writing over stdio are in `MCPStdio`.
public actor MCPServer {
    /// Serves on standard input until it is closed.
    public static func run(root: URL) async { await MCPStdio.serve(root: root) }

    /// The library ReconStudio uses on this Mac.
    public static var defaultRoot: URL {
        UserDefaults.standard.string(forKey: "sessionsRoot").map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/ReconStudio/Sessions", directoryHint: .isDirectory)
    }

    let root: URL
    /// Notifications that are not a response to anything go out here (progress of a tool, new tool list).
    private let notify: @Sendable (String) -> Void
    private var open: [URL: AssistantToolbox] = [:]
    /// What is being done, so ReconStudio can show it live.
    private let recorder = AIActivityRecorder()
    /// Scan being worked on: "latest" is still that one even if a new one arrives.
    var pinned: URL?
    /// Program that introduced itself with `initialize` (previous protocol).
    private var greeted: String?
    /// Open subscriptions to changes in the tool list (new protocol): the `id` of each request.
    private var listening: [JSONValue] = []

    static let edits: Set<String> = ["apply_print_fix", "clean_remnants", "set_crop", "undo_edit", "edit_mesh", "perfect_shape",
                                     "add_known_dimension", "apply_model", "use_model", "import_model", "set_scale"]
    /// The cropped mesh (or the dimensions) the diagnosis comes from change: it is computed again.
    static let reshaping: Set<String> = ["clean_remnants", "set_crop", "undo_edit", "add_known_dimension",
                                         "apply_model", "use_model", "import_model", "set_scale"]

    static let instructions = """
    scanIT: parts scanned with the iPhone to 3D print them. The goal is that the user is left with few touch-ups, and quick \
    ones. Write to the user, and write titles, reasons and reports, in the user's language. Start with list_sessions; every tool takes session (id, name or "latest"). Then get_session_context and \
    get_part_photos (cutout) to see what the part is really like, and CHOOSE A PATH:

    A) Made of flat faces, cylinders, cones or shapes of revolution (almost any manufactured object): remake it with EXACT \
    SHAPES and named measurements. Read modeling_guide and follow its order: section_part and face_photo to measure, build_model, \
    fit_model (fits the measurements to the photos to tenths of a mm), details with edit_model, check the draft and apply_model. \
    Do not waste time touching up the mesh first.

    B) Organic (a figurine, something soft): touch up the mesh. clean_remnants removes paper and table; find_defects gives bumps, \
    dents and holes S* with their location, and faces P* and cylinders C* with how far they deviate from their ideal shape; \
    edit_mesh (flatten, smooth, round, fill_holes) and perfect_shape fix them; apply_print_fix changes how it is prepared. ONE \
    change at a time, with a reason that cites the data, checking with render_region and undoing with undo_edit whatever makes it worse.

    In both: compare_with_photos measures in mm where there is excess or something missing against the real outline in each photo; \
    compare_with_depth is a second opinion from the sensor (it is off by 0.5–0.7 mm: it confirms or rules out large errors, it \
    does not refine); inspect_topology says whether it can be printed; view_part shows it from any angle. With mesh "draft" they \
    look at the draft of the exact model.

    The absolute size depends on the scale: if the user gives you a real measurement, set_scale (or add_known_dimension to check \
    it). Do not make up measurements. The reconstruction is never touched and everything can be undone; the STL rebuilds itself. \
    If it needs reconstructing again (bad photos, a different detail level), request_processing; if something important is not \
    visible in any photo, request_photos asks the user for them on their iPhone. processing_status with wait_minutes waits for \
    them to finish. The user follows what you do in ReconStudio and has a timeline with every change: give them a clear title and \
    a reason. ALWAYS finish with report_findings: what you assumed, what is not visible in the photos and what should be \
    measured, fixed by hand or photographed again.
    """

    public init(root: URL, notify: @escaping @Sendable (String) -> Void = { _ in }) {
        self.root = root
        self.notify = notify
    }

    // MARK: - Protocol

    static let modernVersions = ["2026-07-28"]
    static let legacyVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    private static let meta = "io.modelcontextprotocol/"
    private static let tasksExtension = "io.modelcontextprotocol/tasks"

    /// Who is asking and what their program supports. In the new protocol it comes with every request.
    struct Caller: Sendable {
        var name = ""
        var modern = false
        /// Can receive a long job as a task and ask about it.
        var tasks = false
        /// Can show the user a form.
        var forms = false
    }

    struct ProtocolError: Error {
        var code: Int
        var message: String
        var data: JSONValue?
    }

    /// What a tool returns.
    enum Outcome {
        case content([JSONValue], isError: Bool)
        /// Carries on by itself: the program will keep asking with `tasks/get`.
        case task(MCPTask)
        /// A piece of information from the user is missing: the program asks them for it and repeats the call with the
        /// answer.
        case needsInput([String: JSONValue])
    }

    /// Response to a line (nothing if it was a notification).
    public func handle(line: String) async -> String? {
        guard let data = line.data(using: .utf8), let message = try? JSONValue.parse(data) else {
            return Self.failure(.null, .init(code: -32700, message: "Invalid JSON"))
        }
        return await answer(message)
    }

    func answer(_ message: JSONValue) async -> String? {
        guard let method = message["method"]?.string, let id = message["id"], id != .null else { return nil }
        let params = message["params"] ?? .object([:])
        do {
            let caller = try caller(params)
            guard var result = try await result(method, params, id: id, caller: caller) else { return nil }
            if caller.modern {
                if result["resultType"] == nil { result["resultType"] = "complete" }
                var m = result["_meta"]?.object ?? [:]
                m[Self.meta + "serverInfo"] = Self.identity
                result["_meta"] = .object(m)
            }
            return Self.encode(["jsonrpc": "2.0", "id": id, "result": .object(result)])
        } catch let e as ProtocolError {
            return Self.failure(id, e)
        } catch {
            return Self.failure(id, .init(code: -32603, message: error.localizedDescription))
        }
    }

    private static func failure(_ id: JSONValue, _ e: ProtocolError) -> String {
        var error: [String: JSONValue] = ["code": .number(Double(e.code)), "message": .string(e.message)]
        error["data"] = e.data
        return encode(["jsonrpc": "2.0", "id": id, "error": .object(error)])
    }

    private static var identity: JSONValue {
        ["name": "scanit", "title": "scanIT", "version": .string(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0")]
    }

    private func caller(_ params: JSONValue) throws -> Caller {
        let m = params["_meta"]
        guard let version = m?[Self.meta + "protocolVersion"]?.string else { return Caller(name: greeted ?? "") }
        guard Self.modernVersions.contains(version) else {
            throw ProtocolError(code: -32022, message: "Unsupported protocol version",
                                data: ["supported": .array((Self.modernVersions + Self.legacyVersions).map { .string($0) }), "requested": .string(version)])
        }
        guard let able = m?[Self.meta + "clientCapabilities"]?.object else {
            throw ProtocolError(code: -32602, message: "missing _meta \(Self.meta)clientCapabilities")
        }
        // A bare `elicitation: {}` also means "with form".
        let ask = able["elicitation"]?.object
        return Caller(name: m?[Self.meta + "clientInfo"]?["name"]?.string ?? "", modern: true,
                      tasks: able["extensions"]?[Self.tasksExtension] != nil, forms: ask.map { $0.isEmpty || $0["form"] != nil } ?? false)
    }

    /// `nil`: the request stays open (a subscription) and is not answered now.
    private func result(_ method: String, _ params: JSONValue, id: JSONValue, caller: Caller) async throws -> [String: JSONValue]? {
        let capabilities: [String: JSONValue] = ["tools": ["listChanged": true]]
        switch method {
        case "initialize" where !caller.modern:
            greeted = params["clientInfo"]?["name"]?.string ?? ""
            // The one requested, if known; otherwise, the latest of those that introduce themselves this way (the program
            // decides whether it works for it).
            let wanted = params["protocolVersion"]?.string ?? ""
            return ["protocolVersion": .string(Self.legacyVersions.contains(wanted) ? wanted : Self.legacyVersions[0]),
                    "capabilities": .object(capabilities), "serverInfo": Self.identity, "instructions": .string(Self.instructions)]
        case "ping" where !caller.modern:
            return [:]
        case "server/discover" where caller.modern:
            return ["supportedVersions": .array((Self.modernVersions + Self.legacyVersions).map { .string($0) }),
                    "capabilities": .object(capabilities.merging(["extensions": [Self.tasksExtension: .object([:])]]) { $1 }),
                    "instructions": .string(Self.instructions), "ttlMs": 300_000, "cacheScope": "public"]
        case "tools/list":
            var out: [String: JSONValue] = ["tools": .array(tools())]
            if caller.modern { out["ttlMs"] = 300_000; out["cacheScope"] = "public" }
            return out
        case "subscriptions/listen" where caller.modern:
            let wants = params["notifications"]?["toolsListChanged"]?.bool == true
            if wants { listening.append(id) }
            say("notifications/subscriptions/acknowledged", ["notifications": wants ? ["toolsListChanged": true] : .object([:])], subscription: id)
            return nil
        case "tools/call":
            guard let name = params["name"]?.string else { throw ProtocolError(code: -32602, message: "missing name") }
            switch await call(name, params["arguments"] ?? .object([:]), caller: caller, progress: params["_meta"]?["progressToken"],
                              answers: params["inputResponses"]?.object) {
            case .content(let content, let isError): return ["content": .array(content), "isError": .bool(isError)]
            case .task(let task): return task.fields.merging(["resultType": "task"]) { $1 }
            case .needsInput(let requests): return ["resultType": "input_required", "inputRequests": .object(requests)]
            }
        case "tasks/get" where caller.modern:
            return try state(of: try task(params)).fields
        case "tasks/cancel" where caller.modern:
            try cancel(try task(params))
            return [:]
        case "tasks/update" where caller.modern:
            _ = try task(params)
            return [:]
        default:
            throw ProtocolError(code: -32601, message: "Unknown method: \(method)")
        }
    }

    private func say(_ method: String, _ params: [String: JSONValue] = [:], subscription: JSONValue? = nil) {
        var p = params
        if let subscription { p["_meta"] = [Self.meta + "subscriptionId": subscription] }
        var note: [String: JSONValue] = ["jsonrpc": "2.0", "method": .string(method)]
        if !p.isEmpty { note["params"] = .object(p) }
        notify(Self.encode(.object(note)))
    }

    /// The program closes a subscription (`notifications/cancelled` with its `id`).
    func stopListening(_ id: JSONValue) { listening.removeAll { $0 == id } }

    static func encode(_ value: JSONValue) -> String {
        (try? value.data()).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    // MARK: - Handover (the app updated while the conversation was open)

    /// What the new version needs to know to carry on where this one was. Everything else is on disk.
    struct Handover: Codable, Equatable {
        var greeted: String?
        var pinned: String?
        var listening: [JSONValue]
    }

    var handover: Handover { .init(greeted: greeted, pinned: pinned?.lastPathComponent, listening: listening) }

    /// Continues the previous version's conversation and announces that there may be new tools.
    func resume(_ h: Handover) {
        greeted = h.greeted
        pinned = h.pinned.map { root.appending(path: $0, directoryHint: .isDirectory) }
        listening = h.listening
        if greeted != nil { say("notifications/tools/list_changed") }
        for id in listening { say("notifications/tools/list_changed", subscription: id) }
    }

    // MARK: - One at a time

    private var tail: Task<Void, Never>?

    /// The tools share the open mesh and its caches: they take turns. Everything else (pings, tasks, cancel) does not wait.
    private func inTurn<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        let (turn, mine) = AsyncStream<Void>.makeStream()
        let before = tail
        tail = Task { for await _ in turn {} }
        defer { mine.finish() }
        await before?.value
        try Task.checkCancellation()
        return try await body()
    }

    // MARK: - Tools

    func tools() -> [JSONValue] {
        var out: [JSONValue] = [[
            "name": "list_sessions",
            "description": "Scans in the ReconStudio library, from newest to oldest: id, name, date, photos, whether it has a reconstruction and STL (with its size) and how it is prepared for printing.",
            "inputSchema": ["type": "object", "properties": .object([:])],
        ], [
            "name": "request_processing",
            "description": "Asks ReconStudio to reconstruct the part again (takes minutes; the app has to be open). detail: keep (the usual one), reduced, medium, full or raw (more detail = more time and more faithful to fine edges). exclude_photos: indices of photos that must not count (blurry, with reflections, with the part moved); [] for none. Exact-shape touch-ups readjust themselves to the new reconstruction; zone touch-ups should be reviewed.",
            "inputSchema": ["type": "object", "required": ["session", "detail", "exclude_photos", "reason"],
                            "properties": ["session": ["type": "string"],
                                           "detail": ["type": "string", "enum": ["keep", "reduced", "medium", "full", "raw"]],
                                           "exclude_photos": ["type": "array", "items": ["type": "integer"]],
                                           "reason": ["type": "string"]]],
        ], [
            "name": "processing_status",
            "description": "Status of what was requested (processing again, or photos with request_photos): whether ReconStudio accepted it, how far along it is and whether there is already a new reconstruction (then diagnose again). With wait_minutes it does not answer until it finishes or that time passes: better than asking many times.",
            "inputSchema": ["type": "object", "required": ["session"],
                            "properties": ["session": ["type": "string"], "wait_minutes": ["type": "number", "minimum": 0, "maximum": 20]]],
        ], [
            "name": "ask_measurement",
            "description": "Asks the user for a measurement of the real part (with calipers or a ruler). If their program can, it opens a box for them to type it; if not, ask them yourself. Ask only for those that change the result: one large, easy-to-measure dimension sets the size of the whole part (set_scale). One at a time.",
            "inputSchema": ["type": "object", "required": ["what"],
                            "properties": ["what": ["type": "string", "description": "What to measure, from where to where, for someone holding the part: “the total length, from the nozzle to the back”"],
                                           "why": ["type": "string", "description": "What it is for, in one sentence"]]],
        ]]
        for spec in AssistantToolbox.specs {
            var schema = spec.inputSchema.object ?? [:]
            var properties = schema["properties"]?.object ?? [:]
            properties["session"] = ["type": "string", "description": "Id (or its beginning), scan name or \"latest\""]
            schema["properties"] = .object(properties)
            schema["required"] = .array([.string("session")] + (schema["required"]?.array ?? []))
            schema.removeValue(forKey: "additionalProperties")
            out.append(["name": .string(spec.name), "description": .string(spec.description), "inputSchema": .object(schema)])
        }
        // So the program knows which ones only look (it may not ask for permission) and that none of them breaks anything:
        // everything can be undone.
        return out.map { tool in
            guard var t = tool.object, let name = t["name"]?.string else { return tool }
            t["annotations"] = ["readOnlyHint": .bool(!Self.writes.contains(name)), "destructiveHint": false, "openWorldHint": false]
            return .object(t)
        }
    }

    /// The ones that leave something written: they change the part, the model draft or what the user sees.
    static let writes = edits.union(["build_model", "edit_model", "fit_model", "export_part", "report_findings", "request_processing", "request_photos", "ask_measurement"])

    func call(_ name: String, _ args: JSONValue, caller: Caller = Caller(), progress token: JSONValue? = nil,
              answers: [String: JSONValue]? = nil) async -> Outcome {
        do {
            let allowed = AIPermissions.load(root)
            let report: @Sendable (String) -> Void = { [notify] in Self.progress($0, token: token, notify: notify) }
            switch name {
            case "list_sessions": return .content([Self.text(try listSessions())], isError: false)
            case "request_processing":
                guard allowed.edits else { return .content([Self.text(Self.notAllowed)], isError: true) }
                let (task, text) = try requestProcessing(args)
                if caller.tasks, let task { return .task(task) }
                return .content([Self.text(text)], isError: false)
            case "processing_status": return .content([Self.text(try await processingStatus(args, report))], isError: false)
            case "ask_measurement": return try askMeasurement(args, caller: caller, answers: answers)
            default: break
            }
            guard AssistantToolbox.specs.contains(where: { $0.name == name }) else {
                return .content([Self.text("Unknown tool: \(name)")], isError: true)
            }
            let (content, isError) = try await inTurn { try await use(name, args, caller: caller, allowed: allowed, report: report) }
            // A person takes the photos: it may take a while. Whoever can follow a task finds out on their own.
            if name == "request_photos", !isError, caller.tasks, allowed.edits, let folder = pinned, let r = PhotoRequest.load(SessionFolder(root: folder)), Self.reconStudioRunning {
                return .task(try state(of: .init(kind: .photos, folder: folder.lastPathComponent, date: r.date)))
            }
            return .content(content, isError: isError)
        } catch {
            return .content([Self.text("Error: \(error is CancellationError ? "cancelled" : error.localizedDescription)")], isError: true)
        }
    }

    private static func progress(_ text: String, token: JSONValue?, notify: @Sendable (String) -> Void) {
        guard let token else { return }
        // Each notification must carry a number larger than the previous one: milliseconds work and need not be remembered.
        notify(encode(["jsonrpc": "2.0", "method": "notifications/progress",
                       "params": ["progressToken": token, "progress": .number((Date().timeIntervalSinceReferenceDate * 1000).rounded()), "message": .string(text)]]))
    }

    private func use(_ name: String, _ args: JSONValue, caller: Caller, allowed: AIPermissions,
                     report: @escaping @Sendable (String) -> Void) async throws -> ([JSONValue], Bool) {
        let (folder, note) = try resolve(args["session"]?.string ?? "latest", editing: Self.edits.contains(name))
        let session = SessionFolder(root: folder)
        recorder.client = caller.name
        let step = recorder.begin(session, tool: name, args: args)
        let toolbox: AssistantToolbox
        do { toolbox = try await self.toolbox(for: folder) } catch {
            recorder.end(session, step, parts: [.text(error.localizedDescription)], failed: true, look: nil)
            throw error
        }
        pinned = folder
        var arguments = args.object ?? [:]
        arguments.removeValue(forKey: "session")
        toolbox.clearLook()
        toolbox.author = AIActivity.displayName(caller.name)
        (toolbox.editsAllowed, toolbox.photosAllowed) = (allowed.edits, allowed.photos)
        toolbox.onProgress = { [recorder] text in
            recorder.progress(session, step, text)
            report(text)
        }
        let output = await toolbox.execute(ToolCall(id: UUID().uuidString, name: name, argumentsJSON: try JSONValue.object(arguments).data()))
        // Cancelling does not leave a change half done: one that was completed stays, and is in the timeline to undo it.
        let cancelled = Task.isCancelled
        // The last thing the user sees of the step: its result (and the STL, if the part changed).
        defer {
            recorder.end(session, step, parts: output.parts, failed: output.isError || cancelled, look: toolbox.lastLook,
                         outcome: cancelled ? "Cancelled" + (output.isError || !Self.edits.contains(name) ? "" : ": the change was already made") : toolbox.outcome)
        }
        var content = output.parts.map { part -> JSONValue in
            switch part {
            case .text(let t): return Self.text(t)
            case .image(let data, let type): return ["type": "image", "data": .string(data.base64EncodedString()), "mimeType": .string(type)]
            }
        }
        if let note { content.insert(Self.text(note), at: 0) }
        if !output.isError, Self.edits.contains(name) {
            if Self.reshaping.contains(name) { open[folder] = nil }
            content.append(Self.text(await Task.detached { Self.exportSTL(folder) }.value))
        }
        return (content, output.isError)
    }

    static let notAllowed = "The user does not allow the AI to change the part (ReconStudio › AI panel › Permissions): tell them what you would do and why."

    static func text(_ s: String) -> JSONValue { ["type": "text", "text": .string(s)] }

    // MARK: - Sessions

    func sessions() -> [(folder: SessionFolder, manifest: SessionManifest)] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return urls.compactMap { url -> (SessionFolder, SessionManifest)? in
            let folder = SessionFolder(root: url)
            // Loose photos that are added to another scan are not a scan: they would be "the latest" without being a part.
            guard let manifest = try? folder.readManifest(), manifest.complements == nil else { return nil }
            return (folder, manifest)
        }.sorted { $0.1.createdAt > $1.1.createdAt }
    }

    func listSessions() throws -> String {
        let all = sessions()
        guard !all.isEmpty else { return "There are no scans in \(root.path)." }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return all.map { s in
            let id = s.folder.root.lastPathComponent
            var line = "\(id) · “\(s.manifest.name)” · \(f.string(from: s.manifest.createdAt)) · \(s.manifest.activeShots.count) photos"
            line += ReconOutputs.objURL(for: s.folder) == nil ? " · not reconstructed" : " · reconstructed"
            if let stl = AutoPipeline.loadReport(s.folder)?.stl {
                line += String(format: " · STL %.1f × %.1f × %.1f mm", stl.sizeMillimeters[0], stl.sizeMillimeters[1], stl.sizeMillimeters[2])
            }
            if let prep = s.manifest.printPrep {
                line += " · preparation: repair \(prep.repair), revolution \(prep.revolution.rawValue), straighten \(prep.straighten)"
            }
            let edits = AssistantEditLog.load(s.folder).filter { !$0.undone }.count
            if edits > 0 { line += " · \(edits) AI change(s)" }
            return line
        }.joined(separator: "\n")
    }

    /// Which scan `query` is, and what has to be told to the AI if it is not clear.
    ///
    /// "latest" is the newest one the first time and afterwards the one in use. Otherwise, a scan arriving from the iPhone
    /// in the middle of the work became "the latest" and the following changes landed on another part. For looking, it
    /// carries on with the previous one and says so; to change something you have to say which.
    func resolve(_ query: String, editing: Bool = false) throws -> (url: URL, note: String?) {
        let all = sessions()
        let q = query.trimmingCharacters(in: .whitespaces)
        func named(_ s: (folder: SessionFolder, manifest: SessionManifest)) -> String { "“\(s.manifest.name)” (\(s.folder.root.lastPathComponent))" }
        if ["latest", "last", ""].contains(q.lowercased()), let newest = all.first {
            guard let pinned, let current = all.first(where: { $0.folder.root.lastPathComponent == pinned.lastPathComponent }) else {
                if ReconOutputs.objURL(for: newest.folder) == nil, let ready = all.first(where: { ReconOutputs.objURL(for: $0.folder) != nil }) {
                    throw ShapeError("the latest scan is \(named(newest)) and it is not reconstructed yet. The latest reconstructed one is \(named(ready)): if it is that one, pass its id in session")
                }
                return (newest.folder.root, nil)
            }
            guard newest.folder.root.lastPathComponent != current.folder.root.lastPathComponent else { return (current.folder.root, nil) }
            if editing {
                throw ShapeError("“latest” is ambiguous: you were on \(named(current)) and the newest is \(named(newest)). Repeat with the id of the one you want to change in session")
            }
            return (current.folder.root, "Continuing with \(named(current)), the scan you were on. There is a newer one, \(named(newest)): if the user means that one, pass its id in session.")
        }
        if let hit = all.first(where: { $0.folder.root.lastPathComponent.lowercased() == q.lowercased() })
            ?? all.first(where: { q.count >= 6 && $0.folder.root.lastPathComponent.lowercased().hasPrefix(q.lowercased()) })
            ?? all.first(where: { $0.manifest.name == q }) { return (hit.folder.root, nil) }
        let similar = all.filter { $0.manifest.name.localizedCaseInsensitiveContains(q) }
        if similar.count > 1 { throw ShapeError("“\(query)” matches several: \(similar.prefix(6).map(named).joined(separator: ", ")). Pass the id") }
        guard let hit = similar.first else { throw ShapeError("I can't find the scan “\(query)” (use list_sessions)") }
        return (hit.folder.root, nil)
    }

    func toolbox(for root: URL) async throws -> AssistantToolbox {
        let folder = SessionFolder(root: root)
        // If it was processed again in ReconStudio (a different mesh), the saved diagnosis is no longer valid: it is
        // redone.
        let stamp = AssistantEditLog.reconstructionStamp(folder)
        if let t = open[root], openStamps[root] == stamp { return t }
        guard ReconOutputs.objURL(for: folder) != nil else {
            throw ShapeError("that scan is not reconstructed: process it in ReconStudio first")
        }
        // A second or more: outside the actor, to keep serving everything else.
        let context = try await Task.detached { try Diagnostics.run(folder: folder, renderImages: false) }.value
        let t = AssistantToolbox(context: context, photosAllowed: true, editsAllowed: true)
        // Each open scan is its mesh and its diagnosis: only the last two.
        opened.removeAll { $0 == root }
        opened.append(root)
        while opened.count > 2 { let old = opened.removeFirst(); open[old] = nil; openStamps[old] = nil }
        open[root] = t
        openStamps[root] = stamp
        return t
    }
    var openStamps: [URL: String?] = [:]
    private var opened: [URL] = []

    static let time: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()
    static let dayTime: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US")
        f.dateFormat = "d MMM HH:mm"
        return f
    }()

    /// The app is open. This same server is the same program started with `mcp`: that one does not count.
    static var reconStudioRunning: Bool {
        let out = Pipe(), task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        task.arguments = ["-fl", "ReconStudio.*\\.app/Contents/MacOS/"]
        task.standardOutput = out
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return false }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return isAppListed(String(decoding: data, as: UTF8.self))
    }

    static func isAppListed(_ processes: String) -> Bool {
        processes.split(separator: "\n").contains { $0.contains("/Contents/MacOS/") && !$0.contains(" mcp") }
    }

    /// The STL up to date with the change, and the print check (as at the end of the automatic process).
    static func exportSTL(_ root: URL) -> String {
        let folder = SessionFolder(root: root)
        do {
            // As at the end of the automatic process (also brings the report ReconStudio reads up to date).
            let (report, mesh) = try AutoPipeline.refreshSTLReturningMesh(folder: folder)
            let (_, check) = MeshRepair.printCheck(mesh)
            try? ScanJSON.encoder().encode(check).write(to: folder.exportsDirectory.appending(path: "print_check.json"), options: .atomic)
            let s = report.stl?.sizeMillimeters ?? []
            return (s.count == 3 ? String(format: "STL updated: %.2f × %.2f × %.2f mm · ", s[0], s[1], s[2]) : "STL updated · ")
                + (check.isPrintReady ? "ready to print" : "NOT ready to print: " + (check.issues.first?.message ?? ""))
                + ". ReconStudio, if open, shows it in a few seconds."
        } catch {
            return "Could not rebuild the STL: \(error.localizedDescription)"
        }
    }
}
