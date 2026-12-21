import Foundation
import simd
import Testing
@testable import ReconEngine
@testable import ScanCore

/// Processing again does not wipe out what the AI did.
@Suite("Keeping the part when processing again")
struct KeptPieceTests {
    /// Size that does not depend on how it ends up turned: root of the area and the point farthest from the center (mm).
    static func size(_ folder: SessionFolder) throws -> SIMD2<Float> {
        let m = try PrintPart.prepare(folder: folder).part.mesh
        var area: Float = 0, middle = SIMD3<Float>.zero
        for t in 0..<m.triangleCount {
            let (a, b, c) = m.triangle(t), s = simd_length(simd_cross(b - a, c - a)) / 2
            area += s
            middle += s * (a + b + c) / 3
        }
        middle /= area
        return [area.squareRoot(), m.positions.map { simd_distance($0, middle) }.max() ?? 0]
    }

    /// Distance from the first camera to the center of the part, in real millimeters of `scale`: if it does not change, it
    /// is in its place.
    static func reach(_ folder: SessionFolder) throws -> Double {
        let p = try PrintPart.prepare(folder: folder), b = p.part.mesh.bounds, c = try #require(try ExactModelTests.firstCenter(folder))
        return simd_distance(p.part.frame.apply(c), SIMD3<Double>((b.min + b.max) / 2) + SIMD3(0, 0, p.bedShift))
    }

    static func bench(_ folder: SessionFolder, finished: Date) throws {
        let r = BenchRecord(label: "", sessionName: "", settingsSummary: "", settings: ReconSettings(), host: .current, startedAt: finished, wallSeconds: 0, peakMemoryBytes: 0,
                            inputSamples: 0, invalidSamples: 0, skippedSamples: 0, automaticDownsampling: false, stitchingIncomplete: false, outputBytes: 0, cancelled: false, errors: [])
        try ScanJSON.encoder().encode(r).write(to: folder.exportsDirectory.appending(path: "bench.json"))
    }

    /// The same thing `ReconRunner` does when it finishes: another mesh (the box, 20% taller) in another coordinate system.
    static func reprocess(_ folder: SessionFolder) throws -> String? {
        let s: Float = 1.25, q = simd_quatf(angle: 0.7, axis: simd_normalize([0.2, 1, 0.1])), t = SIMD3<Float>(0.3, -0.1, 0.2)
        let old = try ScanJSON.decoder().decode(PoseFile.self, from: Data(contentsOf: folder.posesURL))
        let url = try #require(ReconOutputs.objURL(for: folder)), mesh = try OBJReader.read(url: url).mesh
        let note = try AssistantEditLog.keepPiece(folder)
        var new = old, obj = ""
        new.entries = old.entries.map { e in .init(id: e.id, pose: CameraPose(translation: s * q.act(e.pose.translation) + t, rotation: q * e.pose.quaternion)) }
        for p in mesh.positions { let v = s * q.act(p * [1, 1.2, 1]) + t; obj += "v \(v.x) \(v.y) \(v.z)\n" }
        for i in 0..<mesh.triangleCount { obj += "f \(mesh.indices[3 * i] + 1) \(mesh.indices[3 * i + 1] + 1) \(mesh.indices[3 * i + 2] + 1)\n" }
        try obj.write(to: url, atomically: true, encoding: .utf8)
        try ScanJSON.encoder().encode(new).write(to: folder.posesURL)
        _ = try ReconstructionMove.carryMeasures(folder, from: old, to: new)
        try bench(folder, finished: Date())
        return note
    }

    static func session() throws -> SessionFolder {
        let folder = try AssistantToolsTests.makeSession()
        // The real measurement someone gave: the box is 60 mm long (the model says 40).
        try folder.updateManifest {
            $0.calibration = try? Calibration.make(pointA: [-0.02, 0, 0], pointB: [0.02, 0, 0], measuredMillimeters: 60)
            $0.preferredScaleSource = .caliper
            $0.knownDimensions[0].nominalMillimeters = 12
            $0.knownDimensions[0].anchors = [Vector3(x: 0.004, y: 0, z: 0)]
        }
        try bench(folder, finished: Date())
        return folder
    }

    static func tool(_ folder: SessionFolder, _ name: String, _ json: String) async throws -> String {
        let box = AssistantToolbox(context: try Diagnostics.run(folder: folder, renderImages: false), photosAllowed: true)
        let out = await box.execute(ToolCall(id: "1", name: name, argumentsJSON: Data(json.utf8)))
        return out.parts.compactMap { if case .text(let t) = $0 { t } else { nil } }.joined(separator: "\n")
    }

