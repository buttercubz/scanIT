import AppKit
import ReconEngine
import ScanCore
import SwiftUI

// MARK: - Diagnóstico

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
                    } label: { Label("Generar diagnóstico", systemImage: "stethoscope") }
                    .buttonStyle(.borderedProminent)
                    .disabled(ai.diagnosticsStep != nil || !item.hasModel || model.selectedIsReconstructing)
                    if let step = ai.diagnosticsStep { ProgressView().controlSize(.small); Text(step).foregroundStyle(.secondary) }
                    Spacer()
                    if let r = ai.report { Text("Generado \(r.generatedAt.formatted(date: .abbreviated, time: .shortened))").foregroundStyle(.secondary) }
                }
                if !item.hasModel {
                    Text("Reconstruye primero (con salida OBJ y poses) para poder diagnosticar.").foregroundStyle(.secondary)
                }
                if let error = ai.error { Label(error, systemImage: "xmark.octagon").foregroundStyle(.red) }
                if ai.report != nil, ai.diagnosticsIsStale {
                    Label("Calculado con los datos de antes: la escala, el recorte, las cotas o la malla cambiaron después. «Generar diagnóstico» lo pone al día.",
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
            GroupBox("Malla") {
                Grid(alignment: .leading, verticalSpacing: 4) {
                    GridRow { Text("Triángulos"); Text("\(r.mesh.triangleCount)") }
                    GridRow { Text("Cerrada"); Text(r.mesh.isWatertight ? "sí" : "no (\(r.mesh.holes.count) huecos)") }
                    GridRow { Text("Componentes"); Text("\(r.mesh.components.count) (\(r.mesh.components.filter(\.isFloater).count) sueltas)") }
                    GridRow { Text("Tamaño"); Text(String(format: "%.1f × %.1f × %.1f mm", r.mesh.boundsMax.x - r.mesh.boundsMin.x,
                                                          r.mesh.boundsMax.y - r.mesh.boundsMin.y, r.mesh.boundsMax.z - r.mesh.boundsMin.z)) }
                    if let v = r.mesh.volume { GridRow { Text("Volumen"); Text(String(format: "%.1f cm³", v / 1000)) } }
                    GridRow { Text("Escala"); Text(String(format: "×%.5f (%@)", r.scale.factor, r.scale.source)) }
                }
                .font(.caption)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let cov = r.coverage {
                GroupBox("Cobertura de cámaras") {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(String(format: "%.0f %% bien vista · %.0f %% débil · %d cámaras", cov.fractionWellSeen * 100, cov.fractionWeak * 100, cov.cameras))
                        ForEach(cov.regions, id: \.id) { z in
                            Text(String(format: "%@ %@: %.1f cm², máx %d vistas", z.id, z.direction, z.areaSquareCentimeters, z.maxViews))
                        }
                        let missing = PhotoRequests.spots(r)
                        if !missing.isEmpty {
                            let waiting = model.photoRequests[item.id]?.status == .waiting
                            Button { model.requestPhotos(item, zones: missing) } label: {
                                Label(waiting ? "Pedidas al iPhone" : "Pedir al iPhone las fotos que faltan", systemImage: "iphone.gen3")
                            }
                            .controlSize(.small)
                            .disabled(waiting || model.preparingPhotoRequest || model.isQueuedOrProcessing(item.id))
                            .help("Al iPhone le llega una imagen de cada sitio (\(missing.map(\.title).joined(separator: ", "))); al hacer las fotos se suman a este escaneo y se vuelve a procesar")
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
        GroupBox("Problemas detectados (\(r.issues.count))") {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(r.issues) { issue in IssueRow(issue: issue) }
                if r.issues.isEmpty { Text("Sin problemas detectados por las reglas.").foregroundStyle(.secondary) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        let images = r.images
        if !images.isEmpty {
            GroupBox("Vistas") {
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

        // Lado a lado si caben; si no, una debajo de otra (ventana estrecha o inspector abierto).
        ByWidth(from: 620) {
            HStack(alignment: .top, spacing: 16) { meshAndCoverage(r) }
        } narrow: {
            VStack(alignment: .leading, spacing: 12) { meshAndCoverage(r) }
        }

        GroupBox("Rasgos detectados") {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(r.features.cylinders, id: \.id) { c in
                    Text(String(format: "%@ · %@ Ø%.2f mm · largo %.1f mm · arco %.0f %% · residuo %.3f mm", c.id,
                                c.isHole ? "agujero" : "resalte", c.diameter, c.length, c.arcCoverage * 100, c.residualRMS))
                }
                ForEach(r.features.planes, id: \.id) { p in
                    Text(String(format: "%@ · cara %@ · %.1f cm² · planitud %.2f mm", p.id, CoverageAnalyzer.describe(p.normal.simd),
                                p.area / 100, p.flatnessRMS))
                }
                if r.features.planes.isEmpty && r.features.cylinders.isEmpty { Text("Ninguno (superficie orgánica).").foregroundStyle(.secondary) }
            }
            .font(.caption.monospaced())
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        if !r.knownDimensions.isEmpty {
            GroupBox("Cotas conocidas") {
                Grid(alignment: .leading, verticalSpacing: 4) {
                    ForEach(r.knownDimensions, id: \.id) { d in
                        GridRow {
                            Text("\(d.id) \(d.name)")
                            Text(String(format: "%.2f ± %.2f", d.nominalMillimeters, d.toleranceMillimeters))
                            Text(d.measuredMillimeters.map { String(format: "%.2f mm", $0) } ?? "—")
                            Text(d.status == .ok ? "OK" : d.status == .outOfTolerance ? "Fuera" : "Sin resolver")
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

/// Imagen del disco cargada fuera del cuerpo de la vista (antes se releía del disco en cada redibujado).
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

// MARK: - Cotas conocidas (pestaña Modelo)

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
        Section("Cotas conocidas") {
            ForEach(item.manifest.knownDimensions, id: \.id) { (d: KnownDimension) in
                KnownDimensionRow(dimension: d) { model.deleteKnownDimension(d.id) }
            }
            TextField("Nombre (p. ej. Agujero de montaje)", text: $name)
            Picker("Tipo", selection: $kind) {
                ForEach(KnownDimension.Kind.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            if kind == .overall {
                Picker("Eje", selection: $axis) { Text("X").tag("x"); Text("Y").tag("y"); Text("Z (alto)").tag("z") }
            } else {
                Text(kind == .diameter ? "Marca un punto sobre el agujero o resalte (punto A), o déjalo sin marcar y que lo busque tu IA conectada."
                     : "Marca los puntos A y B en el visor (en cada cara, para un espesor).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                TextField("Nominal (mm)", text: $nominal)
                TextField("Tolerancia ± (mm)", text: $tolerance)
            }
            Button("Añadir cota") {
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
        return dimension.hasReferences ? base : base + " · sin referencia"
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
