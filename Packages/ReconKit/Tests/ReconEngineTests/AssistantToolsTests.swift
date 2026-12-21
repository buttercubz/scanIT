import Foundation
import simd
import Testing
@testable import ReconEngine
@testable import ScanCore

func call(_ id: String, _ name: String, _ args: JSONValue) -> ToolCall {
    ToolCall(id: id, name: name, argumentsJSON: (try? args.data()) ?? Data("{}".utf8))
}

@Suite("AI tools and MCP server")
struct AssistantToolsTests {
    /// Session with a 40×30×20 mm box with a Ø8 hole (model in meters, scale 1 → mm = model × 1000), cameras only above it
    /// and a "Hole Ø8" dimension with no references.
    static func makeSession() throws -> SessionFolder {
        let root = FileManager.default.temporaryDirectory.appending(path: "assistant-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        var manifest = SessionManifest(name: "box", captureMode: .heif48)
        manifest.knownDimensions = [KnownDimension(id: "D1", name: "Mounting hole", kind: .diameter, nominalMillimeters: 8, toleranceMillimeters: 0.1)]
        let folder = try SessionFolder.create(at: root, manifest: manifest)
        try FileManager.default.createDirectory(at: folder.modelOBJDirectory, withIntermediateDirectories: true)

        // Y-up mesh (like RealityKit): box + wall of the vertical hole (Y axis).
        var obj = "", vcount = 0
        func quad(_ a: SIMD3<Double>, _ b: SIMD3<Double>, _ c: SIMD3<Double>, _ d: SIMD3<Double>) {
            for v in [a, b, c, d] { obj += "v \(v.x) \(v.y) \(v.z)\n" }
            obj += "f \(vcount + 1) \(vcount + 2) \(vcount + 3)\nf \(vcount + 1) \(vcount + 3) \(vcount + 4)\n"
            vcount += 4
        }
        let h = SIMD3<Double>(0.020, 0.010, 0.015), n = 10
        // Faces subdivided into n×n so there are enough triangles.
        func face(_ o: SIMD3<Double>, _ u: SIMD3<Double>, _ v: SIMD3<Double>) {
            for i in 0..<n { for j in 0..<n {
                let a = o + u * Double(i) / Double(n) + v * Double(j) / Double(n)
                quad(a, a + u / Double(n), a + u / Double(n) + v / Double(n), a + v / Double(n))
            } }
        }
        face([-h.x, -h.y, h.z], [2 * h.x, 0, 0], [0, 2 * h.y, 0]); face([h.x, -h.y, -h.z], [-2 * h.x, 0, 0], [0, 2 * h.y, 0])
        face([h.x, -h.y, h.z], [0, 0, -2 * h.z], [0, 2 * h.y, 0]); face([-h.x, -h.y, -h.z], [0, 0, 2 * h.z], [0, 2 * h.y, 0])
        face([-h.x, h.y, h.z], [2 * h.x, 0, 0], [0, 0, -2 * h.z]); face([-h.x, -h.y, -h.z], [2 * h.x, 0, 0], [0, 0, 2 * h.z])
        let seg = 48, r = 0.004
        for s in 0..<seg {
            let a0 = 2 * Double.pi * Double(s) / Double(seg), a1 = 2 * Double.pi * Double(s + 1) / Double(seg)
            for k in 0..<6 {
                let y0 = -h.y + 2 * h.y * Double(k) / 6, y1 = -h.y + 2 * h.y * Double(k + 1) / 6
                // Wall of a hole: normals toward the axis.
                quad([r * cos(a0), y0, r * sin(a0)], [r * cos(a1), y0, r * sin(a1)], [r * cos(a1), y1, r * sin(a1)], [r * cos(a0), y1, r * sin(a0)])
            }
        }
        try obj.write(to: folder.modelOBJDirectory.appending(path: "baked_mesh.obj"), atomically: true, encoding: .utf8)

        // Cameras above (Y up), looking at the center, OpenGL convention.
        var entries: [PoseFile.Entry] = []
        for i in 0..<16 {
            let az = Double(i) / 16 * 2 * .pi, el = (i % 2 == 0 ? 30.0 : 60.0) * .pi / 180
            let eye = SIMD3(cos(el) * cos(az), sin(el), cos(el) * sin(az)) * 0.25
            let f = simd_normalize(-eye), right = simd_normalize(simd_cross(f, [0, 1, 0])), up = simd_cross(right, f)
            let q = simd_quatd(simd_double3x3(columns: (right, up, -f)))
            entries.append(.init(id: i + 1, pose: CameraPose(translation: SIMD3<Float>(eye),
                                                             rotation: simd_quatf(ix: Float(q.imag.x), iy: Float(q.imag.y), iz: Float(q.imag.z), r: Float(q.real)))))
            manifest.shots.append(ShotRecord(index: i + 1, frameFile: "frames/\(i + 1).heic", sha256: "", byteCount: 0,
                                             intrinsics: CameraIntrinsics(fx: 3000, fy: 3000, cx: 1512, cy: 2016, referenceSize: .init(width: 3024, height: 4032)),
                                             imageSize: .init(width: 3024, height: 4032), ring: .mid))
        }
        try folder.writeManifest(manifest)
        try ScanJSON.encoder().encode(PoseFile(entries: entries)).write(to: folder.posesURL)
        return folder
    }

    @Test func diagnosticsFindsHoleBottomAndUnresolvedDimension() throws {
        let folder = try Self.makeSession()
        let ctx = try Diagnostics.run(folder: folder, renderImages: false)
        let r = ctx.report
        #expect(r.features.cylinders.count == 1)
        #expect(abs((r.features.cylinders.first?.diameter ?? 0) - 8) < 0.05)
        #expect(r.features.cylinders.first?.isHole == true)
        #expect(r.coverage?.regions.first?.direction == "base (−Z)") // the cameras only look from above
        #expect(r.knownDimensions.first?.status == .unresolved)
        #expect(r.issues.contains { $0.category == "coverage" && $0.evidence.contains("Z1") })
        #expect(r.issues.contains { $0.category == "scale" && $0.severity == .critical }) // no metric scale
    }

    /// The assistant repairs it itself (with permission): the change is kept in the session with before/after and can be
    /// undone.
    @Test func assistantAppliesAFixAndUndoesIt() async throws {
        let folder = try Self.makeSession()
        let ctx = try Diagnostics.run(folder: folder, renderImages: false)
        let toolbox = AssistantToolbox(context: ctx, photosAllowed: false)
        let inspect = await toolbox.execute(call("i1", "inspect_print_mesh", ["view": "none"]))
        #expect(!inspect.isError)
        let fix: JSONValue = ["repair": "keep", "surface": "0.2", "fit_to_dimensions": "keep", "straighten": "true",
                                        "revolution": "off", "title": "Straighten", "reason": "C1 and P1 detected"]
        let applied = await toolbox.execute(call("a1", "apply_print_fix", fix))
        #expect(!applied.isError)
        var prep = try folder.readManifest().printPrep
        #expect(prep?.straighten == true && prep?.surface == .manual(0.2) && prep?.revolution == .off)
        var log = AssistantEditLog.load(folder)
        #expect(log.count == 1 && log[0].id == "E1" && log[0].before != nil && log[0].after != nil)

        let undone = await toolbox.execute(call("u1", "undo_edit", ["id": "last"]))
        #expect(!undone.isError)
        prep = try folder.readManifest().printPrep
        #expect(prep?.straighten == false && prep?.surface == .auto && prep?.revolution == .auto)
        log = AssistantEditLog.load(folder)
        #expect(log[0].undone)

        // Without permission, nothing changes.
        toolbox.editsAllowed = false
        _ = await toolbox.execute(call("a2", "apply_print_fix", fix))
        #expect(try folder.readManifest().printPrep?.straighten == false)
        #expect(AssistantEditLog.load(folder).count == 1)
    }

    /// Undoing a change in the middle undoes the later ones first (each one saves the state from just before).
    @Test func undoingAnEarlierEditUndoesTheLaterOnesFirst() async throws {
        let folder = try Self.makeSession()
        let ctx = try Diagnostics.run(folder: folder, renderImages: false)
        let toolbox = AssistantToolbox(context: ctx, photosAllowed: false)
        func fix(_ key: String) -> JSONValue {
            var o: [String: JSONValue] = ["repair": "keep", "surface": "keep", "fit_to_dimensions": "keep", "straighten": "keep",
                                          "revolution": "keep", "title": .string(key), "reason": "test"]
            o[key] = key == "revolution" ? "off" : "true"
            return .object(o)
        }
        _ = await toolbox.execute(call("a", "apply_print_fix", fix("straighten")))
        _ = await toolbox.execute(call("b", "apply_print_fix", fix("revolution")))
        let mid = try folder.readManifest().printPrep
        #expect(mid?.revolution == .off)
        _ = await toolbox.execute(call("u", "undo_edit", ["id": "E1"]))
        let prep = try folder.readManifest().printPrep
        #expect(prep?.straighten == false && prep?.revolution == .auto)
        let undone = AssistantEditLog.load(folder).map(\.undone)
        #expect(undone == [true, true])
    }

    @Test func injectedHoleAndFloaterAreFlagged() throws {
        let folder = try Self.makeSession()
        let objURL = folder.modelOBJDirectory.appending(path: "baked_mesh.obj")
        var lines = try String(contentsOf: objURL, encoding: .utf8).components(separatedBy: "\n")
        // Hole: remove 8 contiguous faces of the top face (the first ones in the mesh).
        var removed = 0
        lines = lines.filter { line in
            if line.hasPrefix("f "), removed < 8 { removed += 1; return false }
            return true
        }
        // Loose piece: a small triangle far from the box.
        let nVerts = lines.filter { $0.hasPrefix("v ") }.count
        lines += ["v 0.05 0 0", "v 0.051 0 0", "v 0.05 0.001 0", "f \(nVerts + 1) \(nVerts + 2) \(nVerts + 3)"]
        try lines.joined(separator: "\n").write(to: objURL, atomically: true, encoding: .utf8)

        let r = try Diagnostics.run(folder: folder, renderImages: false).report
        #expect(!r.mesh.isWatertight)
        #expect(r.issues.contains { $0.category == "holes" && $0.evidence.contains("H1") })
        #expect(r.issues.contains { $0.category == "floaters" && $0.evidence.contains("K2") })
        #expect(r.mesh.components.first { $0.id == "K2" }?.isFloater == true)
    }

    @Test func photosAreRefusedWhenNotAllowed() async throws {
        let folder = try Self.makeSession()
        let toolbox = AssistantToolbox(context: try Diagnostics.run(folder: folder, renderImages: false), photosAllowed: false)
        let out = await toolbox.execute(call("p", "get_photos", ["indices": [1, 2]]))
        #expect(out.parts.count == 1)
    }

    // MARK: - MCP server

    /// Library with a single session, and a client that speaks JSON-RPC with the server.
    struct Client {
        let root: URL, folder: SessionFolder, server: MCPServer
        init() throws {
            root = FileManager.default.temporaryDirectory.appending(path: "mcp-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let made = try AssistantToolsTests.makeSession(), home = root.appending(path: "session", directoryHint: .isDirectory)
            try FileManager.default.moveItem(at: made.root, to: home)
            folder = SessionFolder(root: home)
            server = MCPServer(root: root)
        }
        func send(_ method: String, _ params: JSONValue) async throws -> JSONValue {
            let line = String(decoding: try JSONValue.object(["jsonrpc": "2.0", "id": 1, "method": .string(method), "params": params]).data(), as: UTF8.self)
            let answer = try #require(await server.handle(line: line))
            return try #require(try JSONValue.parse(Data(answer.utf8))["result"])
        }
        func tool(_ name: String, _ args: [String: JSONValue] = [:]) async throws -> (text: String, isError: Bool) {
            var a = args
            a["session"] = "latest"
            let r = try await send("tools/call", ["name": .string(name), "arguments": .object(a)])
            return ((r["content"]?.array ?? []).compactMap { $0["text"]?.string }.joined(separator: "\n"), r["isError"]?.bool ?? false)
        }
    }

    @Test func anyClientSeesEveryToolAndTheAppSeesWhatItDoes() async throws {
        let c = try Client()
        defer { try? FileManager.default.removeItem(at: c.root) }
        let hello = try await c.send("initialize", ["protocolVersion": "2025-06-18", "clientInfo": ["name": "codex-mcp-client", "version": "1"]])
        #expect(hello["instructions"]?.string?.contains("modeling_guide") == true)
        #expect(hello["instructions"]?.string?.localizedCaseInsensitiveContains("claude") == false) // works for any LLM
        let names = Set(try await c.send("tools/list", [:])["tools"]?.array?.compactMap { $0["name"]?.string } ?? [])
        #expect(names.isSuperset(of: ["list_sessions", "get_part_photos", "face_photo", "zoom_photo", "locate_points", "section_part", "modeling_guide", "build_model",
                                      "edit_model", "fit_model", "apply_model", "use_model", "import_model", "set_scale", "export_part", "report_findings", "undo_edit"]))

