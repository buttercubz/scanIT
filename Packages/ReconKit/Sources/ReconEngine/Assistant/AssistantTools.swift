import CoreGraphics
import Foundation
import ImageIO
import ScanCore
import simd
import UniformTypeIdentifiers

/// Something the AI left said about the part (`report_findings`): what the user sees in "What to check".
public struct AIFinding: Codable, Sendable, Equatable {
    /// critical, warning o info.
    public var severity: String
    public var title: String
    public var recommendation: String
    /// Where it is (mm, STL coordinate system), to point it out in the viewer.
    public var at: [Double]?

    public init(severity: String, title: String, recommendation: String, at: [Double]? = nil) {
        self.severity = severity; self.title = title; self.recommendation = recommendation; self.at = at
    }
}

public struct RecaptureStep: Codable, Sendable, Equatable {
    public var zone: String
    public var how: String
}

/// The last thing the connected AI told the user about a scan (`exports/ai_report.json`).
public struct AIReport: Codable, Sendable, Equatable {
    public var author: String
    public var date: Date
    public var summary: String
    public var findings: [AIFinding]
    public var recapturePlan: [RecaptureStep]

    public init(author: String, date: Date, summary: String, findings: [AIFinding], recapturePlan: [RecaptureStep] = []) {
        self.author = author; self.date = date; self.summary = summary; self.findings = findings; self.recapturePlan = recapturePlan
    }

    public static func url(_ folder: SessionFolder) -> URL { folder.exportsDirectory.appending(path: "ai_report.json") }
    public static func load(_ folder: SessionFolder) -> AIReport? {
        guard let data = try? Data(contentsOf: url(folder)) else { return nil }
        return try? ScanJSON.decoder().decode(AIReport.self, from: data)
    }
}

/// What a connected AI may do, according to the user (`ai_settings.json`, next to the scans: the app writes it and the MCP
/// server reads it on every call).
public struct AIPermissions: Codable, Sendable, Equatable {
    /// Change the part (the reconstruction is never touched and everything can be undone) and ask for it to be processed
    /// again.
    public var edits = true
    /// See the capture photos.
    public var photos = true
    public init() {}

    public static func url(_ sessionsRoot: URL) -> URL { sessionsRoot.appending(path: "ai_settings.json") }
    public static func load(_ sessionsRoot: URL) -> AIPermissions {
        (try? Data(contentsOf: url(sessionsRoot))).flatMap { try? JSONDecoder().decode(AIPermissions.self, from: $0) } ?? AIPermissions()
    }
    public func save(_ sessionsRoot: URL) throws { try JSONEncoder().encode(self).write(to: Self.url(sessionsRoot), options: .atomic) }
}

/// Tools for an AI (`MCPServer` serves them to any MCP client): diagnose, measure and look at photos, and, with permission,
/// repair or remake the part. They change how it is prepared for printing, never the reconstruction, and can be undone.
public final class AssistantToolbox: @unchecked Sendable {
    public let context: Diagnostics.Context
    /// Permission to send real capture photos. It can be changed mid-conversation (the interface reflects it instantly: the
    /// permission that counts is the one at the moment of each photo request).
    public var photosAllowed: Bool {
        get { lock.withLock { _photosAllowed } }
        set { lock.withLock { _photosAllowed = newValue } }
    }
    private var _photosAllowed: Bool
    /// Permission for the AI to change the model on its own (print preparation, crop, remnant cleanup; never the
    /// reconstruction, and everything can be undone). Without it, it only proposes.
    public var editsAllowed: Bool {
        get { lock.withLock { _editsAllowed } }
        set { lock.withLock { _editsAllowed = newValue } }
    }
    private var _editsAllowed = true
    /// Who is using the tools (Claude, Codex, Gemini…): signs the changes.
    public var author: String {
        get { lock.withLock { _author } }
        set { lock.withLock { _author = newValue } }
    }
    private var _author = "The AI"
    /// What the AI is looking at (to show it live in the app).
    public struct Look: Codable, Sendable, Equatable {
        public var photo: Int?
        public var center: [Double]?
        public var radius: Double?
    }
    public var lastLook: Look? { lock.withLock { _lastLook } }
    private var _lastLook: Look?
    func look(photo: Int?, center: SIMD3<Double>?, radius: Double?) {
        lock.withLock { _lastLook = Look(photo: photo, center: center.map { [$0.x, $0.y, $0.z] }, radius: radius) }
    }
    /// Result of the last tool in words for the user (nil if there is nothing to tell).
    public var outcome: String? { lock.withLock { _outcome } }
    private var _outcome: String?
    func tell(_ text: String) { lock.withLock { _outcome = text } }
    public func clearLook() { lock.withLock { _lastLook = nil; _outcome = nil } }
    /// Progress of a long-running tool.
    public var onProgress: (@Sendable (String) -> Void)? {
        get { lock.withLock { _onProgress } }
        set { lock.withLock { _onProgress = newValue } }
    }
    private var _onProgress: (@Sendable (String) -> Void)?
    private let lock = NSLock()