    @Test("Without AI changes the new scan rules, and the real measurement is carried over")
    func nothingToKeep() throws {
        let folder = try Self.session()
        defer { try? FileManager.default.removeItem(at: folder.root) }
        let before = try Self.size(folder)
        #expect(try Self.reprocess(folder) == nil)
        #expect(AssistantEditLog.load(folder).isEmpty && ExactModel.versions(folder).isEmpty)
        let m = try folder.readManifest(), now = try Self.size(folder)
        #expect(abs((m.calibration?.factor ?? 0) - 1.5 / 1.25) < 1e-4 && m.effectiveScale.source == .caliper)
        #expect(m.knownDimensions[0].anchors.count == 1)
        #expect(simd_length(now) > simd_length(before) + 1) // the new mesh, not the previous one
    }

    @Test("A mesh made outside is still the part, in its place, and a copy is kept as is")
    func aMeshMadeOutside() throws {
        let folder = try Self.session()
        defer { try? FileManager.default.removeItem(at: folder.root) }
        #expect(!AssistantEditLog.hasOwnShape(folder))
        try Self.bench(folder, finished: Date().addingTimeInterval(-3600)) // the mesh is newer than the reconstruction
        // The processing report being newer does not make the mesh its own (it happened with a real scan).
        var report = AutoReport(fingerprint: "x", startedAt: Date(), settings: "", steps: [], warnings: [], succeeded: true)
        report.finishedAt = Date()
        try ScanJSON.encoder().encode(report).write(to: AutoPipeline.reportURL(folder))
        #expect(AssistantEditLog.hasOwnShape(folder))

        // With its texture, which the new one does not have.
        let url = try #require(ReconOutputs.objURL(for: folder)), plain = try String(contentsOf: url, encoding: .utf8)
        let textured = "mtllib a.mtl\nvt 0.25 0.75\nusemtl g0\n" + plain.split(separator: "\n").map { l in
            l.hasPrefix("f ") ? "f " + l.dropFirst(2).split(separator: " ").map { "\($0)/1" }.joined(separator: " ") : String(l)
        }.joined(separator: "\n") + "\n"
        try textured.write(to: url, atomically: true, encoding: .utf8)
        try "newmtl g0\nmap_Kd a.png\n".write(to: folder.modelOBJDirectory.appending(path: "a.mtl"), atomically: true, encoding: .utf8)
        let obj = try Data(contentsOf: url), size = try Self.size(folder), reach = try Self.reach(folder)
        let note = try Self.reprocess(folder), reachNow = try Self.reach(folder)
        #expect(note != nil && abs(reachNow - reach) < 0.05, "\(reachNow) / \(reach)")
        #expect(try simd_distance(Self.size(folder), size) < 0.02)
        let printed = try PrintPart.prepare(folder: folder).report.exactModel
        #expect(printed == "M1" && ExactModel.load(folder, id: "M1")?.kept == true)
        let copies = try FileManager.default.contentsOfDirectory(at: folder.exportsDirectory.appending(path: "replaced"), includingPropertiesForKeys: nil)
        let copied = try Data(contentsOf: copies[0].appending(path: "obj/baked_mesh.obj"))
        #expect(copies.count == 1 && copied == obj)

        #expect(ExactModel.load(folder, id: "M1")?.colors == "replaced/" + copies[0].lastPathComponent)
        let colors = try #require(AssistantEditLog.colors(of: "M1", folder: folder))
        #expect(colors.uvs == [[0.25, 0.75]] && colors.materials.contains { $0.diffuseTexture?.lastPathComponent == "a.png" })
        // In the system of the new reconstruction: 1.25 times larger in model units.
        let corners = colors.mesh.positions, middle = (colors.mesh.bounds.min + colors.mesh.bounds.max) / 2
        #expect(abs((corners.map { simd_distance($0, middle) }.max() ?? 0) / 0.02693 - 1.25) < 0.01)
        #expect(Evolution.hasShape(folder, "E0") && Evolution.hasShape(folder, "E1")) // the timeline shows it

        // Again: it is still the same one and no extra copies are made.
        #expect(try Self.reprocess(folder) != nil)
        let again = try Self.size(folder)
        #expect(simd_distance(again, size) < 0.03 && ExactModel.versions(folder).count == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.exportsDirectory.appending(path: "replaced").path).count == 1)
    }

