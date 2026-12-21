import Foundation
import simd
import ScanCore

/// What was done to the mesh for printing. Saved in `exports/print_prep.json` next to the STL; read by the interface and
/// the AI.
public struct PrintPrepReport: Codable, Sendable, Equatable {
    public struct Repair: Codable, Sendable, Equatable {
        public var holesFilled: Int
        public var holesLeft: Int
        public var floatersRemoved: Int
        public var flippedTriangles: Int
        public var watertight: Bool
    }

    /// A known dimension before and after preparing the mesh (actual measurements on each mesh, not forecasts).
    public struct Dimension: Codable, Sendable, Equatable {
        public var id: String
        public var name: String
        public var nominal: Double
        public var tolerance: Double
        public var before: Double?
        public var after: Double?
    }

    public var prep: PrintPrep
    public var repair: Repair?
    /// Surface moved inward (mm; positive = swelling was removed) and where it came from ("dimensions", "manual").
    public var surfaceOffset: Double
    public var surfaceSource: String?
    /// Fit to the caliper dimensions (scale and surface), if there were solved dimensions.
    public var fit: DimensionFit.Result?
    /// Scale applied by the dimensions (1 = none).
    public var scaleCorrection: Double
    public var straighten: FeatureSnap.Report?
    /// Part of revolution: dents corrected (axis, how much of its height and how much it moved).
    public var revolution: RevolutionFit.Report?
    /// Fit to the photo silhouettes (visual hull).
    public var silhouette: SilhouetteFit.Report?
    /// This exact version (id) is printed instead of the scanned mesh.
    public var exactModel: String?
    /// Local touch-ups applied and vertices (or holes) that changed.
    public var meshEdits: Int?
    public var meshEditsChanged: Int?
    public var dimensions: [Dimension]
    /// RealityKit cropped the part with its own mask (inflates the surface 0.4–0.8 mm).
    public var objectMasking: Bool?
    public var notes: [String]

    public static func url(for folder: SessionFolder) -> URL { folder.exportsDirectory.appending(path: "print_prep.json") }

    public static func load(_ folder: SessionFolder) -> PrintPrepReport? {
        guard let data = try? Data(contentsOf: url(for: folder)) else { return nil }
        return try? ScanJSON.decoder().decode(PrintPrepReport.self, from: data)
    }
}

extension PrintPart {
    public struct Prepared: Sendable {
        /// The part already prepared (mesh in mm, STL frame).
        public var part: Loaded
        public var report: PrintPrepReport
        /// How far it was lowered in Z at the end to rest it on the bed (in addition to `part.frame`): to go back to the
        /// model, `frame.inverse(p + (0, 0, bedShift))`.
        public var bedShift: Double = 0
    }

    /// While it holds, "the part that is printed" is the draft of the exact model: that way the usual checks (photos,
    /// depth, topology…) work before applying it.
    @TaskLocal static var checkingDraft = false

