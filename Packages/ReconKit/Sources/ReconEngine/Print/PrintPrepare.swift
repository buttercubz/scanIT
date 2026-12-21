import Foundation
import simd
import ScanCore

/// Lo que se hizo a la malla para imprimir. Se guarda en `exports/print_prep.json` junto al STL; lo leen la interfaz y
/// la IA.
public struct PrintPrepReport: Codable, Sendable, Equatable {
    public struct Repair: Codable, Sendable, Equatable {
        public var holesFilled: Int
        public var holesLeft: Int
        public var floatersRemoved: Int
        public var flippedTriangles: Int
        public var watertight: Bool
    }

    /// Una cota conocida antes y después de preparar la malla (medidas reales sobre cada malla, no previsiones).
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
    /// Superficie desplazada hacia dentro (mm; positivo = se quitó inflado) y de dónde salió ("cotas", "manual").
    public var surfaceOffset: Double
    public var surfaceSource: String?
    /// Ajuste a las cotas del calibre (escala y superficie), si había cotas resueltas.
    public var fit: DimensionFit.Result?
    /// Escala aplicada por las cotas (1 = ninguna).
    public var scaleCorrection: Double
    public var straighten: FeatureSnap.Report?
    /// Pieza de revolución: abolladuras corregidas (eje, cuánto de su altura y cuánto se movió).
    public var revolution: RevolutionFit.Report?
    /// Ajuste a las siluetas de las fotos (envolvente visual).
    public var silhouette: SilhouetteFit.Report?
    /// Se imprime esta versión exacta (id) en lugar de la malla escaneada.
    public var exactModel: String?
    /// Retoques locales aplicados y vértices (o huecos) que cambiaron.
    public var meshEdits: Int?
    public var meshEditsChanged: Int?
    public var dimensions: [Dimension]
    /// RealityKit recortó la pieza con su propia máscara (infla la superficie 0,4–0,8 mm).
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
        /// La pieza ya preparada (malla en mm, sistema del STL).
        public var part: Loaded
        public var report: PrintPrepReport
        /// Lo que se bajó en Z al final para apoyarla en la cama (además de `part.frame`): para volver al modelo,
        /// `frame.inverse(p + (0, 0, bedShift))`.
        public var bedShift: Double = 0
    }

    /// Mientras vale, «la pieza que se imprime» es el borrador del modelo exacto: así las comprobaciones de siempre (fotos,
    /// profundidad, topología…) sirven antes de aplicarlo.
    @TaskLocal static var checkingDraft = false

    /// Carga la pieza y la prepara para imprimir según `prep` (por defecto, la de la sesión): reparar, compensar la
    /// superficie, ajustar escala y superficie a las cotas del calibre y, si se pide, aplanar caras y redondear agujeros.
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

        // Versión exacta: sustituye a la malla escaneada. Ya es cerrada y con sus medidas: no se repara, ni se ajusta a las
        // siluetas, ni se compensa (eso corrige defectos del escaneo que aquí no hay).
        if let id = prep.exactModel {
            do {
                guard let exact = ExactModel.load(folder, id: id) else { throw ShapeError("no se encuentra el modelo exacto \(id)") }
                mesh = try exact.placed(folder, in: part.frame)
                report.exactModel = id
            } catch {
                report.notes.append("Se imprime la malla escaneada: \(error.localizedDescription).")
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

        // Siluetas de las fotos: lo que se sale de la pieza real, dentro; las abolladuras lisas, rellenas hasta la silueta.
        if prep.silhouette, !exact, let fitted = SilhouetteFit.apply(mesh, folder: folder, frame: part.frame) {
            mesh = fitted.mesh
            report.silhouette = fitted.report
            report.notes.append("Siluetas: " + fitted.report.text)
        }

        // Pieza de revolución: cada sección circular a su radio (las abolladuras de las zonas lisas no son de la pieza).
        if prep.revolution != .off, !exact {
            let fitted = RevolutionFit.apply(mesh, force: prep.revolution == .on)
            if let r = fitted.report {
                mesh = fitted.mesh
                report.revolution = r
            }
        }

        // Cotas conocidas medidas sobre esta malla (mismo sistema que el STL).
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
                // Lo que se sabe antes de mirar las cotas: la escala viene de la hoja/LiDAR (±0,3 %) y la superficie,
                // según cómo se reconstruyó (con la máscara de RealityKit sale inflada).
                let offsetPrior = masking == false ? DimensionFit.Prior(mean: 0, sigma: 0.15) : DimensionFit.Prior(mean: 0.5, sigma: 0.4)
                // La escala es tan buena como su fuente: hoja o LiDAR ±0,3 %, pero la trayectoria de ARKit (iPhone sin
                // LiDAR ni hoja) ±1,5 %. Con ±0,3 % fijo, una cota de diámetro apenas corregía la escala de ARKit y
                // se la llevaba la superficie.
                let scaleSigma = max(0.003, ScalePrecision.estimate(manifest)?.relative ?? 0.003)
                report.fit = DimensionFit.solve(observations, scalePrior: .init(mean: 1, sigma: scaleSigma), offsetPrior: offsetPrior)
            }
        }

        // Superficie: hacia dentro lo que esté inflada.
        switch prep.surface {
        case .off: break
        case .manual(let v):
            report.surfaceOffset = v
            report.surfaceSource = "manual"
        case .auto:
            if !exact, let fit = report.fit, fit.offsetConstrained, abs(fit.offset) >= 0.02 {
                report.surfaceOffset = fit.offset
                report.surfaceSource = "cotas"
            }
        }
        if abs(report.surfaceOffset) >= 0.01 {
            mesh = SurfaceOffset.apply(mesh, distance: -report.surfaceOffset).mesh
        }
        // Escala de las cotas, solo si la determinan y es creíble (una cota mal marcada no debe deformar la pieza).
        if let fit = report.fit, fit.scaleConstrained, abs(fit.scale - 1) > 1e-4 {
            if abs(fit.scale - 1) < 0.03 {
                report.scaleCorrection = 1 / fit.scale
                let b = mesh.bounds
                let pivot = SIMD3<Float>((b.min.x + b.max.x) / 2, (b.min.y + b.max.y) / 2, b.min.z)
                let k = Float(report.scaleCorrection)
                mesh.positions = mesh.positions.map { pivot + ($0 - pivot) * k }
            } else {
                report.notes.append(String(format: "Las cotas piden cambiar la escala un %.1f %%: demasiado; revisa que estén bien marcadas.",
                                           (fit.scale - 1) * 100))
            }
        }
        if prep.straighten {
            let (features, labels) = FeatureExtractor.extractLabeled(mesh)
            // Agujeros y resaltes con cota de diámetro: exactamente al valor del calibre.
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
        // Retoques locales (hoyos, bultos, huecos grandes): en el sistema del STL, que es donde se señalaron.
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
                // Hechos sobre otra reconstrucción (se volvió a procesar): las formas exactas se reajustan solas; los
                // retoques de zona se aplican donde estaban.
                let current = AssistantEditLog.reconstructionStamp(folder)
                let stale = prep.meshEdits.filter { $0.reconstruction != nil && $0.reconstruction != current }
                if !stale.isEmpty {
                    let zones = stale.filter { $0.refit != true && $0.operation != .fillHoles }.count
                    report.notes.append("\(stale.count) retoque(s) se hicieron sobre la reconstrucción anterior: las caras y cilindros exactos se reajustaron a la nueva"
                        + (zones > 0 ? "; \(zones) de zona (aplanar, suavizar, redondear) se aplicaron donde estaban: pide a la IA que revise la pieza." : "."))
                }
                rest()
            } else {
                report.notes.append("Los retoques locales solo se aplican con la pieza apoyada en la cama (sistema del STL).")
            }
        }
        if !dimensions.isEmpty {
            let after = measure(mesh).results
            report.dimensions = dimensions.map { d in
                PrintPrepReport.Dimension(id: d.id, name: d.name, nominal: d.nominalMillimeters, tolerance: d.toleranceMillimeters,
                                          before: before.first { $0.id == d.id }?.measuredMillimeters,
                                          // La distancia entre puntos marcados sale de los puntos, no de la malla: solo le afecta la escala.
                                          after: d.kind == .distance
                                            ? before.first { $0.id == d.id }?.measuredMillimeters.map { $0 * report.scaleCorrection }
                                            : after.first { $0.id == d.id }?.measuredMillimeters)
            }
        }
        if masking == true, report.surfaceSource == nil, !exact {
            report.notes.append("Reconstruida con el recorte de RealityKit, que infla la superficie 0,4–0,8 mm: mide una cota con calibre para compensarlo, o vuelve a procesar (las capturas guiadas ya se procesan sin él).")
        }
        part.mesh = mesh
        return Prepared(part: part, report: report, bedShift: bedShift)
    }
}
