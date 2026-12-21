import Foundation
import RealityKit
import ReconEngine
import ScanCore

// scanit — reconstrucción y utilidades de sesión sin interfaz (benchmarks, pruebas sin Xcode).

let usageText = """
scanit — fotogrametría iPhone → Mac

USO
  scanit info
  scanit guide [--out GUIA.md]                 guía de uso del iPhone y del Mac en Markdown (los textos de las apps)
  scanit import <carpeta-fotos> <carpeta-sesión> [--name N]
  scanit verify <sesión>
  scanit qa <sesión> [--analysis 2048] [--force] [--prune]
  scanit recon <sesión> [opciones de reconstrucción] [--out DIR] [--label L]
  scanit scale <sesión>                       escala métrica por LiDAR y/o la trayectoria de ARKit (captura guiada)
  scanit sheet <hoja.pdf> [--paper a4|letter]  genera la hoja de calibración (imprimir al 100 %)
  scanit markers <sesión> [--sheet-h 140.0 --sheet-v 140.0] [--force]
                                              escala por la hoja (A–B y C–D medidos con calibre)
  scanit calibrate <sesión> --a x,y,z --b x,y,z --mm 50.0
  scanit stl <sesión> [--factor F] [--no-align] [--keep-yup] [--no-bed] [--out archivo.stl]
  scanit bench <sesión> --presets full,raw,custom [--masks on,off] [opciones]
  scanit reference [--out pieza.stl] | <sesión>  pieza de referencia: STL para imprimir, o comparar su escaneo con el diseño
  scanit bias <sesión>                        superficie inflada medida sobre la hoja (solo lectura)
  scanit masks <sesión> [--no-mesh] [--out <carpeta>]
                                              recalcula las máscaras de la pieza (no de la hoja); con --out
                                              las deja en esa carpeta sin tocar la sesión
  scanit exact <sesión> <modelo.json> [--fit] [--apply]  modelo de formas exactas: compararlo con las fotos, ajustarlo y usarlo
  scanit mcp [carpeta-de-sesiones]            servidor MCP (stdio) con las herramientas del asistente: Claude Code
                                              diagnostica y repara las piezas (por defecto, la biblioteca de ReconStudio)
  scanit revolve <sesión> [--force] [--check] [--fin]           ¿pieza de revolución? eje, secciones circulares y abolladuras corregidas
  scanit carve <sesión> [--stats]             quita de la malla los restos que caen fuera de la silueta de la pieza
                                              en la mayoría de las fotos (trozos de hoja pegados a la base)
  scanit compare <sesión sintética>           superficie reconstruida frente a la verdad (escena de `synth --sheet [--part bracket]`)
  scanit diagnose <sesión> [--no-images]       diagnóstico: huecos, cobertura, rasgos, cotas → exports/diagnostics.json
  scanit dims <sesión> list | clear | add --name N --kind distance|diameter|thickness|overall --nominal MM
              [--tol MM] [--at x,y,z]… [--axis x|y|z]   cotas conocidas (puntos en coordenadas del modelo)
  scanit assist <sesión> [--provider claude|openai|gemini] [--model M] [--no-photos] [--ask "pregunta"]
              [--list-models]   asistente con LLM (clave: ANTHROPIC_API_KEY/OPENAI_API_KEY/GEMINI_API_KEY o Llavero)
  scanit preview <sesión> [--max-shots 90] [--max-side 1600]   vista previa 3D rápida + cobertura → exports/live
  scanit serve <carpeta-sesiones> [--code 123456] [--port N] [--no-preview]
              receptor sin interfaz: recibe sesiones del iPhone, vista previa 3D en vivo y avisos de vuelta
  scanit live-send <sesión> --code 123456 (--port N [--host H] | --mac "nombre Bonjour") [--interval 0.5]
              iPhone virtual: reenvía una sesión foto a foto por el enlace en vivo (para probar sin iPhone)
  scanit auto <sesión> [--detail full|raw|…] [--sheet-h 140.0 --sheet-v 140.0] [--no-images]
              de las fotos al STL sin intervención: poda, reconstrucción, escala, recorte, diagnóstico y STL
  scanit depthpoints <sesión>   (los puntos de la profundidad sobre la malla: cuánto coinciden)
  scanit synth <carpeta> [--views 72] [--no-depth] [--sheet [--print-scale 0.985,0.992]] [--arkit [--arkit-scale-error 0.015]]
                                              sesión sintética con verdad de terreno (pruebas)

OPCIONES DE RECONSTRUCCIÓN
  --detail preview|reduced|medium|full|raw|custom   (por defecto: según la memoria del Mac)
  --polys N  --texture 1k|2k|4k|8k|16k  --maps diffuse,normal,roughness,displacement,ambientOcclusion
  --jpeg Q                     texturas JPEG con calidad Q (por defecto PNG sin pérdida)
  --max-side N | --full-res    reducción controlada (MPS Lanczos) antes de reconstruir
  --sensitivity normal|high    --ordering unordered|sequential   --quad
  --vision-masks               usar masks/ de Vision como objectMask
  --no-object-masking          desactivar el recorte automático de RealityKit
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
                                      "kind", "nominal", "tol", "at", "axis", "provider", "model", "ask",
                                      "max-shots", "code", "port", "host", "mac", "interval", "arkit-scale-error", "photos", "corner-weight",
                                      "width", "height", "fov", "depth-source"]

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
    if folder.root != url.standardizedFileURL { say("Sesión creada en \(folder.root.path)") }
    return (folder, manifest)
}

func settings(from args: Args) throws -> ReconSettings {
    var s = ReconSettings.defaults()
    if let d = args.options["detail"] {
        guard let v = ReconSettings.Detail(rawValue: d) else { throw CLIError.invalid("--detail no válido: \(d)") }
        s.detail = v
        if v != .custom, args.options["max-side"] == nil, !args.flags.contains("full-res") { s.maxInputLongSide = nil }
    }
    if let p = args.options["polys"] {
        guard let n = UInt(p), n >= 1000 else { throw CLIError.invalid("--polys no válido: \(p) (número entero, p. ej. 500000)") }
        s.customMaxPolygons = n
        s.detail = .custom
    }
    if let t = args.options["texture"] {
        let map: [String: ReconSettings.TextureDimension] = ["1k": .oneK, "2k": .twoK, "4k": .fourK, "8k": .eightK, "16k": .sixteenK]
        guard let v = map[t.lowercased()] else { throw CLIError.invalid("--texture no válido: \(t)") }
        s.customTextureDimension = v
    }
    if let m = args.options["maps"] {
        s.customTextureMaps = try m.split(separator: ",").map {
            guard let v = ReconSettings.TextureMap(rawValue: String($0)) else { throw CLIError.invalid("mapa desconocido: \($0)") }
            return v
        }
    }
    if let q = args.options["jpeg"] {
        // Acepta 0–1 o un porcentaje (90 → 0,9). Un valor mal escrito no debe pasar en silencio.
        guard var v = Float(q), v > 0 else { throw CLIError.invalid("--jpeg no válido: \(q) (calidad entre 0 y 1)") }
        if v > 1 { v /= 100 }
        guard v <= 1 else { throw CLIError.invalid("--jpeg no válido: \(q) (calidad entre 0 y 1)") }
        s.customTextureFormat = .jpeg
        s.customJPEGQuality = v
    }
    if let m = args.options["max-side"] {
        guard let n = Int(m), n >= 256 else { throw CLIError.invalid("--max-side no válido: \(m) (píxeles, p. ej. 6048)") }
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
    guard parts.count == 3 else { throw CLIError.invalid("vector no válido: \(s ?? "") (formato x,y,z)") }
    return SIMD3(parts[0], parts[1], parts[2])
}

/// Ejecuta una reconstrucción mostrando el monitor en la terminal. Devuelve el registro de benchmark.
func runRecon(folder: SessionFolder, settings: ReconSettings, out: URL?, label: String) async throws -> BenchRecord? {
    let runner = ReconRunner(folder: folder, settings: settings, outputDirectory: out, label: label)
    say("Reconstruyendo «\(label)»: \(settings.summary)")
    signal(SIGINT, SIG_IGN)
    let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    sigint.setEventHandler { warn("\nCancelando…"); runner.cancel() }
    sigint.resume()
    defer { sigint.cancel(); signal(SIGINT, SIG_DFL) }

    var record: BenchRecord?
    var lastLine = ""
    for try await event in runner.run() {
        switch event {
        case .started(let n, _):
            say("\(n) fotos activas")
        case .progress(let f, let stage, let remaining):
            let line = String(format: "  %5.1f %%", f * 100) + (stage.map { " · \($0)" } ?? "")
                + (remaining.map { String(format: " · quedan ~%.0f s", $0) } ?? "")
            if line != lastLine { FileHandle.standardOutput.write(Data(("\r" + line.padding(toLength: 70, withPad: " ", startingAt: 0)).utf8)) }
            lastLine = line
        case .invalidSample(let id, let reason): say("\n  ⚠︎ foto #\(id) no válida: \(reason)")
        case .skippedSample(let id): say("\n  ⚠︎ foto #\(id) omitida")
        case .sampleLoadFailed(let id, let reason): say("\n  ⚠︎ no se pudo cargar #\(id): \(reason)")
        case .automaticDownsampling:
            say("\n  ⛔︎ RealityKit REDUJO LAS FOTOS por presión de memoria (.automaticDownsampling). Prueba --max-side 6048 o 4032.")
        case .stitchingIncomplete: say("\n  ⚠︎ Unión incompleta: faltan fotos que conecten partes del objeto")
        case .outputWritten(let url): say("\n  → \(url.path)")
        case .requestFailed(let m): say("\n  ✗ \(m)")
        case .log(let m): say("\n  \(m)")
        case .finished(let r):
            record = r
            say(String(format: "\nTerminado en %.0f s · memoria pico %@ · %d no válidas · %d omitidas%@",
                       r.wallSeconds, gb(r.peakMemoryBytes), r.invalidSamples, r.skippedSamples,
                       r.automaticDownsampling ? " · CON downsampling automático" : ""))
        }
    }
    return record
}

func printMarkerReport(_ r: MarkerFusion.Report) {
    let e = r.result.estimate
    say(String(format: "Escala por hoja: ×%.5f (±%.2f %%) · %d marcadores, %d avistamientos en %d/%d fotos",
               e.factor, e.relativeMAD * 100, e.markersUsed, e.sightingsUsed, r.framesWithMarkers, r.framesScanned))
    say(String(format: "  Residuo de la hoja: RMS %.2f mm · máx %.2f mm · reproyección %.2f px · focal %.3f (%@) · ejes %@",
               e.residualRMSMillimeters, e.residualMaxMillimeters, e.reprojectionRMSPixels, e.focalNormalized,
               e.focalSource, e.convention.rawValue))
    if let a = e.anisotropy { say(String(format: "  Anisotropía H/V de la hoja: %+.2f %%", a * 100)) }
    if let c = e.checks {
        say(String(format: "  Puntos de chequeo (%d pares apartados): escala %@ · marcadores a %.2f mm RMS (máx %.2f)", c.pairs,
                   c.scaleErrors.map { String(format: "%+.3f %%", $0 * 100) }.joined(separator: ", "), c.positionRMSMillimeters, c.positionMaxMillimeters))
    }
    if !e.sheet.isMeasured { say("  ⚠︎ Hoja sin medir: se asume impresión al 100 %. Mide A–B y C–D (--sheet-h/--sheet-v).") }
}

func printPreview(_ r: LivePreview.Result) {
    say(String(format: "\rVista previa en %.1f s · %d fotos · %d triángulos · escala %@", r.seconds, r.shotsUsed, r.triangles, r.scaleSource.rawValue))
    if let s = r.sizeMillimeters { say(String(format: "  Tamaño: %.1f × %.1f × %.1f mm", s.x, s.y, s.z)) }
    if let c = r.coverage {
        say(String(format: "  Cobertura: %.0f %% bien vista · %.0f %% débil · %d cámaras", c.fractionWellSeen * 100, c.fractionWeak * 100, c.cameras))
    }
    if !r.unalignedShots.isEmpty { say("  Sin alinear: \(r.unalignedShots.map(String.init).joined(separator: ", "))") }
    for h in r.hints { say("  → \(h)") }
    if let url = r.coverageImageURL { say("  Mapa de cobertura (\(r.view.displayName)): \(url.path)") }
}

func main() async throws {
    let args = Args(Array(CommandLine.arguments.dropFirst()))
    guard let command = args.positional.first else { say(usageText); return }
    let rest = Args(Array(CommandLine.arguments.dropFirst(2)))

    switch command {
    case "guide":
        let text = Guide.markdown()
        if let out = rest.options["out"] {
            let url = URL(fileURLWithPath: (out as NSString).expandingTildeInPath)
            try Data(text.utf8).write(to: url, options: .atomic)
            say("Guía escrita en \(url.path)")
        } else {
            FileHandle.standardOutput.write(Data(text.utf8))
        }

    case "info":
        let tier = ReconSettings.memoryTier()
        let limits = PhotogrammetrySession.limits
        say("PhotogrammetrySession: \(PhotogrammetrySession.isSupported ? "disponible" : "NO disponible")")
        say("Límites del equipo: \(limits.maximumInputImageDimension) px máx. por imagen · \(limits.maximumNumberOfInputImages) imágenes máx.")
        say(String(format: "Memoria: %.0f GB → %@", tier.physicalMemoryGB, tier.label))
        say("Ajustes por defecto: \(ReconSettings.defaults().summary)")

    case "import":
        let folder = try SessionFolder.importLooseImages(from: try rest.url(0), into: try rest.url(1), name: rest.options["name"])
        let m = try folder.readManifest()
        say("Importadas \(m.shots.count) fotos (\(m.captureMode.displayName)) en \(folder.root.path)")

    case "verify":
        let (folder, manifest) = try openSession(try rest.url(0))
        let issues = folder.verifyIntegrity(manifest)
        say("\(manifest.shots.count) tomas · \(manifest.shots.filter { $0.depthFile != nil }.count) con LiDAR · \(manifest.shots.filter(\.excluded).count) excluidas")
        if issues.isEmpty { say("Integridad SHA-256: OK") } else { issues.forEach { say("✗ \($0)") }; exit(1) }

    case "qa":
        let (folder, _) = try openSession(try rest.url(0))
        let side = Int(rest.options["analysis"] ?? "") ?? 2048
        let start = Date()
        let quality = try QualityAnalyzer.analyze(folder: folder, analysisLongSide: side, force: rest.flags.contains("force")) { p in
            FileHandle.standardOutput.write(Data("\r  analizando \(p.done)/\(p.total)".utf8))
        }
        let sorted = quality.values.map(\.sharpnessScore).sorted()
        guard !sorted.isEmpty else { say("\nLa sesión no tiene fotos que analizar"); break }
        say(String(format: "\nQA de %d fotos en %.1f s · nitidez mediana %.2f (mín %.2f, máx %.2f)", quality.count,
                   Date().timeIntervalSince(start), sorted[sorted.count / 2], sorted.first ?? 0, sorted.last ?? 0))
        if rest.flags.contains("prune") {
            var decisions: [Curation.Decision] = []
            try folder.updateManifest { manifest in
                decisions = Curation.prune(shots: manifest.shots, quality: quality)
                Curation.apply(decisions, to: &manifest)
            }
            for d in decisions where !d.keep { say("  − #\(d.index): \(d.reason ?? "")") }
            say("Se quedan \(decisions.filter(\.keep).count) de \(decisions.count) fotos")
        }

    case "recon":
        let (folder, manifest) = try openSession(try rest.url(0))
        let s = try settings(from: rest)
        let out = rest.options["out"].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        let record = try await runRecon(folder: folder, settings: s, out: out, label: rest.options["label"] ?? "default")
        if record?.cancelled == true {
            warn("Reconstrucción cancelada: se conserva lo que había antes")
            exit(130)
        }
        if let errors = record?.errors, !errors.isEmpty { warn("Terminó con \(errors.count) salida(s) con error") }
        if out == nil, s.outputs.poses, await MarkerFusion.sessionHasSheet(folder: folder, manifest: manifest) {
            do {
                let r = try await MarkerFusion.estimateAndStore(folder: folder)
                printMarkerReport(r)
            } catch {
                warn("Escala por hoja no disponible: \(error.localizedDescription)")
            }
        }
        if out == nil, manifest.hasDepth, s.outputs.poses, s.outputs.obj {
            do {
                let r = try DepthFusion.estimateAndStore(folder: folder)
                say(String(format: "Escala LiDAR: ×%.4f (±%.2f %%) · residuo RMS %.2f mm · P90 %.2f mm · %d tomas",
                           r.result.estimate.factor, r.result.estimate.relativeMAD * 100,
                           r.result.estimate.residualRMSMillimeters, r.result.estimate.residualP90Millimeters,
                           r.result.estimate.shotsUsed))
            } catch {
                warn("Escala LiDAR no disponible: \(error.localizedDescription)")
            }
        }

    case "scale":
        let (folder, manifest) = try openSession(try rest.url(0))
        let hasARKit = manifest.shots.contains { $0.arkit != nil }
        guard manifest.hasDepth || hasARKit else {
            throw CLIError.invalid("La sesión no tiene LiDAR ni poses de ARKit: usa la hoja (scanit markers) o el calibre")
        }
        if manifest.hasDepth {
            let r = try DepthFusion.estimateAndStore(folder: folder)
            let e = r.result.estimate
            say(String(format: "Escala LiDAR ×%.5f (MAD %.2f %%) · %d rayos en %d/%d tomas · ejes %@",
                       e.factor, e.relativeMAD * 100, e.samplesUsed, e.shotsUsed, r.shotsWithDepth, r.result.convention.rawValue))
            say(String(format: "Error residual LiDAR↔malla: RMS %.2f mm · P90 %.2f mm", e.residualRMSMillimeters, e.residualP90Millimeters))
        }
        if hasARKit {
            let r = try ARKitScale.estimateAndStore(folder: folder)
            let e = r.estimate
            say(String(format: "Escala ARKit ×%.5f (MAD %.2f %%) · %d parejas de %d tomas · residuo de trayectoria %.1f mm",
                       e.factor, e.relativeMAD * 100, e.pairsUsed, e.shotsUsed, e.residualRMSMillimeters))
            for a in r.alignments where !a.outlierShots.isEmpty {
                say("  Pasada \(a.pass): tomas descartadas por no encajar: \(a.outlierShots.map(String.init).joined(separator: ", "))")
            }
        }
        let m = try folder.readManifest()
        if let lidar = m.scaleFactor(.lidar), let arkit = m.scaleFactor(.arkit) {
            say(String(format: "ARKit vs LiDAR: %.2f %%", (arkit / lidar - 1) * 100))
        }
        if let d = m.scaleDiscrepancy { say(String(format: "Diferencia con el calibre: %.2f %%", d * 100)) }

    case "calibrate":
        let (folder, _) = try openSession(try rest.url(0))
        guard let mm = Double(rest.options["mm"] ?? "") else { throw CLIError.invalid("falta --mm") }
        let cal = try Calibration.make(pointA: try parseVector(rest.options["a"]), pointB: try parseVector(rest.options["b"]), measuredMillimeters: mm)
        try folder.updateManifest { $0.calibration = cal }
        let m = try folder.readManifest()
        say(String(format: "Calibre: factor ×%.5f", cal.factor))
        if let d = m.scaleDiscrepancy { say(String(format: "Diferencia con la escala LiDAR: %.2f %% (se exporta con %@)", d * 100, m.effectiveScale.source.rawValue)) }

    case "sheet":
        let url = try rest.url(0)
        let paper = CalibrationSheet.Paper(rawValue: (rest.options["paper"] ?? "a4").lowercased()) ?? .a4
        try CalibrationSheet.writePDF(to: url, paper: paper)
        say("Hoja de calibración \(paper.displayName) en \(url.path)")
        say("Imprímela al 100 % (tamaño real) y mide con el calibre A–B y C–D (nominal \(Int(CalibrationSheet.nominalCheckDistance)) mm).")

    case "merge":
        // Añade las fotos de otro escaneo de la misma pieza (p. ej. con TrueDepth) a este.
        let dest = SessionFolder(root: try rest.url(0)), src = SessionFolder(root: try rest.url(1))
        let report = try SessionMerge.merge(into: dest, from: src)
        say("Combinado: \(report.text). Procésalo para reconstruirlo todo junto (scanit auto \(dest.root.path)).")

    case "exact":
        // scanit exact <sesión> <modelo.json> [--fit] [--apply]
        let folder = SessionFolder(root: try rest.url(0))
        let model = try ShapeModel.parse(Data(contentsOf: try rest.url(1)))
        let (draft, mesh) = try ModelWorkshop.setDraft(model, folder: folder)
        func size(_ m: TriangleMesh) -> String { let b = m.bounds, s = b.max - b.min; return String(format: "%.2f × %.2f × %.2f mm, %d triángulos", s.x, s.y, s.z, m.triangleCount) }
        @Sendable func text(_ s: PhotoFit.Stats) -> String { String(format: "mediana %.3f mm · 90 %% ≤ %.2f · sesgo %+.3f · %.1f %% descartado", s.median, s.p90, s.bias, s.discarded * 100) + (s.sheet.map { String(format: " · hoja %.2f", $0) } ?? "") }
        say("Borrador: " + size(mesh))
        let c = try ModelWorkshop.compareDraft(draft, folder: folder)
        say("  frente a las fotos: " + text(c.stats))
        for z in c.zones.prefix(6) { say("  " + z.text) }
        if rest.flags.contains("fit") {
            let f = try ModelWorkshop.fit(names: [], folder: folder, moveCameras: !rest.flags.contains("fixed"), useSheet: !rest.flags.contains("no-sheet")) { i, s in say("  vuelta \(i): " + text(s)) }
            say(String(format: "Ajustado en %.1f s: ", f.seconds) + size(f.mesh))
            for (i, n) in f.names.enumerated() { say(String(format: "  %@ %.3f → %.3f ± %.3f", n.padding(toLength: 18, withPad: " ", startingAt: 0), f.before[i], f.result.values[i], f.result.sigmas[i])) }
            for z in f.result.zones { say("  " + z.text) }
            if rest.flags.contains("check") {
                for refined in [false, true] { say("  hoja con las cámaras \(refined ? "recolocadas" : "originales"): \(try CameraRefinement.sheetError(folder: folder, refined: refined).map { String(format: "%.2f mm", $0) } ?? "—")") }
            }
            if !f.undetermined.isEmpty { say("  sin determinar: " + f.undetermined.joined(separator: ", ")) }
        }
        if rest.flags.contains("apply") {
            let start = Date(), p = try ModelWorkshop.publish(folder: folder), a = MeshAnalyzer.analyze(p.mesh)
            try folder.updateManifest { var prep = $0.printPrep ?? PrintPrep(); prep.exactModel = p.exact.id; $0.printPrep = prep }
            say(String(format: "Aplicado %@ en %.1f s: ", p.exact.id, Date().timeIntervalSince(start)) + size(p.mesh) + (a.isWatertight ? " · cerrada" : " · ABIERTA"))
            _ = try STLExport.export(folder: folder)
        }

    case "markers":
        let (folder, manifest) = try openSession(try rest.url(0))
        var sheet = manifest.calibrationSheet ?? manifest.markerScale?.sheet ?? CalibrationSheetInfo()
        if let h = rest.options["sheet-h"].flatMap(Double.init) { sheet.measuredHorizontalMillimeters = h }
        if let v = rest.options["sheet-v"].flatMap(Double.init) { sheet.measuredVerticalMillimeters = v }
        MarkerFusion.cornerWeightOverride = rest.options["corner-weight"].flatMap(Double.init)
        let r = try await MarkerFusion.estimateAndStore(folder: folder, sheet: sheet, force: rest.flags.contains("force")) { done, total in
            FileHandle.standardOutput.write(Data("\r  buscando la hoja \(done)/\(total)".utf8))
        }
        say("")
        printMarkerReport(r)
        let m = try folder.readManifest()
        for (src, f) in m.availableScales where src != .markers {
            say(String(format: "  vs %@: ×%.5f (diferencia %.2f %%)", src.rawValue, f, (m.scaleDifference(src, .markers) ?? 0) * 100))
        }

    case "stl":
        let (folder, _) = try openSession(try rest.url(0))
        // Se guarda en la sesión: el diagnóstico y el STL usan siempre el mismo sistema de coordenadas.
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
        say(String(format: "STL: %@ · %d triángulos · %.2f × %.2f × %.2f mm · escala ×%.5f (%@)%@",
                   r.url.path, r.summary.triangleCount, r.summary.size.x, r.summary.size.y, r.summary.size.z, r.factor, r.source.rawValue,
                   r.alignedToSheet ? " · apoyada como sobre la hoja" : ""))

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
        say("\nRESUMEN")
        say("etiqueta                         tiempo   memoria   inválidas  omitidas  downsampling  disco")
        for r in records {
            say(String(format: "%-32@ %6.0fs  %8@  %9d  %8d  %12@  %.0f MB",
                       r.label as NSString, r.wallSeconds, gb(r.peakMemoryBytes) as NSString, r.invalidSamples,
                       r.skippedSamples, (r.automaticDownsampling ? "SÍ" : "no") as NSString, Double(r.outputBytes) / 1e6))
        }
        try ScanJSON.encoder().encode(records).write(to: folder.exportsDirectory.appending(path: "bench/summary.json"))

    case "synth":
        var o = Synth.Options()
        // `--part rock|bracket` se lee de los argumentos crudos (no está entre las opciones con valor comunes) y se quita
        // antes de analizar el resto para que su valor no se tome por la carpeta.
        var synthRaw = Array(CommandLine.arguments.dropFirst(2))
        if let i = synthRaw.firstIndex(of: "--part") {
            let names = SyntheticScene.Part.allCases.map(\.rawValue).joined(separator: "|")
            guard i + 1 < synthRaw.count, let part = SyntheticScene.Part(rawValue: synthRaw[i + 1]) else {
                throw CLIError.invalid("--part \(names) (p. ej. --part bracket: escuadra con agujero pasante y saliente)")
            }
            o.part = part
            synthRaw.removeSubrange(i...(i + 1))
        }
        let rest = Args(synthRaw)
        if let v = rest.options["views"].flatMap(Int.init) { o.views = v }
        if rest.flags.contains("no-depth") { o.withDepth = false }
        // Otra cámara (para simular un segundo escaneo, p. ej. con la frontal): resolución, campo de visión y fuente.
        if let w = rest.options["width"].flatMap(Int.init) { o.width = w }
        if let h = rest.options["height"].flatMap(Int.init) { o.height = h }
        if let f = rest.options["fov"].flatMap(Float.init) { o.verticalFOVDegrees = f }
        if let src = rest.options["depth-source"].flatMap(DepthSource.init(rawValue:)) { o.depthSource = src }
        if rest.flags.contains("sheet") { o.withSheet = true }
        if let m = rest.options["masks"] {
            guard let kind = Synth.MaskKind(rawValue: m) else { throw CLIError.invalid("--masks part|sheet") }
            o.masks = kind
        }
        if rest.flags.contains("arkit") { o.arkit = true }
        if let e = rest.options["arkit-scale-error"] {
            guard let v = Double(e), abs(v) < 0.5 else { throw CLIError.invalid("--arkit-scale-error no válido: \(e) (p. ej. 0.015)") }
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
        say(String(format: "Sesión sintética en %@ (%.0f s). Verdad de terreno en truth/truth.json", root.path, Date().timeIntervalSince(t0)))

    case "auto":
        let (folder, _) = try openSession(try rest.url(0))
        var options = AutoPipeline.Options()
        if let d = rest.options["detail"] {
            guard let v = ReconSettings.Detail(rawValue: d) else { throw CLIError.invalid("--detail no válido: \(d)") }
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
        sigint.setEventHandler { warn("\nCancelando…"); run.cancel() }
        sigint.resume()
        defer { sigint.cancel(); signal(SIGINT, SIG_DFL) }
        let lastStage = Box<AutoPipeline.Stage?>(nil)
        let report = try await run.run { p in
            if lastStage.value != p.stage {
                lastStage.value = p.stage
                say("\n▸ \(p.stage.displayName)")
            }
            FileHandle.standardOutput.write(Data(String(format: "\r  %5.1f %% %@", p.fraction * 100,
                                                        (p.detail ?? "").padding(toLength: 60, withPad: " ", startingAt: 0)).utf8))
        }
        say("")
        for step in report.steps {
            say(String(format: "  %@ %-22@ %6.1f s  %@", step.status == "ok" ? "✓" : step.status == "skipped" ? "–" : "✗",
                       step.stage.displayName, step.seconds, step.detail ?? ""))
        }
        if let scale = report.scale {
            say(String(format: "Escala: %@ ×%.5f", scale.source.rawValue, scale.factor)
                + scale.crossChecks.map { String(format: " · vs %@ %.2f %%", $0.key, $0.value * 100) }.sorted().joined())
        }
        if let stl = report.stl {
            say(String(format: "STL: %.2f × %.2f × %.2f mm · %d triángulos · orientación %@%@", stl.sizeMillimeters[0], stl.sizeMillimeters[1],
                       stl.sizeMillimeters[2], stl.triangles, stl.orientation, stl.cropped ? " · recortada" : ""))
            say("  → \(stl.path)")
        }
        for w in report.warnings { say("  ⚠︎ \(w)") }
        let start = report.startedAt, end = report.finishedAt ?? Date()
        say(String(format: "Proceso automático en %.0f s · informe en %@", end.timeIntervalSince(start), AutoPipeline.reportURL(folder).path))

    case "preview":
        let (folder, _) = try openSession(try rest.url(0))
        var options = LivePreview.Options()
        if let n = rest.options["max-shots"].flatMap(Int.init) { options.maxShots = n }
        if let n = rest.options["max-side"].flatMap(Int.init) { options.maxLongSide = n }
        let r = try await LivePreview.run(folder: folder, options: options) { fraction, stage in
            let line = String(format: "  %5.1f %%", fraction * 100) + (stage.map { " · \($0)" } ?? "")
            FileHandle.standardOutput.write(Data(("\r" + line.padding(toLength: 60, withPad: " ", startingAt: 0)).utf8))
        }
        printPreview(r)

    case "serve":
        try await Live.serve(root: try rest.url(0), code: rest.options["code"], port: rest.options["port"].flatMap(UInt16.init),
                             preview: !rest.flags.contains("no-preview"))

    case "live-send":
        let (folder, _) = try openSession(try rest.url(0))
        guard let code = rest.options["code"] else { throw CLIError.invalid("falta --code (el código que muestra ReconStudio o scanit serve)") }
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
        say(String(format: "\rDiagnóstico en %.1f s · %@", Date().timeIntervalSince(t0), r.frame))
        say(String(format: "Malla: %d triángulos · %@ · %d hueco(s) · %d componente(s) · %.0f × %.0f × %.0f mm",
                   r.mesh.triangleCount, r.mesh.isWatertight ? "cerrada" : "abierta", r.mesh.holes.count, r.mesh.components.count,
                   r.mesh.boundsMax.x - r.mesh.boundsMin.x, r.mesh.boundsMax.y - r.mesh.boundsMin.y, r.mesh.boundsMax.z - r.mesh.boundsMin.z))
        if let v = r.mesh.volume { say(String(format: "Volumen: %.1f cm³", v / 1000)) }
        say("Rasgos: \(r.features.planes.count) caras planas · \(r.features.cylinders.count) cilindros")
        for c in r.features.cylinders.prefix(8) {
            say(String(format: "  %@ %@ Ø%.2f mm · largo %.1f mm · arco %.0f %% · residuo %.3f mm", c.id, c.isHole ? "agujero" : "resalte",
                       c.diameter, c.length, c.arcCoverage * 100, c.residualRMS))
        }
        if let cov = r.coverage {
            say(String(format: "Cobertura: %.0f %% bien vista · %.0f %% débil · %d cámaras (focal %@)",
                       cov.fractionWellSeen * 100, cov.fractionWeak * 100, cov.cameras, cov.focalSource))
            for z in cov.regions.prefix(5) { say(String(format: "  %@ %@: %.1f cm², máx %d vistas", z.id, z.direction, z.areaSquareCentimeters, z.maxViews)) }
        }
        for d in r.knownDimensions {
            say(String(format: "Cota %@ %@: %@ (nominal %.2f ± %.2f) → %@", d.id, d.name,
                       d.measuredMillimeters.map { String(format: "%.2f mm", $0) } ?? "—", d.nominalMillimeters, d.toleranceMillimeters,
                       d.status.rawValue))
        }
        say("Problemas:")
        for i in r.issues {
            let icon = i.severity == .critical ? "⛔︎" : i.severity == .warning ? "⚠︎" : "ℹ︎"
            say("  \(icon) \(i.id) [\(i.category)] \(i.message)\(i.evidence.isEmpty ? "" : " (" + i.evidence.joined(separator: ", ") + ")")")
            say("     → \(i.recommendation)")
        }
        say("Informe: \(Diagnostics.reportURL(folder).path) · \(r.images.count) imágenes en \(Diagnostics.imagesDirectory(folder).path)")

    case "dims":
        let (folder, _) = try openSession(try rest.url(0))
        let action = rest.positional.count > 1 ? rest.positional[1] : "list"
        switch action {
        case "add":
            guard let name = rest.options["name"], let kindRaw = rest.options["kind"], let kind = KnownDimension.Kind(rawValue: kindRaw),
                  let nominal = rest.options["nominal"].flatMap(Double.init) else {
                throw CLIError.invalid("uso: scanit dims <sesión> add --name N --kind … --nominal MM [--tol MM] [--at x,y,z]… [--axis x|y|z]")
            }
            // `--at` puede repetirse: se leen todas sus apariciones de los argumentos crudos.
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
            say("Cota añadida.")
        case "clear":
            try folder.updateManifest { $0.knownDimensions = [] }
            say("Cotas borradas.")
        default:
            for d in try folder.readManifest().knownDimensions {
                say(String(format: "%@ %@ · %@ · %.2f ± %.2f mm · %d punto(s)%@", d.id, d.name, d.kind.displayName, d.nominalMillimeters,
                           d.toleranceMillimeters, d.anchors.count, d.axis.map { " · eje \($0)" } ?? ""))
            }
        }

    case "assist":
        guard let pid = ProviderID(rawValue: rest.options["provider"] ?? "claude") else {
            throw CLIError.invalid("--provider debe ser claude, openai o gemini")
        }
        let envName = ["claude": "ANTHROPIC_API_KEY", "openai": "OPENAI_API_KEY", "gemini": "GEMINI_API_KEY"][pid.rawValue]!
        guard let key = ProcessInfo.processInfo.environment[envName].flatMap({ $0.isEmpty ? nil : $0 }) ?? KeychainStore.load(pid) else {
            throw ProviderError.missingKey(pid)
        }
        if rest.flags.contains("list-models") {
            let models = switch pid {
            case .claude: try await ClaudeProvider.listModels(apiKey: key)
            case .openai: try await OpenAIProvider.listModels(apiKey: key)
            case .gemini: try await GeminiProvider.listModels(apiKey: key)
            }
            models.forEach { say($0) }
            return
        }
        guard let model = rest.options["model"] ?? pid.defaultModel else {
            throw CLIError.invalid("Elige un modelo con --model (lista: scanit assist <sesión> --provider \(pid.rawValue) --list-models)")
        }
        let (folder, _) = try openSession(try rest.url(0))
        say("Diagnóstico…")
        let context = try Diagnostics.run(folder: folder)
        let provider: any LLMProvider = switch pid {
        case .claude: ClaudeProvider(apiKey: key, model: model)
        case .openai: OpenAIProvider(apiKey: key, model: model)
        case .gemini: GeminiProvider(apiKey: key, model: model)
        }
        let photos = !rest.flags.contains("no-photos")
        say("Asistente: \(pid.displayName) · \(model) · fotos \(photos ? "permitidas" : "no")")
        let session = AssistantSession(provider: provider, toolbox: AssistantToolbox(context: context, photosAllowed: photos))
        let printer: @Sendable (AssistantSession.Event) -> Void = { e in
            switch e {
            case .thinking(let t): say("  💭 " + t.replacingOccurrences(of: "\n", with: "\n     "))
            case .text(let t): say("\n" + t)
            case .toolCall(let name, let args): say("  → \(name) \(args.prefix(120))")
            case .toolResult(let name, let summary, let images, let isError):
                say("  ← \(name)\(isError ? " ✗" : ""): \(summary.prefix(100))\(images.isEmpty ? "" : " [\(images.count) imagen(es)]")")
            case .usage(let u, let cost):
                FileHandle.standardError.write(Data("  tokens: \(u.input) entrada / \(u.output) salida\(cost.map { String(format: " · ~%.3f $", $0) } ?? "")\n".utf8))
            case .stopped(let reason):
                if case .refusal(let why) = reason { say("  ⛔︎ El proveedor rechazó la petición: \(why ?? "sin explicación")") }
                if case .maxTokens = reason { say("  ⚠︎ Respuesta cortada por el límite de tokens") }
            case .finished: break
            }
        }
        if let report = try await session.review(onEvent: printer) {
            say("\nHALLAZGOS")
            for f in report.findings { say("  [\(f.severity)] \(f.title) (\(f.evidence.joined(separator: ", "))) → \(f.recommendation)") }
            for step in report.recapturePlan { say("  Recaptura: \(step.zone): \(step.how)") }
            for p in report.dimensionProposals { say("  Propuesta: \(p.dimensionID) ↔ \(p.featureIDs.joined(separator: "+")) (\(p.explanation))") }
            say("Informe: \(AssistantSession.reportURL(folder).path)")
        } else {
            say("El asistente no entregó report_findings.")
        }
        if let question = rest.options["ask"] { try await session.ask(question, onEvent: printer) }

    case "reference":
        // Sin sesión: escribe el STL para imprimir. Con sesión: compara el escaneo con el diseño.
        if rest.positional.isEmpty || rest.options["out"] != nil {
            let url = rest.options["out"].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
                ?? URL(fileURLWithPath: "pieza-referencia-scanit.stl")
            let s = try ReferencePart.writeSTL(to: url)
            say(String(format: "Pieza de referencia: %@ · %.1f × %.1f × %.1f mm · %d triángulos", url.path, s.size.x, s.size.y, s.size.z, s.triangleCount))
        } else {
            let r = try ReferencePart.compare(folder: SessionFolder(root: try rest.url(0)))
            say("Pieza de referencia (medido − diseño):")
            for m in r.measures {
                say(m.measured.map { String(format: "  %@: %.2f mm (diseño %.2f, %+.2f)%@", m.name, $0, m.nominal, $0 - m.nominal, m.note.map { " · " + $0 } ?? "") }
                    ?? String(format: "  %@: sin detectar (diseño %.2f)", m.name, m.nominal))
            }
            if let e = r.meanAbsoluteError { say(String(format: "Error medio: %.2f mm", e)) }
            r.notes.forEach { say("  · " + $0) }
        }

    case "masks":
        let folder = SessionFolder(root: try rest.url(0))
        let out = rest.options["out"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        let report = try await PartMasks.regenerate(folder: folder, useMesh: !rest.flags.contains("no-mesh"), outputDirectory: out) { done, total in
            if done % 10 == 0 || done == total { say("  \(done)/\(total)") }
        }
        let methods = Dictionary(grouping: report.shots, by: \.method).mapValues(\.count)
        say(String(format: "Máscaras de la pieza: %d de %d fotos (%@) · región: %@ · %.0f s", report.shots.count,
                   report.shots.count + report.failed.count, methods.map { "\($0.key) \($0.value)" }.sorted().joined(separator: ", "),
                   report.regionSource, report.seconds))
        if !report.failed.isEmpty { say("  Sin máscara de la pieza: \(report.failed.map(String.init).joined(separator: ", "))") }

    case "mcp":
        // Solo stdout lleva el protocolo: aquí no se usa `say`.
        let root = rest.positional.first.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/ReconStudio/Sessions", directoryHint: .isDirectory)
        warn("scanit mcp · biblioteca: \(root.path)")
        let server = MCPServer(root: root)
        while let line = readLine(strippingNewline: true) {
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            if let response = await server.handle(line: line) {
                FileHandle.standardOutput.write(Data((response + "\n").utf8))
            }
        }

    case "depthpoints":
        let (folder, _) = try openSession(try rest.url(0))
        guard let cloud = DepthPoints.load(folder: folder) else { throw CLIError.invalid("Sin profundidad con pose en esta sesión") }
        say("\(cloud.points.count) puntos de \(cloud.shots) fotos (\(cloud.sources.map(\.displayName).joined(separator: ", "))) · "
            + String(format: "colocados a ×%.5f", cloud.metersPerUnit)
            + (cloud.differenceFromCurrentScale.map { String(format: " (%+.1f %% frente a la escala vigente)", $0 * 100) } ?? ""))
        let n = Double(max(1, cloud.points.count))
        say(String(format: "≤1 mm %.0f %% · 1–3 mm %.0f %% · 3–8 mm %.0f %% · fuera de la pieza %.0f %%",
                   Double(cloud.count(.onSurface)) / n * 100, Double(cloud.count(.near)) / n * 100,
                   Double(cloud.count(.off)) / n * 100, Double(cloud.count(.background)) / n * 100)
            + (cloud.medianDistanceMillimeters.map { String(format: " · mediana sobre la pieza %.2f mm", $0) } ?? ""))

    case "aidepth":
        // Profundidad por IA frente a la malla: ¿ve las abolladuras? En una pieza de revolución se compara con lo que
        // corrige la revolución (que en las latas es la abolladura de verdad).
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
        say(String(format: "%d fotos en %.1f s · correlación IA–malla: mediana %.3f (mín %.3f, máx %.3f)", r.count, result.seconds,
                   r.isEmpty ? 0 : r[r.count / 2], r.first ?? 0, r.last ?? 0))
        let valid = result.residual.filter { $0.isFinite }
        say(String(format: "Vértices con dato: %d de %d", valid.count, result.residual.count))
        guard rev.part.mesh.positions.count == mesh.positions.count else { say("La revolución cambió la malla: sin comparación"); break }
        // Lo que movió la revolución hacia fuera (por la normal) en cada vértice: la abolladura «de verdad».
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
            return String(format: "mediana %.2f mm (p10 %.2f, p90 %.2f, %d vért.)", s[s.count / 2], s[s.count / 10], s[s.count * 9 / 10], s.count)
        }
        say("Abollado (la revolución lo sacó > 1 mm): IA dice " + stats(pairs.filter { $0.dent > 1 }.map { $0.ai }))
        say("  y la revolución, " + stats(pairs.filter { $0.dent > 1 }.map { $0.dent }))
        say("Sano (la revolución lo movió < 0,2 mm): IA dice " + stats(pairs.filter { abs($0.dent) < 0.2 }.map { $0.ai }))
        let xs: [Double] = pairs.map { $0.dent }, ys: [Double] = pairs.map { $0.ai }
        if pairs.count > 10 {
            let mx: Double = xs.reduce(0, +) / Double(xs.count), my: Double = ys.reduce(0, +) / Double(ys.count)
            var cov = 0.0, vx = 0.0, vy = 0.0
            for (x, y) in zip(xs, ys) { cov += (x - mx) * (y - my); vx += (x - mx) * (x - mx); vy += (y - my) * (y - my) }
            say(String(format: "Correlación por vértice IA ↔ revolución: %.3f", cov / max(1e-12, (vx * vy).squareRoot())))
        }

    case "hull":
        // Envolvente visual: qué hace en esta sesión y cómo queda frente a las fotos y los defectos, con y sin.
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
            say(String(format: "== %@ (%.1f s) · %.2f × %.2f × %.2f mm", on ? "CON siluetas" : "sin siluetas", Date().timeIntervalSince(start), size.x, size.y, size.z))
            if let r = prepared.report.silhouette {
                say("   " + r.text + " · normales giradas: \(r.flippedNormals)")
                for d in r.excess.sorted(by: { $0.vertices > $1.vertices }).prefix(rest.flags.contains("dents") ? 12 : 0) {
                    say(String(format: "     METIDA z %6.1f (%.0f,%.0f) · hasta %.2f mm, %.1f de ancho, %d vért.", d.center[2], d.center[0], d.center[1],
                               d.depth, d.width, d.vertices))
                }
                for d in r.dents.sorted(by: { $0.vertices > $1.vertices }).prefix(rest.flags.contains("dents") ? 40 : 0) {
                    say(String(format: "     z %6.1f (%.0f,%.0f) · %.2f mm de hondo, %.1f de ancho, %d vért. · %@", d.center[2], d.center[0], d.center[1],
                               d.depth, d.width, d.vertices, d.kept ?? "RELLENADA"))
                }
            }
            let defects = SurfaceDefects.find(mesh).defects.filter { $0.kind != .hole }
            say(String(format: "   defectos (escala 8): %d, peor %.2f mm", defects.count, defects.map { abs($0.height) }.max() ?? 0))
            var big = SurfaceDefects.Options()
            big.scale = 25
            let large = SurfaceDefects.find(mesh, options: big).defects.filter { $0.kind != .hole }
            say(String(format: "   abolladuras grandes (escala 25): %d, peor %.2f mm", large.count, large.map { abs($0.height) }.max() ?? 0))
            if let fit = prepared.report.revolution { say(String(format: "   revolución: media %.2f, máx %.2f mm", fit.meanCorrection, fit.maxCorrection)) }
            // Frente a las fotos: preparo una copia de la sesión con esta preparación y comparo.
            let context = try Diagnostics.run(folder: folder, renderImages: false)
            try folder.updateManifest { $0.printPrep = prep }
            if let check = try PartFidelity.check(folder: folder, context: context) {
                let ex = check.photos.map(\.excessMeanMillimeters).sorted(), mi = check.photos.map(\.missingMeanMillimeters).sorted()
                say(String(format: "   fotos: IoU %.4f · sobra %.3f mm · falta %.3f mm (medianas) · zonas que sobran %d",
                           check.meanIoU, ex[ex.count / 2], mi[mi.count / 2], check.zones.count))
            }
        }

    case "views":
        // Las vistas del visor de la pieza aislada, comparadas: todas deben ser la misma pieza que el STL.
        let folder = SessionFolder(root: try rest.url(0))
        let start = Date()
        guard let views = ViewerLayers.printedViews(folder: folder) else { say("Sin recorte activo: el visor enseña la malla entera."); break }
        say(String(format: "Preparada en %.1f s", Date().timeIntervalSince(start)))
        func size(_ positions: [SIMD3<Float>], used: [UInt32]? = nil) -> SIMD3<Double> {
            let pts = used.map { Set($0).map { positions[Int($0)] } } ?? positions
            var lo = SIMD3<Double>(repeating: .infinity), hi = -lo
            for p in pts { let q = views.frame.apply(p); lo = simd_min(lo, q); hi = simd_max(hi, q) }
            return hi - lo
        }
        let printed = size(views.mesh.positions)
        say(String(format: "Forma (se imprime): %.2f × %.2f × %.2f mm", printed.x, printed.y, printed.z))
        say(String(format: "Caja y medidas:     %.2f × %.2f × %.2f mm", views.guides.sizeMillimeters.x, views.guides.sizeMillimeters.y, views.guides.sizeMillimeters.z))
        if let stl = AutoPipeline.loadReport(folder)?.stl {
            say(String(format: "STL:                %.2f × %.2f × %.2f mm", stl.sizeMillimeters[0], stl.sizeMillimeters[1], stl.sizeMillimeters[2]))
        }
        if let obj = views.textured {
            let t = size(obj.mesh.positions, used: obj.mesh.indices)
            say(String(format: "Textura:            %.2f × %.2f × %.2f mm · %d de %d triángulos con foto", t.x, t.y, t.z,
                        obj.mesh.indices.count / 3, (try? PartGeometry.load(folder: folder, includeTexturing: true).textured?.mesh.indices.count ?? 0).map { $0 / 3 } ?? 0))
            // Superficie de la pieza que queda sin textura (en gris): vértices de la malla que se imprime a más de 0,5 mm.
            let mm = obj.mesh.positions.map { views.frame.apply($0) }
            let grid = ClosestPointGrid(positions: mm, indices: obj.mesh.indices)
            let pr = views.mesh.positions.map { views.frame.apply($0) }
            let bare = pr.filter { grid.closest(to: $0, maxDistance: 0.5) == nil }.count
            say(String(format: "Sin foto (gris): %.1f %% de los vértices de la pieza", Double(bare) / Double(max(1, pr.count)) * 100))
        }
        let old = try? PartGeometry.load(folder: folder)
        if let old {
            let raw = size(old.mesh.positions)
            say(String(format: "Antes (caja sin preparar): %.2f × %.2f × %.2f mm", raw.x, raw.y, raw.z))
        }
        say(String(format: "Total %.1f s", Date().timeIntervalSince(start)))

    case "revolve":
        let folder = SessionFolder(root: try rest.url(0))
        var prep = (try folder.readManifest()).printPrep ?? PrintPrep()
        prep.revolution = .off
        let mesh = try PrintPart.prepare(folder: folder, prep: prep).part.mesh
        guard let fit = RevolutionFit.detect(mesh) else { say("No hay un eje con secciones circulares."); break }
        say(String(format: "Eje (%.2f, %.2f, %.2f) · secciones circulares: %.0f %% de la altura", fit.direction.x, fit.direction.y,
                   fit.direction.z, fit.circularFraction * 100))
        var revOptions = RevolutionFit.Options()
        if rest.flags.contains("fin") { revOptions.clampBaseFin = true }
        let (fixed, report) = RevolutionFit.apply(mesh, force: rest.flags.contains("force"), options: revOptions)
        if rest.flags.contains("check") {
            for (label, m) in [("sin corregir", mesh), ("corregida", fixed)] {
                let check = MeshRepair.printCheck(m).check
                say("  Comprobación \(label): " + (check.issues.isEmpty ? "lista" : check.issues.map(\.message).joined(separator: " | ")))
            }
        }
        if let r = report {
            say(String(format: "Corregido: %d vértices · media %.2f mm · máx %.2f mm · Ø mediano %.2f mm", r.verticesMoved,
                       r.meanCorrection, r.maxCorrection, r.medianDiameter))
        } else {
            say("Sin corregir (en automático hace falta ≥ \(Int(RevolutionFit.Options().autoMinimumCircularFraction * 100)) % de secciones circulares; --force corrige las que lo son).")
        }

    case "carve":
        let folder = SessionFolder(root: try rest.url(0))
        if rest.flags.contains("stats") {
            let manifest = try folder.readManifest()
            let loaded = try PartGeometry.load(folder: folder, applyCrop: false)
            guard let votes = SilhouetteCarve.votes(folder: folder, manifest: manifest, mesh: loaded.mesh, tableUp: loaded.tableUp) else {
                throw CLIError.invalid("sin poses o sin bastantes fotos con máscara de la pieza (scanit masks)")
            }
            var histogram = [Int](repeating: 0, count: 11)
            for (seen, out) in zip(votes.seen, votes.outside) where seen >= 4 {
                histogram[Int((Double(out) / Double(seen) * 10).rounded(.down))] += 1
            }
            say("Fotos: \(votes.cameras) · vértices vistos en ≥ 4: \(histogram.reduce(0, +)) de \(votes.seen.count)")
            for (k, n) in histogram.enumerated() { say(String(format: "  fuera en %3d %%+: %d", k * 10, n)) }
            // Dónde caen (sistema de la pieza, mm) los vértices que se quitarían dentro del volumen de la pieza.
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
                say(String(format: "  Altura en la pieza (mm): pieza %.1f…%.1f · quitados P0 %.1f P25 %.1f P50 %.1f P75 %.1f P100 %.1f",
                           pct(all, 0), pct(all, 1), pct(zs, 0), pct(zs, 0.25), pct(zs, 0.5), pct(zs, 0.75), pct(zs, 1)))
                // Escena sintética con verdad: ¿lo quitado es pieza (dentro de su caja) o entorno?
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
                    // Votos de lo que no es pieza dentro del volumen (lo que debería irse).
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
                    say("  Entorno dentro del volumen: \(junkSeen.count) vértices (vistos P50 \(junkSeen.isEmpty ? 0 : junkSeen[junkSeen.count / 2])) · fuera en 0…100 %: \(junk)")
                    onPartZ.sort()
                    say(String(format: "  Verdad: quitados sobre la pieza %d (z P50 %.1f mm, máx %.1f) · fuera de ella %d", onPart,
                               pct(onPartZ, 0.5), pct(onPartZ, 1), outside))
                }
            }
        }
        guard let carve = try SilhouetteCarve.build(folder: folder) else {
            say("No se quitó nada (sin poses, sin máscaras de la pieza, sin recorte o quitaría demasiado de la pieza).")
            break
        }
        say(String(format: "Fuera de la silueta: %d vértices de la pieza de %d (%.1f %%), con %d fotos", carve.removedPartVertices,
                   carve.partVertices, 100 * Double(carve.removedPartVertices) / Double(max(1, carve.partVertices)), carve.cameras))

    case "bias":
        // Solo lectura: no escribe nada en la sesión (vale para la biblioteca real).
        let folder = SessionFolder(root: try rest.url(0))
        let manifest = try folder.readManifest()
        guard let estimate = manifest.markerScale else { throw CLIError.invalid("la sesión no tiene escala por hoja de calibración") }
        guard let objURL = ReconOutputs.objURL(for: folder) else { throw CLIError.invalid("la sesión no tiene malla reconstruida") }
        let obj = try OBJReader.read(url: objURL, includeTexturing: false)
        if let m = SurfaceBias.fromSheet(mesh: obj.mesh, estimate: estimate) {
            say(String(format: "Superficie respecto al papel: %+.2f mm (dispersión %.2f mm, %.0f cm² de hoja, %d triángulos)",
                       m.millimeters, m.spreadMillimeters, m.areaSquareMillimeters / 100, m.triangles))
        } else {
            say("No hay bastante hoja reconstruida alrededor de la pieza para medir.")
        }

    case "compare":
        // Sesión sintética con hoja: superficie reconstruida frente a la verdad, en el sistema de la hoja (mm).
        let folder = SessionFolder(root: try rest.url(0))
        let manifest = try folder.readManifest()
        guard let estimate = manifest.markerScale else { throw CLIError.invalid("hace falta la escala por hoja (scanit markers)") }
        guard let objURL = ReconOutputs.objURL(for: folder) else { throw CLIError.invalid("la sesión no tiene malla reconstruida") }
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
            // Las cotas de la escuadra medidas en el STL (lo que se imprimiría), frente a las nominales.
            say(TruthComparison.bracketDimensions(folder: folder, truth: bracket))
        }
        if let m = SurfaceBias.fromSheet(mesh: raw, estimate: estimate) {
            say(String(format: "Hoja (sin verdad, lo que medirá la app): %+.2f mm (dispersión %.2f, %.0f cm²)",
                       m.millimeters, m.spreadMillimeters, m.areaSquareMillimeters / 100))
        } else {
            say("Hoja: no hay bastante hoja reconstruida para medir.")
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

/// Valor mutable compartido con cierres `@Sendable` (progreso en la terminal).
final class Box<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}
