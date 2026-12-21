import Foundation
import RealityKit
import ReconEngine
import ScanCore

// scanit — headless reconstruction and session utilities (benchmarks, testing without Xcode).

let usageText = """
scanit — iPhone → Mac photogrammetry

USAGE
  scanit info
  scanit guide [--out GUIDE.md]                usage guide for the iPhone and the Mac in Markdown (the apps' texts)
  scanit import <photos-folder> <session-folder> [--name N]
  scanit verify <session>
  scanit qa <session> [--analysis 2048] [--force] [--prune]
  scanit recon <session> [reconstruction options] [--out DIR] [--label L]
  scanit scale <session>                      metric scale from LiDAR and/or the ARKit trajectory (guided capture)
  scanit sheet <sheet.pdf> [--paper a4|letter]  generates the calibration sheet (print at 100%)
  scanit markers <session> [--sheet-h 140.0 --sheet-v 140.0] [--force]
                                              scale from the sheet (A–B and C–D measured with calipers)
  scanit calibrate <session> --a x,y,z --b x,y,z --mm 50.0
  scanit stl <session> [--factor F] [--no-align] [--keep-yup] [--no-bed] [--out file.stl]
  scanit bench <session> --presets full,raw,custom [--masks on,off] [options]
  scanit risers [--height 12] [--out risers.stl]   three posts to print that lift the part off the sheet
  scanit reference [--out part.stl] | <session>   reference part: STL to print, or compare its scan with the design
  scanit bias <session>                       swollen surface measured on the sheet (read-only)
  scanit masks <session> [--no-mesh] [--vision] [--out <folder>]
                                              recomputes the part masks (not the sheet's); --vision uses the
                                              previous segmenter; with --out
                                              it leaves them in that folder without touching the session
  scanit exact <session> <model.json> [--fit] [--apply]  exact-shape model: compare it with the photos, fit it and use it
  scanit mcp [sessions-folder]                MCP server (stdio): any AI that speaks MCP looks at, measures, repairs and rebuilds the
                                              parts (by default, the ReconStudio library; the app ships the same one)
  scanit revolve <session> [--force] [--check] [--fin]          part of revolution? axis, circular sections and corrected dents
  scanit carve <session> [--stats]            removes from the mesh the remnants that fall outside the part's silhouette
                                              in most photos (bits of sheet stuck to the base)
  scanit compare <synthetic session>          reconstructed surface against the truth (scene from `synth --sheet [--part bracket]`)
  scanit diagnose <session> [--no-images]      diagnosis: holes, coverage, features, dimensions → exports/diagnostics.json
  scanit dims <session> list | clear | add --name N --kind distance|diameter|thickness|overall --nominal MM
              [--tol MM] [--at x,y,z]… [--axis x|y|z]   known dimensions (points in model coordinates)
  scanit preview <session> [--max-shots 90] [--max-side 1600]   quick 3D preview + coverage → exports/live
  scanit serve <sessions-folder> [--code 123456] [--port N] [--no-preview]
              headless receiver: gets sessions from the iPhone, live 3D preview and notices back
  scanit live-send <session> --code 123456 (--port N [--host H] | --mac "Bonjour name") [--interval 0.5]
              virtual iPhone: resends a session photo by photo over the live link (to test without an iPhone)
  scanit auto <session> [--detail full|raw|…] [--sheet-h 140.0 --sheet-v 140.0] [--no-images]
              from the photos to the STL with no intervention: pruning, reconstruction, scale, crop, diagnosis and STL
  scanit depthpoints <session>   (the depth points over the mesh: how much they agree)
  scanit synth <folder> [--views 72] [--no-depth] [--sheet [--print-scale 0.985,0.992]] [--arkit [--arkit-scale-error 0.015]]
                                              synthetic session with ground truth (tests)

RECONSTRUCTION OPTIONS
  --detail preview|reduced|medium|full|raw|custom   (default: based on the Mac's memory)
  --polys N  --texture 1k|2k|4k|8k|16k  --maps diffuse,normal,roughness,displacement,ambientOcclusion
  --jpeg Q                     JPEG textures with quality Q (lossless PNG by default)
  --max-side N | --full-res    controlled downscaling (MPS Lanczos) before reconstructing
  --sensitivity normal|high    --ordering unordered|sequential   --quad
  --vision-masks               use Vision's masks/ as objectMask
  --no-object-masking          turn off RealityKit's automatic cropping
  --no-gravity  --no-depth  --ignore-bbox  --no-checkpoint
  --no-usdz  --no-obj  --no-pointcloud  --no-poses
"""

struct Args {
    var positional: [String] = []
    var options: [String: String] = [:]
    var flags: Set<String> = []

    init(_ raw: [String]) {
        var i = 0
        while i < raw.count {
            let a = raw[i]
            if a.hasPrefix("--") {
                let key = String(a.dropFirst(2))
                if i + 1 < raw.count, !raw[i + 1].hasPrefix("--"), Args.valued.contains(key) {
                    options[key] = raw[i + 1]
                    i += 2
                    continue
                }
                flags.insert(key)
            } else {
                positional.append(a)
            }
            i += 1
        }
    }

    static let valued: Set<String> = ["name", "analysis", "out", "label", "detail", "rk-mask", "polys", "texture", "maps", "jpeg",
                                      "max-side", "sensitivity", "ordering", "a", "b", "mm", "factor", "presets", "masks", "views",
                                      "paper", "sheet-h", "sheet-v", "print-scale",
                                      "kind", "nominal", "tol", "at", "axis",                                       "max-shots", "code", "port", "host", "mac", "interval", "arkit-scale-error", "photos", "corner-weight",
                                      "width", "height", "fov", "depth-source", "raised"]

    func url(_ n: Int) throws -> URL {
        guard positional.count > n else { throw CLIError.usage }
        return URL(fileURLWithPath: (positional[n] as NSString).expandingTildeInPath).standardizedFileURL
    }
}

enum CLIError: Error, LocalizedError {
    case usage
    case invalid(String)

    var errorDescription: String? {
        switch self {
        case .usage: usageText
        case .invalid(let m): m
        }
    }
}

func say(_ s: String) { FileHandle.standardOutput.write(Data((s + "\n").utf8)) }
func warn(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }

func gb(_ bytes: UInt64) -> String { String(format: "%.1f GB", Double(bytes) / 1_073_741_824) }

func openSession(_ url: URL) throws -> (SessionFolder, SessionManifest) {
    let (folder, manifest) = try SessionFolder.openOrAdopt(url)
    if folder.root != url.standardizedFileURL { say("Session created at \(folder.root.path)") }
    return (folder, manifest)
}

