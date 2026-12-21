import CoreGraphics
import Foundation
import ImageIO
import ScanCore
import simd

/// Problem detected by deterministic rules (no LLM). The AI uses them as a starting point.
public struct DiagnosticIssue: Codable, Sendable, Equatable, Identifiable {
    public enum Severity: String, Codable, Sendable, CaseIterable, Comparable {
        case critical, warning, info

        public static func < (a: Severity, b: Severity) -> Bool {
            let order: [Severity] = [.critical, .warning, .info]
            return order.firstIndex(of: a)! < order.firstIndex(of: b)!
        }
    }

    public var id: String
    public var severity: Severity
    /// coverage, holes, floaters, capture, reconstruction, scale, dimensions
    public var category: String
    public var message: String
    /// Citable IDs: zones `Z1`, holes `H1`, components `K2`, features `P1`/`C1`, dimensions `D1`.
    public var evidence: [String]
    public var recommendation: String

    public init(id: String, severity: Severity, category: String, message: String, evidence: [String], recommendation: String) {
        self.id = id
        self.severity = severity
        self.category = category
        self.message = message
        self.evidence = evidence
        self.recommendation = recommendation
    }
}

/// `exports/diagnostics.json`: everything measurable in the session, in mm and in the STL coordinate system.
public struct DiagnosticsReport: Codable, Sendable {
    public static let version = 1

    public struct CaptureSummary: Codable, Sendable {
        public var captureMode: String
        public var depthSource: String
        public var shots: Int
        public var active: Int
        public var excluded: Int
        public var depthShots: Int
        public var maskShots: Int
        /// Active shots per ring and 15° yaw sectors covered (out of 24).
        public var ringShots: [String: Int]
        public var ringSectors: [String: Int]
        public var sharpnessMedian: Double?
        public var sharpnessP10: Double?
        public var excludedReasons: [String: Int]
    }

    public struct ReconstructionSummary: Codable, Sendable {
        public var settings: String
        public var wallSeconds: Double
        public var peakMemoryGB: Double
        public var inputSamples: Int
        public var invalidSamples: Int
        public var skippedSamples: Int
        public var automaticDownsampling: Bool
        public var stitchingIncomplete: Bool
    }

    public struct ScaleSummary: Codable, Sendable {
        public struct Entry: Codable, Sendable {
            public var source: String
            public var factor: Double
            public var note: String
        }

        public var factor: Double
        public var source: String
        public var alignedToSheet: Bool
        public var available: [Entry]
        /// Largest relative difference between the current scale and the other sources.
        public var maxCrossCheckDifference: Double?
    }

    public struct ImageRef: Codable, Sendable, Equatable {
        public var id: String
        public var view: ViewRenderer.View
        public var mode: ViewRenderer.Mode
        public var file: String
    }

    public var version = DiagnosticsReport.version
    public var generatedAt: Date
    public var sessionName: String
    public var units = "mm"
    public var frame: String
    public var capture: CaptureSummary
    public var reconstruction: ReconstructionSummary?
    public var scale: ScaleSummary
    public var mesh: MeshAnalysis
    public var features: MeshFeatures
    public var coverage: CoverageReport?
    public var knownDimensions: [KnownDimensionResult]
    public var issues: [DiagnosticIssue]
    public var images: [ImageRef]
    public var notes: [String]
}

public enum Diagnostics {
    /// State needed to render more views later (`render_view` tool).
    public struct Context: @unchecked Sendable {
        public var report: DiagnosticsReport
        public var frame: PartFrame
        public var scene: ViewRenderer.Scene
        public var cameras: [PartCamera]
        public var folder: SessionFolder
    }

    public static func reportURL(_ folder: SessionFolder) -> URL { folder.exportsDirectory.appending(path: "diagnostics.json") }
    public static func imagesDirectory(_ folder: SessionFolder) -> URL {
        folder.exportsDirectory.appending(path: "diagnostics", directoryHint: .isDirectory)
    }

