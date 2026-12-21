import Foundation
import ScanCore

/// A job that carries on by itself (the MCP `tasks` extension): the AI's program asks every few seconds and, when it
/// finishes, gives the result to the AI so it can continue on its own.
///
/// Nothing is stored: the identifier says which scan and which request, and the status is read from disk every time. So it
/// works even if the server restarts or updates midway.
struct MCPTask: Sendable, Equatable {
    enum Kind: String, Sendable { case processing, photos }

    struct ID: Sendable, Equatable {
        var kind: Kind
        /// Name of the scan folder.
        var folder: String
        /// When it was requested: if something else was requested afterwards, it is no longer this one.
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

        /// The date is saved to disk with milliseconds.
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

    /// As it goes in the response to `tools/call` and `tasks/get`.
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
            throw ProtocolError(code: -32602, message: "unknown task")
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
            // If the app is already on it, it is left to finish: the result is just as useful and stopping it would throw
            // away minutes of work.
            guard var request = ProcessingRequest.load(folder), id.matches(request.date), request.status == .pending else { return }
            request.status = .rejected
            request.message = "cancelled"
            try request.save(folder)
        case .photos: try cancelPhotos(id, folder)
        }
    }

    // MARK: - Processing again (done by ReconStudio)

    func requestProcessing(_ args: JSONValue) throws -> (task: MCPTask?, text: String) {
        let root = try resolve(args["session"]?.string ?? "latest", editing: true).url
        let folder = SessionFolder(root: root)
        let detail = args["detail"]?.string.flatMap { $0 == "keep" ? nil : $0 }
        if let detail, ReconSettings.Detail(rawValue: detail) == nil { throw ShapeError("detail: keep | reduced | medium | full | raw") }
        let manifest = try folder.readManifest()
        let wanted = (args["exclude_photos"]?.array ?? []).compactMap(\.int)
        let unknown = wanted.filter { manifest.shot(index: $0) == nil }
        guard unknown.isEmpty else { throw ShapeError("photos \(unknown) do not exist") }
        guard manifest.activeShots.count - wanted.count >= 20 else {
            throw ShapeError("fewer than 20 photos would remain: it cannot be reconstructed like that")
        }
        let request = ProcessingRequest(detail: detail, excludePhotos: wanted, reason: args["reason"]?.string ?? "",
                                        reconstructionBefore: AssistantEditLog.reconstructionStamp(folder))
        try request.save(folder)
        pinned = root
        let open = Self.reconStudioRunning
        let text = "Requested from ReconStudio: process “\(manifest.name)” again" + (detail.map { " with detail \($0)" } ?? "")
            + (wanted.isEmpty ? "" : " without photos \(wanted.map(String.init).joined(separator: ", "))") + ". "
            + (open ? "ReconStudio is open: it will see it in a few seconds. Wait for the result with processing_status (wait_minutes: 10)."
                : "ReconStudio is NOT open: ask the user to open it (the request is saved and will be handled when it opens).")
        let id = MCPTask.ID(kind: .processing, folder: root.lastPathComponent, date: request.date)
        return (open ? MCPTask(id: id, status: .working("Waiting for ReconStudio"), updatedAt: request.date) : nil, text)
    }

    private func processingTask(_ id: MCPTask.ID, _ folder: SessionFolder) -> MCPTask {
        func now(_ s: MCPTask.Status) -> MCPTask { MCPTask(id: id, status: s, updatedAt: Date()) }
        guard let request = ProcessingRequest.load(folder) else { return now(.cancelled("The request no longer exists")) }
        guard id.matches(request.date) else { return now(.cancelled("Another processing run was requested afterwards")) }
        let report = AutoPipeline.loadReport(folder)
        switch request.status {
        case .rejected:
            return now(request.message == "cancelled" ? .cancelled("Cancelled") : .finished(text: statusText(folder), isError: true))
        case .accepted where (report?.finishedAt).map { $0 > request.date } ?? false:
            return now(.finished(text: statusText(folder), isError: report?.succeeded != true))
        case .pending, .accepted:
            // Without the app nobody is going to do it: better to say so than leave the AI waiting.
            guard Self.reconStudioRunning || Date().timeIntervalSince(request.date) < 30 else {
                return now(.finished(text: "ReconStudio is closed: the request is saved and will be handled when it opens. Ask the user to open it and check processing_status.", isError: true))
            }
            return now(.working(request.status == .pending ? "Waiting for ReconStudio" : Self.stage(report, since: request.date)))
        }
    }

    /// "Reconstructing (3 min)": the step that comes after the last one finished.
    static func stage(_ report: AutoReport?, since: Date, now: Date = Date()) -> String {
        guard let report, report.finishedAt == nil, report.startedAt > since.addingTimeInterval(-1) else { return "Queued in ReconStudio" }
        let done = Set(report.steps.map(\.stage)), next = AutoPipeline.Stage.allCases.first { !done.contains($0) }
        let minutes = Int(now.timeIntervalSince(report.startedAt) / 60)
        return (next?.displayName ?? "Finishing") + (minutes > 0 ? " (\(minutes) min)" : "")
    }

    /// Status of the process. With `wait_minutes` it does not answer until it finishes (or that time passes), reporting how
    /// far along it is.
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

    /// What is still pending on this scan: photos requested from the iPhone or a processing run.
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
                lines.append("Request from \(date) not yet handled: " + (Self.reconStudioRunning ? "ReconStudio will see it in a few seconds." : "ReconStudio is not open."))
            case .rejected:
                lines.append("ReconStudio rejected the request from \(date): \(request.message ?? "")")
            case .accepted:
                if let finished = report?.finishedAt, finished > request.date {
                    lines.append(report?.succeeded == true
                        ? "Finished: the request from \(date) was processed" + (newer ? " and there is a NEW reconstruction: diagnose again (get_diagnostics, find_defects, compare_with_photos)." : ".")
                        : "The request from \(date) was processed but failed: \(report?.error ?? "check ReconStudio").")
                } else {
                    lines.append("The request from \(date) is in progress: \(Self.stage(report, since: request.date)). Wait with wait_minutes.")
                }
            }
        } else if lines.isEmpty {
            lines.append("There are no requests to process again.")
        }
        if AssistantEditLog.newerScan(AssistantEditLog.load(folder)) {
            lines.append("NOTE: the part that was already made was kept (none of your work was lost) and it is the one printed. To work on the new reconstruction: use_model version=scan (undone with undo_edit).")
        }
        if let report {
            lines.append("Last processing run: " + (report.finishedAt.map { Self.dayTime.string(from: $0) } ?? "not finished")
                         + (report.succeeded ? ", OK" : ", with error")
                         + (report.stl.map { String(format: ", STL %.1f × %.1f × %.1f mm", $0.sizeMillimeters[0], $0.sizeMillimeters[1], $0.sizeMillimeters[2]) } ?? ""))
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Asking for a measurement

    /// Shows the user a box to type what they measure with calipers, if their program can; otherwise, have the AI ask.
    func askMeasurement(_ args: JSONValue, caller: Caller, answers: [String: JSONValue]?) throws -> Outcome {
        guard let what = args["what"]?.string, !what.isEmpty else { throw ShapeError("what: what to measure, in words that whoever is holding the part understands") }
        if let answer = answers?["measurement"] {
            guard answer["action"]?.string == "accept", let mm = answer["content"]?["millimeters"]?.double, mm.isFinite, mm > 0, mm <= 5000 else {
                return .content([Self.text("The user cannot measure it now (“\(what)”). Continue without that measurement and note it in report_findings.")], isError: false)
            }
            return .content([Self.text(String(format: "The user measured “%@”: %.2f mm. With set_scale you correct the size of the whole part; with add_known_dimension you keep it as a check.", what, mm))], isError: false)
        }
        guard caller.forms else {
            return .content([Self.text("This program cannot open a box: ask them yourself in the conversation (“How long is \(what), in mm?”) and continue with what they tell you.")], isError: false)
        }
        let form: JSONValue = ["method": "elicitation/create", "params": [
            "mode": "form", "message": .string("How long is \(what)?" + (args["why"]?.string.map { "\n\($0)" } ?? "")),
            "requestedSchema": ["type": "object", "required": ["millimeters"],
                                "properties": ["millimeters": ["type": "number", "title": "Millimeters", "description": "With calipers if you can; a ruler works too", "minimum": 0.1, "maximum": 5000]]],
        ]]
        return .needsInput(["measurement": form])
    }
}