func settings(from args: Args) throws -> ReconSettings {
    var s = ReconSettings.defaults()
    if let d = args.options["detail"] {
        guard let v = ReconSettings.Detail(rawValue: d) else { throw CLIError.invalid("invalid --detail: \(d)") }
        s.detail = v
        if v != .custom, args.options["max-side"] == nil, !args.flags.contains("full-res") { s.maxInputLongSide = nil }
    }
    if let p = args.options["polys"] {
        guard let n = UInt(p), n >= 1000 else { throw CLIError.invalid("invalid --polys: \(p) (integer, e.g. 500000)") }
        s.customMaxPolygons = n
        s.detail = .custom
    }
    if let t = args.options["texture"] {
        let map: [String: ReconSettings.TextureDimension] = ["1k": .oneK, "2k": .twoK, "4k": .fourK, "8k": .eightK, "16k": .sixteenK]
        guard let v = map[t.lowercased()] else { throw CLIError.invalid("invalid --texture: \(t)") }
        s.customTextureDimension = v
    }
    if let m = args.options["maps"] {
        s.customTextureMaps = try m.split(separator: ",").map {
            guard let v = ReconSettings.TextureMap(rawValue: String($0)) else { throw CLIError.invalid("unknown map: \($0)") }
            return v
        }
    }
    if let q = args.options["jpeg"] {
        // Accepts 0–1 or a percentage (90 → 0.9). A mistyped value must not pass silently.
        guard var v = Float(q), v > 0 else { throw CLIError.invalid("invalid --jpeg: \(q) (quality between 0 and 1)") }
        if v > 1 { v /= 100 }
        guard v <= 1 else { throw CLIError.invalid("invalid --jpeg: \(q) (quality between 0 and 1)") }
        s.customTextureFormat = .jpeg
        s.customJPEGQuality = v
    }
    if let m = args.options["max-side"] {
        guard let n = Int(m), n >= 256 else { throw CLIError.invalid("invalid --max-side: \(m) (pixels, e.g. 6048)") }
        s.maxInputLongSide = n
    }
    if args.flags.contains("full-res") { s.maxInputLongSide = nil }
    if let v = args.options["sensitivity"] {
        guard let x = ReconSettings.Sensitivity(rawValue: v) else { throw CLIError.invalid("--sensitivity: \(v)") }
        s.featureSensitivity = x
    }
    if let v = args.options["ordering"] {
        guard let x = ReconSettings.Ordering(rawValue: v) else { throw CLIError.invalid("--ordering: \(v)") }
        s.sampleOrdering = x
    }
    if args.flags.contains("quad") { s.meshPrimitive = .quad }
    if args.flags.contains("vision-masks") { s.useCaptureMasks = true }
    if args.flags.contains("no-object-masking") { s.objectMasking = false }
    if args.flags.contains("no-gravity") { s.useGravity = false }
    if args.flags.contains("no-depth") { s.useLiDARDepth = false }
    if args.flags.contains("ignore-bbox") { s.ignoreBoundingBox = true }
    if args.flags.contains("no-checkpoint") { s.useCheckpoint = false }
    if args.flags.contains("no-usdz") { s.outputs.usdz = false }
    if args.flags.contains("no-obj") { s.outputs.obj = false }
    if args.flags.contains("no-pointcloud") { s.outputs.pointCloud = false }
    if args.flags.contains("no-poses") { s.outputs.poses = false }
    return s
}

func parseVector(_ s: String?) throws -> SIMD3<Float> {
    let parts = (s ?? "").split(separator: ",").compactMap { Float($0.trimmingCharacters(in: .whitespaces)) }
    guard parts.count == 3 else { throw CLIError.invalid("invalid vector: \(s ?? "") (format x,y,z)") }
    return SIMD3(parts[0], parts[1], parts[2])
}

/// Runs a reconstruction showing the monitor in the terminal. Returns the benchmark record.
func runRecon(folder: SessionFolder, settings: ReconSettings, out: URL?, label: String) async throws -> BenchRecord? {
    let runner = ReconRunner(folder: folder, settings: settings, outputDirectory: out, label: label)
    say("Reconstructing “\(label)”: \(settings.summary)")
    signal(SIGINT, SIG_IGN)
    let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    sigint.setEventHandler { warn("\nCancelling…"); runner.cancel() }
    sigint.resume()
    defer { sigint.cancel(); signal(SIGINT, SIG_DFL) }

    var record: BenchRecord?
    var lastLine = ""
    for try await event in runner.run() {
        switch event {
        case .started(let n, _):
            say("\(n) active photos")
        case .progress(let f, let stage, let remaining):
            let line = String(format: "  %5.1f%%", f * 100) + (stage.map { " · \($0)" } ?? "")
                + (remaining.map { String(format: " · ~%.0f s left", $0) } ?? "")
            if line != lastLine { FileHandle.standardOutput.write(Data(("\r" + line.padding(toLength: 70, withPad: " ", startingAt: 0)).utf8)) }
            lastLine = line
        case .invalidSample(let id, let reason): say("\n  ⚠︎ photo #\(id) invalid: \(reason)")
        case .skippedSample(let id): say("\n  ⚠︎ photo #\(id) skipped")
        case .sampleLoadFailed(let id, let reason): say("\n  ⚠︎ could not load #\(id): \(reason)")
        case .automaticDownsampling:
            say("\n  ⛔︎ RealityKit DOWNSCALED THE PHOTOS due to memory pressure (.automaticDownsampling). Try --max-side 6048 or 4032.")
        case .stitchingIncomplete: say("\n  ⚠︎ Incomplete stitching: photos that connect parts of the object are missing")
        case .outputWritten(let url): say("\n  → \(url.path)")
        case .requestFailed(let m): say("\n  ✗ \(m)")
        case .log(let m): say("\n  \(m)")
        case .finished(let r):
            record = r
            say(String(format: "\nFinished in %.0f s · peak memory %@ · %d invalid · %d skipped%@",
                       r.wallSeconds, gb(r.peakMemoryBytes), r.invalidSamples, r.skippedSamples,
                       r.automaticDownsampling ? " · WITH automatic downsampling" : ""))
        }
    }
    return record
}

func printMarkerReport(_ r: MarkerFusion.Report) {
    let e = r.result.estimate
    say(String(format: "Scale from sheet: ×%.5f (±%.2f%%) · %d markers, %d sightings in %d/%d photos",
               e.factor, e.relativeMAD * 100, e.markersUsed, e.sightingsUsed, r.framesWithMarkers, r.framesScanned))
    say(String(format: "  Sheet residual: RMS %.2f mm · max %.2f mm · reprojection %.2f px · focal %.3f (%@) · axes %@",
               e.residualRMSMillimeters, e.residualMaxMillimeters, e.reprojectionRMSPixels, e.focalNormalized,
               e.focalSource, e.convention.rawValue))
    if let a = e.anisotropy { say(String(format: "  H/V anisotropy of the sheet: %+.2f%%", a * 100)) }
    if let c = e.checks {
        say(String(format: "  Check points (%d pairs held out): scale %@ · markers at %.2f mm RMS (max %.2f)", c.pairs,
                   c.scaleErrors.map { String(format: "%+.3f%%", $0 * 100) }.joined(separator: ", "), c.positionRMSMillimeters, c.positionMaxMillimeters))
    }
    if !e.sheet.isMeasured { say("  ⚠︎ Sheet not measured: 100% printing is assumed. Measure A–B and C–D (--sheet-h/--sheet-v).") }
}

func printPreview(_ r: LivePreview.Result) {
    say(String(format: "\rPreview in %.1f s · %d photos · %d triangles · scale %@", r.seconds, r.shotsUsed, r.triangles, r.scaleSource.rawValue))
    if let s = r.sizeMillimeters { say(String(format: "  Size: %.1f × %.1f × %.1f mm", s.x, s.y, s.z)) }
    if let c = r.coverage {
        say(String(format: "  Coverage: %.0f%% well seen · %.0f%% weak · %d cameras", c.fractionWellSeen * 100, c.fractionWeak * 100, c.cameras))
    }
    if !r.unalignedShots.isEmpty { say("  Unaligned: \(r.unalignedShots.map(String.init).joined(separator: ", "))") }
    for h in r.hints { say("  → \(h)") }
    if let url = r.coverageImageURL { say("  Coverage map (\(r.view.displayName)): \(url.path)") }
}

