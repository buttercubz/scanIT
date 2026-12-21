import CoreGraphics
import Foundation
import ScanCore
import Testing
@testable import ReconEngine

@Suite("MCP server: both protocol eras, tasks and handover")
struct MCPServerTests {
    typealias Client = AssistantToolsTests.Client

    static func meta(_ version: String = "2026-07-28", tasks: Bool = false, forms: Bool = false) -> JSONValue {
        var able: [String: JSONValue] = [:]
        if tasks { able["extensions"] = ["io.modelcontextprotocol/tasks": .object([:])] }
        if forms { able["elicitation"] = ["form": .object([:])] }
        return ["io.modelcontextprotocol/protocolVersion": .string(version), "io.modelcontextprotocol/clientInfo": ["name": "claude-code", "version": "2"],
                "io.modelcontextprotocol/clientCapabilities": .object(able)]
    }

    static func ask(_ s: MCPServer, _ method: String, _ params: [String: JSONValue] = [:], id: JSONValue = 7) async throws -> JSONValue {
        let line = String(decoding: try JSONValue.object(["jsonrpc": "2.0", "id": id, "method": .string(method), "params": .object(params)]).data(), as: UTF8.self)
        return try JSONValue.parse(Data(try #require(await s.handle(line: line)).utf8))
    }

    static func addScan(_ root: URL, name: String, folder: String, like other: SessionFolder?, minutesLater: Double = 60) throws -> SessionFolder {
        let to = root.appending(path: folder, directoryHint: .isDirectory)
        if let other {
            try FileManager.default.copyItem(at: other.root, to: to)
            let f = SessionFolder(root: to)
            try f.updateManifest { $0.name = name; $0.sessionID = UUID(); $0.createdAt = $0.createdAt.addingTimeInterval(minutesLater * 60) }
            return f
        }
        return try SessionFolder.create(at: to, manifest: SessionManifest(name: name, createdAt: Date().addingTimeInterval(minutesLater * 60), captureMode: .heif48))
    }

    @Test func newClientsNeedNoGreeting() async throws {
        let c = try Client()
        defer { try? FileManager.default.removeItem(at: c.root) }
        let hello = try await Self.ask(c.server, "server/discover", ["_meta": Self.meta()])["result"]
        #expect(hello?["supportedVersions"]?.array?.first == "2026-07-28" && hello?["resultType"] == "complete")
        #expect(hello?["capabilities"]?["extensions"]?["io.modelcontextprotocol/tasks"] != nil && hello?["instructions"]?.string?.isEmpty == false)
        #expect(hello?["_meta"]?["io.modelcontextprotocol/serverInfo"]?["name"] == "scanit")
        let list = try await Self.ask(c.server, "tools/list", ["_meta": Self.meta()])["result"]
        #expect(list?["ttlMs"]?.int != nil && list?["cacheScope"]?.string == "public")
        // What only looks is marked: the program may not ask every time.
        let hints = Dictionary(uniqueKeysWithValues: (list?["tools"]?.array ?? []).map { ($0["name"]!.string!, $0["annotations"]?["readOnlyHint"]?.bool) })
        #expect(hints["find_defects"] == true && hints["list_sessions"] == true && hints["edit_mesh"] == false && hints["fit_model"] == false && hints["request_photos"] == false)
        #expect(hints.values.allSatisfy { $0 != nil })

        // Errors the protocol requires.
        let future = try await Self.ask(c.server, "tools/list", ["_meta": Self.meta("2031-01-01")])["error"]
        #expect(future?["code"]?.int == -32022 && future?["data"]?["supported"]?.array?.contains("2026-07-28") == true)
        #expect(try await Self.ask(c.server, "tools/list", ["_meta": ["io.modelcontextprotocol/protocolVersion": "2026-07-28"]])["error"]?["code"]?.int == -32602)
        #expect(try await Self.ask(c.server, "ping", ["_meta": Self.meta()])["error"]?["code"]?.int == -32601, "there is no ping in the new one")
        #expect(try await Self.ask(c.server, "tasks/get", ["_meta": Self.meta(), "taskId": "other"])["error"]?["code"]?.int == -32602)
    }

    @Test func oldClientsStillWork() async throws {
        let c = try Client()
        defer { try? FileManager.default.removeItem(at: c.root) }
        #expect(try await Self.ask(c.server, "initialize", ["protocolVersion": "2025-06-18"])["result"]?["protocolVersion"]?.string == "2025-06-18")
        // Before, it said yes to any version, even one it did not know.
        #expect(try await Self.ask(c.server, "initialize", ["protocolVersion": "1999-01-01"])["result"]?["protocolVersion"]?.string == "2025-11-25")
        #expect(try await Self.ask(c.server, "ping")["result"] == .object([:]))
        #expect(try await Self.ask(c.server, "server/discover")["error"]?["code"]?.int == -32601, "that way it knows it is one of the old ones")
        let r = try await Self.ask(c.server, "tools/call", ["name": "list_sessions"])["result"]
        #expect(r?["isError"]?.bool == false && r?["resultType"] == nil)
    }

    /// A new scan arrives in the middle of the work: what comes next cannot end up going to it.
    @Test func latestStaysOnThePieceBeingWorkedOn() async throws {
        let c = try Client()
        defer { try? FileManager.default.removeItem(at: c.root) }
        #expect(try await !c.tool("inspect_topology", ["view": "none"]).isError)
        let new = try Self.addScan(c.root, name: "Another part", folder: "new", like: c.folder)
        let look = try await c.tool("inspect_topology", ["view": "none"])
        #expect(!look.isError && look.text.contains("Continuing with") && look.text.contains("(new)"), "\(look.text)")
        let change = try await c.tool("set_crop", ["enabled": false, "reason": "x"])
        #expect(change.isError && change.text.contains("is ambiguous") && change.text.contains("(session)"), "\(change.text)")
        #expect(AssistantEditLog.load(new).isEmpty && AssistantEditLog.load(c.folder).isEmpty)
        // Saying which one, yes; and from then on it is that one.
        let named = try await Self.ask(c.server, "tools/call", ["name": "inspect_topology", "arguments": ["session": "new", "view": "none"]])["result"]
        #expect(named?["isError"]?.bool == false)
        #expect(try await c.server.resolve("latest", editing: true).url.lastPathComponent == "new")
    }

    @Test func latestWithoutReconstructionSaysWhichOnesThereAre() async throws {
        let c = try Client()
        defer { try? FileManager.default.removeItem(at: c.root) }
        _ = try Self.addScan(c.root, name: "Just arrived", folder: "new", like: nil)
        let r = try await c.tool("get_diagnostics")
        #expect(r.isError && r.text.contains("Just arrived") && r.text.contains("(session)"), "\(r.text)")
        _ = try Self.addScan(c.root, name: "Just arrived 2", folder: "new2", like: nil)
        await #expect(throws: (any Error).self) { try await c.server.resolve("just") } // it matches two
        #expect(try await c.server.resolve("Just arrived").url.lastPathComponent == "new", "the exact name, yes")
    }

    @Test func badArgumentsSayWhatIsMissing() async throws {
        let c = try Client()
        defer { try? FileManager.default.removeItem(at: c.root) }
        let r = try await c.tool("get_part_photos", ["count": 4])
        #expect(r.isError && r.text.contains("indices") && r.text.contains("Not found: count"), "\(r.text)")
    }

    // MARK: - Tasks

    @Test func processingIsFollowedAsATask() async throws {
        let c = try Client()
        defer { try? FileManager.default.removeItem(at: c.root) }
        var request = ProcessingRequest(detail: nil, excludePhotos: [], reason: "", reconstructionBefore: nil)
        try request.save(c.folder)
        request = try #require(ProcessingRequest.load(c.folder))
        let id = MCPTask.ID(kind: .processing, folder: "session", date: request.date)
        #expect(MCPTask.ID(id.text) == id && id.text.allSatisfy { $0.isASCII && !$0.isWhitespace })
        #expect(MCPTask.ID("scanit:processing:1:..") == nil && MCPTask.ID("scanit:processing:1:a%2Fb") == nil && MCPTask.ID("x") == nil)
        func get() async throws -> JSONValue { try #require(try await Self.ask(c.server, "tasks/get", ["_meta": Self.meta(tasks: true), "taskId": .string(id.text)])["result"]) }
        let waiting = try await get()
        #expect(waiting["status"] == "working" && waiting["resultType"] == "complete" && waiting["ttlMs"] == .null && waiting["createdAt"]?.string != nil)
        // Finished: the result goes inside, like that of any tool.
        request.status = .accepted
        try request.save(c.folder)
        var report = AutoReport(fingerprint: "f", startedAt: request.date, settings: "", steps: [], warnings: [], succeeded: true)
        report.finishedAt = request.date.addingTimeInterval(5)
        try ScanJSON.encoder().encode(report).write(to: AutoPipeline.reportURL(c.folder))
        let done = try await get()
        #expect(done["status"] == "completed" && done["result"]?["isError"]?.bool == false && done["result"]?["content"]?.array?.first?["text"]?.string?.contains("Finished") == true)
        // A new request: this task's one is no longer it.
        try ProcessingRequest(detail: "raw", excludePhotos: [], reason: "", reconstructionBefore: nil).save(c.folder)
        #expect(try await get()["status"] == "cancelled")
    }

    @Test func aPendingRequestCanBeCancelled() async throws {
        let c = try Client()
        defer { try? FileManager.default.removeItem(at: c.root) }
        try ProcessingRequest(detail: nil, excludePhotos: [], reason: "", reconstructionBefore: nil).save(c.folder)
        let id = MCPTask.ID(kind: .processing, folder: "session", date: try #require(ProcessingRequest.load(c.folder)).date).text
        #expect(try await Self.ask(c.server, "tasks/cancel", ["_meta": Self.meta(tasks: true), "taskId": .string(id)])["error"] == nil)
        #expect(ProcessingRequest.load(c.folder)?.status == .rejected, "ReconStudio will not do it anymore")
        #expect(try await Self.ask(c.server, "tasks/get", ["_meta": Self.meta(tasks: true), "taskId": .string(id)])["result"]?["status"] == "cancelled")
    }

    @Test func aMeasurementIsAskedWithAFormWhenPossible() async throws {
        let c = try Client()
        defer { try? FileManager.default.removeItem(at: c.root) }
        let args: JSONValue = ["what": "the total length", "why": "sets the size"]
        let form = try await Self.ask(c.server, "tools/call", ["_meta": Self.meta(forms: true), "name": "ask_measurement", "arguments": args])["result"]
        #expect(form?["resultType"] == "input_required" && form?["inputRequests"]?["measurement"]?["method"] == "elicitation/create")
        #expect(form?["inputRequests"]?["measurement"]?["params"]?["message"]?.string?.contains("the total length") == true)
        func reply(_ a: JSONValue) async throws -> String {
            let r = try await Self.ask(c.server, "tools/call", ["_meta": Self.meta(forms: true), "name": "ask_measurement", "arguments": args, "inputResponses": ["measurement": a]])
            return r["result"]?["content"]?.array?.first?["text"]?.string ?? ""
        }
        #expect(try await reply(["action": "accept", "content": ["millimeters": 201.5]]).contains("201.50 mm"))
        #expect(try await reply(["action": "decline"]).contains("cannot measure it"))
        #expect(try await reply(["action": "accept", "content": ["millimeters": -3]]).contains("cannot measure it"))
        let chat = try await Self.ask(c.server, "tools/call", ["_meta": Self.meta(), "name": "ask_measurement", "arguments": args])["result"]
        #expect(chat?["resultType"] == "complete" && chat?["content"]?.array?.first?["text"]?.string?.contains("ask them yourself") == true)
    }

    // MARK: - Missing photos

    @Test func missingPhotosAreRequestedAndAddedToTheirScan() async throws {
        let c = try Client()
        defer { try? FileManager.default.removeItem(at: c.root) }
        let bad = try await c.tool("request_photos", ["zones": ["Z99"], "reason": "x"])
        #expect(bad.isError && bad.text.contains("Z99"))
        #expect(try await c.tool("request_photos", ["reason": "x"]).isError)
        let ok = try await c.tool("request_photos", ["reason": "the base is not visible", "views": [["title": "The base", "azimuth_deg": 0, "elevation_deg": -80, "at": [0, 0, 0]],
                                                                                          ["title": "From the front", "azimuth_deg": 0, "elevation_deg": 20]]])
        #expect(!ok.isError && ok.text.contains("2 views (6 photos)"), "\(ok.text)")
        let r = try #require(PhotoRequest.load(c.folder))
        #expect(r.status == .waiting && r.views[0].how?.contains("Lay") == true && r.views[1].how == nil)
        #expect(r.images(c.folder).allSatisfy { $0.count > 1000 })

        // They come back as a short scan: it is added to its own and does not appear as a separate scan.
        let extra = try SessionFolder.create(at: c.root.appending(path: "extra"), manifest: SessionManifest(name: "Photos", captureMode: .heif48))
        try Data([1, 2, 3]).write(to: extra.resolve("frames/0001.heic"))
        try extra.updateManifest { m in
            m.shots = [ShotRecord(index: 1, frameFile: "frames/0001.heic", sha256: "z", byteCount: 3, ring: .detail)]
            m.complements = r.sessionID
            m.photoRequest = r.id
        }
        #expect(try PhotoRequests.receive(extra, root: c.root) == nil, "it has not finished taking them yet")
        try extra.updateManifest { $0.captureFinishedAt = Date() }
        let before = try c.folder.readManifest().shots.count
        let got = try #require(try PhotoRequests.receive(extra, root: c.root))
        #expect(got.added == 1 && got.destination.root.lastPathComponent == "session")
        let m = try c.folder.readManifest()
        #expect(m.shots.count == before + 1 && m.shots.last?.requested == true && m.shots.last?.mergedFrom != nil)
        #expect(PhotoRequest.load(c.folder)?.status == .received && PhotoRequest.load(c.folder)?.added == 1)
        #expect(try PhotoRequests.receive(extra, root: c.root) == nil, "they are not added twice")
        let e = try extra.readManifest()
        #expect(PhotoRequests.isAbsorbed(e, among: [m, e]) && !PhotoRequests.isAbsorbed(e, among: [e]) && !PhotoRequests.isAbsorbed(m, among: [m, e]))
        #expect(try await c.server.resolve("latest").url.lastPathComponent == "session", "the loose photos are not “the latest scan”")
        // The part moved in between: it is isolated from what surrounds it, and the scale comes only from its own sheet.
        #expect(AutoPipeline.settings(for: m).objectMasking)
        #expect(MarkerFusion.eligibleShots(m).allSatisfy { $0.mergedFrom == nil })
    }

    @Test func thePictureIsFilledByThePiece() throws {
        let ctx = CGContext(data: nil, width: 400, height: 400, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(gray: 0.95, alpha: 1); ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 400))
        ctx.setFillColor(gray: 0.1, alpha: 1); ctx.fill(CGRect(x: 300, y: 20, width: 20, height: 60)) // bottom right
        let out = PhotoRequests.framed(ctx.makeImage()!, side: 100)
        var px = [UInt8](repeating: 0, count: 100 * 100)
        CGContext(data: &px, width: 100, height: 100, bitsPerComponent: 8, bytesPerRow: 100, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!.draw(out, in: CGRect(x: 0, y: 0, width: 100, height: 100))
        let dark = (0..<10_000).filter { px[$0] < 128 }, rows = dark.map { $0 / 100 }, cols = dark.map { $0 % 100 }
        #expect(rows.min()! <= 8 && rows.max()! >= 91, "top to bottom")
        #expect(abs(cols.min()! + cols.max()! - 99) <= 2 && cols.max()! - cols.min()! < 34, "centered and undistorted")
    }

    /// A large hole in the base is requested as "lay it down"; the app closes the small ones.
    @Test func bigHolesAreWorthPhotographing() throws {
        let c = try Client()
        defer { try? FileManager.default.removeItem(at: c.root) }
        var r = try Diagnostics.run(folder: c.folder, renderImages: false).report
        r.coverage?.regions = []
        let template = try JSONDecoder().decode(MeshAnalysis.Hole.self, from: Data(#"{"id":"H","edgeCount":9,"perimeter":1,"area":9,"centroid":{"x":0,"y":0,"z":0},"normal":{"x":0,"y":0,"z":-1}}"#.utf8))
        r.mesh.boundsMin = Vector3(x: -10, y: -10, z: 0)
        r.mesh.boundsMax = Vector3(x: 10, y: 10, z: 200)
        func hole(_ id: String, _ perimeter: Double, _ at: SIMD3<Double>) -> MeshAnalysis.Hole {
            var h = r.mesh.holes.first ?? template
            (h.id, h.perimeter, h.centroid) = (id, perimeter, Vector3(x: at.x, y: at.y, z: at.z))
            return h
        }
        r.mesh.holes = [hole("H1", 180, [0, 0, 1]), hole("H2", 12, [10, 0, 50]), hole("H3", 60, [10, 0, 120])]
        let spots = PhotoRequests.spots(r), views = PhotoRequests.views(for: spots)
        #expect(spots.map(\.title) == ["Hole in the base", "Hole on one side"])
        #expect(views[0].elevationDegrees == -90 && views[0].how?.contains("Lay") == true && views[1].azimuthDegrees == 90 && views[1].elevationDegrees == 15)
    }

    /// The requested photos are from another camera: measured against the sharpness of the scan they were discarded as "out
    /// of focus" (2 of 6 in a real case). They are compared among themselves, and they have to be very bad to be thrown
    /// out.
    @Test func requestedPhotosAreJudgedAmongThemselves() {
        let other = UUID()
        func shot(_ i: Int, requested: Bool) -> ShotRecord {
            var s = ShotRecord(index: i, frameFile: "f\(i)", sha256: "\(i)", byteCount: 1, ring: .mid, capturedAt: Date(timeIntervalSince1970: Double(i) * 10))
            if requested { (s.mergedFrom, s.requested) = (other, true) }
            return s
        }
        let shots = (1...30).map { shot($0, requested: false) } + (1001...1004).map { shot($0, requested: true) }
        func q(_ v: Double, dark: Double = 0) -> FrameQuality { FrameQuality(laplacianVariance: v, lumaMean: 0.5, lumaVariance: 0.05, clippedHighFraction: 0, clippedLowFraction: dark, analysisSize: PixelSize(width: 100, height: 100)) }
        var quality = Dictionary(uniqueKeysWithValues: shots.map { ($0.index, q($0.requested == true ? 0.001 : 0.01)) })
        quality[7] = q(0.002) // blurry, among the scan ones
        quality[1002] = q(0.0004, dark: 0.6) // the base, dark and somewhat soft: it is fine
        quality[1004] = q(0.0001) // this one is not
        let out = Set(Curation.prune(shots: shots, quality: quality).filter { !$0.keep }.map(\.index))
        #expect(out == [7, 1004])
    }

    @Test func anglesPointAtTheSurface() {
        func a(_ n: SIMD3<Double>) -> [Int] { let r = PhotoRequests.angles(facing: n); return [Int(r.azimuth.rounded()), Int(r.elevation.rounded())] }
        #expect(a([0, -1, 0]) == [0, 0] && a([1, 0, 0]) == [90, 0] && a([0, 1, 0]) == [180, 0] && a([-1, 0, 0]) == [270, 0])
        #expect(a([0, 0, 1]) == [0, 90] && a([0, 0, -1]) == [0, -90])
    }

    // MARK: - Several at once, cancel and handover

    @Test func signalsDoNotWaitAndCancelledCallsAreNotAnswered() async throws {
        let c = try Client()
        defer { try? FileManager.default.removeItem(at: c.root) }
        let flight = MCPStdio.InFlight(), out = Lines()
        func send(_ m: JSONValue) async throws { await MCPStdio.dispatch(String(decoding: try m.data(), as: UTF8.self), to: c.server, flight) { out.add($0) } }
        for i in 1...3 { try await send(["jsonrpc": "2.0", "id": .number(Double(i)), "method": "tools/call", "params": ["name": "find_defects", "arguments": ["session": "session"]]]) }
        try await send(["jsonrpc": "2.0", "method": "notifications/cancelled", "params": ["requestId": 3]])
        try await send(["jsonrpc": "2.0", "id": "signal", "method": "ping"])
        for t in flight.all { await t.value }
        while !flight.isIdle { try await Task.sleep(for: .milliseconds(5)) }
        let ids = out.all.compactMap { try? JSONValue.parse(Data($0.utf8))["id"] }
        #expect(ids.first == "signal", "\(ids)")
        #expect(Set(ids.map(MCPServer.encode)) == ["\"signal\"", "1", "2"])
    }

    @Test func aSubscriptionIsAcknowledgedAndSurvivesTheHandover() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), out = Lines()
        let s = MCPServer(root: root) { out.add($0) }
        let line = String(decoding: try JSONValue.object(["jsonrpc": "2.0", "id": 4, "method": "subscriptions/listen",
                                                          "params": ["_meta": Self.meta(), "notifications": ["toolsListChanged": true]]]).data(), as: UTF8.self)
        #expect(await s.handle(line: line) == nil, "stays open")
        let ack = try JSONValue.parse(Data(try #require(out.all.first).utf8))
        #expect(ack["method"] == "notifications/subscriptions/acknowledged" && ack["params"]?["_meta"]?["io.modelcontextprotocol/subscriptionId"]?.int == 4)

        let next = MCPServer(root: root) { out.add($0) }
        await next.resume(try JSONDecoder().decode(MCPServer.Handover.self, from: JSONEncoder().encode(await s.handover)))
        let news = try JSONValue.parse(Data(try #require(out.all.last).utf8))
        #expect(news["method"] == "notifications/tools/list_changed" && news["params"]?["_meta"]?["io.modelcontextprotocol/subscriptionId"]?.int == 4)
        await next.stopListening(4)
        #expect(await next.handover.listening.isEmpty)
    }

    @Test func theProgramIsReplacedOnlyWhenTheNewOneIsComplete() throws {
        let path = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).path
        defer { try? FileManager.default.removeItem(atPath: path) }
        try Data([1]).write(to: URL(fileURLWithPath: path))
        var relay = Relay(path: path)
        #expect(!relay.isUpdated { _ in true }, "it is the same one")
        try FileManager.default.removeItem(atPath: path)
        #expect(!relay.isUpdated { _ in true }, "half installed: it is not there")
        try Data([1, 2]).write(to: URL(fileURLWithPath: path))
        #expect(!relay.isUpdated { _ in true }, "it has just appeared: it may still be copying")
        try Data([1, 2, 3]).write(to: URL(fileURLWithPath: path))
        #expect(!relay.isUpdated { _ in true }, "it was still changing")
        #expect(!relay.isUpdated { _ in false }, "complete but with a bad signature")
        #expect(relay.isUpdated { _ in true })
    }

    @Test func theServerItselfIsNotTheApp() {
        #expect(!MCPServer.isAppListed("608 /Applications/ReconStudio.app/Contents/MacOS/ReconStudio mcp\n"))
        #expect(MCPServer.isAppListed("608 /Applications/ReconStudio.app/Contents/MacOS/ReconStudio mcp\n700 /Applications/ReconStudio.app/Contents/MacOS/ReconStudio\n"))
        #expect(!MCPServer.isAppListed(""))
    }

    final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func add(_ s: String) { lock.withLock { lines.append(s) } }
        var all: [String] { lock.withLock { lines } }
    }
}