    /// Images that are always generated (the AI can ask for others).
    public static let standardImages: [(ViewRenderer.View, ViewRenderer.Mode)] = [
        (.iso, .texture), (.front, .texture), (.top, .texture),
        (.iso, .coverage), (.bottom, .coverage), (.top, .coverage), (.front, .coverage), (.back, .coverage),
        (.iso, .features), (.top, .features),
    ]

    public static func run(folder: SessionFolder, renderImages: Bool = true,
                           progress: (@Sendable (String) -> Void)? = nil) throws -> Context {
        let manifest = try folder.readManifest()
        progress?("Reading the mesh")
        // The same mesh as the STL: cropped with the guided capture volume and oriented with the real table.
        let loaded = try PartGeometry.load(folder: folder, includeTexturing: true)
        let obj = loaded.textured!
        let frame = PartFrame.make(manifest: manifest, mesh: loaded.mesh, tableUp: loaded.tableUp)
        let part = frame.transform(loaded.mesh)

        progress?("Analyzing the topology")
        let analysis = MeshAnalyzer.analyze(part)
        progress?("Detecting flat faces and cylinders")
        let (features, labels) = FeatureExtractor.extractLabeled(part)

        var notes: [String] = []
        var cameras: [PartCamera] = []
        var coverage: CoverageAnalyzer.Result?
        if let data = try? Data(contentsOf: folder.posesURL), let poses = try? ScanJSON.decoder().decode(PoseFile.self, from: data) {
            progress?("Computing camera coverage")
            let (cams, focalSource) = Self.cameras(folder: folder, manifest: manifest, poses: poses, frame: frame,
                                                   refined: manifest.printPrep?.exactModel != nil)
            cameras = cams
            coverage = CoverageAnalyzer.analyze(partMesh: part, cameras: cams, focalSource: focalSource)
        } else {
            notes.append("No camera poses (exports/poses.json): coverage was not computed. Reconstruct with pose output.")
        }

        let main = analysis.components.first
        let bounds = (min: main?.boundsMin.simd ?? analysis.boundsMin.simd, max: main?.boundsMax.simd ?? analysis.boundsMax.simd)
        let dims = KnownDimensionChecker.evaluate(manifest.knownDimensions, features: features, toPart: frame.apply,
                                                  mmPerModelUnit: frame.scale, partBounds: bounds)
        let capture = captureSummary(folder: folder, manifest: manifest)
        let reconstruction = reconstructionSummary(folder: folder)
        let scale = scaleSummary(manifest: manifest, frame: frame)
        if let c = loaded.cropReport {
            notes.append("Cropped with the guided capture volume: \(c.trianglesBefore - c.trianglesAfter + c.capTriangles) surrounding triangles removed, \(c.componentsRemoved) loose chunks deleted\(c.capTriangles > 0 ? ", base closed with a flat cap" : "").")
        }
        if frame.source == .none { notes.append("No metric scale: the measurements are in RealityKit units × 1000, not real mm.") }

        var report = DiagnosticsReport(
            generatedAt: Date(), sessionName: manifest.name,
            frame: frame.alignedToSheet ? "part resting as it stood on the sheet; Z up, in mm"
                : frame.alignedToTable ? "part resting as it stood on the table (ARKit vertical); Z up, in mm"
                : "Z up (rotated from RealityKit's Y up), in mm, centered and resting on Z = 0",
            capture: capture, reconstruction: reconstruction, scale: scale, mesh: analysis, features: features,
            coverage: coverage?.report, knownDimensions: dims, issues: [], images: [], notes: notes)
        report.issues = issues(report: report, manifest: manifest)

        let scene = ViewRenderer.Scene(mesh: part, textured: obj, frame: frame, triangleViews: coverage?.triangleViews,
                                       featureLabels: labels, features: features)
        var context = Context(report: report, frame: frame, scene: scene, cameras: cameras, folder: folder)
        if renderImages {
            let dir = imagesDirectory(folder)
            try? FileManager.default.removeItem(at: dir)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for (view, mode) in standardImages where mode != .coverage || coverage != nil {
                progress?("Rendering \(view.displayName) · \(mode.rawValue)")
                let image = try ViewRenderer.render(scene, view: view, mode: mode)
                let name = "\(view.rawValue)-\(mode.rawValue).png"
                try ViewRenderer.writePNG(image, to: dir.appending(path: name))
                context.report.images.append(.init(id: "\(view.rawValue)-\(mode.rawValue)", view: view, mode: mode,
                                                   file: "exports/diagnostics/\(name)"))
            }
        }
        try ScanJSON.encoder().encode(context.report).write(to: reportURL(folder), options: .atomic)
        return context
    }