        let model: JSONValue = ["params": ["d": ["value": 12, "note": "diameter"]], "parts": [["id": "c", "shape": "cylinder", "from": [0, 0, 0], "to": [0, 0, "d*2"], "r": "d/2"]]]
        #expect(try await !c.tool("build_model", ["model": model, "view": "none"]).isError)
        let applied = try await c.tool("apply_model", ["title": "Cylinder", "reason": "it is a cylinder"])
        #expect(!applied.isError && applied.text.contains("version M1"), "\(applied.text)")
        _ = try await c.tool("no_such")
        _ = try await c.tool("report_findings", ["summary": "Done.", "findings": [["severity": "warning", "title": "The base is not visible", "recommendation": "Measure it", "at": [0, 0, 1]]]])

        // What the app shows live: who, what and with what result.
        let activity = try #require(AIActivity.load(c.folder))
        #expect(activity.clientName == "Codex" && activity.isLive())
        #expect(activity.steps.map(\.tool) == ["build_model", "apply_model", "report_findings"])
        #expect(activity.steps.allSatisfy { $0.finishedAt != nil && !$0.failed } && activity.steps[1].title == "Cylinder" && activity.steps[1].reason == "it is a cylinder")
        let report = try #require(AIReport.load(c.folder))
        #expect(report.author == "Codex" && report.findings.first?.at == [0, 0, 1] && report.recapturePlan.isEmpty)
        #expect(AssistantEditLog.load(c.folder).last?.author == "Codex")
    }

    @Test func thePermissionsOfTheAppApplyAtOnce() async throws {
        let c = try Client()
        defer { try? FileManager.default.removeItem(at: c.root) }
        var allowed = AIPermissions()
        (allowed.edits, allowed.photos) = (false, false)
        try allowed.save(c.root)
        #expect(try await c.tool("set_crop", ["enabled": false, "reason": "x"]).text.contains("does not allow"))
        #expect(try await c.tool("get_photos", ["indices": [1]]).text.contains("does not allow"))
        #expect(try await c.tool("request_processing", ["detail": "keep", "exclude_photos": [], "reason": "x"]).isError)
        #expect(ProcessingRequest.load(c.folder) == nil && AssistantEditLog.load(c.folder).isEmpty)
        // Looking still works; and when permission is given again, there is no need to reconnect.
        #expect(try await !c.tool("inspect_topology", ["view": "none"]).isError)
        allowed.edits = true
        try allowed.save(c.root)
        #expect(try await !c.tool("request_processing", ["detail": "keep", "exclude_photos": [], "reason": "x"]).text.contains("does not allow"))
    }
}
