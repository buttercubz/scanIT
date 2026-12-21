import Foundation
import ScanCore

/// Un trabajo que sigue por su cuenta (extensión `tasks` de MCP): el programa de la IA pregunta cada pocos segundos y, al
/// terminar, le da el resultado a la IA para que continúe sola.
///
/// No se guarda nada: el identificador dice qué escaneo y qué petición, y el estado se lee del disco cada vez. Así vale aunque el
/// servidor se reinicie o se actualice a mitad.
struct MCPTask: Sendable, Equatable {
    enum Kind: String, Sendable { case processing, photos }

    struct ID: Sendable, Equatable {
        var kind: Kind
        /// Nombre de la carpeta del escaneo.
        var folder: String
        /// Cuándo se pidió: si después se pidió otra cosa, ya no es esta.
        var date: Date

        var text: String {
            "scanit:\(kind.rawValue):\(Int((date.timeIntervalSince1970 * 1000).rounded())):\(folder.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(.init(charactersIn: "-_."))) ?? folder)"
        }

        init(kind: Kind, folder: String, date: Date) { (self.kind, self.folder, self.date) = (kind, folder, date) }

        init?(_ text: String) {
            let p = text.split(separator: ":", maxSplits: 3).map(String.init)
            guard p.count == 4, p[0] == "scanit", let kind = Kind(rawValue: p[1]), let ms = Double(p[2]), let folder = p[3].removingPercentEncoding,
                  !folder.isEmpty, !folder.contains("/"), folder != "..", folder != "." else { return nil }
            self.init(kind: kind, folder: folder, date: Date(timeIntervalSince1970: ms / 1000))
        }

        /// La fecha se guarda en el disco con milisegundos.
        func matches(_ other: Date) -> Bool { abs(date.timeIntervalSince(other)) < 0.005 }
    }

    enum Status: Sendable, Equatable {
        case working(String)
        case finished(text: String, isError: Bool)
        case cancelled(String)
    }

    var id: ID
    var status: Status
    var updatedAt: Date

    /// Como va en la respuesta de `tools/call` y de `tasks/get`.
    var fields: [String: JSONValue] {
        var out: [String: JSONValue] = ["taskId": .string(id.text), "createdAt": .string(Self.iso(id.date)), "lastUpdatedAt": .string(Self.iso(updatedAt)),
                                        "ttlMs": .null, "pollIntervalMs": 10_000]
        switch status {
        case .working(let message): out["status"] = "working"; out["statusMessage"] = .string(message)
        case .cancelled(let message): out["status"] = "cancelled"; out["statusMessage"] = .string(message)
        case .finished(let text, let isError):
            out["status"] = "completed"
            out["result"] = ["content": [MCPServer.text(text)], "isError": .bool(isError)]
        }
        return out
    }

    private static func iso(_ d: Date) -> String { d.formatted(.iso8601) }
}

extension MCPServer {
    func task(_ params: JSONValue) throws -> MCPTask.ID {
        guard let id = params["taskId"]?.string.flatMap(MCPTask.ID.init), sessions().contains(where: { $0.folder.root.lastPathComponent == id.folder }) else {
            throw ProtocolError(code: -32602, message: "tarea desconocida")
        }
        return id
    }

    func state(of id: MCPTask.ID) throws -> MCPTask {
        let folder = SessionFolder(root: root.appending(path: id.folder, directoryHint: .isDirectory))
        switch id.kind {
        case .processing: return processingTask(id, folder)
        case .photos: return photosTask(id, folder)
        }
    }

    func cancel(_ id: MCPTask.ID) throws {
        let folder = SessionFolder(root: root.appending(path: id.folder, directoryHint: .isDirectory))
        switch id.kind {
        case .processing:
            // Si la app ya está en ello, se deja terminar: el resultado sirve igual y pararlo tiraría minutos de trabajo.
            guard var request = ProcessingRequest.load(folder), id.matches(request.date), request.status == .pending else { return }
            request.status = .rejected
            request.message = "cancelada"
            try request.save(folder)
        case .photos: try cancelPhotos(id, folder)
        }
    }

    // MARK: - Volver a procesar (lo hace ReconStudio)

    func requestProcessing(_ args: JSONValue) throws -> (task: MCPTask?, text: String) {
        let root = try resolve(args["session"]?.string ?? "latest", editing: true).url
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
        pinned = root
        let open = Self.reconStudioRunning
        let text = "Pedido a ReconStudio: volver a procesar «\(manifest.name)»" + (detail.map { " con detalle \($0)" } ?? "")
            + (wanted.isEmpty ? "" : " sin las fotos \(wanted.map(String.init).joined(separator: ", "))") + ". "
            + (open ? "ReconStudio está abierto: lo verá en unos segundos. Espera el resultado con processing_status (wait_minutes: 10)."
                : "ReconStudio NO está abierto: pídele al usuario que lo abra (la petición queda guardada y la atenderá al abrirse).")
        let id = MCPTask.ID(kind: .processing, folder: root.lastPathComponent, date: request.date)
        return (open ? MCPTask(id: id, status: .working("Esperando a ReconStudio"), updatedAt: request.date) : nil, text)
    }