    // MARK: - Cameras

    /// - Parameter refined: with the poses repositioned when fitting the exact model (`CameraRefinement`), if there are
    ///   any. Only for comparing that model: the scanned mesh is consistent with RealityKit's.
    public static func cameras(folder: SessionFolder, manifest: SessionManifest, poses: PoseFile, frame: PartFrame,
                               refined: Bool = false) -> ([PartCamera], String) {
        let refinement = refined ? CameraRefinement.load(folder, poses: poses) : nil
        let shots = Dictionary(manifest.shots.map { ($0.index, $0) }, uniquingKeysWith: { a, _ in a })
        let frameRotation = simd_double3x3(frame.rotation)
        let convention = manifest.markerScale?.convention ?? .openGL
        var sources = Set<String>()
        var cameras: [PartCamera] = []
        for entry in poses.entries {
            guard let shot = shots[entry.id] else { continue }
            let url = try? folder.resolve(shot.frameFile)
            let size = shot.imageSize ?? url.flatMap(uprightSize) ?? PixelSize(width: 4032, height: 3024)
            let longSide = Double(max(size.width, size.height))
            var fx: Double, fy: Double, cx = Double(size.width) / 2, cy = Double(size.height) / 2
            if let k = shot.intrinsics?.scaled(to: size) {
                (fx, fy, cx, cy) = (k.fx, k.fy, k.cx, k.cy)
                sources.insert("known")
            } else if let fn = manifest.markerScale?.focalNormalized {
                fx = fn * longSide; fy = fx
                sources.insert("sheet")
            } else if let f35 = url.flatMap(focal35) {
                let diag = Double(size.width * size.width + size.height * size.height).squareRoot()
                fx = f35 * diag / 43.27; fy = fx
                sources.insert("exif")
            } else {
                fx = 0.8 * longSide; fy = fx
                sources.insert("assumed")
            }
            let q = entry.pose.quaternion
            let rq = simd_quatd(ix: Double(q.imag.x), iy: Double(q.imag.y), iz: Double(q.imag.z), r: Double(q.real))
            let move = refinement?.moves[entry.id]
            let center = SIMD3<Double>(entry.pose.translation), turn = move?.quaternion ?? simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
            let camera = PartCamera(shotIndex: entry.id, center: frame.apply(move?.apply(center) ?? center), rotation: frameRotation * simd_double3x3(turn * rq),
                                    fx: fx, fy: fy, cx: cx, cy: cy, width: Double(size.width), height: Double(size.height), convention: convention)
            cameras.append(move?.lens?.apply(camera) ?? camera)
        }
        return (cameras, sources.sorted().joined(separator: "+"))
    }

