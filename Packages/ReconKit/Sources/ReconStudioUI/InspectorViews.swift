import AppKit
import ReconEngine
import ScanCore
import SwiftUI

/// Inspector de la sesión: proceso (automático o a mano), escala y exportación.
struct SessionInspector: View {
    let item: StudioModel.SessionItem
    @AppStorage("inspectorPane") private var pane = Pane.process.rawValue

    enum Pane: String, CaseIterable, Identifiable {
        case process, scale, export
        var id: String { rawValue }
        var title: String {
            switch self {
            case .process: "Proceso"
            case .scale: "Escala"
            case .export: "Exportar"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Panel", selection: $pane) {
                ForEach(Pane.allCases) { Text($0.title).tag($0.rawValue) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 14).padding(.vertical, 10)
            Divider()
            switch Pane(rawValue: pane) ?? .process {
            case .process: ProcessPane(item: item)
            case .scale: ScalePane(item: item)
            case .export: ExportPane(item: item)
            }
        }
    }
}

// MARK: - Proceso

struct ProcessPane: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                AutoStatusView(item: item)
                Toggle("Procesar solo al terminar la captura", isOn: $model.autoProcess)
                    .help("Cuando el iPhone pulsa «Terminar», el Mac hace todo el proceso y avisa con el STL listo")
                AIProcessingControls(item: item)
            } header: {
                Text("Proceso automático")
            } footer: {
                Text("Poda, reconstrucción, escala (hoja, LiDAR o ARKit), recorte de la pieza, diagnóstico y STL.")
            }

            if model.downsamplingAlert, model.runningSessionID == item.id {
                Section {
                    Label("RealityKit redujo las fotos por falta de memoria: activa la reducción controlada a 6048 o 4032 px.",
                          systemImage: "exclamationmark.octagon.fill")
                        .foregroundStyle(.red)
                }
            }

            ReconSettingsSections(item: item)

            Section("Reconstrucción manual") {
                HStack {
                    Button { model.enqueueRecon() } label: { Label("Reconstruir con estos ajustes", systemImage: "play.fill") }
                        .disabled(item.manifest.activeShots.count < 3)
                    if model.isReconstructing, model.autoRunningID == nil {
                        Button("Cancelar", role: .destructive) { model.cancelRecon() }
                    }
                }
                if !model.queue.isEmpty {
                    LabeledContent("En cola", value: "\(model.queue.count)")
                    if model.queue.contains(item.id) { Button("Quitar de la cola") { model.removeFromQueue(item.id) } }
                }
                if let b = model.lastBench {
                    LabeledContent("Última ejecución", value: String(format: "%.0f s · %.1f GB pico", b.wallSeconds,
                                                                     Double(b.peakMemoryBytes) / 1_073_741_824))
                }
                let limits = PhotogrammetrySessionInfo.limits
                LabeledContent("Límites de RealityKit", value: "\(limits.0) px · \(limits.1) fotos")
            }

            if !model.log.isEmpty {
                Section("Registro") {
                    ForEach(model.log.suffix(40).reversed()) { line in
                        Label { Text(line.text).font(.caption).textSelection(.enabled) } icon: {
                            Image(systemName: icon(line.kind)).foregroundStyle(color(line.kind))
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    func icon(_ k: StudioModel.LogLine.Kind) -> String {
        switch k {
        case .info: "info.circle"
        case .warning: "exclamationmark.triangle"
        case .error: "xmark.octagon"
        case .output: "doc"
        }
    }

    func color(_ k: StudioModel.LogLine.Kind) -> Color {
        switch k {
        case .info: .secondary
        case .warning: .orange
        case .error: .red
        case .output: .accentColor
        }
    }
}

/// Los pasos del proceso automático: en marcha, el último resultado o qué falta.
struct AutoStatusView: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem

    var body: some View {
        let running = model.autoRunningID == item.id
        let report = item.autoReport
        VStack(alignment: .leading, spacing: 6) {
            ForEach(AutoPipeline.Stage.allCases, id: \.self) { stage in
                HStack(spacing: 8) {
                    stepIcon(stage, running: running, report: report).frame(width: 18)
                    Text(stage.displayName)
                    Spacer()
                    if let step = report?.steps.first(where: { $0.stage == stage }), !running {
                        Text(step.seconds >= 1 ? String(format: "%.0f s", step.seconds) : "").foregroundStyle(.secondary).monospacedDigit()
                    }
                }
                .font(.callout)
                if running, model.autoProgress?.stage == stage, let detail = model.autoProgress?.detail {
                    Text(detail).font(.caption).foregroundStyle(.secondary).padding(.leading, 26).lineLimit(2)
                } else if !running, let step = report?.steps.first(where: { $0.stage == stage }), let detail = step.detail {
                    Text(detail).font(.caption).foregroundStyle(.secondary).padding(.leading, 26).lineLimit(2)
                }
            }
            if running, let p = model.autoProgress {
                ProgressView(value: p.fraction)
            } else if let report, !report.warnings.isEmpty, item.autoUpToDate {
                ForEach(report.warnings, id: \.self) { w in
                    Label(w, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
                }
            } else if let report, !report.succeeded, let error = report.error {
                Label(error, systemImage: "xmark.octagon.fill").font(.caption).foregroundStyle(error == "Cancelado" ? Color.secondary : Color.red)
            }
            HStack {
                if model.isQueuedOrProcessing(item.id) {
                    Button(running ? "Detener" : "Quitar de la cola", role: .destructive) { model.cancelProcessing(item.id) }
                } else {
                    Button(item.autoReport == nil ? "Procesar ahora" : "Volver a procesar") { model.process(item.id) }
                        .buttonStyle(.glassProminent)
                        .disabled(item.manifest.activeShots.count < 3)
                }
            }
            .padding(.top, 4)
        }
    }

    @ViewBuilder
    func stepIcon(_ stage: AutoPipeline.Stage, running: Bool, report: AutoReport?) -> some View {
        if running, let current = model.autoProgress?.stage {
            if stage == current {
                ProgressView().controlSize(.small)
            } else if AutoPipeline.Stage.allCases.firstIndex(of: stage)! < AutoPipeline.Stage.allCases.firstIndex(of: current)! {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            } else {
                Image(systemName: "circle").foregroundStyle(.tertiary)
            }
        } else if let step = report?.steps.first(where: { $0.stage == stage }) {
            switch step.status {
            case "ok": Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case "skipped": Image(systemName: "minus.circle").foregroundStyle(.secondary)
            case "cancelled": Image(systemName: "stop.circle").foregroundStyle(.secondary)
            default: Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
            }
        } else {
            Image(systemName: "circle").foregroundStyle(.tertiary)
        }
    }
}

/// Ajustes de reconstrucción (para reconstruir a mano o como base de la siguiente).
struct ReconSettingsSections: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem

    var body: some View {
        @Bindable var model = model
        Section {
            Picker("Detalle", selection: $model.settings.detail) {
                ForEach(ReconSettings.Detail.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            if model.settings.detail == .custom {
                Stepper("Polígonos: \(model.settings.customMaxPolygons.formatted())",
                        value: $model.settings.customMaxPolygons, in: 10_000...30_000_000, step: 50_000)
                Picker("Textura", selection: $model.settings.customTextureDimension) {
                    ForEach(ReconSettings.TextureDimension.allCases, id: \.self) { Text("\($0.rawValue) px").tag($0) }
                }
                Picker("Formato", selection: $model.settings.customTextureFormat) {
                    Text("PNG (sin pérdida)").tag(ReconSettings.TextureFormat.png)
                    Text("JPEG").tag(ReconSettings.TextureFormat.jpeg)
                }
                ForEach(ReconSettings.TextureMap.allCases, id: \.self) { map in
                    Toggle(map.rawValue, isOn: Binding(
                        get: { model.settings.customTextureMaps.contains(map) },
                        set: { on in
                            model.settings.customTextureMaps.removeAll { $0 == map }
                            if on { model.settings.customTextureMaps.append(map) }
                        }))
                }
            }
            Picker("Primitiva", selection: $model.settings.meshPrimitive) {
                Text("Triángulos").tag(ReconSettings.Primitive.triangle)
                Text("Quads").tag(ReconSettings.Primitive.quad)
            }
        } header: {
            Text("Ajustes de reconstrucción")
        }
        Section {
            Toggle("Reducir antes de reconstruir", isOn: Binding(
                get: { model.settings.maxInputLongSide != nil },
                set: { model.settings.maxInputLongSide = $0 ? 6048 : nil }))
            if let side = model.settings.maxInputLongSide {
                Picker("Lado largo", selection: Binding(get: { side }, set: { model.settings.maxInputLongSide = $0 })) {
                    ForEach([3024, 4032, 6048, 8064], id: \.self) { Text("\($0) px").tag($0) }
                }
            }
            Picker("Sensibilidad", selection: $model.settings.featureSensitivity) {
                Text("Normal").tag(ReconSettings.Sensitivity.normal)
                Text("Alta (poco contraste)").tag(ReconSettings.Sensitivity.high)
            }
            Picker("Orden de fotos", selection: $model.settings.sampleOrdering) {
                Text("Libre").tag(ReconSettings.Ordering.unordered)
                Text("Secuencial").tag(ReconSettings.Ordering.sequential)
            }
            Toggle("Recorte automático de RealityKit", isOn: $model.settings.objectMasking)
                .help("Solo para «Reconstruir» a mano. Infla la superficie 0,4–0,8 mm en piezas redondeadas: el proceso automático lo desactiva en las capturas guiadas (recorta él, con la malla acotada a la pieza) y lo usa en las manuales.")
            Toggle("Máscaras de la pieza", isOn: $model.settings.useCaptureMasks)
                .disabled(!item.manifest.shots.contains { $0.maskFile != nil })
                .help("Aísla la pieza en cada foto (las genera el iPhone; en Fotos › «Aislar la pieza» se recalculan). Con la pieza sola, la reconstrucción sale sin restos de hoja y más rápida")
            Toggle("Gravedad", isOn: $model.settings.useGravity)
            Toggle("Profundidad LiDAR", isOn: $model.settings.useLiDARDepth).disabled(!item.manifest.hasDepth)
            Toggle("Ignorar caja delimitadora", isOn: $model.settings.ignoreBoundingBox)
        } header: {
            Text("Entrada")
        }
        Section {
            Toggle("USDZ", isOn: $model.settings.outputs.usdz).help("RealityKit lo calcula aparte del OBJ: añade casi otro tanto al tiempo de la malla. El proceso automático no lo hace")
            Toggle("OBJ + texturas", isOn: $model.settings.outputs.obj).help("Necesario para la escala, el STL y el diagnóstico")
            Toggle("Nube de puntos (PLY)", isOn: $model.settings.outputs.pointCloud)
            Toggle("Poses de cámara", isOn: $model.settings.outputs.poses)
        } header: {
            Text("Salidas")
        } footer: {
            HStack {
                Text("\(String(format: "%.0f GB", model.memoryTier.physicalMemoryGB)) · \(model.memoryTier.label)")
                Spacer()
                Button("Valores por defecto") { model.settings = .defaults() }.controlSize(.small)
            }
        }
    }
}

// MARK: - Escala

struct ScalePane: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem
    @ViewState private var millimeters = ""

    var manifest: SessionManifest { item.manifest }

    var body: some View {
        Form {
            Section("Escala vigente") {
                let s = manifest.effectiveScale
                HStack(alignment: .firstTextBaseline) {
                    Text(String(format: "×%.5f", s.factor)).font(.title2.monospacedDigit().weight(.semibold))
                    Spacer()
                    Text(StudioModel.scaleName(s.source)).foregroundStyle(s.source == .none ? .red : .secondary)
                }
                if s.source == .none {
                    Text("Sin escala métrica el STL no tendrá medidas reales. Usa la hoja, el LiDAR, la captura guiada o el calibre.")
                        .font(.caption).foregroundStyle(.red)
                }
                if let precision = ScalePrecision.estimate(manifest) {
                    LabeledContent("Precisión estimada") {
                        Text(StudioModel.precisionText(item) ?? "")
                            .foregroundStyle(precision.relative <= 0.005 ? .green : precision.relative <= 0.012 ? .orange : .secondary)
                    }
                    Text(precision.basis).font(.caption).foregroundStyle(.secondary)
                    if precision.sourcesDisagree {
                        Label("Las fuentes difieren un \(ScalePrecision.percent(precision.disagreement ?? 0)), más de lo esperable: comprueba las medidas de la hoja o el calibre.",
                              systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    let sheetKnown = model.sheetInfo.printCheck?.isUsable == true || manifest.calibrationSheet?.printCheck?.isUsable == true
                    if precision.source == .markers, manifest.markerScale?.sheet.isMeasured == false, sheetKnown {
                        // La escala se calculó antes de medir la hoja: basta recalcularla (±1,2 % → ±0,2 %).
                        Button("Recalcular la escala con la hoja medida") {
                            Task { await model.estimateMarkerScale(for: item.folder) }
                        }
                        .controlSize(.small)
                        .disabled(model.markerProgress != nil)
                    } else if precision.source == .arkit || (precision.source == .markers && !sheetKnown) {
                        Button("Mejorar la precisión con la hoja medida…") { model.showSheetWizard = true }
                            .controlSize(.small)
                    }
                }
                let available = manifest.availableScales
                if available.count > 1 {
                    Picker("Preferir", selection: Binding(get: { s.source }, set: { model.setPreferredScale($0) })) {
                        ForEach(available.map(\.source), id: \.self) { Text(StudioModel.scaleName($0)).tag($0) }
                    }
                    ForEach(available.filter { $0.source != s.source }, id: \.source) { other in
                        let d = manifest.scaleDifference(other.source, s.source) ?? 0
                        // Verde si cabe en lo que explican las dos fuentes (2σ); naranja hasta 3σ; rojo más allá.
                        // (Antes 0,5 % / 2 % fijos: ARKit a un 2,5 % de la hoja salía en rojo y es normal.)
                        let expected = ScalePrecision.expectedDifference(other.source, s.source, in: manifest) ?? 0.02
                        LabeledContent(StudioModel.scaleName(other.source),
                                       value: String(format: "×%.5f · ", other.factor) + ScalePrecision.percent(d))
                            .foregroundStyle(d <= expected ? .green : d <= expected * 1.5 ? .orange : .red)
                            .help("Dentro de lo esperable entre estas dos fuentes: hasta \(ScalePrecision.percent(expected))")
                    }
                }
            }

            if let a = manifest.arkitScale {
                Section("ARKit (captura guiada)") {
                    LabeledContent("Factor", value: String(format: "×%.5f ± %.2f %%", a.factor, a.relativeMAD * 100))
                    LabeledContent("Trayectoria", value: String(format: "%d tomas · residuo %.1f mm", a.shotsUsed, a.residualRMSMillimeters))
                    Text("Compara las posiciones del iPhone que mide ARKit (metros reales) con las de la reconstrucción. Precisión típica ±1–2 %: la hoja afina hasta ±0,2 %.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            SheetSection(item: item)

            Section("LiDAR") {
                if let d = manifest.depthScale {
                    LabeledContent("Factor", value: String(format: "×%.5f ± %.2f %%", d.factor, d.relativeMAD * 100))
                    LabeledContent("Residuo", value: String(format: "RMS %.2f mm · P90 %.2f mm", d.residualRMSMillimeters, d.residualP90Millimeters))
                } else if !manifest.hasDepth {
                    Text("Esta sesión no tiene profundidad LiDAR.").font(.caption).foregroundStyle(.secondary)
                }
                if manifest.hasDepth {
                    HStack {
                        Button("Calcular escala LiDAR") { Task { await model.estimateLiDARScale() } }
                            .disabled(!item.hasModel || model.lidarBusy)
                        if model.lidarBusy { ProgressView().controlSize(.small) }
                    }
                }
            }

            Section {
                let points = model.pickedPoints
                LabeledContent("Punto A", value: points.first.map(format) ?? "—")
                LabeledContent("Punto B", value: points.count > 1 ? format(points[1]) : "—")
                if points.count == 2 {
                    LabeledContent("Distancia actual", value: String(format: "%.2f mm", Calibration.millimeters(
                        between: points[0], and: points[1], factor: manifest.effectiveScale.factor)))
                }
                TextField("Medida real (mm)", text: $millimeters)
                HStack {
                    Button("Calibrar") {
                        if points.count == 2, let mm = Double(millimeters.replacingOccurrences(of: ",", with: ".")) {
                            model.calibrate(a: points[0], b: points[1], millimeters: mm)
                        }
                    }
                    .disabled(points.count != 2 || Double(millimeters.replacingOccurrences(of: ",", with: ".")) == nil)
                    Button("Borrar puntos") { model.pickedPoints = [] }.disabled(points.isEmpty)
                }
                if let c = manifest.calibration {
                    LabeledContent("Guardado", value: String(format: "×%.5f (%.2f mm)", c.factor, c.measuredMillimeters))
                }
            } header: {
                Text("Calibre (2 puntos)")
            } footer: {
                Text("Haz clic en dos puntos claros del modelo (en la vista Modelo) y escribe la medida real entre ellos.")
            }

            KnownDimensionsSection(item: item, points: model.pickedPoints)
        }
        .formStyle(.grouped)
        .disabled(model.selectedIsReconstructing)
    }

    func format(_ p: SIMD3<Float>) -> String { String(format: "%.4f, %.4f, %.4f", p.x, p.y, p.z) }
}

/// Hoja de calibración con marcadores: medidas de la hoja impresa, detección y resultado.
struct SheetSection: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem
    @ViewState private var paper: CalibrationSheet.Paper = .a4

    var body: some View {
        @Bindable var model = model
        Section {
            HStack {
                Picker("Papel", selection: $paper) {
                    ForEach(CalibrationSheet.Paper.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }
                .labelsHidden()
                Button("Guardar PDF…") { model.saveSheetPDF(paper: paper) }
            }
            TextField("A–B medido (mm)", text: $model.sheetMeasuredHorizontal)
            TextField("C–D medido (mm)", text: $model.sheetMeasuredVertical)
            if let check = model.sheetInfo.printCheck {
                Text(check.message).font(.caption)
                    .foregroundStyle(check.isUsable ? (model.sheetWarning == nil ? .green : .orange) : .red)
            } else if model.sheetInfo.isMeasured == false {
                Text("Sin medir se asume impresión al 100 % (las impresoras suelen desviarse 0,5–1,5 %).")
                    .font(.caption).foregroundStyle(.orange)
            }
            Button("Asistente de la hoja…") { model.showSheetWizard = true }
            HStack {
                Button("Detectar hoja y calcular escala") { Task { await model.estimateMarkerScale() } }
                    .disabled(model.markerProgress != nil || !item.hasModel)
                if let p = model.markerProgress { ProgressView(value: p).frame(width: 90) }
            }
            if let e = item.manifest.markerScale {
                LabeledContent("Factor", value: String(format: "×%.5f ± %.2f %%", e.factor, e.relativeMAD * 100))
                LabeledContent("Residuo", value: String(format: "RMS %.2f mm · máx %.2f mm", e.residualRMSMillimeters, e.residualMaxMillimeters))
                    .foregroundStyle(e.residualRMSMillimeters < 0.5 ? .green : e.residualRMSMillimeters < 1.5 ? .orange : .red)
                LabeledContent("Datos", value: "\(e.markersUsed) marcadores · \(e.shotsUsed) fotos")
                if let a = e.anisotropy {
                    LabeledContent("Deformación H/V", value: String(format: "%+.2f %%", a * 100))
                        .foregroundStyle(abs(a) < 0.003 ? .green : .orange)
                }
                if let c = e.checks {
                    LabeledContent("Comprobada", value: String(format: "±%.2f %% (máx %.2f %%) · marcadores a %.1f mm", c.scaleRMS * 100, c.scaleMax * 100, c.positionMaxMillimeters))
                        .foregroundStyle(c.scaleMax < 0.003 && c.positionMaxMillimeters < 1.5 ? .green : c.scaleMax < 0.006 ? .orange : .red)
                        .help("Puntos de chequeo: la escala se calcula otra vez apartando dos marcadores opuestos (\(c.pairs) pares) y se mide con ellos la distancia entre ambos. Es el error real de la escala en una medida que no se usó para calcularla. Un marcador lejos de su sitio delata una hoja que no estaba plana o se movió.")
                }
            }
        } header: {
            Text("Hoja de calibración")
        } footer: {
            Text("Imprime al 100 %, mide A–B y C–D con el calibre (nominal 140 mm) y pon la pieza en el recuadro. Vale para cualquier iPhone.")
        }
    }
}

// MARK: - Exportar

struct ExportPane: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem

    var manifest: SessionManifest { item.manifest }

    var body: some View {
        Form {
            Section {
                if let crop = model.cropVolume(for: item) {
                    Toggle("Aislar la pieza", isOn: Binding(get: { crop.enabled }, set: { model.setCropEnabled($0) }))
                    Text(manifest.guided == nil
                         ? "Corta por el plano de la hoja (la hoja y la mesa fuera)\(crop.planes.contains { $0.capsBase } ? " y cierra la base con una tapa plana" : ""); quita los restos que caen fuera de la silueta de la pieza en las fotos."
                         : crop.planes.contains { $0.capsBase }
                         ? "Quita la mesa, el suelo y lo que queda fuera del volumen que midió el iPhone, y cierra la base con una tapa plana."
                         : "Quita lo que queda fuera del volumen que midió el iPhone (mesa, suelo, restos sueltos).")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(manifest.guided == nil ? "El recorte automático necesita una captura guiada o, en el modo manual, la hoja de calibración debajo de la pieza."
                         : "Reconstruye (o procesa) para calcular el volumen de la pieza.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if manifest.markerScale != nil {
                    Toggle("Apoyar como estaba sobre la hoja", isOn: Binding(get: { manifest.alignToSheet ?? true },
                                                                           set: { model.setAlignToSheet($0) }))
                }
            } header: {
                Text("Pieza")
            }

            PrintSection(item: item)

            Section("Carpeta") {
                Button("Abrir exports en el Finder") { model.reveal(item.folder.exportsDirectory) }
                Button("Mostrar la sesión en el Finder") { model.reveal(item.folder.root) }
            }
        }
        .formStyle(.grouped)
    }
}

/// Lo que se hizo a la malla para imprimir y cómo quedan las cotas del calibre.
struct PrepSummary: View {
    let report: PrintPrepReport

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let fit = report.fit {
                Text(String(format: "Cotas: escala ×%.4f · superficie %@ mm · error %@ → %@ mm",
                            report.scaleCorrection, ScalePrecision.mm(fit.offset).replacingOccurrences(of: " mm", with: ""),
                            ScalePrecision.mm(fit.rmsBefore), ScalePrecision.mm(fit.rmsAfter)))
            }
            if abs(report.surfaceOffset) >= 0.01 {
                Text("Superficie desplazada \(ScalePrecision.mm(report.surfaceOffset)) hacia dentro (\(report.surfaceSource == "cotas" ? "por tus cotas" : "a mano")).")
            }
            if let sil = report.silhouette {
                Text("Siluetas de las fotos: " + sil.text + ".")
            }
            if let rev = report.revolution {
                Text("Pieza de revolución: abolladuras corregidas en el \(Int((rev.circularFraction * 100).rounded())) % de su altura (media \(ScalePrecision.mm(rev.meanCorrection)), máx. \(ScalePrecision.mm(rev.maxCorrection))) · Ø \(String(format: "%.2f", rev.medianDiameter)) mm.")
            }
            if let n = report.meshEdits, n > 0 {
                Text("\(n) retoque(s) local(es) (bultos, hoyos, huecos): se deshacen en Asistente › Cambios del asistente.")
            }
            if let snap = report.straighten {
                let planes = snap.changes.filter { $0.kind == "plane" }.count, cylinders = snap.changes.filter { $0.kind == "cylinder" }.count
                Text("Enderezadas \(planes) caras y \(cylinders) cilindros (máx. \(ScalePrecision.mm(snap.maxDisplacement))).")
            }
            ForEach(report.dimensions, id: \.id) { d in
                DimensionLine(dimension: d)
            }
            ForEach(report.notes, id: \.self) { note in
                Label(note, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}

private struct DimensionLine: View {
    let dimension: PrintPrepReport.Dimension

    var body: some View {
        let d = dimension
        let ok = d.after.map { abs($0 - d.nominal) <= d.tolerance }
        HStack(spacing: 4) {
            Image(systemName: ok == nil ? "questionmark.circle" : ok! ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(ok == nil ? Color.secondary : ok! ? Color.green : Color.red)
            Text(d.name).lineLimit(1)
            Spacer(minLength: 4)
            Text(String(format: "%.2f", d.nominal)).monospacedDigit()
            if let before = d.before {
                Text("·").foregroundStyle(.tertiary)
                Text(String(format: "%.2f", before)).monospacedDigit().strikethrough(d.after != nil && abs(d.after! - before) > 0.005)
            }
            if let after = d.after, d.before.map({ abs(after - $0) > 0.005 }) ?? true {
                Image(systemName: "arrow.right").imageScale(.small)
                Text(String(format: "%.2f", after)).monospacedDigit().foregroundStyle(ok == true ? .primary : .secondary)
            }
        }
        .help("Nominal · medida en la malla reconstruida → medida en la malla preparada (tolerancia ±\(String(format: "%.2f", d.tolerance)) mm)")
    }
}

/// Del escaneo a la impresora: formato, material, ajustes, comprobación, estimación, exportar y abrir en el laminador.
struct PrintSection: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem
    @ViewState private var computing = false

    struct StatusKey: Hashable {
        var session: URL
        var stamp: Date?
        var material: PrintMaterial
        var shrinkXY, shrinkZ, offset, minWall: Double
        var prep: PrintPrep
        /// Lo que cambia la pieza en mm: escala, cotas y recorte.
        var scale: Double
        var dimensions: [String]
        var crop: Int
    }

    private var statusKey: StatusKey {
        StatusKey(session: item.id, stamp: item.autoReport?.finishedAt ?? item.meshStamp, material: model.printMaterial,
                  shrinkXY: model.shrinkXYPercent, shrinkZ: model.shrinkZPercent, offset: model.xyOffsetMillimeters,
                  minWall: model.minWallThickness, prep: prep, scale: item.manifest.effectiveScale.factor,
                  dimensions: item.manifest.knownDimensions.map { "\($0.id) \($0.kind.rawValue) \($0.nominalMillimeters) \($0.anchors.count) \($0.axis ?? "")" },
                  crop: model.cropRevision)
    }

    private var prep: PrintPrep { item.manifest.printPrep ?? PrintPrep() }

    private func binding<T>(_ keyPath: WritableKeyPath<PrintPrep, T>) -> Binding<T> {
        Binding(get: { prep[keyPath: keyPath] }, set: { value in
            var p = prep
            p[keyPath: keyPath] = value
            model.setPrintPrep(p)
        })
    }

    private enum SurfaceMode: Hashable { case auto, off, manual }
    private var surfaceMode: Binding<SurfaceMode> {
        Binding(get: {
            switch prep.surface { case .auto: .auto; case .off: .off; case .manual: .manual }
        }, set: { mode in
            var p = prep
            switch mode {
            case .auto: p.surface = .auto
            case .off: p.surface = .off
            case .manual:
                // Punto de partida: lo que dijeron las cotas, o lo típico con el recorte de RealityKit.
                let suggested = model.printStatus[item.id]?.prep.fit?.offset ?? 0.3
                p.surface = .manual((suggested * 100).rounded() / 100)
            }
            model.setPrintPrep(p)
        })
    }
    private var manualOffset: Binding<Double> {
        Binding(get: { if case .manual(let v) = prep.surface { v } else { 0 } },
                set: { v in var p = prep; p.surface = .manual(v); model.setPrintPrep(p) })
    }

    var body: some View {
        @Bindable var model = model
        Section {
            Toggle("Reparar la malla", isOn: binding(\.repair))
                .help("Cierra huecos de hasta 30 mm de perímetro, quita piezas sueltas y orienta las caras. Lo inventado al tapar se marca en la comprobación.")
            Picker("Compensar superficie", selection: surfaceMode) {
                Text("Con mis cotas").tag(SurfaceMode.auto)
                Text("No").tag(SurfaceMode.off)
                Text("A mano").tag(SurfaceMode.manual)
            }
            .help("La fotogrametría puede dejar la superficie algo «inflada»: las cotas exteriores salen grandes y los agujeros pequeños. «Con mis cotas» lo calcula con las medidas de calibre que des en Diagnóstico.")
            if case .manual = prep.surface {
                LabeledContent("Hacia dentro") {
                    TextField("0,3", value: manualOffset, format: .number.precision(.fractionLength(0...2)))
                        .multilineTextAlignment(.trailing).frame(width: 60)
                    Text("mm").foregroundStyle(.secondary)
                }
            }
            Toggle("Ajustar a mis cotas", isOn: binding(\.fitToDimensions))
                .disabled(item.manifest.knownDimensions.isEmpty)
                .help(item.manifest.knownDimensions.isEmpty
                      ? "Añade medidas de calibre en Diagnóstico › Cotas conocidas."
                      : "Corrige escala y superficie con las medidas de calibre (solo si lo determinan y es creíble).")
            Toggle("Enderezar caras y agujeros", isOn: binding(\.straighten))
                .help("Aplana las caras planas y redondea agujeros y resaltes detectados (piezas mecánicas). Un agujero con cota de diámetro queda exactamente a esa medida.")
            Toggle("Ajustar a las siluetas", isOn: binding(\.silhouette))
                .help("Compara la pieza con su silueta en cada foto: rellena las abolladuras lisas que deja la fotogrametría en zonas brillantes (hasta 4 mm) y mete lo que se sale de la pieza real (hasta 2 mm). No toca agujeros ni rebajes con aristas, ni la base. Sirve sobre todo en iPhones sin LiDAR.")
            Picker("Pieza de revolución", selection: Binding(get: { prep.revolution },
                                                            set: { v in var p = prep; p.revolution = v; model.setPrintPrep(p) })) {
                Text("Automático").tag(PrintPrep.Revolution.auto)
                Text("Sí").tag(PrintPrep.Revolution.on)
                Text("No").tag(PrintPrep.Revolution.off)
            }
            .help("Latas, botellas, casquillos, poleas: en las zonas lisas y brillantes la fotogrametría deja abolladuras. Cada sección circular vuelve a su radio; lo que no es circular (un pulsador, una pestaña) no se toca. «Automático» solo actúa si la mayor parte de la pieza es de revolución; «Sí» corrige también las partes circulares de una pieza que no lo es del todo.")
            if let report = model.printStatus[item.id]?.prep {
                PrepSummary(report: report)
            }
        } header: {
            Text("Precisión de la pieza")
        } footer: {
            Text("Se guarda en el escaneo y se aplica al STL, al 3MF y a la estimación; la reconstrucción no cambia.")
        }

        Section {
            Picker("Formato", selection: $model.exportFormat) {
                ForEach(StudioModel.ExportFormat.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            Picker("Material", selection: $model.printMaterial) {
                ForEach(PrintMaterial.allCases) { Text($0.displayName).tag($0) }
            }
            LabeledContent("Contracción XY") {
                TextField("0", value: $model.shrinkXYPercent, format: .number.precision(.fractionLength(0...2)))
                    .multilineTextAlignment(.trailing).frame(width: 60)
                Text("%").foregroundStyle(.secondary)
            }
            .help("Lo que encoge el material al enfriarse (p. ej. ABS ≈ 0,5 %). Se agranda la pieza para compensarlo.")
            LabeledContent("Contracción Z") {
                TextField("0", value: $model.shrinkZPercent, format: .number.precision(.fractionLength(0...2)))
                    .multilineTextAlignment(.trailing).frame(width: 60)
                Text("%").foregroundStyle(.secondary)
            }
            LabeledContent("Holgura XY") {
                TextField("0", value: $model.xyOffsetMillimeters, format: .number.precision(.fractionLength(0...2)))
                    .multilineTextAlignment(.trailing).frame(width: 60)
                Text("mm").foregroundStyle(.secondary)
            }
            .help("Como la «compensación XY» del laminador: positivo engorda las paredes exteriores y estrecha los agujeros; negativo al revés (p. ej. −0,15 para que encaje en un hueco).")
            LabeledContent("Pared mínima") {
                TextField("0,8", value: $model.minWallThickness, format: .number.precision(.fractionLength(0...2)))
                    .multilineTextAlignment(.trailing).frame(width: 60)
                Text("mm").foregroundStyle(.secondary)
            }
            .help("Por debajo se avisa de pared fina (0,8 mm = dos perímetros con boquilla de 0,4).")
        } header: {
            Text("Para imprimir")
        } footer: {
            Text("Se aplica al exportar y al abrir en el laminador; el modelo de la sesión no cambia.")
        }

        Section {
            if computing && model.printStatus[item.id] == nil {
                HStack { ProgressView().controlSize(.small); Text("Comprobando la malla…").foregroundStyle(.secondary) }
            } else if let status = model.printStatus[item.id] {
                let check = status.check
                Label(check.isPrintReady ? "Lista para imprimir" : "Aún no está lista para imprimir",
                      systemImage: check.isPrintReady ? "checkmark.seal.fill" : "exclamationmark.octagon.fill")
                    .foregroundStyle(check.isPrintReady ? .green : .red)
                    .font(.callout.weight(.semibold))
                ForEach(Array(check.issues.enumerated()), id: \.offset) { _, issue in
                    Label(issue.message, systemImage: issue.severity == .blocker ? "xmark.octagon" : issue.severity == .warning ? "exclamationmark.triangle" : "info.circle")
                        .font(.caption)
                        .foregroundStyle(issue.severity == .blocker ? .red : issue.severity == .warning ? .orange : .secondary)
                }
                if !check.thinRegions.isEmpty {
                    Text("Las paredes finas se ven en el visor con la capa «Paredes finas».").font(.caption).foregroundStyle(.secondary)
                }
            } else if !item.hasModel {
                Text("Procesa la sesión para comprobarla.").font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("Comprobación para imprimir")
        }

        Section {
            if let e = model.printStatus[item.id]?.estimate {
                LabeledContent("Peso", value: String(format: "≈ %.0f g", e.grams))
                if let meters = e.filamentMeters {
                    LabeledContent("Filamento", value: String(format: "≈ %.1f m", meters))
                }
                LabeledContent("Tiempo", value: Duration.seconds(e.seconds).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated)))
                LabeledContent("Capas", value: "\(e.layerCount)")
                Text(PrintEstimate.disclaimer).font(.caption).foregroundStyle(.secondary)
            } else if model.printStatus[item.id] != nil {
                Text(prep.repair ? "La malla sigue abierta tras repararla (huecos grandes): sin volumen no se puede estimar."
                                 : "La malla no está cerrada: activa «Reparar la malla» para estimar.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("Estimación · \(model.printMaterial.displayName)")
        }
        .task(id: statusKey) {
            guard item.hasModel else { return }
            // Volver a la pestaña con los mismos ajustes no repite la reparación, los rasgos y la estimación.
            let key = AnyHashable(statusKey)
            if model.printStatus[item.id] != nil, model.printStatusKeys[item.id] == key { return }
            computing = true
            await model.refreshPrintStatus(item)
            if !Task.isCancelled { model.printStatusKeys[item.id] = key }
            computing = false
        }

        Section {
            LabeledContent("Escala", value: StudioModel.scaleName(item.manifest.effectiveScale.source))
            if let stl = item.autoReport?.stl, item.autoUpToDate {
                LabeledContent("Tamaño", value: String(format: "%.1f × %.1f × %.1f mm", stl.sizeMillimeters[0], stl.sizeMillimeters[1], stl.sizeMillimeters[2]))
                LabeledContent("Triángulos", value: stl.triangles.formatted())
            }
            Button { model.exportSTL() } label: {
                Label("Exportar \(model.exportFormat == .stl ? "STL" : "3MF")…", systemImage: "square.and.arrow.up")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            .disabled(!item.hasModel || model.exportBusy || model.selectedIsReconstructing)
            let slicers = model.installedSlicers
            if slicers.isEmpty {
                Text("Con Bambu Studio, OrcaSlicer, PrusaSlicer o Cura instalados, aquí podrás abrir la pieza directamente.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(slicers) { slicer in
                    Button { model.openInSlicer(slicer.app) } label: {
                        Label("Abrir en \(slicer.app.name)", systemImage: "printer")
                    }
                    .disabled(!item.hasModel || model.exportBusy || model.selectedIsReconstructing)
                }
            }
            if item.hasSTL {
                let url = item.folder.scaledSTLURL
                HStack(spacing: 10) {
                    Image(systemName: "doc.badge.arrow.up").font(.title2).foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(url.lastPathComponent).font(.callout.weight(.medium))
                        Text("Arrástralo a tu laminador o al Finder").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
                .onDrag { NSItemProvider(contentsOf: url) ?? NSItemProvider() }
                .help("El STL del proceso automático (sin los ajustes de impresión)")
            }
        } header: {
            Text("Exportar")
        } footer: {
            Text("En milímetros, Z arriba, apoyada en la cama y centrada.")
        }
    }

}



/// Procesar con o sin IA: al terminar, el asistente revisa la pieza, aplica los arreglos que justifiquen los datos y
/// comprueba que mejoran. Sin IA, el proceso es solo el determinista (sin coste ni conexión).
struct AIProcessingControls: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem

    var body: some View {
        @Bindable var assistant = model.assistant
        let ready = assistant.hasKey && !assistant.model.isEmpty
        Toggle("Mejorar con IA al terminar", isOn: $assistant.improveAfterProcessing)
            .disabled(!ready && !assistant.improveAfterProcessing)
            .help("Al acabar el proceso, el asistente mira la pieza tal como se imprimiría, aplica uno a uno los arreglos que justifiquen los datos (restos de hoja, huecos, abolladuras, superficie, caras y agujeros) y comprueba cada uno; deshace lo que empeore. Solo cambia la preparación para imprimir, nunca la reconstrucción, y todo se puede deshacer en Asistente.")
        if ready {
            HStack {
                Text("\(assistant.provider.displayName) · \(assistant.model) · cada pieza es una llamada de pago")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                Spacer(minLength: 8)
                if assistant.isRunning(item.folder) {
                    ProgressView().controlSize(.small)
                    Text("Mejorando…").font(.caption).foregroundStyle(.secondary)
                } else {
                    Button("Mejorar ahora") { assistant.review(folder: item.folder, goal: .improve) }
                        .controlSize(.small)
                        .disabled(!item.hasModel || model.selectedIsReconstructing)
                        .help("Pide a la IA que deje esta pieza lo mejor posible ahora (sin volver a procesar)")
                }
            }
        } else {
            Text("Para usarlo, elige proveedor, modelo y clave en Asistente.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
