import AppKit
import ReconEngine
import ScanCore
import SwiftUI

// MARK: - Diagnosis

struct DiagnosticsTab: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem

    var ai: AIModel { model.ai }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Button {
                        Task { await ai.runDiagnostics(folder: item.folder) }
                    } label: { Label("Run diagnosis", systemImage: "stethoscope") }
                    .buttonStyle(.borderedProminent)
                    .disabled(ai.diagnosticsStep != nil || !item.hasModel || model.selectedIsReconstructing)
                    if let step = ai.diagnosticsStep { ProgressView().controlSize(.small); Text(step).foregroundStyle(.secondary) }
                    Spacer()
                    if let r = ai.report { Text("Generated \(r.generatedAt.formatted(date: .abbreviated, time: .shortened))").foregroundStyle(.secondary) }
                }
                if !item.hasModel {
                    Text("Reconstruct first (with OBJ output and poses) to be able to run the diagnosis.").foregroundStyle(.secondary)
                }
                if let error = ai.error { Label(error, systemImage: "xmark.octagon").foregroundStyle(.red) }
                if ai.report != nil, ai.diagnosticsIsStale {
                    Label("Computed with earlier data: the scale, crop, dimensions or mesh changed afterwards. “Run diagnosis” brings it up to date.",
                          systemImage: "clock.arrow.circlepath")
                        .font(.caption).foregroundStyle(.orange)
                }
                if let r = ai.report { content(r) }
                if item.hasModel { ReferencePartSection(item: item) }
            }
            .padding()
        }
        .onAppear { ai.load(folder: item.folder) }
    }

    @ViewBuilder
    private func meshAndCoverage(_ r: DiagnosticsReport) -> some View {
            GroupBox("Mesh") {
                Grid(alignment: .leading, verticalSpacing: 4) {
                    GridRow { Text("Triangles"); Text("\(r.mesh.triangleCount)") }
                    GridRow { Text("Closed"); Text(r.mesh.isWatertight ? "yes" : "no (\(r.mesh.holes.count) holes)") }
                    GridRow { Text("Components"); Text("\(r.mesh.components.count) (\(r.mesh.components.filter(\.isFloater).count) loose)") }
                    GridRow { Text("Size"); Text(String(format: "%.1f × %.1f × %.1f mm", r.mesh.boundsMax.x - r.mesh.boundsMin.x,
                                                          r.mesh.boundsMax.y - r.mesh.boundsMin.y, r.mesh.boundsMax.z - r.mesh.boundsMin.z)) }
                    if let v = r.mesh.volume { GridRow { Text("Volume"); Text(String(format: "%.1f cm³", v / 1000)) } }
                    GridRow { Text("Scale"); Text(String(format: "×%.5f (%@)", r.scale.factor, r.scale.source)) }
                }
                .font(.caption)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let cov = r.coverage {
                GroupBox("Camera coverage") {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(String(format: "%.0f%% well seen · %.0f%% weak · %d cameras", cov.fractionWellSeen * 100, cov.fractionWeak * 100, cov.cameras))
                        ForEach(cov.regions, id: \.id) { z in
                            Text(String(format: "%@ %@: %.1f cm², max %d views", z.id, z.direction, z.areaSquareCentimeters, z.maxViews))
                        }
                        let missing = PhotoRequests.spots(r)
                        if !missing.isEmpty {
                            let waiting = model.photoRequests[item.id]?.status == .waiting
                            Button { model.requestPhotos(item, zones: missing) } label: {
                                Label(waiting ? "Requested from the iPhone" : "Ask the iPhone for the missing photos", systemImage: "iphone.gen3")
                            }
                            .controlSize(.small)
                            .disabled(waiting || model.preparingPhotoRequest || model.isQueuedOrProcessing(item.id))
                            .help("The iPhone gets an image of each spot (\(missing.map(\.title).joined(separator: ", "))); once the photos are taken they are added to this scan and it is processed again")
                            .padding(.top, 4)
                        }
                    }
                    .font(.caption)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
    }

    @ViewBuilder
    func content(_ r: DiagnosticsReport) -> some View {
        GroupBox("Problems detected (\(r.issues.count))") {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(r.issues) { issue in IssueRow(issue: issue) }
                if r.issues.isEmpty { Text("No problems detected by the rules.").foregroundStyle(.secondary) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        let images = r.images
        if !images.isEmpty {
            GroupBox("Views") {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 10)], spacing: 10) {
                    ForEach(images, id: \.id) { ref in
                        VStack(spacing: 4) {
                            DiskImage(url: item.folder.root.appending(path: ref.file)).frame(height: 160)
                            Text("\(ref.view.displayName) · \(ref.mode.rawValue)").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }

        // Side by side if they fit; otherwise, one below the other (narrow window or inspector open).
        ByWidth(from: 620) {
            HStack(alignment: .top, spacing: 16) { meshAndCoverage(r) }
        } narrow: {
            VStack(alignment: .leading, spacing: 12) { meshAndCoverage(r) }
        }

        GroupBox("Detected features") {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(r.features.cylinders, id: \.id) { c in
                    Text(String(format: "%@ · %@ Ø%.2f mm · length %.1f mm · arc %.0f%% · residual %.3f mm", c.id,
                                c.isHole ? "hole" : "boss", c.diameter, c.length, c.arcCoverage * 100, c.residualRMS))
                }
                ForEach(r.features.planes, id: \.id) { p in
                    Text(String(format: "%@ · face %@ · %.1f cm² · flatness %.2f mm", p.id, CoverageAnalyzer.describe(p.normal.simd),
                                p.area / 100, p.flatnessRMS))
                }
                if r.features.planes.isEmpty && r.features.cylinders.isEmpty { Text("None (organic surface).").foregroundStyle(.secondary) }
            }
            .font(.caption.monospaced())
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        if !r.knownDimensions.isEmpty {
            GroupBox("Known dimensions") {
                Grid(alignment: .leading, verticalSpacing: 4) {
                    ForEach(r.knownDimensions, id: \.id) { d in
                        GridRow {
                            Text("\(d.id) \(d.name)")
                            Text(String(format: "%.2f ± %.2f", d.nominalMillimeters, d.toleranceMillimeters))
                            Text(d.measuredMillimeters.map { String(format: "%.2f mm", $0) } ?? "—")
                            Text(d.status == .ok ? "OK" : d.status == .outOfTolerance ? "Out" : "Unresolved")
                                .foregroundStyle(d.status == .ok ? .green : d.status == .outOfTolerance ? .red : .orange)
                        }
                    }
                }
                .font(.caption)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

struct IssueRow: View {
    let issue: DiagnosticIssue

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: issue.severity == .critical ? "exclamationmark.octagon.fill"
                  : issue.severity == .warning ? "exclamationmark.triangle.fill" : "info.circle")
                .foregroundStyle(issue.severity == .critical ? .red : issue.severity == .warning ? .orange : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(issue.message)
                Text("→ \(issue.recommendation)").font(.caption).foregroundStyle(.secondary)
                if !issue.evidence.isEmpty {
                    Text(issue.evidence.joined(separator: " · ")).font(.caption2.monospaced()).foregroundStyle(.tertiary)
                }
            }
        }
    }
}

/// Image from disk loaded outside the view body (previously it was re-read from disk on every redraw).
struct DiskImage: View {
    let url: URL
    @ViewState private var image: NSImage?

    var body: some View {
        ZStack {
            if let image { Image(nsImage: image).resizable().scaledToFit() } else { Rectangle().fill(.quaternary) }
        }
        .task(id: url) {
            let url = url
            image = await Task.detached(priority: .utility) { NSImage(contentsOf: url) }.value
        }
    }
}

// MARK: - Known dimensions (Model tab)

struct KnownDimensionsSection: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem
    let points: [SIMD3<Float>]
    @ViewState private var name = ""
    @ViewState private var kind: KnownDimension.Kind = .diameter
    @ViewState private var nominal = ""
    @ViewState private var tolerance = "0.2"
    @ViewState private var axis = "x"

    var needed: Int { kind == .overall ? 0 : kind == .diameter ? 1 : 2 }

    var body: some View {
        Section("Known dimensions") {
            ForEach(item.manifest.knownDimensions, id: \.id) { (d: KnownDimension) in
                KnownDimensionRow(dimension: d) { model.deleteKnownDimension(d.id) }
            }
            TextField("Name (e.g. Mounting hole)", text: $name)
            Picker("Type", selection: $kind) {
                ForEach(KnownDimension.Kind.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            if kind == .overall {
                Picker("Axis", selection: $axis) { Text("X").tag("x"); Text("Y").tag("y"); Text("Z (height)").tag("z") }
            } else {
                Text(kind == .diameter ? "Mark a point on the hole or boss (point A), or leave it unmarked and let your connected AI find it."
                     : "Mark points A and B in the viewer (on each face, for a thickness).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                TextField("Nominal (mm)", text: $nominal)
                TextField("Tolerance ± (mm)", text: $tolerance)
            }
            Button("Add dimension") {
                let anchors = points.count >= needed ? Array(points.prefix(needed)) : []
                model.addKnownDimension(name: name.isEmpty ? kind.displayName : name, kind: kind, nominal: nominal, tolerance: tolerance,
                                        anchors: anchors, axis: kind == .overall ? axis : nil)
                name = ""
                nominal = ""
            }
            .disabled(Double(nominal.replacingOccurrences(of: ",", with: ".")) == nil)
        }
    }
}

struct KnownDimensionRow: View {
    let dimension: KnownDimension
    let onDelete: () -> Void

    var detail: String {
        let base = "\(dimension.kind.displayName) " + String(format: "%.2f ± %.2f mm", dimension.nominalMillimeters, dimension.toleranceMillimeters)
        return dimension.hasReferences ? base : base + " · no reference"
    }

    var body: some View {
        HStack {
            VStack(alignment: .leading) {
                Text("\(dimension.id) \(dimension.name)")
                Text(detail).font(.caption).foregroundStyle(dimension.hasReferences ? Color.secondary : Color.orange)
            }
            Spacer()
            Button(role: .destructive, action: onDelete) { Image(systemName: "trash") }
                .buttonStyle(.borderless)
        }
    }
}