    /// Loads the part and prepares it for printing according to `prep` (by default, the session's): repair, compensate the
    /// surface, adjust scale and surface to the caliper dimensions and, if requested, flatten faces and round holes.
    public static func prepare(folder: SessionFolder, prep override: PrintPrep? = nil, factorOverride: Double? = nil,
                               alignToSheet: Bool? = nil, convertYUpToZUp: Bool = true, placeOnBed: Bool = true) throws -> Prepared {
        var part = try load(folder: folder, factorOverride: factorOverride, alignToSheet: alignToSheet,
                            convertYUpToZUp: convertYUpToZUp, placeOnBed: placeOnBed)
        let manifest = try folder.readManifest()
        var prep = override ?? manifest.printPrep ?? PrintPrep()
        if checkingDraft, override == nil { prep.exactModel = ExactModel.draftID; prep.meshEdits = [] }
        let masking = ReconSettings.load(from: folder.exportsDirectory.appending(path: "recon_settings.json"))?.objectMasking
        var report = PrintPrepReport(prep: prep, repair: nil, surfaceOffset: 0, surfaceSource: nil, fit: nil, scaleCorrection: 1,
                                     straighten: nil, dimensions: [], objectMasking: masking, notes: [])
        var mesh = part.mesh

        // Exact version: replaces the scanned mesh. It is already closed and has its measurements: it is not repaired,
        // fitted to the silhouettes or compensated (that fixes scan defects that do not exist here).
        if let id = prep.exactModel {
            do {
                guard let exact = ExactModel.load(folder, id: id) else { throw ShapeError("exact model \(id) not found") }
                mesh = try exact.placed(folder, in: part.frame)
                report.exactModel = id
            } catch {
                report.notes.append("Printing the scanned mesh: \(error.localizedDescription).")
            }
        }
        let exact = report.exactModel != nil

        if prep.repair, !exact {
            let r = MeshRepair.repair(mesh)
            mesh = r.mesh
            report.repair = .init(holesFilled: r.report.filledHoles.count, holesLeft: r.report.holesLeft.count,
                                  floatersRemoved: r.report.removedFloaters.count, flippedTriangles: r.report.flippedTriangles,
                                  watertight: r.report.isWatertight)
        }

        // Photo silhouettes: what sticks out of the real part goes in; smooth dents are filled up to the silhouette.
        if prep.silhouette, !exact, let fitted = SilhouetteFit.apply(mesh, folder: folder, frame: part.frame) {
            mesh = fitted.mesh
            report.silhouette = fitted.report
            report.notes.append("Silhouettes: " + fitted.report.text)
        }

        // Part of revolution: each circular cross section to its radius (the dents in smooth areas do not belong to the
        // part).
        if prep.revolution != .off, !exact {
            let fitted = RevolutionFit.apply(mesh, force: prep.revolution == .on)
            if let r = fitted.report {
                mesh = fitted.mesh
                report.revolution = r
            }
        }

        // Known dimensions measured on this mesh (same system as the STL).
        let dimensions = manifest.knownDimensions
        func measure(_ m: TriangleMesh) -> (results: [KnownDimensionResult], features: MeshFeatures) {
            let features = FeatureExtractor.extract(m)
            let analysis = MeshAnalyzer.analyze(m)
            let main = analysis.components.first
            let bounds = (min: main?.boundsMin.simd ?? analysis.boundsMin.simd, max: main?.boundsMax.simd ?? analysis.boundsMax.simd)
            let results = KnownDimensionChecker.evaluate(dimensions, features: features, toPart: part.frame.apply,
                                                         mmPerModelUnit: part.frame.scale, partBounds: bounds)
            return (results, features)
        }
        var before: [KnownDimensionResult] = []
        if !dimensions.isEmpty {
            let (results, features) = measure(mesh)
            before = results
            let observations = results.compactMap { r -> DimensionFit.Observation? in
                guard let m = r.measuredMillimeters else { return nil }
                return DimensionFit.Observation(id: r.id, measured: m, nominal: r.nominalMillimeters,
                                                sigma: max(0.02, r.toleranceMillimeters / 2),
                                                surfaceSign: DimensionFit.surfaceSign(for: r, features: features))
            }
            if prep.fitToDimensions, !observations.isEmpty {
                // What is known before looking at the dimensions: the scale comes from the sheet/LiDAR (±0.3%) and the
                // surface, depending on how it was reconstructed (with the RealityKit mask it comes out inflated).
                let offsetPrior = masking == false ? DimensionFit.Prior(mean: 0, sigma: 0.15) : DimensionFit.Prior(mean: 0.5, sigma: 0.4)
                // The scale is only as good as its source: sheet or LiDAR ±0.3%, but the ARKit trajectory (iPhone without
                // LiDAR or sheet) ±1.5%. With a fixed ±0.3%, a diameter dimension barely corrected the ARKit scale and the
                // surface absorbed it.
                let scaleSigma = max(0.003, ScalePrecision.estimate(manifest)?.relative ?? 0.003)
                report.fit = DimensionFit.solve(observations, scalePrior: .init(mean: 1, sigma: scaleSigma), offsetPrior: offsetPrior)
            }
        }

        // Surface: move inward whatever is swollen.
        switch prep.surface {
        case .off: break
        case .manual(let v):
            report.surfaceOffset = v
            report.surfaceSource = "manual"
        case .auto:
            if !exact, let fit = report.fit, fit.offsetConstrained, abs(fit.offset) >= 0.02 {
                report.surfaceOffset = fit.offset
                report.surfaceSource = "dimensions"
            }
        }
        if abs(report.surfaceOffset) >= 0.01 {
            mesh = SurfaceOffset.apply(mesh, distance: -report.surfaceOffset).mesh
        }
        // Scale from the dimensions, only if they determine it and it is credible (a wrongly marked dimension must not
        // deform the part).
        if let fit = report.fit, fit.scaleConstrained, abs(fit.scale - 1) > 1e-4 {
            if abs(fit.scale - 1) < 0.03 {
                report.scaleCorrection = 1 / fit.scale
                let b = mesh.bounds
                let pivot = SIMD3<Float>((b.min.x + b.max.x) / 2, (b.min.y + b.max.y) / 2, b.min.z)
                let k = Float(report.scaleCorrection)
                mesh.positions = mesh.positions.map { pivot + ($0 - pivot) * k }
            } else {
                report.notes.append(String(format: "The dimensions ask for a %.1f%% scale change: too much; check that they are marked correctly.",
                                           (fit.scale - 1) * 100))
            }
        }
        if prep.straighten {
            let (features, labels) = FeatureExtractor.extractLabeled(mesh)
            // Holes and bosses with a diameter dimension: exactly to the caliper value.
            var targets: [String: Double] = [:]
            if !dimensions.isEmpty {
                let results = KnownDimensionChecker.evaluate(dimensions.filter { $0.kind == .diameter }, features: features,
                                                             toPart: { part.frame.apply($0) }, mmPerModelUnit: part.frame.scale,
                                                             partBounds: (min: .zero, max: .zero))
                for r in results { if let id = r.featureIDs.first { targets[id] = r.nominalMillimeters } }
            }
            let snapped = FeatureSnap.apply(mesh, features: features, labels: labels, diameterTargets: targets)
            mesh = snapped.mesh
            report.straighten = snapped.report
        }
        var bedShift = 0.0
        func rest() {
            guard placeOnBed, let minZ = mesh.positions.map(\.z).min(), abs(minZ) > 1e-6 else { return }
            mesh.positions = mesh.positions.map { SIMD3($0.x, $0.y, $0.z - minZ) }
            bedShift += Double(minZ)
        }
        rest()
        // Local touch-ups (dents, bumps, large holes): in the STL frame, which is where they were marked.
        if !prep.meshEdits.isEmpty {
            if placeOnBed {
                var changed = 0
                for edit in prep.meshEdits {
                    let r = edit.apply(to: mesh)
                    mesh = r.mesh
                    changed += r.changed
                }
                report.meshEdits = prep.meshEdits.count
                report.meshEditsChanged = changed
                // Made on another reconstruction (it was processed again): exact shapes are refitted on their own; area
                // touch-ups are applied where they were.
                let current = AssistantEditLog.reconstructionStamp(folder)
                let stale = prep.meshEdits.filter { $0.reconstruction != nil && $0.reconstruction != current }
                if !stale.isEmpty {
                    let zones = stale.filter { $0.refit != true && $0.operation != .fillHoles }.count
                    report.notes.append("\(stale.count) touch-up(s) were made on the previous reconstruction: the exact faces and cylinders were refitted to the new one"
                        + (zones > 0 ? "; \(zones) area ones (flatten, smooth, round) were applied where they were: ask the AI to review the part." : "."))
                }
                rest()
            } else {
                report.notes.append("Local touch-ups are only applied with the part resting on the bed (STL frame).")
            }
        }
        if !dimensions.isEmpty {
            let after = measure(mesh).results
            report.dimensions = dimensions.map { d in
                PrintPrepReport.Dimension(id: d.id, name: d.name, nominal: d.nominalMillimeters, tolerance: d.toleranceMillimeters,
                                          before: before.first { $0.id == d.id }?.measuredMillimeters,
                                          // The distance between marked points comes from the points, not the mesh: only
                                          // the scale affects it.
                                          after: d.kind == .distance
                                            ? before.first { $0.id == d.id }?.measuredMillimeters.map { $0 * report.scaleCorrection }
                                            : after.first { $0.id == d.id }?.measuredMillimeters)
            }
        }
        if masking == true, report.surfaceSource == nil, !exact {
            report.notes.append("Reconstructed with the RealityKit crop, which inflates the surface 0.4–0.8 mm: measure a dimension with calipers to compensate for it, or process again (guided captures are already processed without it).")
        }
        part.mesh = mesh
        return Prepared(part: part, report: report, bedShift: bedShift)
    }
}
