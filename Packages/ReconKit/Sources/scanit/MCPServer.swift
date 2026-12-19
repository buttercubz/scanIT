import Foundation
import ReconEngine
import ScanCore

/// `scanit mcp [carpeta-de-sesiones]`: servidor MCP (JSON-RPC 2.0 por stdio, un mensaje por línea) con las herramientas
/// del asistente de ReconStudio. Así Claude Code (u otro cliente MCP) diagnostica y repara las piezas de la biblioteca con
/// la suscripción del usuario, sin clave de API: mira cómo se imprimiría, aplica arreglos, los comprueba y los deshace.
/// Igual que el asistente de la app, solo cambia la preparación para imprimir, el recorte y la limpieza de restos (nunca
/// la reconstrucción) y deja cada cambio en `exports/assistant_edits.json`. Tras cada cambio rehace el STL.
/// Solo stdout lleva el protocolo; nada más se escribe en él.
actor MCPServer {
    let root: URL
    private var open: [URL: AssistantToolbox] = [:]

    /// Las del asistente que no tienen sentido sin la app (propuestas con botón, informe para su panel).
    static let excluded: Set<String> = ["propose_dimension_match", "propose_action", "report_findings"]
    static let edits: Set<String> = ["apply_print_fix", "clean_remnants", "set_crop", "undo_edit", "edit_mesh", "perfect_shape"]
    /// Cambian la malla recortada de la que sale el diagnóstico: se vuelve a calcular.
    static let reshaping: Set<String> = ["clean_remnants", "set_crop", "undo_edit"]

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
    las abolladuras de las zonas lisas. No inventes medidas. Los cambios solo tocan la preparación para imprimir (la \
    reconstrucción no) y se pueden deshacer; el STL se rehace solo. Lo que necesita volver a procesar o fotografiar, \
    díselo al usuario.
    """

    init(root: URL) { self.root = root }

    // MARK: - Protocolo

    /// Respuesta a una línea (nada si era una notificación).
    func handle(line: String) async -> String? {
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
            let (content, isError) = await call(name, params["arguments"] ?? .object([:]))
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
        ]]
        for spec in AssistantToolbox.specs where !Self.excluded.contains(spec.name) {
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

    func call(_ name: String, _ args: JSONValue) async -> (content: [JSONValue], isError: Bool) {
        do {
            if name == "list_sessions" { return ([Self.text(try listSessions())], false) }
            guard !Self.excluded.contains(name), AssistantToolbox.specs.contains(where: { $0.name == name }) else {
                return ([Self.text("Herramienta desconocida: \(name)")], true)
            }
            let folder = try resolve(args["session"]?.string ?? "latest")
            let toolbox = try toolbox(for: folder)
            var arguments = args.object ?? [:]
            arguments.removeValue(forKey: "session")
            let output = await toolbox.execute(ToolCall(id: UUID().uuidString, name: name, argumentsJSON: try JSONValue.object(arguments).data()))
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
            if edits > 0 { line += " · \(edits) cambio(s) del asistente" }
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
        throw CLIError.invalid("no encuentro el escaneo «\(query)» (usa list_sessions)")
    }

    func toolbox(for root: URL) throws -> AssistantToolbox {
        if let t = open[root] { return t }
        let folder = SessionFolder(root: root)
        guard ReconOutputs.objURL(for: folder) != nil else {
            throw CLIError.invalid("ese escaneo no está reconstruido: procésalo en ReconStudio primero")
        }
        let context = try Diagnostics.run(folder: folder, renderImages: false)
        let t = AssistantToolbox(context: context, photosAllowed: true, editsAllowed: true)
        open[root] = t
        return t
    }

    /// El STL al día con el cambio, y la comprobación para imprimir (como al final del proceso automático).
    func exportSTL(_ root: URL) -> String {
        let folder = SessionFolder(root: root)
        do {
            let r = try STLExport.export(folder: folder)
            let (_, check) = MeshRepair.printCheck(r.mesh)
            try? ScanJSON.encoder().encode(check).write(to: folder.exportsDirectory.appending(path: "print_check.json"), options: .atomic)
            let s = r.summary.size
            return String(format: "STL actualizado: %.2f × %.2f × %.2f mm · ", s.x, s.y, s.z)
                + (check.isPrintReady ? "lista para imprimir" : "NO lista para imprimir: " + (check.issues.first?.message ?? ""))
                + ". ReconStudio lo muestra al volver a abrir el escaneo."
        } catch {
            return "No se pudo rehacer el STL: \(error.localizedDescription)"
        }
    }
}