    public init(context: Diagnostics.Context, photosAllowed: Bool, editsAllowed: Bool = true) {
        self.context = context
        self._photosAllowed = photosAllowed
        self._editsAllowed = editsAllowed
    }

    // MARK: - Definitions (strict schemas)

    static let empty: JSONValue = ["type": "object", "properties": [:], "required": [], "additionalProperties": false]

    public static var specs: [ToolSpec] {
        let views = JSONValue.array(ViewRenderer.View.allCases.map { .string($0.rawValue) })
        let modes = JSONValue.array([ViewRenderer.Mode.texture, .shaded, .coverage, .features].map { .string($0.rawValue) })
        return [
            ToolSpec(name: "get_diagnostics",
                     description: "Returns the full diagnosis report as JSON (mm, print coordinate system with Z up): capture, reconstruction, scale, mesh (holes H*, components K*), features (planes P*, cylinders C*), coverage (zones Z*), known dimensions (D*) and problems detected by rules (I*).",
                     inputSchema: empty),
            ToolSpec(name: "get_session_context",
                     description: "Summary of everything the app knows about this session: how it was captured (mode, passes, resolution, ISO and exposure, excluded photos and why, masks, LiDAR), the scale (each source with its uncertainty and how much they differ), the automatic process (steps, times, warnings), the crop and the STL. It is already in the first message; use it if something changed.",
                     inputSchema: empty),
            ToolSpec(name: "render_view",
                     description: "Renders the part from one view. Modes: texture (real color), shaded (shape), coverage (red = no camera, orange = 1–2, green = 3+), features (planes in blue, cylinders in violet, with IDs).",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["view", "mode"],
                                   "properties": ["view": ["type": "string", "enum": views], "mode": ["type": "string", "enum": modes]]]),
            ToolSpec(name: "list_photos",
                     description: "Lists the capture photos: index, where it looks at the part from (azimuth and elevation, the same angles as view_part: 0 = front −Y, 90 = right +X, 180 = back +Y, 270 = left −X), relative sharpness, whether it has LiDAR and whether it is excluded (with the reason).",
                     inputSchema: empty),
            ToolSpec(name: "get_photos",
                     description: "Returns up to 6 real capture photos (downscaled to 1280 px) by index, to check reflections, blur, lighting or the background.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["indices"],
                                   "properties": ["indices": ["type": "array", "items": ["type": "integer"], "maxItems": 6]]]),
            ToolSpec(name: "measure_features",
                     description: "Measures between two detected features (IDs P* or C*): thickness between parallel planes, distance and angle between cylinder axes, or distance from an axis to a plane. Result in mm.",
                     inputSchema: ["type": "object", "additionalProperties": false, "required": ["a", "b"],
                                   "properties": ["a": ["type": "string"], "b": ["type": "string"]]]),
            ToolSpec(name: "check_known_dimensions",
                     description: "Checks the user's known dimensions against the mesh: measurement, deviation and status (ok, outOfTolerance, unresolved).",
                     inputSchema: empty),
            ToolSpec(name: "report_findings",
                     description: "Leaves in ReconStudio what the user needs to know at the end: a summary and the “What to check” list (what you assumed, what the photos do not show, what did not turn out well and should be fixed by hand, with its location in mm if it has one) and, if worthwhile, what to photograph again. Replaces the previous one. Call it at the end.",
                     inputSchema: [
                        "type": "object", "additionalProperties": false, "required": ["summary", "findings"],
                        "properties": [
                            "summary": ["type": "string", "description": "One or two sentences, no jargon"],
                            "findings": ["type": "array", "items": [
                                "type": "object", "additionalProperties": false, "required": ["severity", "title", "recommendation"],
                                "properties": ["severity": ["type": "string", "enum": ["critical", "warning", "info"]], "title": ["type": "string"],
                                               "recommendation": ["type": "string", "description": "What to do, specifically"],
                                               "at": ["type": "array", "items": ["type": "number"], "minItems": 3, "maxItems": 3, "description": "mm, STL coordinate system"]],
                            ]],
                            "recapture_plan": ["type": "array", "items": [
                                "type": "object", "additionalProperties": false, "required": ["zone", "how"],
                                "properties": ["zone": ["type": "string"], "how": ["type": "string"]],
                            ]],
                        ],
                     ]),
        ] + editSpecs + fidelitySpecs + modelingSpecs
    }

    // MARK: - Execution

    public func execute(_ call: ToolCall) async -> ToolOutput {
        do {
            let parts = try await run(call.name, call.arguments)
            // Answering nothing leaves the AI not knowing whether the part has none or it asked wrong.
            guard !parts.isEmpty else { throw ToolError.badArguments("there is nothing to give with those arguments") }
            return ToolOutput(callID: call.id, name: call.name, parts: parts)
        } catch {
            return ToolOutput(callID: call.id, name: call.name, parts: [.text("Error: \(error.localizedDescription)" + Self.missingHint(call, error))], isError: true)
        }
    }

    /// If it asked wrong, what it is missing.
    static func missingHint(_ call: ToolCall, _ error: any Error) -> String {
        guard case ToolError.badArguments = error, let schema = specs.first(where: { $0.name == call.name })?.inputSchema else { return "" }
        let missing = (schema["required"]?.array ?? []).compactMap(\.string).filter { call.arguments[$0] == nil }
        let unknown = (call.arguments.object ?? [:]).keys.filter { schema["properties"]?[$0] == nil }.sorted()
        return (missing.isEmpty ? "" : ". Missing: \(missing.joined(separator: ", "))") + (unknown.isEmpty ? "" : ". Not found: \(unknown.joined(separator: ", "))")
    }

    /// The diagnosis to compare against: with the draft, the cameras repositioned when fitting it.
    var current: Diagnostics.Context {
        guard PrintPart.checkingDraft, let manifest = try? context.folder.readManifest(), let data = try? Data(contentsOf: context.folder.posesURL),
              let poses = try? ScanJSON.decoder().decode(PoseFile.self, from: data) else { return context }
        var c = context
        c.cameras = Diagnostics.cameras(folder: context.folder, manifest: manifest, poses: poses, frame: context.frame, refined: true).0
        return c
    }

    func run(_ name: String, _ args: JSONValue) async throws -> [ContentPart] {
        // "mesh: draft": the same tool, looking at the draft instead of the part that gets printed.
        if name != "section_part", !PrintPart.checkingDraft, args["mesh"]?.string == "draft" {
            guard try ModelWorkshop.current(folder: context.folder) != nil else { throw ToolError.badArguments("there is no draft (build_model)") }
            let parts = try await PrintPart.$checkingDraft.withValue(true) { try await run(name, args) }
            return [.text("DRAFT (not printed yet):")] + parts
        }
        if let parts = try await runEdit(name, args) { return parts }
        if let parts = try await runFidelity(name, args) { return parts }
        if let parts = try await runModeling(name, args) { return parts }
        let report = context.report
        switch name {
        case "get_diagnostics":
            return [.text(try Self.compactJSON(report))]

        case "render_view":
            guard let view = args["view"]?.string.flatMap(ViewRenderer.View.init),
                  let mode = args["mode"]?.string.flatMap(ViewRenderer.Mode.init) else { throw ToolError.badArguments("view/mode") }
            if mode == .coverage, context.scene.triangleViews == nil { throw ToolError.badArguments("there is no coverage data (poses are missing)") }
            let image = try ViewRenderer.render(context.scene, view: view, mode: mode)
            return [.text("View \(view.displayName), mode \(mode.rawValue)."), .image(try Self.png(image), mediaType: "image/png")]

        case "list_photos":
            let manifest = try context.folder.readManifest()
            let q = manifest.shots.compactMap { context.folder.readMeta(index: $0.index)?.quality?.laplacianVariance }.sorted()
            let median = q.isEmpty ? 0 : q[q.count / 2]
            let bounds = context.scene.mesh.bounds, middle = SIMD3<Double>((bounds.min + bounds.max) / 2)
            let lines = manifest.shots.map { s -> String in
                let sharp = context.folder.readMeta(index: s.index)?.quality.map { median > 0 ? String(format: "%.0f%%", $0.laplacianVariance / median * 100) : "?" } ?? "?"
                let from = context.cameras.first { $0.shotIndex == s.index }.map { c -> String in
                    let d = c.center - middle
                    let az = (atan2(d.x, -d.y) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360), el = asin(d.z / max(simd_length(d), 1e-9)) * 180 / .pi
                    return String(format: "azimuth=%.0f° elevation=%.0f°", az, el)
                } ?? "NOT ALIGNED"
                return "#\(s.index) \(from) sharpness=\(sharp)"
                    + (s.depthFile != nil ? " " + manifest.depthSource(of: s).displayName : "") + (s.excluded ? " EXCLUDED(\(s.exclusionReason ?? ""))" : "")
            }
            return [.text(lines.joined(separator: "\n"))]

        case "get_photos":
            guard photosAllowed else {
                return [.text("The user does not allow sending capture photos. Use render_view and the metrics.")]
            }
            let indices = try Self.photoIndices(args)
            let manifest = try context.folder.readManifest()
            var parts: [ContentPart] = []
            for i in indices {
                guard let shot = manifest.shot(index: i) else { parts.append(.text("#\(i): does not exist")); continue }
                parts.append(.text("Photo #\(i) (ring \(shot.ring.rawValue)\(shot.excluded ? ", excluded" : "")):"))
                parts.append(.image(try Self.photoJPEG(try context.folder.resolve(shot.frameFile)), mediaType: "image/jpeg"))
            }
            return parts

        case "measure_features":
            guard let a = args["a"]?.string, let b = args["b"]?.string else { throw ToolError.badArguments("a/b") }
            return [.text(try measure(a, b, features: report.features))]

        case "check_known_dimensions":
            return [.text(try Self.compactJSON(report.knownDimensions))]

        case "get_session_context":
            return [.text(Self.sessionBrief(context))]

        case "report_findings":
            let findings: [AIFinding] = (args["findings"]?.array ?? []).map {
                let at = $0["at"]?.array?.compactMap(\.double)
                return AIFinding(severity: $0["severity"]?.string ?? "info", title: $0["title"]?.string ?? "", recommendation: $0["recommendation"]?.string ?? "",
                                 at: at?.count == 3 ? at : nil)
            }
            let plan = (args["recapture_plan"]?.array ?? []).map { RecaptureStep(zone: $0["zone"]?.string ?? "", how: $0["how"]?.string ?? "") }
            let report = AIReport(author: author, date: Date(), summary: args["summary"]?.string ?? "", findings: findings, recapturePlan: plan)
            try ScanJSON.encoder().encode(report).write(to: AIReport.url(context.folder), options: .atomic)
            return [.text("Saved: the user sees it in ReconStudio, AI panel › What to check.")]

        default:
            throw ToolError.badArguments("unknown tool \(name)")
        }
    }

    func measure(_ a: String, _ b: String, features: MeshFeatures) throws -> String {
        let planes = Dictionary(uniqueKeysWithValues: features.planes.map { ($0.id, $0) })
        let cyls = Dictionary(uniqueKeysWithValues: features.cylinders.map { ($0.id, $0) })
        if let pa = planes[a], let pb = planes[b] {
            let angle = acos(min(1, abs(simd_dot(pa.normal.simd, pb.normal.simd)))) * 180 / .pi
            if let t = FeatureExtractor.distance(between: pa, and: pb) {
                return String(format: "%@–%@: parallel faces (%.1f°), thickness %.3f mm", a, b, angle, t)
            }
            return String(format: "%@–%@: not parallel (they form %.1f°)", a, b, angle)
        }
        if let ca = cyls[a], let cb = cyls[b] {
            let angle = acos(min(1, abs(simd_dot(ca.axis.simd, cb.axis.simd)))) * 180 / .pi
            let d = ca.center.simd - cb.center.simd
            let perp = simd_length(d - simd_dot(d, ca.axis.simd) * ca.axis.simd)
            return String(format: "%@ (Ø%.3f) – %@ (Ø%.3f): axes %.3f mm apart (perpendicular to the axis of %@), angle between axes %.1f°",
                          a, ca.diameter, b, cb.diameter, perp, a, angle)
        }
        if let (p, c) = planes[a].flatMap({ p in cyls[b].map { (p, $0) } }) ?? planes[b].flatMap({ p in cyls[a].map { (p, $0) } }) {
            let dist = abs(simd_dot(p.normal.simd, c.center.simd) - p.offset)
            let angle = asin(min(1, abs(simd_dot(p.normal.simd, c.axis.simd)))) * 180 / .pi
            return String(format: "Axis of %@ (Ø%.3f) to face %@: %.3f mm (center of the cylinder); the axis forms %.1f° with the face",
                          c.id, c.diameter, p.id, dist, angle)
        }
        throw ToolError.badArguments("features not found: \(a), \(b)")
    }

    // MARK: - Utilities

    enum ToolError: Error, LocalizedError {
        case badArguments(String)
        var errorDescription: String? { if case .badArguments(let m) = self { "invalid arguments: \(m)" } else { nil } }
    }

    static func photoIndices(_ args: JSONValue) throws -> ArraySlice<Int> {
        let indices = (args["indices"]?.array ?? []).compactMap(\.int).prefix(6)
        guard !indices.isEmpty else { throw ToolError.badArguments("indices: say which photos (up to 6; list_photos lists them)") }
        return indices
    }

    static func compactJSON<T: Encodable>(_ value: T) throws -> String {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        return String(decoding: try e.encode(value), as: UTF8.self)
    }

    static func png(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw ToolError.badArguments("png")
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw ToolError.badArguments("png") }
        return data as Data
    }

    /// Photo rotated to portrait and downscaled to 1280 px (JPEG 0.85): enough to see reflections and blur, cheap in
    /// tokens.
    static func photoJPEG(_ url: URL, maxSide: Int = 1280) throws -> Data {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxSide,
              ] as CFDictionary) else { throw ToolError.badArguments("could not read \(url.lastPathComponent)") }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw ToolError.badArguments("jpeg")
        }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw ToolError.badArguments("jpeg") }
        return data as Data
    }
}