    @Test("The AI's touch-ups are kept; you can use the new scan and go back")
    func retouchesAndTheNewScan() async throws {
        let folder = try Self.session()
        defer { try? FileManager.default.removeItem(at: folder.root) }
        try folder.updateManifest { $0.printPrep = PrintPrep(); $0.printPrep?.straighten = true }
        AssistantEditLog.keepBefore(folder)
        let applied = try await Self.tool(folder, "perfect_shape", #"{"feature":"C1","diameter":12.8,"title":"Hole to 12.8 mm","reason":"test"}"#)
        #expect(applied.contains("E1"), "\(applied)")
        let size = try Self.size(folder), reach = try Self.reach(folder)
        #expect(try folder.readManifest().printPrep?.meshEdits.count == 1)

        #expect(try Self.reprocess(folder) != nil)
        var prep = try #require(folder.readManifest().printPrep), log = AssistantEditLog.load(folder)
        #expect(prep.exactModel == "M1" && prep.meshEdits.isEmpty && log.map(\.tool) == ["perfect_shape", "reprocess"] && AssistantEditLog.newerScan(log))
        let reachNow = try Self.reach(folder), kept = try Self.size(folder)
        #expect(simd_distance(kept, size) < 0.02, "\(kept) / \(size)")
        #expect(abs(reachNow - reach) < 0.05, "\(reachNow) / \(reach)")

        try AssistantEditLog.useNewScan(folder, author: "You")
        prep = try #require(try folder.readManifest().printPrep)
        #expect(prep.exactModel == nil && prep.straighten && prep.meshEdits.isEmpty)
        #expect(try simd_distance(Self.size(folder), size) > 3)
        #expect(!AssistantEditLog.hasOwnShape(folder)) // what gets printed is already the scan

        // "Return here" on the reprocessing entry recovers the part, and also on the earlier touch-up and on the original
        // scan.
        for id in ["E3", "E2"] {
            _ = try AssistantEditLog.undo(id, folder: folder)
            #expect(try simd_distance(Self.size(folder), size) < 0.02, "when undoing \(id)")
        }
        _ = try AssistantEditLog.undo("E1", folder: folder)
        log = AssistantEditLog.load(folder)
        #expect(!log.contains { !$0.undone })
    }

    @Test("Going back to the original scan after processing again gives the part from back then, not the new one")
    func backToTheFirstScan() async throws {
        let folder = try Self.session()
        defer { try? FileManager.default.removeItem(at: folder.root) }
        let first = try Self.size(folder)
        AssistantEditLog.keepBefore(folder)
        _ = try await Self.tool(folder, "perfect_shape", #"{"feature":"C1","diameter":12.8,"title":"Hole to 12.8 mm","reason":"test"}"#)
        _ = try Self.reprocess(folder)
        _ = try AssistantEditLog.undo("E1", folder: folder)
        #expect(try simd_distance(Self.size(folder), first) < 0.02)
    }

    @Test("An exact model stays as it was, with its editable dimensions, and the AI one can move to the scan")
    func exactModels() async throws {
        let folder = try Self.session()
        defer { try? FileManager.default.removeItem(at: folder.root) }
        let model = try ShapeModel.parse(Data(#"{"params":{"d":{"value":12,"note":"diameter"}},"parts":[{"id":"c","shape":"cylinder","from":[0,0,0],"to":[0,0,"d*2"],"r":"d/2"}]}"#.utf8))
        try ModelWorkshop.setDraft(model, folder: folder)
        _ = try await Self.tool(folder, "apply_model", #"{"title":"Cylinder","reason":"test"}"#)
        let size = try Self.size(folder)
        _ = try Self.reprocess(folder)
        #expect(try simd_distance(Self.size(folder), size) < 0.02)
        let using = try folder.readManifest().printPrep?.exactModel
        #expect(using == "M1" && ExactModel.versions(folder).count == 1)
        #expect(try ModelWorkshop.current("M1", folder: folder)?.model?.params["d"]?.value == 12)
        let scan = try await Self.tool(folder, "use_model", #"{"version":"scan","reason":"I want the new scan"}"#)
        #expect(scan.contains("Applied E3"), "\(scan)")
        #expect(try simd_distance(Self.size(folder), size) > 3)
    }

    @Test("Undoing a scale change made before processing again does not bring the scale of the old mesh")
    func undoingAnOldScale() async throws {
        let folder = try Self.session()
        defer { try? FileManager.default.removeItem(at: folder.root) }
        _ = try await Self.tool(folder, "set_scale", #"{"mode":"reference","real_mm":66,"measured_mm":60,"reason":"calipers"}"#)
        _ = try Self.reprocess(folder)
        let factor = try #require(try folder.readManifest().calibration?.factor)
        #expect(abs(factor - 1.65 / 1.25) < 1e-4)
        _ = try AssistantEditLog.undo("last", folder: folder)
        let now = try folder.readManifest().effectiveScale.factor
        #expect(abs(now - 1.5 / 1.25) < 1e-3, "\(now)")
    }
}