func main() async throws {
    MemoryRelief.relaunchIfNeeded()
    let args = Args(Array(CommandLine.arguments.dropFirst()))
    guard let command = args.positional.first else { say(usageText); return }
    let rest = Args(Array(CommandLine.arguments.dropFirst(2)))

    switch command {
    case "guide":
        let text = Guide.markdown()
        if let out = rest.options["out"] {
            let url = URL(fileURLWithPath: (out as NSString).expandingTildeInPath)
            try Data(text.utf8).write(to: url, options: .atomic)
            say("Guide written to \(url.path)")
        } else {
            FileHandle.standardOutput.write(Data(text.utf8))
        }

    case "info":
        let tier = ReconSettings.memoryTier()
        let limits = PhotogrammetrySession.limits
        say("PhotogrammetrySession: \(PhotogrammetrySession.isSupported ? "available" : "NOT available")")
        say("Machine limits: \(limits.maximumInputImageDimension) px max per image · \(limits.maximumNumberOfInputImages) images max")
        say(String(format: "Memory: %.0f GB → %@", tier.physicalMemoryGB, tier.label))
        say("Default settings: \(ReconSettings.defaults().summary)")

    case "import":
        let folder = try SessionFolder.importLooseImages(from: try rest.url(0), into: try rest.url(1), name: rest.options["name"])
        let m = try folder.readManifest()
        say("Imported \(m.shots.count) photos (\(m.captureMode.displayName)) into \(folder.root.path)")

    case "verify":
        let (folder, manifest) = try openSession(try rest.url(0))
        let issues = folder.verifyIntegrity(manifest)
        say("\(manifest.shots.count) shots · \(manifest.shots.filter { $0.depthFile != nil }.count) with LiDAR · \(manifest.shots.filter(\.excluded).count) excluded")
        if issues.isEmpty { say("SHA-256 integrity: OK") } else { issues.forEach { say("✗ \($0)") }; exit(1) }

    case "qa":
        let (folder, _) = try openSession(try rest.url(0))
        let side = Int(rest.options["analysis"] ?? "") ?? 2048
        let start = Date()
        let quality = try QualityAnalyzer.analyze(folder: folder, analysisLongSide: side, force: rest.flags.contains("force")) { p in
            FileHandle.standardOutput.write(Data("\r  analyzing \(p.done)/\(p.total)".utf8))
        }
        let sorted = quality.values.map(\.sharpnessScore).sorted()
        guard !sorted.isEmpty else { say("\nThe session has no photos to analyze"); break }
        say(String(format: "\nQA of %d photos in %.1f s · median sharpness %.2f (min %.2f, max %.2f)", quality.count,
                   Date().timeIntervalSince(start), sorted[sorted.count / 2], sorted.first ?? 0, sorted.last ?? 0))
        if rest.flags.contains("prune") {
            var decisions: [Curation.Decision] = []
            try folder.updateManifest { manifest in
                decisions = Curation.prune(shots: manifest.shots, quality: quality)
                Curation.apply(decisions, to: &manifest)
            }
            for d in decisions where !d.keep { say("  − #\(d.index): \(d.reason ?? "")") }
            say("Keeping \(decisions.filter(\.keep).count) of \(decisions.count) photos")
        }

    case "recon":
        let (folder, manifest) = try openSession(try rest.url(0))
        let s = try settings(from: rest)
        let out = rest.options["out"].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        let record = try await runRecon(folder: folder, settings: s, out: out, label: rest.options["label"] ?? "default")
        if record?.cancelled == true {
            warn("Reconstruction cancelled: what was there before is kept")
            exit(130)
        }
        if let errors = record?.errors, !errors.isEmpty { warn("Finished with \(errors.count) failed output(s)") }
        if out == nil, s.outputs.poses, await MarkerFusion.sessionHasSheet(folder: folder, manifest: manifest) {
            do {
                let r = try await MarkerFusion.estimateAndStore(folder: folder)
                printMarkerReport(r)
            } catch {
                warn("Scale from sheet not available: \(error.localizedDescription)")
            }
        }
        if out == nil, manifest.hasDepth, s.outputs.poses, s.outputs.obj {
            do {
                let r = try DepthFusion.estimateAndStore(folder: folder)
                say(String(format: "LiDAR scale: ×%.4f (±%.2f%%) · RMS residual %.2f mm · P90 %.2f mm · %d shots",
                           r.result.estimate.factor, r.result.estimate.relativeMAD * 100,
                           r.result.estimate.residualRMSMillimeters, r.result.estimate.residualP90Millimeters,
                           r.result.estimate.shotsUsed))
            } catch {
                warn("LiDAR scale not available: \(error.localizedDescription)")
            }
        }

    case "scale":
        let (folder, manifest) = try openSession(try rest.url(0))
        let hasARKit = manifest.shots.contains { $0.arkit != nil }
        guard manifest.hasDepth || hasARKit else {
            throw CLIError.invalid("The session has no LiDAR or ARKit poses: use the sheet (scanit markers) or calipers")
        }
        if manifest.hasDepth {
            let r = try DepthFusion.estimateAndStore(folder: folder)
            let e = r.result.estimate
            say(String(format: "LiDAR scale ×%.5f (MAD %.2f%%) · %d rays in %d/%d shots · axes %@",
                       e.factor, e.relativeMAD * 100, e.samplesUsed, e.shotsUsed, r.shotsWithDepth, r.result.convention.rawValue))
            say(String(format: "LiDAR↔mesh residual error: RMS %.2f mm · P90 %.2f mm", e.residualRMSMillimeters, e.residualP90Millimeters))
        }
        if hasARKit {
            let r = try ARKitScale.estimateAndStore(folder: folder)
            let e = r.estimate
            say(String(format: "ARKit scale ×%.5f (MAD %.2f%%) · %d pairs from %d shots · trajectory residual %.1f mm",
                       e.factor, e.relativeMAD * 100, e.pairsUsed, e.shotsUsed, e.residualRMSMillimeters))
            for a in r.alignments where !a.outlierShots.isEmpty {
                say("  Pass \(a.pass): shots discarded for not fitting: \(a.outlierShots.map(String.init).joined(separator: ", "))")
            }
        }
        let m = try folder.readManifest()
        if let lidar = m.scaleFactor(.lidar), let arkit = m.scaleFactor(.arkit) {
            say(String(format: "ARKit vs LiDAR: %.2f%%", (arkit / lidar - 1) * 100))
        }
        if let d = m.scaleDiscrepancy { say(String(format: "Difference from calipers: %.2f%%", d * 100)) }

    case "calibrate":
        let (folder, _) = try openSession(try rest.url(0))
        guard let mm = Double(rest.options["mm"] ?? "") else { throw CLIError.invalid("missing --mm") }
        let cal = try Calibration.make(pointA: try parseVector(rest.options["a"]), pointB: try parseVector(rest.options["b"]), measuredMillimeters: mm)
        try folder.updateManifest { $0.calibration = cal }
        let m = try folder.readManifest()
        say(String(format: "Calipers: factor ×%.5f", cal.factor))
        if let d = m.scaleDiscrepancy { say(String(format: "Difference from the LiDAR scale: %.2f%% (exporting with %@)", d * 100, m.effectiveScale.source.rawValue)) }

    case "sheet":
        let url = try rest.url(0)
        let paper = CalibrationSheet.Paper(rawValue: (rest.options["paper"] ?? "a4").lowercased()) ?? .a4
        try CalibrationSheet.writePDF(to: url, paper: paper)
        say("Calibration sheet \(paper.displayName) at \(url.path)")
        say("Print it at 100% (actual size) and measure A–B and C–D with calipers (nominal \(Int(CalibrationSheet.nominalCheckDistance)) mm).")

    case "merge":
        // Adds the photos from another scan of the same part (e.g. with TrueDepth) to this one.
        let dest = SessionFolder(root: try rest.url(0)), src = SessionFolder(root: try rest.url(1))
        let report = try SessionMerge.merge(into: dest, from: src)
        say("Combined: \(report.text). Process it to reconstruct everything together (scanit auto \(dest.root.path)).")

    case "exact":
        // scanit exact <session> <model.json> [--fit] [--apply]
        let folder = SessionFolder(root: try rest.url(0))
        let model = try ShapeModel.parse(Data(contentsOf: try rest.url(1)))
        let (draft, mesh) = try ModelWorkshop.setDraft(model, folder: folder)
        func size(_ m: TriangleMesh) -> String { let b = m.bounds, s = b.max - b.min; return String(format: "%.2f × %.2f × %.2f mm, %d triangles", s.x, s.y, s.z, m.triangleCount) }
        @Sendable func text(_ s: PhotoFit.Stats) -> String { String(format: "median %.3f mm · 90%% ≤ %.2f · bias %+.3f · %.1f%% discarded", s.median, s.p90, s.bias, s.discarded * 100) + (s.sheet.map { String(format: " · sheet %.2f", $0) } ?? "") }
        say("Draft: " + size(mesh))
        let c = try ModelWorkshop.compareDraft(draft, folder: folder)
        say("  against the photos: " + text(c.stats))
        for z in c.zones.prefix(6) { say("  " + z.text) }
        if rest.flags.contains("fit") {
            let f = try ModelWorkshop.fit(names: [], folder: folder, moveCameras: !rest.flags.contains("fixed"), useSheet: !rest.flags.contains("no-sheet")) { i, s in say("  round \(i): " + text(s)) }
            say(String(format: "Fitted in %.1f s: ", f.seconds) + size(f.mesh))
            for (i, n) in f.names.enumerated() { say(String(format: "  %@ %.3f → %.3f ± %.3f", n.padding(toLength: 18, withPad: " ", startingAt: 0), f.before[i], f.result.values[i], f.result.sigmas[i])) }
            for z in f.result.zones { say("  " + z.text) }
            if rest.flags.contains("check") {
                for refined in [false, true] { say("  sheet with the \(refined ? "repositioned" : "original") cameras: \(try CameraRefinement.sheetError(folder: folder, refined: refined).map { String(format: "%.2f mm", $0) } ?? "—")") }
            }
            if !f.undetermined.isEmpty { say("  undetermined: " + f.undetermined.joined(separator: ", ")) }
        }
        if rest.flags.contains("apply") {
            let start = Date(), p = try ModelWorkshop.publish(folder: folder), a = MeshAnalyzer.analyze(p.mesh)
            try folder.updateManifest { var prep = $0.printPrep ?? PrintPrep(); prep.exactModel = p.exact.id; $0.printPrep = prep }
            say(String(format: "Applied %@ in %.1f s: ", p.exact.id, Date().timeIntervalSince(start)) + size(p.mesh) + (a.isWatertight ? " · closed" : " · OPEN"))
            _ = try STLExport.export(folder: folder)
        }

    case "markers":
        let (folder, manifest) = try openSession(try rest.url(0))
        var sheet = manifest.calibrationSheet ?? manifest.markerScale?.sheet ?? CalibrationSheetInfo()
        if let h = rest.options["sheet-h"].flatMap(Double.init) { sheet.measuredHorizontalMillimeters = h }
        if let v = rest.options["sheet-v"].flatMap(Double.init) { sheet.measuredVerticalMillimeters = v }
        if rest.options["sheet-h"] != nil || rest.options["sheet-v"] != nil { sheet.method = .calipers }
        MarkerFusion.cornerWeightOverride = rest.options["corner-weight"].flatMap(Double.init)
        let r = try await MarkerFusion.estimateAndStore(folder: folder, sheet: sheet, force: rest.flags.contains("force")) { done, total in
            FileHandle.standardOutput.write(Data("\r  looking for the sheet \(done)/\(total)".utf8))
        }
        say("")
        printMarkerReport(r)
        let m = try folder.readManifest()
        for (src, f) in m.availableScales where src != .markers {
            say(String(format: "  vs %@: ×%.5f (difference %.2f%%)", src.rawValue, f, (m.scaleDifference(src, .markers) ?? 0) * 100))
        }
        if let warning = SheetSizeEvidence(m)?.warning { say("  " + warning) }

    case "stl":
        let (folder, _) = try openSession(try rest.url(0))
        // Saved in the session: the diagnosis and the STL always use the same coordinate system.
        if rest.flags.contains("no-align") { try folder.updateManifest { $0.alignToSheet = false } }
        if rest.flags.contains("align") { try folder.updateManifest { $0.alignToSheet = true } }
        let r = try STLExport.export(
            folder: folder,
            factorOverride: rest.options["factor"].flatMap(Double.init),
            alignToSheet: nil,
            convertYUpToZUp: !rest.flags.contains("keep-yup"),
            placeOnBed: !rest.flags.contains("no-bed"),
            to: rest.options["out"].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        )
        say(String(format: "STL: %@ · %d triangles · %.2f × %.2f × %.2f mm · scale ×%.5f (%@)%@",
                   r.url.path, r.summary.triangleCount, r.summary.size.x, r.summary.size.y, r.summary.size.z, r.factor, r.source.rawValue,
                   r.alignedToSheet ? " · rested as on the sheet" : ""))

    case "bench":
        let (folder, _) = try openSession(try rest.url(0))
        let base = try settings(from: rest)
        let presets = (rest.options["presets"] ?? "full").split(separator: ",").map(String.init)
        let masks = (rest.options["masks"] ?? "on").split(separator: ",").map { $0 == "on" }
        var records: [BenchRecord] = []
        for preset in presets {
            for mask in masks {
                var s = base
                guard let d = ReconSettings.Detail(rawValue: preset) else { throw CLIError.invalid("preset: \(preset)") }
                s.detail = d
                s.objectMasking = mask
                let label = "\(preset)-\(mask ? "mask" : "nomask")\(s.maxInputLongSide.map { "-\($0)px" } ?? "")"
                let out = folder.exportsDirectory.appending(path: "bench/\(label)", directoryHint: .isDirectory)
                if let r = try await runRecon(folder: folder, settings: s, out: out, label: label) { records.append(r) }
            }
        }
        say("\nSUMMARY")
        say("label                            time     memory    invalid    skipped   downsampling  disk")
        for r in records {
            say(String(format: "%-32@ %6.0fs  %8@  %9d  %8d  %12@  %.0f MB",
                       r.label as NSString, r.wallSeconds, gb(r.peakMemoryBytes) as NSString, r.invalidSamples,
                       r.skippedSamples, (r.automaticDownsampling ? "YES" : "no") as NSString, Double(r.outputBytes) / 1e6))
        }
        try ScanJSON.encoder().encode(records).write(to: folder.exportsDirectory.appending(path: "bench/summary.json"))

    case "synth":
        var o = Synth.Options()
        // `--part rock|bracket` is read from the raw arguments (it is not among the common options with a value) and is
        // removed before parsing the rest so that its value is not taken as the folder.
        var synthRaw = Array(CommandLine.arguments.dropFirst(2))
        if let i = synthRaw.firstIndex(of: "--part") {
            let names = SyntheticScene.Part.allCases.map(\.rawValue).joined(separator: "|")
            guard i + 1 < synthRaw.count, let part = SyntheticScene.Part(rawValue: synthRaw[i + 1]) else {
                throw CLIError.invalid("--part \(names) (e.g. --part bracket: bracket with a through hole and a boss)")
            }
            o.part = part
            synthRaw.removeSubrange(i...(i + 1))
        }
        let rest = Args(synthRaw)
        if let v = rest.options["views"].flatMap(Int.init) { o.views = v }
        if rest.flags.contains("no-depth") { o.withDepth = false }
        // Another camera (to simulate a second scan, e.g. with the front one): resolution, field of view and source.
        if let w = rest.options["width"].flatMap(Int.init) { o.width = w }
        if let h = rest.options["height"].flatMap(Int.init) { o.height = h }
        if let f = rest.options["fov"].flatMap(Float.init) { o.verticalFOVDegrees = f }
        if let src = rest.options["depth-source"].flatMap(DepthSource.init(rawValue:)) { o.depthSource = src }
        if rest.flags.contains("sheet") { o.withSheet = true }
        if rest.flags.contains("raised") { throw CLIError.invalid("--raised needs a height in mm") }
        if let r = rest.options["raised"] {
            guard let v = Double(r), Risers.allowedHeights.contains(v) else { throw CLIError.invalid("invalid --raised: \(r) (4 to 60 mm)") }
            (o.withSheet, o.raised) = (true, v)
        }
        if let m = rest.options["masks"] {
            guard let kind = Synth.MaskKind(rawValue: m) else { throw CLIError.invalid("--masks part|sheet") }
            o.masks = kind
        }
        if rest.flags.contains("arkit") { o.arkit = true }
        if let e = rest.options["arkit-scale-error"] {
            guard let v = Double(e), abs(v) < 0.5 else { throw CLIError.invalid("invalid --arkit-scale-error: \(e) (e.g. 0.015)") }
            o.arkit = true
            o.arkitScaleError = v
        }
        if let ps = rest.options["print-scale"] {
            let v = ps.split(separator: ",").compactMap { Double($0) }
            guard v.count == 2 else { throw CLIError.invalid("--print-scale sx,sy") }
            o.printScale = SIMD2(v[0], v[1])
        }
        let root = try rest.url(0)
        let t0 = Date()
        try Synth.run(into: root, options: o)
        say(String(format: "Synthetic session at %@ (%.0f s). Ground truth in truth/truth.json", root.path, Date().timeIntervalSince(t0)))

    case "auto":
        let (folder, _) = try openSession(try rest.url(0))
        var options = AutoPipeline.Options()
        if let d = rest.options["detail"] {
            guard let v = ReconSettings.Detail(rawValue: d) else { throw CLIError.invalid("invalid --detail: \(d)") }
            options.detail = v
        }
        if let h = rest.options["sheet-h"].flatMap(Double.init), let v = rest.options["sheet-v"].flatMap(Double.init) {
            options.sheet = CalibrationSheetInfo(measuredHorizontalMillimeters: h, measuredVerticalMillimeters: v)
        }
        if rest.flags.contains("no-images") { options.renderDiagnosticImages = false }
        if let m = rest.options["rk-mask"] {
            guard ["on", "off"].contains(m) else { throw CLIError.invalid("--rk-mask on|off") }
            options.objectMasking = m == "on"
        }
        let run = AutoPipeline.Run(folder: folder, options: options)
        signal(SIGINT, SIG_IGN)
        let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        sigint.setEventHandler { warn("\nCancelling…"); run.cancel() }
        sigint.resume()
        defer { sigint.cancel(); signal(SIGINT, SIG_DFL) }
        let lastStage = Box<AutoPipeline.Stage?>(nil)
        let report = try await run.run { p in
            if lastStage.value != p.stage {
                lastStage.value = p.stage
                say("\n▸ \(p.stage.displayName)")
            }
            FileHandle.standardOutput.write(Data(String(format: "\r  %5.1f%% %@", p.fraction * 100,
                                                        (p.detail ?? "").padding(toLength: 60, withPad: " ", startingAt: 0)).utf8))
        }
        say("")
        for step in report.steps {
            say(String(format: "  %@ %-22@ %6.1f s  %@", step.status == "ok" ? "✓" : step.status == "skipped" ? "–" : "✗",
                       step.stage.displayName, step.seconds, step.detail ?? ""))
        }
        if let scale = report.scale {
            say(String(format: "Scale: %@ ×%.5f", scale.source.rawValue, scale.factor)
                + scale.crossChecks.map { String(format: " · vs %@ %.2f%%", $0.key, $0.value * 100) }.sorted().joined())
        }
        if let stl = report.stl {
            say(String(format: "STL: %.2f × %.2f × %.2f mm · %d triangles · orientation %@%@", stl.sizeMillimeters[0], stl.sizeMillimeters[1],
                       stl.sizeMillimeters[2], stl.triangles, stl.orientation, stl.cropped ? " · cropped" : ""))
            say("  → \(stl.path)")
        }
        for w in report.warnings { say("  ⚠︎ \(w)") }
        let start = report.startedAt, end = report.finishedAt ?? Date()
        say(String(format: "Automatic processing in %.0f s · report at %@", end.timeIntervalSince(start), AutoPipeline.reportURL(folder).path))

    case "preview":
        let (folder, _) = try openSession(try rest.url(0))
        var options = LivePreview.Options()
        if let n = rest.options["max-shots"].flatMap(Int.init) { options.maxShots = n }
        if let n = rest.options["max-side"].flatMap(Int.init) { options.maxLongSide = n }
        let r = try await LivePreview.run(folder: folder, options: options) { fraction, stage in
            let line = String(format: "  %5.1f%%", fraction * 100) + (stage.map { " · \($0)" } ?? "")
            FileHandle.standardOutput.write(Data(("\r" + line.padding(toLength: 60, withPad: " ", startingAt: 0)).utf8))
        }
        printPreview(r)

    case "serve":
        try await Live.serve(root: try rest.url(0), code: rest.options["code"], port: rest.options["port"].flatMap(UInt16.init),
                             preview: !rest.flags.contains("no-preview"))

    case "live-send":
        let (folder, _) = try openSession(try rest.url(0))
        guard let code = rest.options["code"] else { throw CLIError.invalid("missing --code (the code shown by ReconStudio or scanit serve)") }
        try await Live.send(folder: folder, code: code, host: rest.options["host"] ?? "127.0.0.1",
                            port: rest.options["port"].flatMap(UInt16.init), mac: rest.options["mac"],
                            interval: rest.options["interval"].flatMap(Double.init) ?? 0.5)

    case "diagnose":
        let (folder, _) = try openSession(try rest.url(0))
        let t0 = Date()
        let context = try Diagnostics.run(folder: folder, renderImages: !rest.flags.contains("no-images")) { step in
            FileHandle.standardOutput.write(Data(("\r  " + step.padding(toLength: 60, withPad: " ", startingAt: 0)).utf8))
        }
        let r = context.report
        say(String(format: "\rDiagnosis in %.1f s · %@", Date().timeIntervalSince(t0), r.frame))
        say(String(format: "Mesh: %d triangles · %@ · %d hole(s) · %d component(s) · %.0f × %.0f × %.0f mm",
                   r.mesh.triangleCount, r.mesh.isWatertight ? "closed" : "open", r.mesh.holes.count, r.mesh.components.count,
                   r.mesh.boundsMax.x - r.mesh.boundsMin.x, r.mesh.boundsMax.y - r.mesh.boundsMin.y, r.mesh.boundsMax.z - r.mesh.boundsMin.z))
        if let v = r.mesh.volume { say(String(format: "Volume: %.1f cm³", v / 1000)) }
        say("Features: \(r.features.planes.count) flat faces · \(r.features.cylinders.count) cylinders")
        for c in r.features.cylinders.prefix(8) {
            say(String(format: "  %@ %@ Ø%.2f mm · length %.1f mm · arc %.0f%% · residual %.3f mm", c.id, c.isHole ? "hole" : "boss",
                       c.diameter, c.length, c.arcCoverage * 100, c.residualRMS))
        }
        if let cov = r.coverage {
            say(String(format: "Coverage: %.0f%% well seen · %.0f%% weak · %d cameras (focal %@)",
                       cov.fractionWellSeen * 100, cov.fractionWeak * 100, cov.cameras, cov.focalSource))
            for z in cov.regions.prefix(5) { say(String(format: "  %@ %@: %.1f cm², max %d views", z.id, z.direction, z.areaSquareCentimeters, z.maxViews)) }
        }
        for d in r.knownDimensions {
            say(String(format: "Dimension %@ %@: %@ (nominal %.2f ± %.2f) → %@", d.id, d.name,
                       d.measuredMillimeters.map { String(format: "%.2f mm", $0) } ?? "—", d.nominalMillimeters, d.toleranceMillimeters,
                       d.status.rawValue))
        }
        say("Problems:")
        for i in r.issues {
            let icon = i.severity == .critical ? "⛔︎" : i.severity == .warning ? "⚠︎" : "ℹ︎"
            say("  \(icon) \(i.id) [\(i.category)] \(i.message)\(i.evidence.isEmpty ? "" : " (" + i.evidence.joined(separator: ", ") + ")")")
            say("     → \(i.recommendation)")
        }
        say("Report: \(Diagnostics.reportURL(folder).path) · \(r.images.count) images in \(Diagnostics.imagesDirectory(folder).path)")

    case "dims":
        let (folder, _) = try openSession(try rest.url(0))
        let action = rest.positional.count > 1 ? rest.positional[1] : "list"
        switch action {
        case "add":
            guard let name = rest.options["name"], let kindRaw = rest.options["kind"], let kind = KnownDimension.Kind(rawValue: kindRaw),
                  let nominal = rest.options["nominal"].flatMap(Double.init) else {
                throw CLIError.invalid("usage: scanit dims <session> add --name N --kind … --nominal MM [--tol MM] [--at x,y,z]… [--axis x|y|z]")
            }
            // `--at` can be repeated: all of its occurrences are read from the raw arguments.
            let raw = Array(CommandLine.arguments.dropFirst(2))
            var anchors: [Vector3] = []
            for (i, a) in raw.enumerated() where a == "--at" && i + 1 < raw.count {
                let v = try parseVector(raw[i + 1])
                anchors.append(Vector3(v))
            }
            try folder.updateManifest { m in
                m.knownDimensions.append(KnownDimension(id: m.nextDimensionID, name: name, kind: kind, nominalMillimeters: nominal,
                                                        toleranceMillimeters: rest.options["tol"].flatMap(Double.init) ?? 0.2,
                                                        anchors: anchors, axis: rest.options["axis"]))
            }
            say("Dimension added.")
        case "clear":
            try folder.updateManifest { $0.knownDimensions = [] }
            say("Dimensions cleared.")
        default:
            for d in try folder.readManifest().knownDimensions {
                say(String(format: "%@ %@ · %@ · %.2f ± %.2f mm · %d point(s)%@", d.id, d.name, d.kind.displayName, d.nominalMillimeters,
                           d.toleranceMillimeters, d.anchors.count, d.axis.map { " · axis \($0)" } ?? ""))
            }
        }

    case "risers":
        let height = rest.options["height"].flatMap(Double.init) ?? Risers.suggestedHeight
        guard Risers.allowedHeights.contains(height) else { throw CLIError.invalid("--height between \(Int(Risers.allowedHeights.lowerBound)) and \(Int(Risers.allowedHeights.upperBound)) mm") }
        let url = rest.options["out"].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) } ?? URL(fileURLWithPath: "scanit-risers.stl")
        try Risers.writeSTL(to: url, height: height)
        say(String(format: "Three risers of %.1f mm: %@", height, url.path))

    case "reference":
        // Without a session: writes the STL to print. With a session: compares the scan with the design.
        if rest.positional.isEmpty || rest.options["out"] != nil {
            let url = rest.options["out"].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
                ?? URL(fileURLWithPath: "scanit-reference-part.stl")
            let s = try ReferencePart.writeSTL(to: url)
            say(String(format: "Reference part: %@ · %.1f × %.1f × %.1f mm · %d triangles", url.path, s.size.x, s.size.y, s.size.z, s.triangleCount))
        } else {
            let r = try ReferencePart.compare(folder: SessionFolder(root: try rest.url(0)))
            say("Reference part (measured − design):")
            for m in r.measures {
                say(m.measured.map { String(format: "  %@: %.2f mm (design %.2f, %+.2f)%@", m.name, $0, m.nominal, $0 - m.nominal, m.note.map { " · " + $0 } ?? "") }
                    ?? String(format: "  %@: not detected (design %.2f)", m.name, m.nominal))
            }
            if let e = r.meanAbsoluteError { say(String(format: "Mean error: %.2f mm", e)) }
            r.notes.forEach { say("  · " + $0) }
        }

    case "masks":
        let folder = SessionFolder(root: try rest.url(0))
        let out = rest.options["out"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        let report = try await PartMasks.regenerate(folder: folder, useMesh: !rest.flags.contains("no-mesh"), useBox: !rest.flags.contains("vision"),
                                                    outputDirectory: out) { done, total in
            if done % 10 == 0 || done == total { say("  \(done)/\(total)") }
        }
        let methods = Dictionary(grouping: report.shots, by: \.method).mapValues(\.count)
        say(String(format: "Part masks: %d of %d photos (%@) · region: %@ · %.0f s", report.shots.count,
                   report.shots.count + report.failed.count, methods.map { "\($0.key) \($0.value)" }.sorted().joined(separator: ", "),
                   report.regionSource, report.seconds))
        if !report.failed.isEmpty { say("  Without a part mask: \(report.failed.map(String.init).joined(separator: ", "))") }

    case "mcp":
        // Only stdout carries the protocol: `say` is not used here.
        await MCPServer.run(root: rest.positional.first.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
            ?? MCPServer.defaultRoot)

    case "depthpoints":
        let (folder, _) = try openSession(try rest.url(0))
        guard let cloud = DepthPoints.load(folder: folder) else { throw CLIError.invalid("No depth with pose in this session") }
        say("\(cloud.points.count) points from \(cloud.shots) photos (\(cloud.sources.map(\.displayName).joined(separator: ", "))) · "
            + String(format: "placed at ×%.5f", cloud.metersPerUnit)
            + (cloud.differenceFromCurrentScale.map { String(format: " (%+.1f%% against the current scale)", $0 * 100) } ?? ""))
        let n = Double(max(1, cloud.points.count))
        say(String(format: "≤1 mm %.0f%% · 1–3 mm %.0f%% · 3–8 mm %.0f%% · outside the part %.0f%%",
                   Double(cloud.count(.onSurface)) / n * 100, Double(cloud.count(.near)) / n * 100,
                   Double(cloud.count(.off)) / n * 100, Double(cloud.count(.background)) / n * 100)
            + (cloud.medianDistanceMillimeters.map { String(format: " · median over the part %.2f mm", $0) } ?? ""))

    case "aidepth":
        // AI depth against the mesh: does it see the dents? In a part of revolution it is compared with what the revolution
        // corrects (which in cans is the real dent).
        let folder = SessionFolder(root: try rest.url(0))
        let modelURL = rest.options["model"].map { URL(fileURLWithPath: $0) } ?? AIDepth.defaultModelURL
        let model = try AIDepth.Model(url: modelURL)
        var prep = (try folder.readManifest()).printPrep ?? PrintPrep()
        prep.silhouette = false
        prep.revolution = .off
        let raw = try PrintPart.prepare(folder: folder, prep: prep)
        prep.revolution = .on
        let rev = try PrintPart.prepare(folder: folder, prep: prep)
        let shift = SIMD3<Float>(0, 0, Float(raw.bedShift))
        var mesh = raw.part.mesh
        mesh.positions = mesh.positions.map { $0 + shift }
        let manifest = try folder.readManifest()
        let poses = try ScanJSON.decoder().decode(PoseFile.self, from: Data(contentsOf: folder.posesURL))
        let (cameras, _) = Diagnostics.cameras(folder: folder, manifest: manifest, poses: poses, frame: raw.part.frame)
        let result = try AIDepth.analyze(mesh: mesh, cameras: cameras, folder: folder, model: model,
                                         maxPhotos: Int(rest.options["photos"] ?? "") ?? 20)
        let r = result.photoFits.map { $0.correlation }.sorted()
        say(String(format: "%d photos in %.1f s · AI–mesh correlation: median %.3f (min %.3f, max %.3f)", r.count, result.seconds,
                   r.isEmpty ? 0 : r[r.count / 2], r.first ?? 0, r.last ?? 0))
        let valid = result.residual.filter { $0.isFinite }
        say(String(format: "Vertices with data: %d of %d", valid.count, result.residual.count))
        guard rev.part.mesh.positions.count == mesh.positions.count else { say("The revolution changed the mesh: no comparison"); break }
        // What the revolution moved outward (along the normal) at each vertex: the "real" dent.
        let revShift = SIMD3<Float>(0, 0, Float(rev.bedShift))
        var normals = [SIMD3<Double>](repeating: .zero, count: mesh.positions.count)
        for t in stride(from: 0, to: mesh.indices.count - 2, by: 3) {
            let a = Int(mesh.indices[t]), b = Int(mesh.indices[t + 1]), c = Int(mesh.indices[t + 2])
            let pa = SIMD3<Double>(mesh.positions[a]), pb = SIMD3<Double>(mesh.positions[b]), pc = SIMD3<Double>(mesh.positions[c])
            let f = simd_cross(pb - pa, pc - pa)
            normals[a] += f; normals[b] += f; normals[c] += f
        }
        var pairs: [(dent: Double, ai: Double)] = []
        for i in 0..<mesh.positions.count where result.residual[i].isFinite && simd_length(normals[i]) > 0 {
            let moved = SIMD3<Double>(rev.part.mesh.positions[i] + revShift) - SIMD3<Double>(mesh.positions[i])
            pairs.append((simd_dot(moved, simd_normalize(normals[i])), result.residual[i]))
        }
        func stats(_ v: [Double]) -> String {
            guard !v.isEmpty else { return "—" }
            let s = v.sorted()
            return String(format: "median %.2f mm (p10 %.2f, p90 %.2f, %d vert.)", s[s.count / 2], s[s.count / 10], s[s.count * 9 / 10], s.count)
        }
        say("Dented (the revolution pushed it out > 1 mm): AI says " + stats(pairs.filter { $0.dent > 1 }.map { $0.ai }))
        say("  and the revolution, " + stats(pairs.filter { $0.dent > 1 }.map { $0.dent }))
        say("Sound (the revolution moved it < 0.2 mm): AI says " + stats(pairs.filter { abs($0.dent) < 0.2 }.map { $0.ai }))
        let xs: [Double] = pairs.map { $0.dent }, ys: [Double] = pairs.map { $0.ai }
        if pairs.count > 10 {
            let mx: Double = xs.reduce(0, +) / Double(xs.count), my: Double = ys.reduce(0, +) / Double(ys.count)
            var cov = 0.0, vx = 0.0, vy = 0.0
            for (x, y) in zip(xs, ys) { cov += (x - mx) * (y - my); vx += (x - mx) * (x - mx); vy += (y - my) * (y - my) }
            say(String(format: "Per-vertex correlation AI ↔ revolution: %.3f", cov / max(1e-12, (vx * vy).squareRoot())))
        }

    case "hull":
        // Visual hull: what it does in this session and how it compares with the photos and the defects, with and without
        // it.
        let folder = SessionFolder(root: try rest.url(0))
        let original = (try folder.readManifest()).printPrep
        var base = original ?? PrintPrep()
        if rest.flags.contains("norev") { base.revolution = .off }
        defer { try? folder.updateManifest { $0.printPrep = original } }
        for on in [false, true] {
            var prep = base
            prep.silhouette = on
            let start = Date()
            let prepared = try PrintPart.prepare(folder: folder, prep: prep)
            let mesh = prepared.part.mesh
            let size = mesh.bounds.max - mesh.bounds.min
            say(String(format: "== %@ (%.1f s) · %.2f × %.2f × %.2f mm", on ? "WITH silhouettes" : "without silhouettes", Date().timeIntervalSince(start), size.x, size.y, size.z))
            if let r = prepared.report.silhouette {
                say("   " + r.text + " · flipped normals: \(r.flippedNormals)")
                for d in r.excess.sorted(by: { $0.vertices > $1.vertices }).prefix(rest.flags.contains("dents") ? 12 : 0) {
                    say(String(format: "     SUNK IN z %6.1f (%.0f,%.0f) · up to %.2f mm, %.1f wide, %d vert.", d.center[2], d.center[0], d.center[1],
                               d.depth, d.width, d.vertices))
                }
                for d in r.dents.sorted(by: { $0.vertices > $1.vertices }).prefix(rest.flags.contains("dents") ? 40 : 0) {
                    say(String(format: "     z %6.1f (%.0f,%.0f) · %.2f mm deep, %.1f wide, %d vert. · %@", d.center[2], d.center[0], d.center[1],
                               d.depth, d.width, d.vertices, d.kept ?? "FILLED"))
                }
            }
            let defects = SurfaceDefects.find(mesh).defects.filter { $0.kind != .hole }
            say(String(format: "   defects (scale 8): %d, worst %.2f mm", defects.count, defects.map { abs($0.height) }.max() ?? 0))
            var big = SurfaceDefects.Options()
            big.scale = 25
            let large = SurfaceDefects.find(mesh, options: big).defects.filter { $0.kind != .hole }
            say(String(format: "   large dents (scale 25): %d, worst %.2f mm", large.count, large.map { abs($0.height) }.max() ?? 0))
            if let fit = prepared.report.revolution { say(String(format: "   revolution: mean %.2f, max %.2f mm", fit.meanCorrection, fit.maxCorrection)) }
            // Against the photos: I prepare a copy of the session with this preparation and compare.
            let context = try Diagnostics.run(folder: folder, renderImages: false)
            try folder.updateManifest { $0.printPrep = prep }
            if let check = try PartFidelity.check(folder: folder, context: context) {
                let ex = check.photos.map(\.excessMeanMillimeters).sorted(), mi = check.photos.map(\.missingMeanMillimeters).sorted()
                say(String(format: "   photos: IoU %.4f · excess %.3f mm · missing %.3f mm (medians) · areas with excess %d",
                           check.meanIoU, ex[ex.count / 2], mi[mi.count / 2], check.zones.count))
            }
        }

    case "views":
        // The views of the isolated-part viewer, compared: they must all be the same part as the STL.
        let folder = SessionFolder(root: try rest.url(0))
        let start = Date()
        guard let views = ViewerLayers.printedViews(folder: folder) else { say("No active crop: the viewer shows the whole mesh."); break }
        say(String(format: "Prepared in %.1f s", Date().timeIntervalSince(start)))
        func size(_ positions: [SIMD3<Float>], used: [UInt32]? = nil) -> SIMD3<Double> {
            let pts = used.map { Set($0).map { positions[Int($0)] } } ?? positions
            var lo = SIMD3<Double>(repeating: .infinity), hi = -lo
            for p in pts { let q = views.frame.apply(p); lo = simd_min(lo, q); hi = simd_max(hi, q) }
            return hi - lo
        }
        let printed = size(views.mesh.positions)
        say(String(format: "Shape (printed): %.2f × %.2f × %.2f mm", printed.x, printed.y, printed.z))
        say(String(format: "Box and measurements: %.2f × %.2f × %.2f mm", views.guides.sizeMillimeters.x, views.guides.sizeMillimeters.y, views.guides.sizeMillimeters.z))
        if let stl = AutoPipeline.loadReport(folder)?.stl {
            say(String(format: "STL:                %.2f × %.2f × %.2f mm", stl.sizeMillimeters[0], stl.sizeMillimeters[1], stl.sizeMillimeters[2]))
        }
        if let obj = views.textured {
            let t = size(obj.mesh.positions, used: obj.mesh.indices)
            say(String(format: "Texture:            %.2f × %.2f × %.2f mm · %d of %d triangles with a photo", t.x, t.y, t.z,
                        obj.mesh.indices.count / 3, (try? PartGeometry.load(folder: folder, includeTexturing: true).textured?.mesh.indices.count ?? 0).map { $0 / 3 } ?? 0))
            // Part surface left without texture (in gray): vertices of the printed mesh more than 0.5 mm away.
            let mm = obj.mesh.positions.map { views.frame.apply($0) }
            let grid = ClosestPointGrid(positions: mm, indices: obj.mesh.indices)
            let pr = views.mesh.positions.map { views.frame.apply($0) }
            let bare = pr.filter { grid.closest(to: $0, maxDistance: 0.5) == nil }.count
            say(String(format: "Without a photo (gray): %.1f%% of the part's vertices", Double(bare) / Double(max(1, pr.count)) * 100))
        }
        let old = try? PartGeometry.load(folder: folder)
        if let old {
            let raw = size(old.mesh.positions)
            say(String(format: "Before (unprepared box): %.2f × %.2f × %.2f mm", raw.x, raw.y, raw.z))
        }
        say(String(format: "Total %.1f s", Date().timeIntervalSince(start)))

    case "revolve":
        let folder = SessionFolder(root: try rest.url(0))
        var prep = (try folder.readManifest()).printPrep ?? PrintPrep()
        prep.revolution = .off
        let mesh = try PrintPart.prepare(folder: folder, prep: prep).part.mesh
        guard let fit = RevolutionFit.detect(mesh) else { say("There is no axis with circular sections."); break }
        say(String(format: "Axis (%.2f, %.2f, %.2f) · circular sections: %.0f%% of the height", fit.direction.x, fit.direction.y,
                   fit.direction.z, fit.circularFraction * 100))
        var revOptions = RevolutionFit.Options()
        if rest.flags.contains("fin") { revOptions.clampBaseFin = true }
        let (fixed, report) = RevolutionFit.apply(mesh, force: rest.flags.contains("force"), options: revOptions)
        if rest.flags.contains("check") {
            for (label, m) in [("uncorrected", mesh), ("corrected", fixed)] {
                let check = MeshRepair.printCheck(m).check
                say("  Check \(label): " + (check.issues.isEmpty ? "ready" : check.issues.map(\.message).joined(separator: " | ")))
            }
        }
        if let r = report {
            say(String(format: "Corrected: %d vertices · mean %.2f mm · max %.2f mm · median Ø %.2f mm", r.verticesMoved,
                       r.meanCorrection, r.maxCorrection, r.medianDiameter))
        } else {
            say("Not corrected (automatic mode needs ≥ \(Int(RevolutionFit.Options().autoMinimumCircularFraction * 100))% circular sections; --force corrects the ones that are).")
        }

    case "carve":
        let folder = SessionFolder(root: try rest.url(0))
        if rest.flags.contains("stats") {
            let manifest = try folder.readManifest()
            let loaded = try PartGeometry.load(folder: folder, applyCrop: false)
            guard let votes = SilhouetteCarve.votes(folder: folder, manifest: manifest, mesh: loaded.mesh, tableUp: loaded.tableUp) else {
                throw CLIError.invalid("no poses or not enough photos with a part mask (scanit masks)")
            }
            var histogram = [Int](repeating: 0, count: 11)
            for (seen, out) in zip(votes.seen, votes.outside) where seen >= 4 {
                histogram[Int((Double(out) / Double(seen) * 10).rounded(.down))] += 1
            }
            say("Photos: \(votes.cameras) · vertices seen in ≥ 4: \(histogram.reduce(0, +)) of \(votes.seen.count)")
            for (k, n) in histogram.enumerated() { say(String(format: "  outside in %3d%%+: %d", k * 10, n)) }
            // Where the vertices that would be removed inside the part volume fall (part frame, mm).
            if let crop = PartGeometry.currentCrop(folder: folder, manifest: manifest, alignment: ARKitAlignmentFile.load(folder), rawMesh: loaded.mesh) {
                let frame = PartFrame.make(manifest: manifest, mesh: loaded.mesh, tableUp: loaded.tableUp)
                let remove = SilhouetteCarve.decide(votes)
                var zs: [Double] = [], all: [Double] = []
                for (i, p) in loaded.mesh.positions.enumerated() {
                    let q = SIMD3<Double>(p)
                    guard crop.containsLaterally(q), crop.planes.allSatisfy({ $0.distance(q) >= 0 }) else { continue }
                    let z = frame.apply(q).z
                    all.append(z)
                    if remove[i] { zs.append(z) }
                }
                all.sort(); zs.sort()
                func pct(_ a: [Double], _ q: Double) -> Double { a.isEmpty ? .nan : a[min(a.count - 1, Int(Double(a.count - 1) * q))] }
                say(String(format: "  Height on the part (mm): part %.1f…%.1f · removed P0 %.1f P25 %.1f P50 %.1f P75 %.1f P100 %.1f",
                           pct(all, 0), pct(all, 1), pct(zs, 0), pct(zs, 0.25), pct(zs, 0.5), pct(zs, 0.75), pct(zs, 1)))
                // Synthetic scene with truth: is what was removed part (inside its box) or surroundings?
                if let e = manifest.markerScale, let truth = try? JSONDecoder().decode(Synth.Truth.self, from: Data(contentsOf: folder.root.appending(path: "truth/truth.json"))),
                   let size = truth.sizeInSheetFrameMillimeters {
                    let k = 1000 * e.factor, r = e.rotation
                    let t = SIMD3(e.sheetTranslationMillimeters[0], e.sheetTranslationMillimeters[1], e.sheetTranslationMillimeters[2])
                    var onPart = 0, outside = 0, onPartZ: [Double] = []
                    for (i, p) in loaded.mesh.positions.enumerated() where remove[i] {
                        let q = r.act(k * SIMD3<Double>(p)) + t
                        guard q.z > 0.3 else { continue }
                        if abs(q.x) <= Double(size[0]) / 2 + 0.6, abs(q.y) <= Double(size[1]) / 2 + 0.6, q.z <= Double(size[2]) + 0.6 {
                            onPart += 1; onPartZ.append(q.z)
                        } else { outside += 1 }
                    }
                    // Votes of what is not part inside the volume (what should go).
                    var junk = [Int](repeating: 0, count: 11), junkSeen = [Int]()
                    for (i, p) in loaded.mesh.positions.enumerated() {
                        let q0 = SIMD3<Double>(p)
                        guard crop.containsLaterally(q0), crop.planes.allSatisfy({ $0.distance(q0) >= 0 }) else { continue }
                        let q = r.act(k * q0) + t
                        guard q.z > 0.3, !(abs(q.x) <= Double(size[0]) / 2 + 0.6 && abs(q.y) <= Double(size[1]) / 2 + 0.6) else { continue }
                        let seen = Int(votes.seen[i]), out = Int(votes.outside[i])
                        junkSeen.append(seen)
                        if seen > 0 { junk[Int(Double(out) / Double(seen) * 10)] += 1 }
                    }
                    junkSeen.sort()
                    say("  Surroundings inside the volume: \(junkSeen.count) vertices (seen P50 \(junkSeen.isEmpty ? 0 : junkSeen[junkSeen.count / 2])) · outside in 0…100%: \(junk)")
                    onPartZ.sort()
                    say(String(format: "  Truth: removed on the part %d (z P50 %.1f mm, max %.1f) · outside it %d", onPart,
                               pct(onPartZ, 0.5), pct(onPartZ, 1), outside))
                }
            }
        }
        guard let carve = try SilhouetteCarve.build(folder: folder) else {
            say("Nothing was removed (no poses, no part masks, no crop, or it would remove too much of the part).")
            break
        }
        say(String(format: "Outside the silhouette: %d part vertices of %d (%.1f%%), with %d photos", carve.removedPartVertices,
                   carve.partVertices, 100 * Double(carve.removedPartVertices) / Double(max(1, carve.partVertices)), carve.cameras))

    case "bias":
        // Read-only: writes nothing to the session (safe for the real library).
        let folder = SessionFolder(root: try rest.url(0))
        let manifest = try folder.readManifest()
        guard let estimate = manifest.markerScale else { throw CLIError.invalid("the session has no scale from the calibration sheet") }
        guard let objURL = ReconOutputs.objURL(for: folder) else { throw CLIError.invalid("the session has no reconstructed mesh") }
        let obj = try OBJReader.read(url: objURL, includeTexturing: false)
        if let m = SurfaceBias.fromSheet(mesh: obj.mesh, estimate: estimate) {
            say(String(format: "Surface relative to the paper: %+.2f mm (spread %.2f mm, %.0f cm² of sheet, %d triangles)",
                       m.millimeters, m.spreadMillimeters, m.areaSquareMillimeters / 100, m.triangles))
        } else {
            say("Not enough sheet reconstructed around the part to measure.")
        }

    case "compare":
        // Synthetic session with sheet: reconstructed surface against the truth, in the sheet frame (mm).
        let folder = SessionFolder(root: try rest.url(0))
        let manifest = try folder.readManifest()
        guard let estimate = manifest.markerScale else { throw CLIError.invalid("the scale from the sheet is needed (scanit markers)") }
        guard let objURL = ReconOutputs.objURL(for: folder) else { throw CLIError.invalid("the session has no reconstructed mesh") }
        let raw = try OBJReader.read(url: objURL, includeTexturing: false).mesh
        var sceneOptions = SyntheticScene.Options()
        sceneOptions.withSheet = true
        let truthURL = folder.root.appending(path: "truth/truth.json")
        let truthInfo = try? JSONDecoder().decode(Synth.Truth.self, from: Data(contentsOf: truthURL))
        sceneOptions.part = truthInfo?.part ?? .rock
        let truthScene = try SyntheticScene(options: sceneOptions)
        let report = TruthComparison.compare(raw: raw, estimate: estimate, truth: truthScene.mesh)
        say(report.text)
        if let bracket = truthInfo?.bracket {
            // The bracket dimensions measured in the STL (what would be printed), against the nominal ones.
            say(TruthComparison.bracketDimensions(folder: folder, truth: bracket))
        }
        if let m = SurfaceBias.fromSheet(mesh: raw, estimate: estimate) {
            say(String(format: "Sheet (without truth, what the app will measure): %+.2f mm (spread %.2f, %.0f cm²)",
                       m.millimeters, m.spreadMillimeters, m.areaSquareMillimeters / 100))
        } else {
            say("Sheet: not enough sheet reconstructed to measure.")
        }

    case "help", "-h", "--help":
        say(usageText)

    default:
        throw CLIError.usage
    }
}

do {
    try await main()
} catch {
    warn("Error: \(error.localizedDescription)")
    exit(1)
}

/// Mutable value shared with `@Sendable` closures (progress in the terminal).
final class Box<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}
