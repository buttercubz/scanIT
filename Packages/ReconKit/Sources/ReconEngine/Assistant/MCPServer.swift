import Foundation
import ScanCore

/// Servidor MCP (JSON-RPC 2.0 por stdio, un mensaje por línea) con todas las herramientas de la IA. Es la única vía: cualquier
/// programa que hable MCP (Claude, Codex, Gemini…) mira, mide, repara y rehace las piezas de la biblioteca con la cuenta del
/// usuario; scanIT no guarda claves ni habla con ningún proveedor. Lo arranca `ReconStudio mcp` (o `scanit mcp`).
/// Solo cambia la preparación para imprimir, el recorte y la limpieza de restos (nunca la reconstrucción), firma cada cambio en
/// `exports/assistant_edits.json`, rehace el STL y deja en `exports/ai_activity.json` lo que va haciendo para que la app lo
/// enseñe en vivo. Solo stdout lleva el protocolo; nada más se escribe en él.
///
/// Habla las dos épocas del protocolo: la 2026-07-28 (sin saludo: cada petición dice su versión y lo que admite el programa) y las
/// anteriores (`initialize`). La lectura y escritura por stdio están en `MCPStdio`.
public actor MCPServer {
    /// Atiende por la entrada estándar hasta que se cierra.
    public static func run(root: URL) async { await MCPStdio.serve(root: root) }

    /// La biblioteca que usa ReconStudio en este Mac.
    public static var defaultRoot: URL {
        UserDefaults.standard.string(forKey: "sessionsRoot").map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/ReconStudio/Sessions", directoryHint: .isDirectory)
    }

    let root: URL
    /// Por aquí salen los avisos que no son respuesta a nada (avance de una herramienta, lista de herramientas nueva).
    private let notify: @Sendable (String) -> Void
    private var open: [URL: AssistantToolbox] = [:]
    /// Lo que se va haciendo, para que ReconStudio lo enseñe en vivo.
    private let recorder = AIActivityRecorder()
    /// Escaneo con el que se está trabajando: «latest» sigue siendo él aunque llegue otro nuevo.
    var pinned: URL?
    /// Programa que se presentó con `initialize` (protocolo anterior).
    private var greeted: String?
    /// Suscripciones abiertas a los cambios de la lista de herramientas (protocolo nuevo): el `id` de cada petición.
    private var listening: [JSONValue] = []

    static let edits: Set<String> = ["apply_print_fix", "clean_remnants", "set_crop", "undo_edit", "edit_mesh", "perfect_shape",
                                     "add_known_dimension", "apply_model", "use_model", "import_model", "set_scale"]
    /// Cambian la malla recortada (o las cotas) de la que sale el diagnóstico: se vuelve a calcular.
    static let reshaping: Set<String> = ["clean_remnants", "set_crop", "undo_edit", "add_known_dimension",
                                         "apply_model", "use_model", "import_model", "set_scale"]

    static let instructions = """
    scanIT: piezas escaneadas con el iPhone para imprimirlas en 3D. La meta es que al usuario le queden pocos retoques, y \
    rápidos. Empieza con list_sessions; cada herramienta lleva session (id, nombre o "latest"). Luego get_session_context y \
    get_part_photos (cutout) para ver cómo es la pieza de verdad, y ELIGE CAMINO:

    A) Hecha de caras planas, cilindros, conos o formas de revolución (casi cualquier objeto fabricado): rehazla con FORMAS \
    EXACTAS y medidas con nombre. Lee modeling_guide y sigue su orden: section_part y face_photo para medir, build_model, \
    fit_model (ajusta las medidas a las fotos a décimas de mm), detalles con edit_model, comprobar el borrador y apply_model. \
    No pierdas tiempo retocando antes la malla.

    B) Orgánica (una figura, algo blando): retoca la malla. clean_remnants quita papel y mesa; find_defects da bultos, hoyos y \
    huecos S* con su sitio, y las caras P* y cilindros C* con lo que se apartan de su forma ideal; edit_mesh (flatten, smooth, \
    round, fill_holes) y perfect_shape los arreglan; apply_print_fix cambia cómo se prepara. UN cambio cada vez, con una razón \
    que cite los datos, comprobando con render_region y deshaciendo con undo_edit lo que empeore.

    En los dos: compare_with_photos mide en mm dónde sobra o falta frente al contorno real de cada foto; compare_with_depth es una \
    segunda opinión del sensor (falla 0,5–0,7 mm: confirma o descarta errores grandes, no afina); inspect_topology dice si se \
    puede imprimir; view_part la enseña desde cualquier ángulo. Con mesh "draft" miran el borrador del modelo exacto.

    El tamaño absoluto depende de la escala: si el usuario te da una medida real, set_scale (o add_known_dimension para \
    comprobarla). No inventes medidas. La reconstrucción nunca se toca y todo se puede deshacer; el STL se rehace solo. Si hace \
    falta reconstruir otra vez (fotos malas, otro detalle), request_processing; si algo importante no se ve en ninguna foto, \
    request_photos se las pide al usuario en su iPhone. processing_status con wait_minutes espera a que terminen. El usuario sigue en \
    ReconStudio lo que haces y tiene una línea de tiempo con cada cambio: ponles un título claro y una razón. Termina SIEMPRE \
    con report_findings: qué has supuesto, qué no se ve en las fotos y qué conviene medir, corregir a mano o fotografiar otra vez.
    """

    public init(root: URL, notify: @escaping @Sendable (String) -> Void = { _ in }) {
        self.root = root
        self.notify = notify
    }

    // MARK: - Protocolo

    static let modernVersions = ["2026-07-28"]
    static let legacyVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    private static let meta = "io.modelcontextprotocol/"
    private static let tasksExtension = "io.modelcontextprotocol/tasks"

    /// Quién pregunta y qué admite su programa. En el protocolo nuevo viene en cada petición.
    struct Caller: Sendable {
        var name = ""
        var modern = false
        /// Puede recibir un trabajo largo como tarea y preguntar por él.
        var tasks = false
        /// Puede enseñarle un formulario al usuario.
        var forms = false
    }

    struct ProtocolError: Error {
        var code: Int
        var message: String
        var data: JSONValue?
    }

    /// Lo que devuelve una herramienta.
    enum Outcome {
        case content([JSONValue], isError: Bool)
        /// Sigue por su cuenta: el programa irá preguntando con `tasks/get`.
        case task(MCPTask)
        /// Falta un dato del usuario: el programa se lo pide y repite la llamada con la respuesta.
        case needsInput([String: JSONValue])
    }

    /// Respuesta a una línea (nada si era una notificación).
    public func handle(line: String) async -> String? {
        guard let data = line.data(using: .utf8), let message = try? JSONValue.parse(data) else {
            return Self.failure(.null, .init(code: -32700, message: "JSON no válido"))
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
            throw ProtocolError(code: -32602, message: "falta _meta \(Self.meta)clientCapabilities")
        }
        // `elicitation: {}` a secas también es «con formulario».
        let ask = able["elicitation"]?.object
        return Caller(name: m?[Self.meta + "clientInfo"]?["name"]?.string ?? "", modern: true,
                      tasks: able["extensions"]?[Self.tasksExtension] != nil, forms: ask.map { $0.isEmpty || $0["form"] != nil } ?? false)
    }

    /// `nil`: la petición queda abierta (una suscripción) y no se contesta ahora.
    private func result(_ method: String, _ params: JSONValue, id: JSONValue, caller: Caller) async throws -> [String: JSONValue]? {
        let capabilities: [String: JSONValue] = ["tools": ["listChanged": true]]
        switch method {
        case "initialize" where !caller.modern:
            greeted = params["clientInfo"]?["name"]?.string ?? ""
            // La que pida si se conoce; si no, la última de las que se presentan así (el programa decide si le vale).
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
            guard let name = params["name"]?.string else { throw ProtocolError(code: -32602, message: "falta name") }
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
            throw ProtocolError(code: -32601, message: "Método desconocido: \(method)")
        }
    }

    private func say(_ method: String, _ params: [String: JSONValue] = [:], subscription: JSONValue? = nil) {
        var p = params
        if let subscription { p["_meta"] = [Self.meta + "subscriptionId": subscription] }
        var note: [String: JSONValue] = ["jsonrpc": "2.0", "method": .string(method)]
        if !p.isEmpty { note["params"] = .object(p) }
        notify(Self.encode(.object(note)))
    }

    /// El programa cierra una suscripción (`notifications/cancelled` con su `id`).
    func stopListening(_ id: JSONValue) { listening.removeAll { $0 == id } }

    static func encode(_ value: JSONValue) -> String {
        (try? value.data()).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    // MARK: - Relevo (la app se actualizó con la conversación abierta)

    /// Lo que la versión nueva necesita saber para seguir donde estaba esta. Todo lo demás está en el disco.
    struct Handover: Codable, Equatable {
        var greeted: String?
        var pinned: String?
        var listening: [JSONValue]
    }

    var handover: Handover { .init(greeted: greeted, pinned: pinned?.lastPathComponent, listening: listening) }

    /// Continúa la conversación de la versión anterior y avisa de que puede haber herramientas nuevas.
    func resume(_ h: Handover) {
        greeted = h.greeted
        pinned = h.pinned.map { root.appending(path: $0, directoryHint: .isDirectory) }
        listening = h.listening
        if greeted != nil { say("notifications/tools/list_changed") }
        for id in listening { say("notifications/tools/list_changed", subscription: id) }
    }

    // MARK: - De una en una

    private var tail: Task<Void, Never>?

    /// Las herramientas comparten la malla abierta y sus cachés: van por turno. Lo demás (señales, tareas, cancelar) no espera.
    private func inTurn<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        let (turn, mine) = AsyncStream<Void>.makeStream()
        let before = tail
        tail = Task { for await _ in turn {} }
        defer { mine.finish() }
        await before?.value
        try Task.checkCancellation()
        return try await body()
    }

    // MARK: - Herramientas

    func tools() -> [JSONValue] {
        var out: [JSONValue] = [[
            "name": "list_sessions",
            "description": "Escaneos de la biblioteca de ReconStudio, del más reciente al más antiguo: id, nombre, fecha, fotos, si tiene reconstrucción y STL (con su tamaño) y cómo se prepara para imprimir.",
            "inputSchema": ["type": "object", "properties": .object([:])],
        ], [
            "name": "request_processing",
            "description": "Pide a ReconStudio que vuelva a reconstruir la pieza (tarda minutos; la app tiene que estar abierta). detail: keep (el de siempre), reduced, medium, full o raw (más detalle = más tiempo y más fiel a aristas finas). exclude_photos: índices de fotos que no deben contar (borrosas, con reflejos, con la pieza movida); [] para ninguna. Los retoques de forma exacta se reajustan solos a la reconstrucción nueva; los de zona conviene revisarlos.",
            "inputSchema": ["type": "object", "required": ["session", "detail", "exclude_photos", "reason"],
                            "properties": ["session": ["type": "string"],
                                           "detail": ["type": "string", "enum": ["keep", "reduced", "medium", "full", "raw"]],
                                           "exclude_photos": ["type": "array", "items": ["type": "integer"]],
                                           "reason": ["type": "string"]]],
        ], [
            "name": "processing_status",
            "description": "Estado de lo pedido (volver a procesar, o fotos con request_photos): si ReconStudio lo aceptó, por dónde va y si ya hay una reconstrucción nueva (entonces vuelve a diagnosticar). Con wait_minutes no contesta hasta que termine o pase ese rato: mejor que preguntar muchas veces.",
            "inputSchema": ["type": "object", "required": ["session"],
                            "properties": ["session": ["type": "string"], "wait_minutes": ["type": "number", "minimum": 0, "maximum": 20]]],
        ], [
            "name": "ask_measurement",
            "description": "Pregunta al usuario una medida de la pieza real (con calibre o regla). Si su programa sabe, le abre un cuadro donde teclearla; si no, pregúntasela tú. Pide solo las que cambian el resultado: una dimensión grande y fácil de medir fija el tamaño de toda la pieza (set_scale). Una cada vez.",
            "inputSchema": ["type": "object", "required": ["what"],
                            "properties": ["what": ["type": "string", "description": "Qué medir, de dónde a dónde, para alguien con la pieza en la mano: «el largo total, de la boquilla a la parte de atrás»"],
                                           "why": ["type": "string", "description": "Para qué sirve, en una frase"]]],
        ]]
        for spec in AssistantToolbox.specs {
            var schema = spec.inputSchema.object ?? [:]
            var properties = schema["properties"]?.object ?? [:]
            properties["session"] = ["type": "string", "description": "Id (o su comienzo), nombre del escaneo o \"latest\""]
            schema["properties"] = .object(properties)
            schema["required"] = .array([.string("session")] + (schema["required"]?.array ?? []))
            schema.removeValue(forKey: "additionalProperties")
            out.append(["name": .string(spec.name), "description": .string(spec.description), "inputSchema": .object(schema)])
        }
        // Para que el programa sepa cuáles solo miran (puede no pedir permiso) y que ninguna rompe nada: todo se puede deshacer.
        return out.map { tool in
            guard var t = tool.object, let name = t["name"]?.string else { return tool }
            t["annotations"] = ["readOnlyHint": .bool(!Self.writes.contains(name)), "destructiveHint": false, "openWorldHint": false]
            return .object(t)
        }
    }

    /// Las que dejan algo escrito: cambian la pieza, el borrador del modelo o lo que ve el usuario.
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
                return .content([Self.text("Herramienta desconocida: \(name)")], isError: true)
            }
            let (content, isError) = try await inTurn { try await use(name, args, caller: caller, allowed: allowed, report: report) }
            // Las fotos las hace una persona: puede tardar. Quien sabe seguir una tarea se entera solo.
            if name == "request_photos", !isError, caller.tasks, allowed.edits, let folder = pinned, let r = PhotoRequest.load(SessionFolder(root: folder)), Self.reconStudioRunning {
                return .task(try state(of: .init(kind: .photos, folder: folder.lastPathComponent, date: r.date)))
            }
            return .content(content, isError: isError)
        } catch {
            return .content([Self.text("Error: \(error is CancellationError ? "cancelado" : error.localizedDescription)")], isError: true)
        }
    }

    private static func progress(_ text: String, token: JSONValue?, notify: @Sendable (String) -> Void) {
        guard let token else { return }
        // Cada aviso tiene que llevar un número mayor que el anterior: los milisegundos valen y no hay que recordarlos.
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
        // Cancelar no deja un cambio a medias: el que llegó a hacerse se queda, y está en la línea de tiempo para deshacerlo.
        let cancelled = Task.isCancelled
        // Lo último que ve el usuario del paso: su resultado (y el STL, si cambió la pieza).
        defer {
            recorder.end(session, step, parts: output.parts, failed: output.isError || cancelled, look: toolbox.lastLook,
                         outcome: cancelled ? "Cancelado" + (output.isError || !Self.edits.contains(name) ? "" : ": el cambio ya estaba hecho") : toolbox.outcome)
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

    static let notAllowed = "El usuario no permite que la IA cambie la pieza (ReconStudio › panel IA › Permisos): dile qué harías y por qué."

    static func text(_ s: String) -> JSONValue { ["type": "text", "text": .string(s)] }

    // MARK: - Sesiones

    func sessions() -> [(folder: SessionFolder, manifest: SessionManifest)] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return urls.compactMap { url -> (SessionFolder, SessionManifest)? in
            let folder = SessionFolder(root: url)
            // Las fotos sueltas que se suman a otro escaneo no son un escaneo: serían «el último» sin ser una pieza.
            guard let manifest = try? folder.readManifest(), manifest.complements == nil else { return nil }
            return (folder, manifest)
        }.sorted { $0.1.createdAt > $1.1.createdAt }
    }

    func listSessions() throws -> String {
        let all = sessions()
        guard !all.isEmpty else { return "No hay escaneos en \(root.path)." }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return all.map { s in
            let id = s.folder.root.lastPathComponent
            var line = "\(id) · «\(s.manifest.name)» · \(f.string(from: s.manifest.createdAt)) · \(s.manifest.activeShots.count) fotos"
            line += ReconOutputs.objURL(for: s.folder) == nil ? " · sin reconstruir" : " · reconstruida"
            if let stl = AutoPipeline.loadReport(s.folder)?.stl {
                line += String(format: " · STL %.1f × %.1f × %.1f mm", stl.sizeMillimeters[0], stl.sizeMillimeters[1], stl.sizeMillimeters[2])
            }
            if let prep = s.manifest.printPrep {
                line += " · preparación: reparar \(prep.repair), revolución \(prep.revolution.rawValue), enderezar \(prep.straighten)"
            }
            let edits = AssistantEditLog.load(s.folder).filter { !$0.undone }.count
            if edits > 0 { line += " · \(edits) cambio(s) de la IA" }
            return line
        }.joined(separator: "\n")
    }

    /// Qué escaneo es `query`, y lo que hay que decirle a la IA si no está claro.
    ///
    /// «latest» es el último la primera vez y después el que se está usando. Si no, un escaneo que llega del iPhone a mitad del
    /// trabajo pasaba a ser «el último» y los cambios siguientes iban a parar a otra pieza. Para mirar se sigue con el de antes y se
    /// avisa; para cambiar algo hay que decir cuál.
    func resolve(_ query: String, editing: Bool = false) throws -> (url: URL, note: String?) {
        let all = sessions()
        let q = query.trimmingCharacters(in: .whitespaces)
        func named(_ s: (folder: SessionFolder, manifest: SessionManifest)) -> String { "«\(s.manifest.name)» (\(s.folder.root.lastPathComponent))" }
        if ["latest", "last", "última", "ultima", "último", "ultimo", ""].contains(q.lowercased()), let newest = all.first {
            guard let pinned, let current = all.first(where: { $0.folder.root.lastPathComponent == pinned.lastPathComponent }) else {
                if ReconOutputs.objURL(for: newest.folder) == nil, let ready = all.first(where: { ReconOutputs.objURL(for: $0.folder) != nil }) {
                    throw ShapeError("el último escaneo es \(named(newest)) y aún no está reconstruido. El último reconstruido es \(named(ready)): si es ese, pasa su id en session")
                }
                return (newest.folder.root, nil)
            }
            guard newest.folder.root.lastPathComponent != current.folder.root.lastPathComponent else { return (current.folder.root, nil) }
            if editing {
                throw ShapeError("«latest» no está claro: estabas con \(named(current)) y el último es \(named(newest)). Repite con el id del que quieres cambiar en session")
            }
            return (current.folder.root, "Sigo con \(named(current)), el escaneo con el que estabas. Hay uno más nuevo, \(named(newest)): si el usuario habla de ese, pasa su id en session.")
        }
        if let hit = all.first(where: { $0.folder.root.lastPathComponent.lowercased() == q.lowercased() })
            ?? all.first(where: { q.count >= 6 && $0.folder.root.lastPathComponent.lowercased().hasPrefix(q.lowercased()) })
            ?? all.first(where: { $0.manifest.name == q }) { return (hit.folder.root, nil) }
        let similar = all.filter { $0.manifest.name.localizedCaseInsensitiveContains(q) }
        if similar.count > 1 { throw ShapeError("«\(query)» vale para varios: \(similar.prefix(6).map(named).joined(separator: ", ")). Pasa el id") }
        guard let hit = similar.first else { throw ShapeError("no encuentro el escaneo «\(query)» (usa list_sessions)") }
        return (hit.folder.root, nil)
    }

    func toolbox(for root: URL) async throws -> AssistantToolbox {
        let folder = SessionFolder(root: root)
        // Si se volvió a procesar en ReconStudio (otra malla), el diagnóstico guardado ya no vale: se rehace.
        let stamp = AssistantEditLog.reconstructionStamp(folder)
        if let t = open[root], openStamps[root] == stamp { return t }
        guard ReconOutputs.objURL(for: folder) != nil else {
            throw ShapeError("ese escaneo no está reconstruido: procésalo en ReconStudio primero")
        }
        // Un segundo o más: fuera del actor, para seguir atendiendo lo demás.
        let context = try await Task.detached { try Diagnostics.run(folder: folder, renderImages: false) }.value
        let t = AssistantToolbox(context: context, photosAllowed: true, editsAllowed: true)
        // Cada escaneo abierto son su malla y su diagnóstico: solo los dos últimos.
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
        f.locale = Locale(identifier: "es_ES")
        f.dateFormat = "d MMM HH:mm"
        return f
    }()

    /// La app está abierta. Este mismo servidor es el mismo programa arrancado con `mcp`: ese no cuenta.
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

    /// El STL al día con el cambio, y la comprobación para imprimir (como al final del proceso automático).
    static func exportSTL(_ root: URL) -> String {
        let folder = SessionFolder(root: root)
        do {
            // Como al final del proceso automático (también deja al día el informe que lee ReconStudio).
            let (report, mesh) = try AutoPipeline.refreshSTLReturningMesh(folder: folder)
            let (_, check) = MeshRepair.printCheck(mesh)
            try? ScanJSON.encoder().encode(check).write(to: folder.exportsDirectory.appending(path: "print_check.json"), options: .atomic)
            let s = report.stl?.sizeMillimeters ?? []
            return (s.count == 3 ? String(format: "STL actualizado: %.2f × %.2f × %.2f mm · ", s[0], s[1], s[2]) : "STL actualizado · ")
                + (check.isPrintReady ? "lista para imprimir" : "NO lista para imprimir: " + (check.issues.first?.message ?? ""))
                + ". ReconStudio, si está abierto, lo muestra en unos segundos."
        } catch {
            return "No se pudo rehacer el STL: \(error.localizedDescription)"
        }
    }
}
