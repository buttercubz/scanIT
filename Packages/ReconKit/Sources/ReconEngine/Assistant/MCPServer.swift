import Foundation
import ScanCore

/// Servidor MCP (JSON-RPC 2.0 por stdio, un mensaje por línea) con todas las herramientas de la IA. Es la única vía: cualquier
/// programa que hable MCP (Claude, Codex, Gemini…) mira, mide, repara y rehace las piezas de la biblioteca con la cuenta del
/// usuario; scanIT no guarda claves ni habla con ningún proveedor. Lo arranca `ReconStudio mcp` (o `scanit mcp`).
/// Solo cambia la preparación para imprimir, el recorte y la limpieza de restos (nunca la reconstrucción), firma cada cambio en
/// `exports/assistant_edits.json`, rehace el STL y deja en `exports/ai_activity.json` lo que va haciendo para que la app lo
/// enseñe en vivo. Solo stdout lleva el protocolo; nada más se escribe en él.
public actor MCPServer {
    /// Atiende por la entrada estándar hasta que se cierra.
    public static func run(root: URL) async {
        FileHandle.standardError.write(Data("scanIT mcp · biblioteca: \(root.path)\n".utf8))
        let server = MCPServer(root: root)
        while let line = readLine(strippingNewline: true) {
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            if let response = await server.handle(line: line) { send(response) }
        }
    }

    /// La biblioteca que usa ReconStudio en este Mac.
    public static var defaultRoot: URL {
        UserDefaults.standard.string(forKey: "sessionsRoot").map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/ReconStudio/Sessions", directoryHint: .isDirectory)
    }

    private static let output = NSLock()
    static func send(_ line: String) { output.withLock { FileHandle.standardOutput.write(Data((line + "\n").utf8)) } }

    let root: URL
    private var open: [URL: AssistantToolbox] = [:]
    /// Lo que se va haciendo, para que ReconStudio lo enseñe en vivo.
    private let recorder = AIActivityRecorder()

    static let edits: Set<String> = ["apply_print_fix", "clean_remnants", "set_crop", "undo_edit", "edit_mesh", "perfect_shape",
                                     "add_known_dimension", "apply_model", "use_model", "import_model", "set_scale"]
    /// Cambian la malla recortada (o las cotas) de la que sale el diagnóstico: se vuelve a calcular.
    static let reshaping: Set<String> = ["clean_remnants", "set_crop", "undo_edit", "add_known_dimension",
                                         "apply_model", "use_model", "import_model", "set_scale"]

    static let instructions = """
    Herramientas de scanIT (escáner de piezas para imprimir en 3D: iPhone → RealityKit en el Mac). Empieza con \
    list_sessions; cada herramienta lleva session (id, nombre o "latest"). Para mejorar una pieza: get_session_context y \
    get_diagnostics (huecos H*, componentes K*, caras P*, cilindros C*, zonas poco vistas Z*, cotas D*, problemas I*), \
    inspect_print_mesh (la pieza tal como se imprimiría), y luego UN cambio cada vez con una razón que cite los datos \
    (clean_remnants, apply_print_fix, set_crop), comprobando con inspect_print_mesh (con una vista si hace falta) y \
    deshaciendo con undo_edit lo que empeore. Interpreta la pieza como formas ideales (lo que ves en las imágenes y lo que \
    mide find_defects: caras planas P*, agujeros y resaltes C*, secciones de revolución) y déjalas exactas con \
    perfect_shape (y round en las de revolución). Para dejarla perfecta: find_defects (bultos, hoyos y huecos S* con \
    posición y tamaño, y un mapa de color), render_region para ver cada uno de cerca, y edit_mesh (flatten en caras \
    planas, smooth en curvas, round para abolladuras grandes de piezas redondas, fill_holes para huecos grandes), \
    comprobando cada retoque. Piezas de revolución (latas, botellas, casquillos): revolution auto/on quita \
    las abolladuras de las zonas lisas. Para que sea FIEL a la pieza real: get_part_photos (la pieza recortada de cada \
    foto) para entender su forma de verdad, compare_with_photos (mide en mm dónde la malla sobra o falta frente a la \
    silueta real en cada foto) y get_part_photos compare en las peores; view_part la muestra desde cualquier ángulo \
    (espesor, fidelidad, marcas de huecos, paredes finas y defectos) e inspect_topology da huecos, piezas sueltas, \
    agujeros pasantes y paredes finas. Si el escaneo trae profundidad (TrueDepth, LiDAR), compare_with_depth da una \
    segunda opinión sobre la forma (confirma o descarta bultos y huecos de varios mm; falla 0,5–0,7 mm: no la uses para \
    afinar). SI LA PIEZA ESTÁ HECHA DE CARAS PLANAS, CILINDROS, CONOS O FORMAS DE REVOLUCIÓN, lo que más la acerca a la real \
    no es retocar la malla sino rehacerla con formas exactas: lee modeling_guide y sigue su orden (section_part y face_photo \
    para medir, build_model, fit_model para ajustar las medidas a las fotos a décimas de mm, detalles, apply_model). La \
    meta es que al usuario le queden pocos retoques y rápidos: medidas con nombre, y dile qué no se ve en las fotos. \
    El tamaño absoluto depende de la escala: si el usuario te da una medida real, set_scale (o add_known_dimension para \
    comprobarla). No inventes medidas. Los \
    cambios solo tocan la preparación para imprimir (la reconstrucción no) y se pueden deshacer; el STL se rehace solo y \
    ReconStudio, si está abierto, lo muestra en unos segundos. Si hace falta volver a reconstruir (otro detalle, quitar \
    fotos malas), request_processing lo pide a ReconStudio y processing_status dice cuándo termina; tras eso, vuelve a \
    diagnosticar (la malla es otra). El usuario sigue en ReconStudio lo que haces y tiene una línea de tiempo con cada cambio: \
    ponles un título claro y una razón. Termina SIEMPRE con report_findings: qué has supuesto, qué no se ve en las fotos y qué \
    conviene corregir a mano o fotografiar otra vez.
    """

    public init(root: URL) { self.root = root }

    // MARK: - Protocolo

    /// Respuesta a una línea (nada si era una notificación).
    public func handle(line: String) async -> String? {
        guard let data = line.data(using: .utf8), let message = try? JSONValue.parse(data) else {
            return Self.encode(["jsonrpc": "2.0", "id": .null, "error": ["code": -32700, "message": "JSON no válido"]])
        }
        guard let method = message["method"]?.string else { return nil }
        let id = message["id"]
        let params = message["params"] ?? .object([:])
        guard let id else { return nil } // notificación (p. ej. notifications/initialized)
        var result: JSONValue
        switch method {
        case "initialize":
            recorder.client = params["clientInfo"]?["name"]?.string ?? ""
            result = ["protocolVersion": .string(params["protocolVersion"]?.string ?? "2025-06-18"),
                      "capabilities": ["tools": ["listChanged": false]],
                      "serverInfo": ["name": "scanit", "version": "1.0"],
                      "instructions": .string(Self.instructions)]
        case "ping":
            result = .object([:])
        case "tools/list":
            result = ["tools": .array(tools())]
        case "tools/call":
            let name = params["name"]?.string ?? ""
            let (content, isError) = await call(name, params["arguments"] ?? .object([:]), progress: params["_meta"]?["progressToken"])
            result = ["content": .array(content), "isError": .bool(isError)]
        default:
            return Self.encode(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": .string("Método desconocido: \(method)")]])
        }
        return Self.encode(["jsonrpc": "2.0", "id": id, "result": result])
    }

    static func encode(_ value: JSONValue) -> String {
        (try? value.data()).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    // MARK: - Herramientas

    func tools() -> [JSONValue] {
        var out: [JSONValue] = [[
            "name": "list_sessions",
            "description": "Escaneos de la biblioteca de ReconStudio, del más reciente al más antiguo: id, nombre, fecha, fotos, si tiene reconstrucción y STL (con su tamaño) y cómo se prepara para imprimir.",
            "inputSchema": ["type": "object", "properties": .object([:])],
        ], [
            "name": "request_processing",
            "description": "Pide a ReconStudio que vuelva a reconstruir la pieza (tarda minutos; la app tiene que estar abierta y con «Permitir que repare la pieza» activado). detail: keep (el de siempre), reduced, medium, full o raw (más detalle = más tiempo y más fiel a aristas finas). exclude_photos: índices de fotos que no deben contar (borrosas, con reflejos, con la pieza movida); [] para ninguna. Los retoques de forma exacta se reajustan solos a la reconstrucción nueva; los de zona conviene revisarlos.",
            "inputSchema": ["type": "object", "required": ["session", "detail", "exclude_photos", "reason"],
                            "properties": ["session": ["type": "string"],
                                           "detail": ["type": "string", "enum": ["keep", "reduced", "medium", "full", "raw"]],
                                           "exclude_photos": ["type": "array", "items": ["type": "integer"]],
                                           "reason": ["type": "string"]]],
        ], [
            "name": "processing_status",
            "description": "Estado de la última petición de volver a procesar y del proceso de la pieza: si ReconStudio la aceptó, si sigue procesando y si ya hay una reconstrucción nueva (entonces vuelve a diagnosticar).",
            "inputSchema": ["type": "object", "required": ["session"], "properties": ["session": ["type": "string"]]],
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
        return out
    }

    func call(_ name: String, _ args: JSONValue, progress token: JSONValue? = nil) async -> (content: [JSONValue], isError: Bool) {
        do {
            let allowed = AIPermissions.load(root)
            if name == "list_sessions" { return ([Self.text(try listSessions())], false) }
            if name == "request_processing", !allowed.edits { return ([Self.text(Self.notAllowed)], true) }
            if name == "request_processing" { return ([Self.text(try requestProcessing(args))], false) }
            if name == "processing_status" { return ([Self.text(try processingStatus(args))], false) }
            guard AssistantToolbox.specs.contains(where: { $0.name == name }) else {
                return ([Self.text("Herramienta desconocida: \(name)")], true)
            }
            let folder = try resolve(args["session"]?.string ?? "latest"), session = SessionFolder(root: folder)
            let step = recorder.begin(session, tool: name, args: args)
            let toolbox: AssistantToolbox
            do { toolbox = try self.toolbox(for: folder) } catch {
                recorder.end(session, step, parts: [.text(error.localizedDescription)], failed: true, look: nil)
                throw error
            }
            var arguments = args.object ?? [:]
            arguments.removeValue(forKey: "session")
            toolbox.clearLook()
            toolbox.author = AIActivity.displayName(recorder.client)
            (toolbox.editsAllowed, toolbox.photosAllowed) = (allowed.edits, allowed.photos)
            let count = Counter()
            toolbox.onProgress = { [recorder] text in
                recorder.progress(session, step, text)
                guard let token else { return }
                let note: JSONValue = ["jsonrpc": "2.0", "method": "notifications/progress",
                                       "params": ["progressToken": token, "progress": .number(Double(count.next())), "message": .string(text)]]
                Self.send(Self.encode(note))
            }
            let output = await toolbox.execute(ToolCall(id: UUID().uuidString, name: name, argumentsJSON: try JSONValue.object(arguments).data()))
            // Lo último que ve el usuario del paso: su resultado (y el STL, si cambió la pieza).
            defer { recorder.end(session, step, parts: output.parts, failed: output.isError, look: toolbox.lastLook, outcome: toolbox.outcome) }
            var content = output.parts.map { part -> JSONValue in
                switch part {
                case .text(let t): return Self.text(t)
                case .image(let data, let type): return ["type": "image", "data": .string(data.base64EncodedString()), "mimeType": .string(type)]
                }
            }
            if !output.isError, Self.edits.contains(name) {
                if Self.reshaping.contains(name) { open[folder] = nil }
                content.append(Self.text(exportSTL(folder)))
            }
            return (content, output.isError)
        } catch {
            return ([Self.text("Error: \(error.localizedDescription)")], true)
        }
    }

    static let notAllowed = "El usuario no permite que la IA cambie la pieza (ReconStudio › panel IA › Permisos): dile qué harías y por qué."

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func next() -> Int { lock.withLock { value += 1; return value } }
    }

    static func text(_ s: String) -> JSONValue { ["type": "text", "text": .string(s)] }

    // MARK: - Sesiones

    func sessions() -> [(folder: SessionFolder, manifest: SessionManifest)] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return urls.compactMap { url -> (SessionFolder, SessionManifest)? in
            let folder = SessionFolder(root: url)
            guard let manifest = try? folder.readManifest() else { return nil }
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

    func resolve(_ query: String) throws -> URL {
        let all = sessions()
        let q = query.trimmingCharacters(in: .whitespaces)
        if ["latest", "last", "última", "ultima", ""].contains(q.lowercased()), let first = all.first { return first.folder.root }
        if let hit = all.first(where: { $0.folder.root.lastPathComponent.lowercased() == q.lowercased() })
            ?? all.first(where: { q.count >= 6 && $0.folder.root.lastPathComponent.lowercased().hasPrefix(q.lowercased()) })
            ?? all.first(where: { $0.manifest.name == q })
            ?? all.first(where: { $0.manifest.name.localizedCaseInsensitiveContains(q) }) {
            return hit.folder.root
        }
        throw ShapeError("no encuentro el escaneo «\(query)» (usa list_sessions)")
    }

    func toolbox(for root: URL) throws -> AssistantToolbox {
        let folder = SessionFolder(root: root)
        // Si se volvió a procesar en ReconStudio (otra malla), el diagnóstico guardado ya no vale: se rehace.
        let stamp = AssistantEditLog.reconstructionStamp(folder)
        if let t = open[root], openStamps[root] == stamp { return t }
        guard ReconOutputs.objURL(for: folder) != nil else {
            throw ShapeError("ese escaneo no está reconstruido: procésalo en ReconStudio primero")
        }
        let context = try Diagnostics.run(folder: folder, renderImages: false)
        let t = AssistantToolbox(context: context, photosAllowed: true, editsAllowed: true)
        open[root] = t
        openStamps[root] = stamp
        return t
    }
    var openStamps: [URL: String?] = [:]

    // MARK: - Volver a procesar (lo hace ReconStudio)

    func requestProcessing(_ args: JSONValue) throws -> String {
        let root = try resolve(args["session"]?.string ?? "latest")
        let folder = SessionFolder(root: root)
        let detail = args["detail"]?.string.flatMap { $0 == "keep" ? nil : $0 }
        if let detail, ReconSettings.Detail(rawValue: detail) == nil { throw ShapeError("detail: keep | reduced | medium | full | raw") }
        let manifest = try folder.readManifest()
        let wanted = (args["exclude_photos"]?.array ?? []).compactMap(\.int)
        let unknown = wanted.filter { manifest.shot(index: $0) == nil }
        guard unknown.isEmpty else { throw ShapeError("no existen las fotos \(unknown)") }
        guard manifest.activeShots.count - wanted.count >= 20 else {
            throw ShapeError("quedarían menos de 20 fotos: no se puede reconstruir así")
        }
        let request = ProcessingRequest(detail: detail, excludePhotos: wanted, reason: args["reason"]?.string ?? "",
                                        reconstructionBefore: AssistantEditLog.reconstructionStamp(folder))
        try request.save(folder)
        return "Pedido a ReconStudio: volver a procesar «\(manifest.name)»" + (detail.map { " con detalle \($0)" } ?? "")
            + (wanted.isEmpty ? "" : " sin las fotos \(wanted.map(String.init).joined(separator: ", "))") + ". "
            + (Self.reconStudioRunning ? "ReconStudio está abierto: lo verá en unos segundos. Mira processing_status en unos minutos."
                : "ReconStudio NO está abierto: pídele al usuario que lo abra (la petición queda guardada y la atenderá al abrirse).")
    }

    func processingStatus(_ args: JSONValue) throws -> String {
        let root = try resolve(args["session"]?.string ?? "latest")
        let folder = SessionFolder(root: root)
        var lines: [String] = []
        let report = AutoPipeline.loadReport(folder)
        if let request = ProcessingRequest.load(folder) {
            let date = Self.time.string(from: request.date)
            let newer = AssistantEditLog.reconstructionStamp(folder) != request.reconstructionBefore
            switch request.status {
            case .pending:
                lines.append("Petición de \(date) sin atender: " + (Self.reconStudioRunning ? "ReconStudio la verá en unos segundos." : "ReconStudio no está abierto."))
            case .rejected:
                lines.append("ReconStudio rechazó la petición de \(date): \(request.message ?? "")")
            case .accepted:
                if let finished = report?.finishedAt, finished > request.date {
                    lines.append(report?.succeeded == true
                        ? "Terminado: la petición de \(date) se procesó" + (newer ? " y hay una reconstrucción NUEVA: vuelve a diagnosticar (get_diagnostics, find_defects, compare_with_photos)." : ".")
                        : "La petición de \(date) se procesó pero falló: \(report?.error ?? "mira ReconStudio").")
                } else {
                    lines.append("En cola o procesando la petición de \(date) (\(request.message ?? "")). Vuelve a mirar en unos minutos.")
                }
            }
        } else {
            lines.append("No hay peticiones de volver a procesar.")
        }
        if let report {
            lines.append("Último proceso: " + (report.finishedAt.map { Self.dayTime.string(from: $0) } ?? "sin terminar")
                         + (report.succeeded ? ", correcto" : ", con error")
                         + (report.stl.map { String(format: ", STL %.1f × %.1f × %.1f mm", $0.sizeMillimeters[0], $0.sizeMillimeters[1], $0.sizeMillimeters[2]) } ?? ""))
        }
        return lines.joined(separator: "\n")
    }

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

    static var reconStudioRunning: Bool {
        let out = Pipe(), task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        task.arguments = ["-f", "ReconStudio.*\\.app/Contents/MacOS/"]
        task.standardOutput = out
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return false }
        task.waitUntilExit()
        return task.terminationStatus == 0
    }

    /// El STL al día con el cambio, y la comprobación para imprimir (como al final del proceso automático).
    func exportSTL(_ root: URL) -> String {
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