    static func uprightSize(_ url: URL) -> PixelSize? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let orientation = props[kCGImagePropertyOrientation] as? Int ?? 1
        return orientation >= 5 ? PixelSize(width: h, height: w) : PixelSize(width: w, height: h)
    }

    static func focal35(_ url: URL) -> Double? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any],
              let f = (exif[kCGImagePropertyExifFocalLenIn35mmFilm] as? NSNumber)?.doubleValue, f > 0 else { return nil }
        return f
    }

    // MARK: - Summaries

    static func captureSummary(folder: SessionFolder, manifest: SessionManifest) -> DiagnosticsReport.CaptureSummary {
        let active = manifest.activeShots
        var ringShots: [String: Int] = [:], ringSectors: [String: Set<Int>] = [:]
        for s in active {
            ringShots[s.ring.rawValue, default: 0] += 1
            if let yaw = s.yawDegrees { ringSectors[s.ring.rawValue, default: []].insert(Int(yaw / 15) % 24) }
        }
        let sharp = active.compactMap { folder.readMeta(index: $0.index)?.quality?.sharpnessScore }.sorted()
        var reasons: [String: Int] = [:]
        for s in manifest.shots where s.excluded {
            let r = (s.exclusionReason ?? "Excluded").components(separatedBy: " (").first ?? "Excluded"
            reasons[r, default: 0] += 1
        }
        return .init(captureMode: manifest.captureMode.displayName, depthSource: manifest.depthSource.rawValue,
                     shots: manifest.shots.count, active: active.count, excluded: manifest.shots.count - active.count,
                     depthShots: active.filter { $0.depthFile != nil }.count, maskShots: active.filter { $0.maskFile != nil }.count,
                     ringShots: ringShots, ringSectors: ringSectors.mapValues(\.count),
                     sharpnessMedian: sharp.isEmpty ? nil : sharp[sharp.count / 2],
                     sharpnessP10: sharp.isEmpty ? nil : sharp[sharp.count / 10], excludedReasons: reasons)
    }

    static func reconstructionSummary(folder: SessionFolder) -> DiagnosticsReport.ReconstructionSummary? {
        guard let data = try? Data(contentsOf: folder.benchURL),
              let b = try? ScanJSON.decoder().decode(BenchRecord.self, from: data) else { return nil }
        return .init(settings: b.settingsSummary, wallSeconds: b.wallSeconds, peakMemoryGB: Double(b.peakMemoryBytes) / 1_073_741_824,
                     inputSamples: b.inputSamples, invalidSamples: b.invalidSamples, skippedSamples: b.skippedSamples,
                     automaticDownsampling: b.automaticDownsampling, stitchingIncomplete: b.stitchingIncomplete)
    }

    static func scaleSummary(manifest: SessionManifest, frame: PartFrame) -> DiagnosticsReport.ScaleSummary {
        var entries: [DiagnosticsReport.ScaleSummary.Entry] = []
        if let m = manifest.markerScale {
            entries.append(.init(source: "markers", factor: m.factor, note: String(
                format: "sheet: residual %.2f mm RMS (max %.2f), %d markers, H/V distortion %@, sheet %@",
                m.residualRMSMillimeters, m.residualMaxMillimeters, m.markersUsed,
                m.anisotropy.map { String(format: "%+.2f%%", $0 * 100) } ?? "—", !m.sheet.isMeasured ? "NOT measured" : m.sheet.isMeasuredByHand ? "measured" : "with its size calculated, not measured")))
        }
        if let d = manifest.depthScale {
            entries.append(.init(source: "lidar", factor: d.factor, note: String(
                format: "LiDAR: residual %.2f mm RMS, P90 %.2f mm, %d shots", d.residualRMSMillimeters, d.residualP90Millimeters, d.shotsUsed)))
        }
        if let c = manifest.calibration {
            entries.append(.init(source: "caliper", factor: c.factor, note: String(format: "calipers: %.2f mm between 2 points", c.measuredMillimeters)))
        }
        let others = entries.filter { $0.source != frame.source.rawValue }.map { abs($0.factor - frame.factor) / frame.factor }
        return .init(factor: frame.factor, source: frame.source.rawValue, alignedToSheet: frame.alignedToSheet, available: entries,
                     maxCrossCheckDifference: others.max())
    }

    // MARK: - Rules

    static func issues(report r: DiagnosticsReport, manifest: SessionManifest) -> [DiagnosticIssue] {
        var out: [DiagnosticIssue] = []
        func add(_ s: DiagnosticIssue.Severity, _ cat: String, _ msg: String, _ ev: [String], _ rec: String) {
            out.append(DiagnosticIssue(id: "", severity: s, category: cat, message: msg, evidence: ev, recommendation: rec))
        }
        let totalArea = r.mesh.surfaceArea

        // Scale
        let sheetSize = r.scale.source == "markers" ? SheetSizeEvidence(manifest) : nil, sheetWarning = sheetSize?.warning
        switch r.scale.source {
        case "none":
            add(.critical, "scale", "The mesh has no metric scale: the measurements are not real millimeters.", [],
                "Use the calibration sheet (any iPhone), LiDAR or the 2-point caliper calibration.")
        case "markers":
            if let m = manifest.markerScale {
                if let sheetWarning {
                    add(abs((sheetSize?.ratio ?? 1) - 1) > 0.04 ? .critical : .warning, "scale", sheetWarning, [], "Measure A–B and C–D with a ruler and enter them in Inspector › Scale: the size of the whole part depends on it.")
                } else if m.sheet.method == .estimated {
                    add(.warning, "scale", "The size of the calibration sheet is calculated (A–B and C–D of about \(SheetSizeEvidence.describe(m.sheet)) instead of 140), not measured: ±1.5%.",
                        [], "Measure A–B and C–D with a ruler and enter them in Inspector › Scale.")
                } else if !m.sheet.isMeasured {
                    add(.warning, "scale", "The calibration sheet is not measured: the scale inherits the printer's error (usually 0.5–1.5%).",
                        [], "Measure A–B and C–D with calipers and compute the sheet scale again.")
                }
                if m.residualRMSMillimeters > 0.5 {
                    add(.warning, "scale", String(format: "High sheet residual: %.2f mm RMS.", m.residualRMSMillimeters), [],
                        "Check that the sheet was flat and still; repeat the capture with the sheet stuck to a rigid surface.")
                }
                if let a = m.anisotropy, abs(a) > 0.003, m.sheet.isMeasured {
                    add(.warning, "scale", String(format: "The sheet is distorted %.2f%% between axes even though it is measured.", a * 100), [],
                        "Check the A–B and C–D measurements; the sheet may be wavy.")
                }
            }
        default: break
        }
        if r.scale.available.count == 1 {
            add(.info, "scale", "There is only one scale source: there is no cross-check.", [],
                "Measure a known dimension with calipers (Model tab) to verify the scale.")
        } else if sheetWarning == nil, let d = r.scale.maxCrossCheckDifference, d > 0.01 {
            add(.warning, "scale", String(format: "The scale sources disagree by %.1f%%.", d * 100), [],
                "Check the caliper measurement and the sheet one; use the source with the smaller residual.")
        }

        // Coverage
        if let cov = r.coverage {
            for z in cov.regions where z.areaSquareCentimeters * 100 > max(25, 0.01 * totalArea) {
                let share = z.areaSquareCentimeters * 100 / max(totalArea, 1e-9)
                let isBase = z.direction.hasPrefix("base")
                let severity: DiagnosticIssue.Severity = (isBase && z.maxViews == 0 && share > 0.05) || share > 0.15 ? .critical : .warning
                add(severity, "coverage",
                    String(format: "Zone %@ poorly seen: %.1f cm² (%.0f%% of the surface), max. %d cameras.", z.direction,
                           z.areaSquareCentimeters, share * 100, z.maxViews),
                    [z.id],
                    isBase ? "No photo shows the underside: it is left flat. If it isn't, do a pass with the part flipped (“Flipped” ring), or ask the iPhone for the bottom in Export."
                        : "Add shots looking at that zone (\(z.direction)) from the low or detail ring, with ≥ 70% overlap.")
            }
            if cov.fractionWellSeen < 0.6 {
                add(.warning, "coverage", String(format: "Only %.0f%% of the surface is well seen (≥ 3 cameras head-on).",
                                                 cov.fractionWellSeen * 100), [],
                    "Complete the low, 45° and top rings (about 24 positions per ring).")
            }
        }

        // Mesh
        let bigHoles = r.mesh.holes.filter { $0.perimeter > 10 }
        if !bigHoles.isEmpty {
            add(bigHoles.contains { $0.perimeter > 60 } ? .warning : .info, "holes",
                "The mesh has \(r.mesh.holes.count) hole(s); the largest is \(String(format: "%.0f", bigHoles[0].perimeter)) mm in perimeter.",
                bigHoles.prefix(5).map(\.id),
                "Slicers close small holes; for large ones, capture more shots of that zone or close them before printing.")
        }
        let floaters = r.mesh.components.filter(\.isFloater)
        if !floaters.isEmpty {
            add(.info, "floaters", "\(floaters.count) small loose piece(s): reconstruction noise.", floaters.prefix(5).map(\.id),
                "“Repair the mesh” removes them on export (Inspector › Export).")
        }

        // Reconstruction and capture
        if let rec = r.reconstruction {
            if rec.automaticDownsampling {
                add(.warning, "reconstruction", "RealityKit downscaled the photos for lack of memory (.automaticDownsampling).", [],
                    "Turn on controlled downscaling to 6048 or 4032 px in the Reconstruction tab.")
            }
            if rec.stitchingIncomplete {
                add(.critical, "reconstruction", "Incomplete stitching: parts of the object could not be linked.", [],
                    "Add intermediate shots between rings and raise the feature sensitivity to “High”.")
            }
            if rec.invalidSamples + rec.skippedSamples > 0 {
                add(.info, "reconstruction", "\(rec.invalidSamples) invalid photo(s) and \(rec.skippedSamples) skipped by RealityKit.", [],
                    "Check in the Photos tab whether they are blurry or out of focus.")
            }
        }
        let c = r.capture
        // A complete guided dome (≈ 60 well-spread photos) is enough; the warning is for handheld captures or half domes.
        let domes = manifest.guided?.passes ?? []
        let domeDone = !domes.isEmpty && domes.allSatisfy { pass in
            Double(pass.capturedTargets.count + (pass.skippedTargets?.count ?? 0)) >= 0.9 * Double(max(1, pass.targetsTotal))
        }
        if domeDone ? c.active < 40 : c.active < 60 {
            add(.warning, "capture", domeDone
                ? "Few active photos (\(c.active)) after discarding the blurry ones: the dome asked for \(domes.map(\.targetsTotal).reduce(0, +))."
                : "Few active photos (\(c.active)); with 60 or more well spread (3 complete rings) the mesh comes out more complete.", [],
                domeDone ? "Retake the points of the discarded photos (more light or steadier)."
                    : "Use guided capture (60-point dome) or do 2–3 complete rings and detail passes.")
        }
        if c.excluded > max(5, c.shots / 10) {
            add(.info, "capture", "\(c.excluded) photos excluded during curation.", [], "Check stability and light (blurry or blown-out photos).")
        }

        // Dimensions
        for d in r.knownDimensions {
            switch d.status {
            case .outOfTolerance:
                let dev = d.deviationMillimeters ?? 0
                add(abs(dev) > 3 * d.toleranceMillimeters ? .critical : .warning, "dimensions",
                    String(format: "%@ (%@): measured %.2f mm, nominal %.2f ± %.2f (deviation %+.2f mm).", d.name, d.id,
                           d.measuredMillimeters ?? 0, d.nominalMillimeters, d.toleranceMillimeters, dev),
                    [d.id] + d.featureIDs,
                    "If all dimensions deviate in the same proportion, check the scale; if only this one, check the coverage of that zone.")
            case .unresolved:
                add(.info, "dimensions", "\(d.name) (\(d.id)) could not be measured: \(d.note ?? "no reference").", [d.id],
                    "Mark the dimension in the viewer or ask your connected AI to find the feature.")
            case .ok:
                break
            }
        }

        out.sort { $0.severity < $1.severity }
        for i in out.indices { out[i].id = "I\(i + 1)" }
        return out
    }
}