// MARK: - Session context

extension AssistantToolbox {
    /// Everything the app knows about the session, in compact text: it goes in the first message so the model does not have
    /// to guess how it was captured, where the scale comes from or what the automatic process did.
    public static func sessionBrief(_ context: Diagnostics.Context) -> String {
        let folder = context.folder
        guard let m = try? folder.readManifest() else { return "Could not read session.json." }
        var lines: [String] = []
        func pct(_ r: Double) -> String { ScalePrecision.percent(r) }

        lines.append("## Capture")
        if let g = m.guided {
            let flipped = g.passes.filter(\.flipped).count
            var t = "- Guided mode (ARKit): \(g.passes.count) pass(es)"
            if g.passes.count > 1 { t += flipped > 0 ? ", \(flipped) with the part flipped" : ", without flipping (an interruption opened another pass)" }
            lines.append(t)
            for p in g.passes {
                lines.append(String(format: "  - Pass %d%@: %d of %d dome points; estimated part Ø %.0f mm × %.0f mm%@",
                                    p.id, p.flipped ? " (flipped)" : "", p.capturedTargets.count, p.targetsTotal,
                                    p.radius * 2000, p.height * 1000,
                                    p.tableHeight == nil ? "; the iPhone did NOT measure the table" : ""))
            }
        } else {
            lines.append("- Manual mode (photo by photo, \(m.captureMode.rawValue))")
        }
        let active = m.activeShots.count, excluded = m.shots.filter(\.excluded)
        lines.append("- Photos: \(m.shots.count) (\(active) active, \(excluded.count) excluded)")
        let reasons = Dictionary(grouping: excluded, by: { ($0.exclusionReason ?? "no reason").components(separatedBy: " (").first ?? "" })
        for (reason, shots) in reasons.sorted(by: { $0.value.count > $1.value.count }) {
            lines.append("  - \(shots.count) × \(reason): \(shots.map { String($0.index) }.joined(separator: ", "))")
        }
        if let size = m.shots.first?.imageSize {
            lines.append(String(format: "- Resolution: %d × %d (%.0f MP)", size.width, size.height, Double(size.width * size.height) / 1e6))
        }
        let focals = m.activeShots.compactMap { s -> Double? in
            guard let k = s.intrinsics else { return nil }
            return k.fx / Double(max(k.referenceSize.width, k.referenceSize.height, 1))
        }
        if focals.count >= 10, let lo = focals.min(), let hi = focals.max(), lo > 0 {
            lines.append(String(format: "- Focal length across photos (ARKit): varies %.1f%% (refocusing at different distances changes the lens focal length; above ~1.5%% it affects accuracy)", (hi / lo - 1) * 100))
        }
        lines.append("- Vision masks: \(m.shots.filter { $0.maskFile != nil }.count) · depth: " + (m.depthSourcesUsed.isEmpty ? "none" : m.depthSourcesUsed.map { source in "\(source.displayName) \(m.shots.filter { m.depthSource(of: $0) == source }.count)" }.joined(separator: ", ")))
        if let st = m.stereoScale {
            let current = m.effectiveScale.factor
            lines.append(String(format: "- Check with stereo depth: scale ×%.5f (spread %.1f%%)", st.factor, st.relativeMAD * 100)
                         + (current > 0 ? String(format: ", %+.1f%% relative to the current one", (st.factor / current - 1) * 100) : "")
                         + ". It is only a check: it is not yet known how accurate the dual camera is at this distance.")
        }
        if let c = m.camera {
            let iso = Int(c.iso.rounded())
            lines.append(String(format: "- Locked exposure: ISO %d, 1/%.0f s%@", iso, 1 / max(c.exposureDurationSeconds, 1e-4),
                                iso > 1600 ? " → VERY LITTLE LIGHT (noise: worse texture and worse part isolation)" : iso > 800 ? " → barely enough light" : ""))
        }
        lines.append("- Capture finished on the iPhone: \(m.captureFinishedAt == nil ? "no" : "yes")")

        lines.append("\n## Scale (mm = model × 1000 × factor)")
        let eff = m.effectiveScale
        if let precision = ScalePrecision.estimate(m) {
            let longest = context.report.mesh.boundsMax.simd - context.report.mesh.boundsMin.simd
            lines.append("- Current: \(eff.source.rawValue) ×\(String(format: "%.5f", eff.factor)) · accuracy \(precision.describe(longestSide: max(longest.x, longest.y, longest.z))) · \(precision.basis)")
        } else {
            lines.append("- No metric scale (the measurements are not real millimeters)")
        }
        for other in m.availableScales where other.source != eff.source {
            let d = m.scaleDifference(other.source, eff.source) ?? 0
            let expected = ScalePrecision.expectedDifference(other.source, eff.source, in: m) ?? 0.02
            lines.append("- \(other.source.rawValue): ×\(String(format: "%.5f", other.factor)) · differs by \(pct(d)) (up to \(pct(expected)) expected)\(d > expected ? " → DOESN'T MATCH" : "")")
        }
        if let e = m.markerScale {
            let measured = e.sheet.isMeasured ? String(format: (e.sheet.isMeasuredByHand ? "measured by the user (\(e.sheet.method?.rawValue ?? "ruler"))" : "size CALCULATED by the app, not measured (±1.5%%): ask the user for")
                + " A–B %.2f / C–D %.2f mm", e.sheet.measuredHorizontalMillimeters ?? 0, e.sheet.measuredVerticalMillimeters ?? 0) : "NOT measured (assumes printing at 100%)"
            lines.append(String(format: "- Sheet: %d markers in %d photos · residual %.2f mm RMS (max %.2f) · H/V distortion %@ · %@",
                                e.markersUsed, e.shotsUsed, e.residualRMSMillimeters, e.residualMaxMillimeters,
                                e.anisotropy.map { pct($0) } ?? "—", measured))
            if let warning = SheetSizeEvidence(m)?.warning { lines.append("  SIZE OF THE SHEET: \(warning) Ask the user (ask_measurement) before trusting any size.") }
            if let c = e.checks {
                lines.append(String(format: "  Check points (scale recomputed leaving out %d pairs of opposite markers and measured with them): scale error %@ RMS (max %@), left-out markers %.2f mm RMS (max %.2f) from their place",
                                    c.pairs, pct(c.scaleRMS), pct(c.scaleMax), c.positionRMSMillimeters, c.positionMaxMillimeters))
            }
        }
        if let a = m.arkitScale {
            lines.append(String(format: "- ARKit: %d shots · spread %@ · trajectory residual %.1f mm", a.shotsUsed, pct(a.relativeMAD), a.residualRMSMillimeters))
        }
        if let c = m.calibration { lines.append(String(format: "- Calipers: %.2f mm measured between two points", c.measuredMillimeters)) }

        if let auto = AutoPipeline.loadReport(folder) {
            lines.append("\n## Automatic process (\(auto.succeeded ? "finished" : "failed: " + (auto.error ?? "")))")
            lines.append("- Settings: \(auto.settings)")
            for step in auto.steps {
                lines.append(String(format: "- %@: %@ (%.0f s)%@", step.stage.displayName, step.status, step.seconds, step.detail.map { " · " + $0 } ?? ""))
            }
            for w in auto.warnings { lines.append("- Warning: \(w)") }
            if let stl = auto.stl {
                lines.append(String(format: "- STL: %.1f × %.1f × %.1f mm · %d triangles · cropped: %@ · orientation: %@",
                                    stl.sizeMillimeters[0], stl.sizeMillimeters[1], stl.sizeMillimeters[2], stl.triangles,
                                    stl.cropped ? "yes" : "no", stl.orientation))
            }
        }
        if let crop = CropVolume.load(folder) {
            let cut = crop.planes.isEmpty ? "none (there is no table or sheet: the base is not cut)" : "\(crop.planes.count) support plane(s)"
            lines.append("\n## Part crop\n- \(crop.enabled ? "Enabled" : "Disabled by the user") · base cut: \(cut)")
            switch Underside.evidence(folder: folder, manifest: m, alignment: ARKitAlignmentFile.load(folder)) {
            case .seen(let n): lines.append("- Underside: \(n) photos look at it from below, located with the rest")
            case .apart(let n):
                let list = m.activeShots.filter { $0.ring == .flipped }.map { String($0.index) }.joined(separator: ", ")
                lines.append("- Underside: ASSUMED FLAT. \(n) photos show it (\(list)) but could not be located with the rest: look at them with get_photos to see what it is like, do not measure in them")
            case .unseen: lines.append("- Underside: ASSUMED FLAT, no photo shows it. Say so in report_findings; if it matters, ask for it with request_photos")
            }
            if let h = m.raisedMillimeters { lines.append(String(format: "- The part was on %.1f mm risers: the base is cut at that height", h)) }
        }
        if let data = try? Data(contentsOf: folder.exportsDirectory.appending(path: "print_check.json")),
           let check = try? ScanJSON.decoder().decode(MeshRepair.PrintCheck.self, from: data) {
            lines.append("\n## Print check (\(check.isPrintReady ? "ready" : "NOT ready"))")
            for issue in check.issues { lines.append("- [\(issue.severity.rawValue)] \(issue.message)") }
            for r in check.thinRegions.prefix(5) {
                lines.append(String(format: "- %@: wall of %.2f mm (median %.2f) at (%.0f, %.0f, %.0f) mm, %.0f mm²",
                                    r.id, r.minThickness, r.medianThickness, r.thinnestPoint.x, r.thinnestPoint.y, r.thinnestPoint.z, r.area))
            }
        }
        if let prep = PrintPrepReport.load(folder) {
            lines.append("\n## Print preparation (what the STL carries)")
            if let masking = prep.objectMasking {
                lines.append(masking ? "- Reconstructed WITH RealityKit's automatic cropping: the surface usually comes out 0.4–0.8 mm swollen (validated with synthetic scenes)."
                                     : "- Reconstructed WITHOUT RealityKit's cropping (mesh bounded to the part): surface ±0.05 mm in synthetic scenes.")
            }
            if let r = prep.repair {
                lines.append("- Repaired: \(r.holesFilled) holes filled, \(r.holesLeft) left unfilled, \(r.floatersRemoved) loose pieces removed, \(r.watertight ? "closed" : "open")")
            }
            if abs(prep.surfaceOffset) >= 0.01 {
                lines.append(String(format: "- Surface offset %.2f mm inward (%@)", prep.surfaceOffset, prep.surfaceSource ?? ""))
            }
            if let fit = prep.fit {
                lines.append(String(format: "- Fit to dimensions: scale %.4f (σ %.4f), swelling %.2f mm (σ %.2f), RMS error %.2f → %.2f mm",
                                    fit.scale, fit.scaleSigma, fit.offset, fit.offsetSigma, fit.rmsBefore, fit.rmsAfter))
            }
            for d in prep.dimensions {
                lines.append("- Dimension \(d.id) “\(d.name)”: nominal \(String(format: "%.2f", d.nominal)) ± \(String(format: "%.2f", d.tolerance)); mesh \(d.before.map { String(format: "%.2f", $0) } ?? "—") → STL \(d.after.map { String(format: "%.2f", $0) } ?? "—")")
            }
            if let snap = prep.straighten { lines.append("- Straightened: \(snap.changes.count) features, max. \(String(format: "%.2f", snap.maxDisplacement)) mm") }
            lines.append("- Settings: repair \(prep.prep.repair), surface \(prep.prep.surface), fit to dimensions \(prep.prep.fitToDimensions), straighten \(prep.prep.straighten)")
        }
        if let ref = ReferencePart.load(folder) {
            lines.append("\n## Comparison with the printed reference part (design 70 × 45 × 12, Ø10, Ø16 × 14; includes the printer's error)")
            for m in ref.measures {
                lines.append("- \(m.name): design \(String(format: "%.2f", m.nominal)) → scan \(m.measured.map { String(format: "%.2f", $0) } ?? "not detected")\(m.deviation.map { String(format: " (%+.2f)", $0) } ?? "")")
            }
            if let e = ref.meanAbsoluteError { lines.append(String(format: "- Mean error %.2f mm", e)) }
        }
        if !m.knownDimensions.isEmpty {
            lines.append("\n## Dimensions given by the user: \(m.knownDimensions.count) (see check_known_dimensions)")
        }
        return lines.joined(separator: "\n")
    }
}

