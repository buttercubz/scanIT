import CoreGraphics
import Foundation
import ImageIO
import ScanCore
import simd

/// Problema detectado por reglas deterministas (sin LLM). El asistente los usa como punto de partida.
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
    /// IDs citables: zonas `Z1`, huecos `H1`, componentes `K2`, rasgos `P1`/`C1`, cotas `D1`.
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

/// `exports/diagnostics.json`: todo lo medible de la sesión, en mm y en el sistema del STL.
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
        /// Tomas activas por anillo y sectores de 15° de guiñada cubiertos (de 24).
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
        /// Mayor diferencia relativa entre la escala vigente y las demás fuentes.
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
    /// Estado necesario para renderizar más vistas después (herramienta `render_view` del asistente).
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

    /// Imágenes que se generan siempre (el asistente puede pedir otras).
    public static let standardImages: [(ViewRenderer.View, ViewRenderer.Mode)] = [
        (.iso, .texture), (.front, .texture), (.top, .texture),
        (.iso, .coverage), (.bottom, .coverage), (.top, .coverage), (.front, .coverage), (.back, .coverage),
        (.iso, .features), (.top, .features),
    ]

    public static func run(folder: SessionFolder, renderImages: Bool = true,
                           progress: (@Sendable (String) -> Void)? = nil) throws -> Context {
        let manifest = try folder.readManifest()
        progress?("Leyendo la malla")
        // La misma malla que el STL: recortada con el volumen de la captura guiada y orientada con la mesa real.
        let loaded = try PartGeometry.load(folder: folder, includeTexturing: true)
        let obj = loaded.textured!
        let frame = PartFrame.make(manifest: manifest, mesh: loaded.mesh, tableUp: loaded.tableUp)
        let part = frame.transform(loaded.mesh)

        progress?("Analizando la topología")
        let analysis = MeshAnalyzer.analyze(part)
        progress?("Detectando caras planas y cilindros")
        let (features, labels) = FeatureExtractor.extractLabeled(part)

        var notes: [String] = []
        var cameras: [PartCamera] = []
        var coverage: CoverageAnalyzer.Result?
        if let data = try? Data(contentsOf: folder.posesURL), let poses = try? ScanJSON.decoder().decode(PoseFile.self, from: data) {
            progress?("Calculando la cobertura de cámaras")
            let (cams, focalSource) = Self.cameras(folder: folder, manifest: manifest, poses: poses, frame: frame,
                                                   refined: manifest.printPrep?.exactModel != nil)
            cameras = cams
            coverage = CoverageAnalyzer.analyze(partMesh: part, cameras: cams, focalSource: focalSource)
        } else {
            notes.append("Sin poses de cámara (exports/poses.json): no se calculó la cobertura. Reconstruye con la salida de poses.")
        }

        let main = analysis.components.first
        let bounds = (min: main?.boundsMin.simd ?? analysis.boundsMin.simd, max: main?.boundsMax.simd ?? analysis.boundsMax.simd)
        let dims = KnownDimensionChecker.evaluate(manifest.knownDimensions, features: features, toPart: frame.apply,
                                                  mmPerModelUnit: frame.scale, partBounds: bounds)
        let capture = captureSummary(folder: folder, manifest: manifest)
        let reconstruction = reconstructionSummary(folder: folder)
        let scale = scaleSummary(manifest: manifest, frame: frame)
        if let c = loaded.cropReport {
            notes.append("Recortada con el volumen de la captura guiada: \(c.trianglesBefore - c.trianglesAfter + c.capTriangles) triángulos de entorno fuera, \(c.componentsRemoved) trozos sueltos eliminados\(c.capTriangles > 0 ? ", base cerrada con una tapa plana" : "").")
        }
        if frame.source == .none { notes.append("Sin escala métrica: las medidas están en unidades de RealityKit × 1000, no en mm reales.") }

        var report = DiagnosticsReport(
            generatedAt: Date(), sessionName: manifest.name,
            frame: frame.alignedToSheet ? "pieza apoyada como estaba sobre la hoja; Z arriba, en mm"
                : frame.alignedToTable ? "pieza apoyada como estaba sobre la mesa (vertical de ARKit); Z arriba, en mm"
                : "Z arriba (girada desde Y arriba de RealityKit), en mm, centrada y apoyada en Z = 0",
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
                progress?("Renderizando \(view.displayName) · \(mode.rawValue)")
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

    // MARK: - Cámaras

    /// - Parameter refined: con las poses recolocadas al ajustar el modelo exacto (`CameraRefinement`), si las hay. Solo
    ///   para comparar ese modelo: la malla escaneada es coherente con las de RealityKit.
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
                sources.insert("conocida")
            } else if let fn = manifest.markerScale?.focalNormalized {
                fx = fn * longSide; fy = fx
                sources.insert("hoja")
            } else if let f35 = url.flatMap(focal35) {
                let diag = Double(size.width * size.width + size.height * size.height).squareRoot()
                fx = f35 * diag / 43.27; fy = fx
                sources.insert("exif")
            } else {
                fx = 0.8 * longSide; fy = fx
                sources.insert("supuesta")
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

    // MARK: - Resúmenes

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
            let r = (s.exclusionReason ?? "Excluida").components(separatedBy: " (").first ?? "Excluida"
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
                format: "hoja: residuo %.2f mm RMS (máx %.2f), %d marcadores, deformación H/V %@, hoja %@",
                m.residualRMSMillimeters, m.residualMaxMillimeters, m.markersUsed,
                m.anisotropy.map { String(format: "%+.2f %%", $0 * 100) } ?? "—", m.sheet.isMeasured ? "medida" : "SIN medir")))
        }
        if let d = manifest.depthScale {
            entries.append(.init(source: "lidar", factor: d.factor, note: String(
                format: "LiDAR: residuo %.2f mm RMS, P90 %.2f mm, %d tomas", d.residualRMSMillimeters, d.residualP90Millimeters, d.shotsUsed)))
        }
        if let c = manifest.calibration {
            entries.append(.init(source: "caliper", factor: c.factor, note: String(format: "calibre: %.2f mm entre 2 puntos", c.measuredMillimeters)))
        }
        let others = entries.filter { $0.source != frame.source.rawValue }.map { abs($0.factor - frame.factor) / frame.factor }
        return .init(factor: frame.factor, source: frame.source.rawValue, alignedToSheet: frame.alignedToSheet, available: entries,
                     maxCrossCheckDifference: others.max())
    }

    // MARK: - Reglas

    static func issues(report r: DiagnosticsReport, manifest: SessionManifest) -> [DiagnosticIssue] {
        var out: [DiagnosticIssue] = []
        func add(_ s: DiagnosticIssue.Severity, _ cat: String, _ msg: String, _ ev: [String], _ rec: String) {
            out.append(DiagnosticIssue(id: "", severity: s, category: cat, message: msg, evidence: ev, recommendation: rec))
        }
        let totalArea = r.mesh.surfaceArea

        // Escala
        switch r.scale.source {
        case "none":
            add(.critical, "scale", "La malla no tiene escala métrica: las medidas no son milímetros reales.", [],
                "Usa la hoja de calibración (cualquier iPhone), el LiDAR o la calibración con calibre de 2 puntos.")
        case "markers":
            if let m = manifest.markerScale {
                if !m.sheet.isMeasured {
                    add(.warning, "scale", "La hoja de calibración no está medida: la escala hereda el error de la impresora (0,5–1,5 % habitual).",
                        [], "Mide A–B y C–D con el calibre y vuelve a calcular la escala por hoja.")
                }
                if m.residualRMSMillimeters > 0.5 {
                    add(.warning, "scale", String(format: "Residuo de la hoja alto: %.2f mm RMS.", m.residualRMSMillimeters), [],
                        "Comprueba que la hoja estaba plana y quieta; repite la captura con la hoja pegada a una superficie rígida.")
                }
                if let a = m.anisotropy, abs(a) > 0.003, m.sheet.isMeasured {
                    add(.warning, "scale", String(format: "La hoja se deforma %.2f %% entre ejes aunque está medida.", a * 100), [],
                        "Revisa las medidas A–B y C–D; la hoja puede estar ondulada.")
                }
            }
        default: break
        }
        if r.scale.available.count == 1 {
            add(.info, "scale", "Solo hay una fuente de escala: no hay verificación cruzada.", [],
                "Mide una cota conocida con el calibre (pestaña Modelo) para verificar la escala.")
        } else if let d = r.scale.maxCrossCheckDifference, d > 0.01 {
            add(.warning, "scale", String(format: "Las fuentes de escala discrepan un %.1f %%.", d * 100), [],
                "Comprueba la medida del calibre y la de la hoja; usa la fuente con menor residuo.")
        }

        // Cobertura
        if let cov = r.coverage {
            for z in cov.regions where z.areaSquareCentimeters * 100 > max(25, 0.01 * totalArea) {
                let share = z.areaSquareCentimeters * 100 / max(totalArea, 1e-9)
                let isBase = z.direction.hasPrefix("base")
                let severity: DiagnosticIssue.Severity = (isBase && z.maxViews == 0 && share > 0.05) || share > 0.15 ? .critical : .warning
                add(severity, "coverage",
                    String(format: "Zona %@ poco vista: %.1f cm² (%.0f %% de la superficie), máx. %d cámaras.", z.direction,
                           z.areaSquareCentimeters, share * 100, z.maxViews),
                    [z.id],
                    isBase ? "Haz la pasada con la pieza volteada (anillo «Volteada») para capturar la cara inferior."
                        : "Añade tomas mirando a esa zona (\(z.direction)) desde el anillo bajo o de detalle, con ≥ 70 % de solapamiento.")
            }
            if cov.fractionWellSeen < 0.6 {
                add(.warning, "coverage", String(format: "Solo el %.0f %% de la superficie está bien vista (≥ 3 cámaras de frente).",
                                                 cov.fractionWellSeen * 100), [],
                    "Completa los anillos bajo, 45° y superior (unas 24 posiciones por anillo).")
            }
        }

        // Malla
        let bigHoles = r.mesh.holes.filter { $0.perimeter > 10 }
        if !bigHoles.isEmpty {
            add(bigHoles.contains { $0.perimeter > 60 } ? .warning : .info, "holes",
                "La malla tiene \(r.mesh.holes.count) hueco(s); el mayor mide \(String(format: "%.0f", bigHoles[0].perimeter)) mm de perímetro.",
                bigHoles.prefix(5).map(\.id),
                "Los slicers cierran huecos pequeños; para los grandes, captura más tomas de esa zona o ciérralos antes de imprimir.")
        }
        let floaters = r.mesh.components.filter(\.isFloater)
        if !floaters.isEmpty {
            add(.info, "floaters", "\(floaters.count) pieza(s) suelta(s) pequeña(s): ruido de reconstrucción.", floaters.prefix(5).map(\.id),
                "Elimínalas antes de imprimir (entrega 2 del asistente, o en el slicer).")
        }

        // Reconstrucción y captura
        if let rec = r.reconstruction {
            if rec.automaticDownsampling {
                add(.warning, "reconstruction", "RealityKit redujo las fotos por falta de memoria (.automaticDownsampling).", [],
                    "Activa la reducción controlada a 6048 o 4032 px en la pestaña Reconstrucción.")
            }
            if rec.stitchingIncomplete {
                add(.critical, "reconstruction", "Unión incompleta: partes del objeto no se pudieron enlazar.", [],
                    "Añade tomas intermedias entre anillos y sube la sensibilidad de rasgos a «Alta».")
            }
            if rec.invalidSamples + rec.skippedSamples > 0 {
                add(.info, "reconstruction", "\(rec.invalidSamples) foto(s) no válidas y \(rec.skippedSamples) omitidas por RealityKit.", [],
                    "Revisa en la pestaña Fotos si están movidas o fuera de foco.")
            }
        }
        let c = r.capture
        // Una cúpula guiada completa (≈ 60 fotos bien repartidas) basta; el aviso es para capturas a mano o cúpulas a medias.
        let domes = manifest.guided?.passes ?? []
        let domeDone = !domes.isEmpty && domes.allSatisfy { pass in
            Double(pass.capturedTargets.count + (pass.skippedTargets?.count ?? 0)) >= 0.9 * Double(max(1, pass.targetsTotal))
        }
        if domeDone ? c.active < 40 : c.active < 60 {
            add(.warning, "capture", domeDone
                ? "Pocas fotos activas (\(c.active)) tras descartar las movidas: la cúpula pedía \(domes.map(\.targetsTotal).reduce(0, +))."
                : "Pocas fotos activas (\(c.active)); con 60 o más bien repartidas (3 anillos completos) la malla sale más completa.", [],
                domeDone ? "Repite los puntos de las fotos descartadas (más luz o más quieto)."
                    : "Usa la captura guiada (cúpula de 60 puntos) o haz 2–3 anillos completos y pasadas de detalle.")
        }
        if c.excluded > max(5, c.shots / 10) {
            add(.info, "capture", "\(c.excluded) fotos excluidas en la curación.", [], "Revisa la estabilidad y la luz (fotos movidas o quemadas).")
        }

        // Cotas
        for d in r.knownDimensions {
            switch d.status {
            case .outOfTolerance:
                let dev = d.deviationMillimeters ?? 0
                add(abs(dev) > 3 * d.toleranceMillimeters ? .critical : .warning, "dimensions",
                    String(format: "%@ (%@): medida %.2f mm, nominal %.2f ± %.2f (desvío %+.2f mm).", d.name, d.id,
                           d.measuredMillimeters ?? 0, d.nominalMillimeters, d.toleranceMillimeters, dev),
                    [d.id] + d.featureIDs,
                    "Si todas las cotas se desvían en la misma proporción, revisa la escala; si solo esta, revisa la cobertura de esa zona.")
            case .unresolved:
                add(.info, "dimensions", "\(d.name) (\(d.id)) no se pudo medir: \(d.note ?? "sin referencia").", [d.id],
                    "Marca la cota en el visor o confirma el rasgo que propone el asistente.")
            case .ok:
                break
            }
        }

        out.sort { $0.severity < $1.severity }
        for i in out.indices { out[i].id = "I\(i + 1)" }
        return out
    }
}