    private func processingTask(_ id: MCPTask.ID, _ folder: SessionFolder) -> MCPTask {
        func now(_ s: MCPTask.Status) -> MCPTask { MCPTask(id: id, status: s, updatedAt: Date()) }
        guard let request = ProcessingRequest.load(folder) else { return now(.cancelled("La petición ya no existe")) }
        guard id.matches(request.date) else { return now(.cancelled("Se pidió otro proceso después")) }
        let report = AutoPipeline.loadReport(folder)
        switch request.status {
        case .rejected:
            return now(request.message == "cancelada" ? .cancelled("Cancelada") : .finished(text: statusText(folder), isError: true))
        case .accepted where (report?.finishedAt).map { $0 > request.date } ?? false:
            return now(.finished(text: statusText(folder), isError: report?.succeeded != true))
        case .pending, .accepted:
            // Sin la app nadie lo va a hacer: mejor decirlo que dejar a la IA esperando.
            guard Self.reconStudioRunning || Date().timeIntervalSince(request.date) < 30 else {
                return now(.finished(text: "ReconStudio está cerrado: la petición queda guardada y se atenderá al abrirlo. Pídele al usuario que lo abra y mira processing_status.", isError: true))
            }
            return now(.working(request.status == .pending ? "Esperando a ReconStudio" : Self.stage(report, since: request.date)))
        }
    }

    /// «Reconstruyendo (3 min)»: el paso que viene después del último terminado.
    static func stage(_ report: AutoReport?, since: Date, now: Date = Date()) -> String {
        guard let report, report.finishedAt == nil, report.startedAt > since.addingTimeInterval(-1) else { return "En cola en ReconStudio" }
        let done = Set(report.steps.map(\.stage)), next = AutoPipeline.Stage.allCases.first { !done.contains($0) }
        let minutes = Int(now.timeIntervalSince(report.startedAt) / 60)
        return (next?.displayName ?? "Terminando") + (minutes > 0 ? " (\(minutes) min)" : "")
    }

    /// Estado del proceso. Con `wait_minutes` no contesta hasta que termine (o pase ese rato), avisando de por dónde va.
    func processingStatus(_ args: JSONValue, _ report: @Sendable (String) -> Void) async throws -> String {
        let (root, note) = try resolve(args["session"]?.string ?? "latest")
        let folder = SessionFolder(root: root)
        let limit = Date().addingTimeInterval(min(20, max(0, args["wait_minutes"]?.double ?? 0)) * 60)
        var last = ""
        while Date() < limit {
            guard let task = waiting(folder), case .working(let what) = task.status else { break }
            if what != last { report(what); last = what }
            try await Task.sleep(for: .seconds(3))
        }
        return [note, statusText(folder)].compactMap(\.self).joined(separator: "\n")
    }

    /// Lo que aún está pendiente en este escaneo: fotos pedidas al iPhone o un proceso.
    private func waiting(_ folder: SessionFolder) -> MCPTask? {
        let name = folder.root.lastPathComponent
        if let r = PhotoRequest.load(folder) {
            let t = photosTask(.init(kind: .photos, folder: name, date: r.date), folder)
            if case .working = t.status { return t }
        }
        return ProcessingRequest.load(folder).map { processingTask(.init(kind: .processing, folder: name, date: $0.date), folder) }
    }

    func statusText(_ folder: SessionFolder) -> String {
        var lines: [String] = []
        let report = AutoPipeline.loadReport(folder)
        if let photos = PhotoRequest.load(folder) { lines.append(photoText(photos, folder)) }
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
                    lines.append("En marcha la petición de \(date): \(Self.stage(report, since: request.date)). Espera con wait_minutes.")
                }
            }
        } else if lines.isEmpty {
            lines.append("No hay peticiones de volver a procesar.")
        }
        if AssistantEditLog.newerScan(AssistantEditLog.load(folder)) {
            lines.append("OJO: se conservó la pieza que ya estaba hecha (nada de lo tuyo se ha perdido) y es la que se imprime. Para trabajar sobre la reconstrucción nueva: use_model version=scan (se deshace con undo_edit).")
        }
        if let report {
            lines.append("Último proceso: " + (report.finishedAt.map { Self.dayTime.string(from: $0) } ?? "sin terminar")
                         + (report.succeeded ? ", correcto" : ", con error")
                         + (report.stl.map { String(format: ", STL %.1f × %.1f × %.1f mm", $0.sizeMillimeters[0], $0.sizeMillimeters[1], $0.sizeMillimeters[2]) } ?? ""))
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Preguntar una medida

    /// Le enseña al usuario un cuadro para que teclee lo que mide con el calibre, si su programa sabe; si no, que lo pregunte la IA.
    func askMeasurement(_ args: JSONValue, caller: Caller, answers: [String: JSONValue]?) throws -> Outcome {
        guard let what = args["what"]?.string, !what.isEmpty else { throw ShapeError("what: qué hay que medir, con palabras que entienda quien tiene la pieza en la mano") }
        if let answer = answers?["measurement"] {
            guard answer["action"]?.string == "accept", let mm = answer["content"]?["millimeters"]?.double, mm.isFinite, mm > 0, mm <= 5000 else {
                return .content([Self.text("El usuario no puede medirlo ahora («\(what)»). Sigue sin esa medida y apúntalo en report_findings.")], isError: false)
            }
            return .content([Self.text(String(format: "El usuario ha medido «%@»: %.2f mm. Con set_scale corriges el tamaño de toda la pieza; con add_known_dimension la dejas como comprobación.", what, mm))], isError: false)
        }
        guard caller.forms else {
            return .content([Self.text("Este programa no puede abrir un cuadro: pregúntaselo tú en la conversación («¿Cuánto mide \(what), en mm?») y sigue con lo que te diga.")], isError: false)
        }
        let form: JSONValue = ["method": "elicitation/create", "params": [
            "mode": "form", "message": .string("¿Cuánto mide \(what)?" + (args["why"]?.string.map { "\n\($0)" } ?? "")),
            "requestedSchema": ["type": "object", "required": ["millimeters"],
                                "properties": ["millimeters": ["type": "number", "title": "Milímetros", "description": "Con calibre si puedes; con regla también vale", "minimum": 0.1, "maximum": 5000]]],
        ]]
        return .needsInput(["measurement": form])
    }
}
