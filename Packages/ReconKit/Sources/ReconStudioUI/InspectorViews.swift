import AppKit
import ReconEngine
import ScanCore
import SwiftUI

/// Session inspector: processing (automatic or by hand), scale and export.
struct SessionInspector: View {
    let item: StudioModel.SessionItem
    @AppStorage("inspectorPane") private var pane = Pane.process.rawValue

    enum Pane: String, CaseIterable, Identifiable {
        case process, scale, ai, export
        var id: String { rawValue }
        var title: String {
            switch self {
            case .process: "Processing"
            case .scale: "Scale"
            case .ai: "AI"
            case .export: "Export"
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
            KeptTabs(tabs: Pane.allCases, selected: Pane(rawValue: pane) ?? .process, data: item) { pane in
                switch pane {
                case .process: ProcessPane(item: item)
                case .scale: ScalePane(item: item)
                case .ai: AIPane(item: item)
                case .export: ExportPane(item: item)
                }
            }
        }
    }
}

// MARK: - Processing

struct ProcessPane: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                AutoStatusView(item: item)
                Toggle("Process automatically when the capture ends", isOn: $model.autoProcess)
                    .help("When “Finish” is tapped on the iPhone, the Mac runs the whole process and notifies you with the STL ready")
            } header: {
                Text("Automatic process")
            } footer: {
                Text("Pruning, reconstruction, scale (sheet, LiDAR or ARKit), part crop, diagnosis and STL.")
            }

            if model.downsamplingAlert, model.runningSessionID == item.id {
                Section {
                    Label("RealityKit shrank the photos for lack of memory: enable controlled reduction to 6048 or 4032 px.",
                          systemImage: "exclamationmark.octagon.fill")
                        .foregroundStyle(.red)
                }
            }

            ReconSettingsSections(item: item)

            Section("Manual reconstruction") {
                HStack {
                    Button { model.enqueueRecon() } label: { Label("Reconstruct with these settings", systemImage: "play.fill") }
                        .disabled(item.manifest.activeShots.count < 3)
                    if model.isReconstructing, model.autoRunningID == nil {
                        Button("Cancel", role: .destructive) { model.cancelRecon() }
                    }
                }
                if !model.queue.isEmpty {
                    LabeledContent("Queued", value: "\(model.queue.count)")
                    if model.queue.contains(item.id) { Button("Remove from queue") { model.removeFromQueue(item.id) } }
                }
                if let b = model.lastBench {
                    LabeledContent("Last run", value: String(format: "%.0f s · %.1f GB peak", b.wallSeconds,
                                                                     Double(b.peakMemoryBytes) / 1_073_741_824))
                }
                let limits = PhotogrammetrySessionInfo.limits
                LabeledContent("RealityKit limits", value: "\(limits.0) px · \(limits.1) photos")
            }

            if !model.log.isEmpty {
                Section("Log") {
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

/// The steps of the automatic process: running, the last result or what's missing.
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
                Label(error, systemImage: "xmark.octagon.fill").font(.caption).foregroundStyle(error == "Cancelled" ? Color.secondary : Color.red)
            }
            HStack {
                if model.isQueuedOrProcessing(item.id) {
                    Button(running ? "Stop" : "Remove from queue", role: .destructive) { model.cancelProcessing(item.id) }
                } else {
                    Button(item.autoReport == nil ? "Process now" : "Process again") { model.process(item.id) }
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

/// Reconstruction settings (to reconstruct by hand or as the base for the next one).
struct ReconSettingsSections: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem

    var body: some View {
        @Bindable var model = model
        Section {
            Picker("Detail", selection: $model.settings.detail) {
                ForEach(ReconSettings.Detail.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            if model.settings.detail == .custom {
                Stepper("Polygons: \(model.settings.customMaxPolygons.formatted())",
                        value: $model.settings.customMaxPolygons, in: 10_000...30_000_000, step: 50_000)
                Picker("Texture", selection: $model.settings.customTextureDimension) {
                    ForEach(ReconSettings.TextureDimension.allCases, id: \.self) { Text("\($0.rawValue) px").tag($0) }
                }
                Picker("Format", selection: $model.settings.customTextureFormat) {
                    Text("PNG (lossless)").tag(ReconSettings.TextureFormat.png)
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
            Picker("Primitive", selection: $model.settings.meshPrimitive) {
                Text("Triangles").tag(ReconSettings.Primitive.triangle)
                Text("Quads").tag(ReconSettings.Primitive.quad)
            }
        } header: {
            Text("Reconstruction settings")
        }
        Section {
            Toggle("Downscale before reconstructing", isOn: Binding(
                get: { model.settings.maxInputLongSide != nil },
                set: { model.settings.maxInputLongSide = $0 ? 6048 : nil }))
            if let side = model.settings.maxInputLongSide {
                Picker("Long side", selection: Binding(get: { side }, set: { model.settings.maxInputLongSide = $0 })) {
                    ForEach([3024, 4032, 6048, 8064], id: \.self) { Text("\($0) px").tag($0) }
                }
            }
            Picker("Sensitivity", selection: $model.settings.featureSensitivity) {
                Text("Normal").tag(ReconSettings.Sensitivity.normal)
                Text("High (low contrast)").tag(ReconSettings.Sensitivity.high)
            }
            Picker("Photo order", selection: $model.settings.sampleOrdering) {
                Text("Free").tag(ReconSettings.Ordering.unordered)
                Text("Sequential").tag(ReconSettings.Ordering.sequential)
            }
            Toggle("RealityKit automatic cropping", isOn: $model.settings.objectMasking)
                .help("Only for “Reconstruct” by hand. It swells the surface by 0.4–0.8 mm on rounded parts: the automatic process turns it off in guided captures (it crops on its own, with the mesh bounded to the part) and uses it in manual ones.")
            Toggle("Part masks", isOn: $model.settings.useCaptureMasks)
                .disabled(!item.manifest.shots.contains { $0.maskFile != nil })
                .help("Isolates the part in each photo (the iPhone generates them; in Photos › “Isolate the part” they are recalculated). With the part alone, the reconstruction comes out without bits of sheet and faster")
            Toggle("Gravity", isOn: $model.settings.useGravity)
            Toggle("LiDAR depth", isOn: $model.settings.useLiDARDepth).disabled(!item.manifest.hasDepth)
            Toggle("Ignore bounding box", isOn: $model.settings.ignoreBoundingBox)
        } header: {
            Text("Input")
        }
        Section {
            Toggle("USDZ", isOn: $model.settings.outputs.usdz).help("RealityKit computes it apart from the OBJ: it adds almost as much again to the mesh time. The automatic process does not do it")
            Toggle("OBJ + textures", isOn: $model.settings.outputs.obj).help("Needed for the scale, the STL and the diagnosis")
            Toggle("Point cloud (PLY)", isOn: $model.settings.outputs.pointCloud)
            Toggle("Camera poses", isOn: $model.settings.outputs.poses)
        } header: {
            Text("Outputs")
        } footer: {
            HStack {
                Text("\(String(format: "%.0f GB", model.memoryTier.physicalMemoryGB)) · \(model.memoryTier.label)")
                Spacer()
                Button("Default values") { model.settings = .defaults() }.controlSize(.small)
            }
        }
    }
}

// MARK: - Scale

struct ScalePane: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem
    @ViewState private var millimeters = ""

    var manifest: SessionManifest { item.manifest }

    var body: some View {
        Form {
            Section("Current scale") {
                let s = manifest.effectiveScale
                HStack(alignment: .firstTextBaseline) {
                    Text(String(format: "×%.5f", s.factor)).font(.title2.monospacedDigit().weight(.semibold))
                    Spacer()
                    Text(StudioModel.scaleName(s.source)).foregroundStyle(s.source == .none ? .red : .secondary)
                }
                if s.source == .none {
                    Text("Without a metric scale the STL will not have real measurements. Use the sheet, LiDAR, guided capture or calipers.")
                        .font(.caption).foregroundStyle(.red)
                }
                if let precision = ScalePrecision.estimate(manifest) {
                    LabeledContent("Estimated accuracy") {
                        Text(StudioModel.precisionText(item) ?? "")
                            .foregroundStyle(precision.relative <= 0.006 ? .green : precision.relative <= 0.012 ? .orange : .secondary)
                    }
                    Text(precision.basis).font(.caption).foregroundStyle(.secondary)
                    if precision.sourcesDisagree {
                        Label("The sources differ by \(ScalePrecision.percent(precision.disagreement ?? 0)), more than expected: check the sheet measurements or the calipers.",
                              systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    let sheetKnown = model.sheetInfo.printCheck?.isUsable == true || manifest.calibrationSheet?.printCheck?.isUsable == true
                    if precision.source == .markers, manifest.markerScale?.sheet.isMeasured == false, sheetKnown {
                        // The scale was computed before measuring the sheet: just recompute it (±1.2% → ±0.2%).
                        Button("Recompute the scale with the measured sheet") {
                            Task { await model.estimateMarkerScale(for: item.folder) }
                        }
                        .controlSize(.small)
                        .disabled(model.markerProgress != nil)
                    } else if precision.source == .arkit || (precision.source == .markers && !sheetKnown) {
                        Button("Improve accuracy with the measured sheet…") { model.showSheetWizard = true }
                            .controlSize(.small)
                    }
                }
                let available = manifest.availableScales
                if available.count > 1 {
                    Picker("Prefer", selection: Binding(get: { s.source }, set: { model.setPreferredScale($0) })) {
                        ForEach(available.map(\.source), id: \.self) { Text(StudioModel.scaleName($0)).tag($0) }
                    }
                    ForEach(available.filter { $0.source != s.source }, id: \.source) { other in
                        let d = manifest.scaleDifference(other.source, s.source) ?? 0
                        // Green if it fits within what the two sources explain (2σ); orange up to 3σ; red beyond. (Before,
                        // fixed 0.5% / 2%: ARKit 2.5% off the sheet showed in red, and that is normal.)
                        let expected = ScalePrecision.expectedDifference(other.source, s.source, in: manifest) ?? 0.02
                        LabeledContent(StudioModel.scaleName(other.source),
                                       value: String(format: "×%.5f · ", other.factor) + ScalePrecision.percent(d))
                            .foregroundStyle(d <= expected ? .green : d <= expected * 1.5 ? .orange : .red)
                            .help("Within what is expected between these two sources: up to \(ScalePrecision.percent(expected))")
                    }
                }
            }

            if let a = manifest.arkitScale {
                Section("ARKit (guided capture)") {
                    LabeledContent("Factor", value: String(format: "×%.5f ± %.2f%%", a.factor, a.relativeMAD * 100))
                    LabeledContent("Path", value: String(format: "%d shots · residual %.1f mm", a.shotsUsed, a.residualRMSMillimeters))
                    Text("Compares the iPhone positions that ARKit measures (real meters) with those of the reconstruction. Typical accuracy ±1–2%: the sheet refines it to ±0.2%.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            SheetSection(item: item)

            Section("LiDAR") {
                if let d = manifest.depthScale {
                    LabeledContent("Factor", value: String(format: "×%.5f ± %.2f%%", d.factor, d.relativeMAD * 100))
                    LabeledContent("Residual", value: String(format: "RMS %.2f mm · P90 %.2f mm", d.residualRMSMillimeters, d.residualP90Millimeters))
                } else if !manifest.hasDepth {
                    Text("This session has no LiDAR depth.").font(.caption).foregroundStyle(.secondary)
                }
                if manifest.hasDepth {
                    HStack {
                        Button("Compute LiDAR scale") { Task { await model.estimateLiDARScale() } }
                            .disabled(!item.hasModel || model.lidarBusy)
                        if model.lidarBusy { ProgressView().controlSize(.small) }
                    }
                }
            }

            Section {
                let points = model.pickedPoints
                LabeledContent("Point A", value: points.first.map(format) ?? "—")
                LabeledContent("Point B", value: points.count > 1 ? format(points[1]) : "—")
                if points.count == 2 {
                    LabeledContent("Current distance", value: String(format: "%.2f mm", Calibration.millimeters(
                        between: points[0], and: points[1], factor: manifest.effectiveScale.factor)))
                }
                TextField("Real measurement (mm)", text: $millimeters)
                HStack {
                    Button("Calibrate") {
                        if points.count == 2, let mm = Double(millimeters.replacingOccurrences(of: ",", with: ".")) {
                            model.calibrate(a: points[0], b: points[1], millimeters: mm)
                        }
                    }
                    .disabled(points.count != 2 || Double(millimeters.replacingOccurrences(of: ",", with: ".")) == nil)
                    Button("Clear points") { model.pickedPoints = [] }.disabled(points.isEmpty)
                }
                if let c = manifest.calibration {
                    LabeledContent("Saved", value: String(format: "×%.5f (%.2f mm)", c.factor, c.measuredMillimeters))
                }
            } header: {
                Text("Calipers (2 points)")
            } footer: {
                Text("Click two clear points on the model (in the Model view) and type the real measurement between them.")
            }

            KnownDimensionsSection(item: item, points: model.pickedPoints)
        }
        .formStyle(.grouped)
        .disabled(model.selectedIsReconstructing)
    }

    func format(_ p: SIMD3<Float>) -> String { String(format: "%.4f, %.4f, %.4f", p.x, p.y, p.z) }
}

/// What the sheet was measured with: it decides how much the scale can be trusted.
struct SheetMethodPicker: View {
    @Environment(StudioModel.self) private var model

    var body: some View {
        if model.sheetInfo.isMeasured {
            Picker("Measured with", selection: Binding(get: { model.sheetMethod ?? .ruler }, set: { model.sheetMethod = $0 })) {
                Text(SheetMeasureMethod.calipers.displayName).tag(SheetMeasureMethod.calipers)
                Text(SheetMeasureMethod.ruler.displayName).tag(SheetMeasureMethod.ruler)
                if model.sheetMethod == .estimated { Text("Not measured: calculated").tag(SheetMeasureMethod.estimated) }
            }
        }
    }
}

/// Calibration sheet with markers: printed sheet measurements, detection and result.
struct SheetSection: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem
    @ViewState private var paper: CalibrationSheet.Paper = .a4

    var body: some View {
        @Bindable var model = model
        Section {
            HStack {
                Picker("Paper", selection: $paper) {
                    ForEach(CalibrationSheet.Paper.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }
                .labelsHidden()
                Button("Save PDF…") { model.saveSheetPDF(paper: paper) }
            }
            TextField("Measured A–B (mm)", text: $model.sheetMeasuredHorizontal)
            TextField("Measured C–D (mm)", text: $model.sheetMeasuredVertical)
            SheetMethodPicker()
            if let evidence = SheetSizeEvidence(item.manifest), let warning = evidence.warning {
                Label(warning, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
                if let corrected = evidence.corrected {
                    Button("Use \(SheetSizeEvidence.describe(corrected)) (calculated)") {
                        Task { await model.useCalculatedSheet(corrected, for: item.folder) }
                    }
                    .disabled(model.markerProgress != nil)
                    .help("Until you measure the sheet: the scale of this part is recomputed with the size that the other sources give the sheet (±1.5%)")
                }
            }
            if let check = model.sheetInfo.printCheck {
                Text(check.message).font(.caption)
                    .foregroundStyle(check.isUsable ? (model.sheetWarning == nil ? .green : .orange) : .red)
            } else if let own = item.manifest.calibrationSheet, own.isMeasured {
                Text("This scan carries its own: \(SheetSizeEvidence.describe(own)), \(own.isMeasuredByHand ? "measured on the iPhone or in a previous process" : "calculated by the app").")
                    .font(.caption).foregroundStyle(.secondary)
            } else if model.sheetInfo.isMeasured == false {
                Text("If not measured, printing at 100% is assumed (printers are usually off by 0.5–1.5%).")
                    .font(.caption).foregroundStyle(.orange)
            }
            Button("Sheet assistant…") { model.showSheetWizard = true }
            HStack {
                Button("Detect sheet and compute scale") { Task { await model.estimateMarkerScale() } }
                    .disabled(model.markerProgress != nil || !item.hasModel)
                if let p = model.markerProgress { ProgressView(value: p).frame(width: 90) }
            }
            if let e = item.manifest.markerScale {
                LabeledContent("Factor", value: String(format: "×%.5f ± %.2f%%", e.factor, e.relativeMAD * 100))
                LabeledContent("Residual", value: String(format: "RMS %.2f mm · max %.2f mm", e.residualRMSMillimeters, e.residualMaxMillimeters))
                    .foregroundStyle(e.residualRMSMillimeters < 0.5 ? .green : e.residualRMSMillimeters < 1.5 ? .orange : .red)
                LabeledContent("Data", value: "\(e.markersUsed) markers · \(e.shotsUsed) photos")
                if let a = e.anisotropy {
                    LabeledContent("H/V distortion", value: String(format: "%+.2f%%", a * 100))
                        .foregroundStyle(abs(a) < 0.003 ? .green : .orange)
                }
                if let c = e.checks {
                    LabeledContent("Checked", value: String(format: "±%.2f%% (max %.2f%%) · markers at %.1f mm", c.scaleRMS * 100, c.scaleMax * 100, c.positionMaxMillimeters))
                        .foregroundStyle(c.scaleMax < 0.003 && c.positionMaxMillimeters < 1.5 ? .green : c.scaleMax < 0.006 ? .orange : .red)
                        .help("Check points: the scale is computed again setting aside two opposite markers (\(c.pairs) pairs) and the distance between them is measured with it. It is the real error of the scale on a measurement that was not used to compute it. A marker far from its place gives away a sheet that wasn't flat or that moved.")
                }
            }
        } header: {
            Text("Calibration sheet")
        } footer: {
            Text("Print at 100%, measure A–B and C–D with calipers or a ruler (nominal 140 mm) and put the part in the box. Works with any iPhone.")
        }
    }
}

// MARK: - Export

/// The face the part rested on: whether it is known, and the risers that lifted it off the paper.
struct UndersideRows: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem

    var body: some View {
        if let crop = model.cropVolume(for: item), crop.enabled, !crop.planes.isEmpty {
            if crop.planes.contains(where: \.capsBase) {
                let photographed = item.manifest.activeShots.filter { $0.ring == .flipped }.count
                let waiting = model.photoRequests[item.id]?.status == .waiting
                VStack(alignment: .leading, spacing: 6) {
                    Label(photographed == 0 ? "The bottom is assumed flat: no photo shows it."
                          : "The bottom is assumed flat: its \(photographed) photos didn't fit with the rest (smooth or dark part). The AI can look at them.",
                          systemImage: "square.bottomhalf.filled")
                        .font(.callout)
                    if photographed == 0 {
                        Button(waiting ? "Requested from the iPhone" : "Ask the iPhone for the bottom") { model.requestPhotos(item, zones: nil) }
                            .controlSize(.small)
                            .disabled(waiting || model.preparingPhotoRequest || model.isQueuedOrProcessing(item.id) || !item.hasModel)
                    }
                }
            }
            Toggle("It was on risers", isOn: Binding(get: { item.manifest.raisedMillimeters != nil },
                                                    set: { model.setRaised($0 ? Risers.suggestedHeight : nil) }))
                .help("The part was lifted off the sheet or the table on three posts of the same height: the cut is made at that height")
            if let height = item.manifest.raisedMillimeters {
                TextField("Riser height (mm)", value: Binding(get: { height }, set: { model.setRaised($0) }), format: .number.precision(.fractionLength(0...2)))
            }
        }
    }
}

struct ExportPane: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem

    var manifest: SessionManifest { item.manifest }

    var body: some View {
        Form {
            Section {
                if let crop = model.cropVolume(for: item) {
                    Toggle("Isolate the part", isOn: Binding(get: { crop.enabled }, set: { model.setCropEnabled($0) }))
                    Text(manifest.guided == nil
                         ? "Cuts along the sheet plane (sheet and table out)\(crop.planes.contains { $0.capsBase } ? " and closes the base with a flat cap" : ""); removes the remnants that fall outside the part's silhouette in the photos."
                         : crop.planes.contains { $0.capsBase }
                         ? "Removes the table, the floor and whatever lies outside the volume the iPhone measured, and closes the base with a flat cap."
                         : "Removes whatever lies outside the volume the iPhone measured (table, floor, loose remnants).")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(manifest.guided == nil ? "Automatic cropping needs a guided capture or, in manual mode, the calibration sheet under the part."
                         : "Reconstruct (or process) to compute the part's volume.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                UndersideRows(item: item)
                if manifest.markerScale != nil {
                    Toggle("Rest it as it stood on the sheet", isOn: Binding(get: { manifest.alignToSheet ?? true },
                                                                           set: { model.setAlignToSheet($0) }))
                }
            } header: {
                Text("Part")
            }

            PrintSection(item: item)

            Section {
                Button { model.showDemoVideo = true } label: { Label("Record demo video…", systemImage: "video") }
                    .disabled(!item.hasModel || model.selectedIsReconstructing)
            } header: { Text("Show it off") } footer: { Text("The part turning, or how it has evolved, in 10, 20 or 30 seconds.") }

            Section("Folder") {
                Button("Open exports in Finder") { model.reveal(item.folder.exportsDirectory) }
                Button("Show the session in Finder") { model.reveal(item.folder.root) }
            }
        }
        .formStyle(.grouped)
    }
}

/// What was done to the mesh to print it and how the caliper dimensions turn out.
struct PrepSummary: View {
    let report: PrintPrepReport

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let fit = report.fit {
                Text(String(format: "Dimensions: scale ×%.4f · surface %@ mm · error %@ → %@ mm",
                            report.scaleCorrection, ScalePrecision.mm(fit.offset).replacingOccurrences(of: " mm", with: ""),
                            ScalePrecision.mm(fit.rmsBefore), ScalePrecision.mm(fit.rmsAfter)))
            }
            if abs(report.surfaceOffset) >= 0.01 {
                Text("Surface offset \(ScalePrecision.mm(report.surfaceOffset)) inward (\(report.surfaceSource == "manual" ? "by hand" : "from your dimensions")).")
            }
            if let sil = report.silhouette {
                Text("Photo silhouettes: " + sil.text + ".")
            }
            if let rev = report.revolution {
                Text("Part of revolution: dents corrected over \(Int((rev.circularFraction * 100).rounded()))% of its height (mean \(ScalePrecision.mm(rev.meanCorrection)), max \(ScalePrecision.mm(rev.maxCorrection))) · Ø \(String(format: "%.2f", rev.medianDiameter)) mm.")
            }
            if let n = report.meshEdits, n > 0 {
                Text("\(n) local touch-up(s) (bumps, dents, holes): they are undone in AI › Timeline.")
            }
            if let snap = report.straighten {
                let planes = snap.changes.filter { $0.kind == "plane" }.count, cylinders = snap.changes.filter { $0.kind == "cylinder" }.count
                Text("Straightened \(planes) faces and \(cylinders) cylinders (max \(ScalePrecision.mm(snap.maxDisplacement))).")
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
        .help("Nominal · measured on the reconstructed mesh → measured on the prepared mesh (tolerance ±\(String(format: "%.2f", d.tolerance)) mm)")
    }
}

/// From the scan to the printer: format, material, settings, check, estimate, export and open in the slicer.
struct PrintSection: View {
    /// The panel stays mounted when hidden: the check (repair, features, estimate) is only done if it is being viewed.
    @AppStorage("inspectorPane") private var pane = SessionInspector.Pane.process.rawValue
    private var tabIsShown: Bool { pane == SessionInspector.Pane.export.rawValue }
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem
    @ViewState private var computing = false

    struct StatusKey: Hashable {
        var session: URL
        var stamp: Date?
        var material: PrintMaterial
        var shrinkXY, shrinkZ, offset, minWall: Double
        var prep: PrintPrep
        /// What changes the part in mm: scale, dimensions and crop.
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
                // Starting point: what the dimensions said, or what is typical with RealityKit cropping.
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
            Toggle("Repair the mesh", isOn: binding(\.repair))
                .help("Closes holes up to 30 mm in perimeter, removes loose pieces and orients the faces. What gets invented when capping is marked in the check.")
            Picker("Compensate surface", selection: surfaceMode) {
                Text("With my dimensions").tag(SurfaceMode.auto)
                Text("No").tag(SurfaceMode.off)
                Text("Manual").tag(SurfaceMode.manual)
            }
            .help("Photogrammetry can leave the surface somewhat “swollen”: outer dimensions come out large and holes small. “With my dimensions” computes it from the caliper measurements you give in Diagnosis.")
            if case .manual = prep.surface {
                LabeledContent("Inward") {
                    TextField("0.3", value: manualOffset, format: .number.precision(.fractionLength(0...2)))
                        .multilineTextAlignment(.trailing).frame(width: 60)
                    Text("mm").foregroundStyle(.secondary)
                }
            }
            Toggle("Fit to my dimensions", isOn: binding(\.fitToDimensions))
                .disabled(item.manifest.knownDimensions.isEmpty)
                .help(item.manifest.knownDimensions.isEmpty
                      ? "Add caliper measurements in Diagnosis › Known dimensions."
                      : "Corrects scale and surface with the caliper measurements (only if they determine it and it is believable).")
            Toggle("Straighten faces and holes", isOn: binding(\.straighten))
                .help("Flattens the flat faces and rounds the detected holes and bosses (mechanical parts). A hole with a diameter dimension ends up exactly at that measurement.")
            Toggle("Fit to the silhouettes", isOn: binding(\.silhouette))
                .help("Compares the part with its silhouette in each photo: fills the smooth dents photogrammetry leaves in shiny areas (up to 4 mm) and pulls in whatever sticks out of the real part (up to 2 mm). It does not touch holes or recesses with edges, or the base. Most useful on iPhones without LiDAR.")
            Picker("Part of revolution", selection: Binding(get: { prep.revolution },
                                                            set: { v in var p = prep; p.revolution = v; model.setPrintPrep(p) })) {
                Text("Automatic").tag(PrintPrep.Revolution.auto)
                Text("Yes").tag(PrintPrep.Revolution.on)
                Text("No").tag(PrintPrep.Revolution.off)
            }
            .help("Cans, bottles, bushings, pulleys: in smooth shiny areas photogrammetry leaves dents. Each circular section returns to its radius; what isn't circular (a push button, a tab) is not touched. “Automatic” only acts if most of the part is of revolution; “Yes” also corrects the circular portions of a part that is not entirely so.")
            if let report = model.printStatus[item.id]?.prep {
                PrepSummary(report: report)
            }
        } header: {
            Text("Part accuracy")
        } footer: {
            Text("It is saved in the scan and applied to the STL, the 3MF and the estimate; the reconstruction does not change.")
        }

        Section {
            Picker("Format", selection: $model.exportFormat) {
                ForEach(StudioModel.ExportFormat.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            Picker("Material", selection: $model.printMaterial) {
                ForEach(PrintMaterial.allCases) { Text($0.displayName).tag($0) }
            }
            LabeledContent("XY shrinkage") {
                TextField("0", value: $model.shrinkXYPercent, format: .number.precision(.fractionLength(0...2)))
                    .multilineTextAlignment(.trailing).frame(width: 60)
                Text("%").foregroundStyle(.secondary)
            }
            .help("How much the material shrinks on cooling (e.g. ABS ≈ 0.5%). The part is enlarged to compensate.")
            LabeledContent("Z shrinkage") {
                TextField("0", value: $model.shrinkZPercent, format: .number.precision(.fractionLength(0...2)))
                    .multilineTextAlignment(.trailing).frame(width: 60)
                Text("%").foregroundStyle(.secondary)
            }
            LabeledContent("XY clearance") {
                TextField("0", value: $model.xyOffsetMillimeters, format: .number.precision(.fractionLength(0...2)))
                    .multilineTextAlignment(.trailing).frame(width: 60)
                Text("mm").foregroundStyle(.secondary)
            }
            .help("Like the slicer's “XY compensation”: positive thickens the outer walls and narrows the holes; negative the opposite (e.g. −0.15 so that it fits into a slot).")
            LabeledContent("Minimum wall") {
                TextField("0.8", value: $model.minWallThickness, format: .number.precision(.fractionLength(0...2)))
                    .multilineTextAlignment(.trailing).frame(width: 60)
                Text("mm").foregroundStyle(.secondary)
            }
            .help("Below this a thin wall is flagged (0.8 mm = two perimeters with a 0.4 nozzle).")
        } header: {
            Text("For printing")
        } footer: {
            Text("Applied when exporting and when opening in the slicer; the session's model does not change.")
        }

        Section {
            if computing && model.printStatus[item.id] == nil {
                HStack { ProgressView().controlSize(.small); Text("Checking the mesh…").foregroundStyle(.secondary) }
            } else if let status = model.printStatus[item.id] {
                let check = status.check
                Label(check.isPrintReady ? "Ready to print" : "Not ready to print yet",
                      systemImage: check.isPrintReady ? "checkmark.seal.fill" : "exclamationmark.octagon.fill")
                    .foregroundStyle(check.isPrintReady ? .green : .red)
                    .font(.callout.weight(.semibold))
                ForEach(Array(check.issues.enumerated()), id: \.offset) { _, issue in
                    Label(issue.message, systemImage: issue.severity == .blocker ? "xmark.octagon" : issue.severity == .warning ? "exclamationmark.triangle" : "info.circle")
                        .font(.caption)
                        .foregroundStyle(issue.severity == .blocker ? .red : issue.severity == .warning ? .orange : .secondary)
                }
                if !check.thinRegions.isEmpty {
                    Text("Thin walls are shown in the viewer with the “Thin walls” layer.").font(.caption).foregroundStyle(.secondary)
                }
            } else if !item.hasModel {
                Text("Process the session to check it.").font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("Print check")
        }

        Section {
            if let e = model.printStatus[item.id]?.estimate {
                LabeledContent("Weight", value: String(format: "≈ %.0f g", e.grams))
                if let meters = e.filamentMeters {
                    LabeledContent("Filament", value: String(format: "≈ %.1f m", meters))
                }
                LabeledContent("Time", value: Duration.seconds(e.seconds).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated)))
                LabeledContent("Layers", value: "\(e.layerCount)")
                Text(PrintEstimate.disclaimer).font(.caption).foregroundStyle(.secondary)
            } else if model.printStatus[item.id] != nil {
                Text(prep.repair ? "The mesh is still open after repairing it (large holes): without a volume it can't be estimated."
                                 : "The mesh is not closed: turn on “Repair the mesh” to estimate.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("Estimate · \(model.printMaterial.displayName)")
        }
        .task(id: tabIsShown ? statusKey : nil) {
            guard tabIsShown else { return }
            guard item.hasModel else { return }
            // Returning to the tab with the same settings does not repeat the repair, features and estimate.
            let key = AnyHashable(statusKey)
            if model.printStatus[item.id] != nil, model.printStatusKeys[item.id] == key { return }
            computing = true
            await model.refreshPrintStatus(item)
            if !Task.isCancelled { model.printStatusKeys[item.id] = key }
            computing = false
        }

        Section {
            LabeledContent("Scale", value: StudioModel.scaleName(item.manifest.effectiveScale.source))
            if let stl = item.autoReport?.stl, item.autoUpToDate {
                LabeledContent("Size", value: String(format: "%.1f × %.1f × %.1f mm", stl.sizeMillimeters[0], stl.sizeMillimeters[1], stl.sizeMillimeters[2]))
                LabeledContent("Triangles", value: stl.triangles.formatted())
            }
            Button { model.exportSTL() } label: {
                Label("Export \(model.exportFormat == .stl ? "STL" : "3MF")…", systemImage: "square.and.arrow.up")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            .disabled(!item.hasModel || model.exportBusy || model.selectedIsReconstructing)
            let slicers = model.installedSlicers
            if slicers.isEmpty {
                Text("With Bambu Studio, OrcaSlicer, PrusaSlicer or Cura installed, you'll be able to open the part directly from here.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(slicers) { slicer in
                    Button { model.openInSlicer(slicer.app) } label: {
                        Label("Open in \(slicer.app.name)", systemImage: "printer")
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
                        Text("Drag it to your slicer or to Finder").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
                .onDrag { NSItemProvider(contentsOf: url) ?? NSItemProvider() }
                .help("The STL from the automatic process (without the print settings)")
            }
        } header: {
            Text("Export")
        } footer: {
            Text("In millimeters, Z up, resting on the bed and centered.")
        }
    }

}

