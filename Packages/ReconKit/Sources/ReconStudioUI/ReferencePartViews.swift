import SwiftUI
import ReconEngine

/// Comprobar la precisión sin calibre: imprimir la pieza de referencia, escanearla y compararla con su diseño.
struct ReferencePartSection: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Text("¿Sin calibre? Imprime la pieza de referencia (placa 70 × 45 × 12 mm con agujero Ø10 y resalte Ø16), píntale puntos con rotulador por todas las caras, escanéala con la captura guiada sobre la hoja y compárala aquí con su diseño.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ViewThatFits(in: .horizontal) {
                    HStack { buttons }
                    VStack(alignment: .leading) { buttons }
                }
                if let report = model.referenceCheck(for: item) {
                    ReferenceResults(report: report)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label("Pieza de referencia", systemImage: "checkmark.seal")
        }
    }

    @ViewBuilder private var buttons: some View {
        Button {
            model.compareWithReference(item)
        } label: {
            Label("Comparar con el diseño", systemImage: "ruler")
        }
        .disabled(model.checkingReference.contains(item.id) || model.selectedIsReconstructing)
        Button("Guardar el STL para imprimir…") { model.saveReferenceSTL() }
        if model.checkingReference.contains(item.id) {
            ProgressView().controlSize(.small)
        }
    }
}

struct ReferenceResults: View {
    let report: ReferencePart.Report

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 4) {
                GridRow {
                    Text("Cota"); Text("Diseño"); Text("Escaneo"); Text("Diferencia")
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                ForEach(report.measures) { m in
                    GridRow {
                        Text(m.name).help(m.note ?? "")
                        Text(String(format: "%.2f", m.nominal)).monospacedDigit()
                        Text(m.measured.map { String(format: "%.2f", $0) } ?? "—").monospacedDigit()
                        if let d = m.deviation {
                            Text(String(format: "%+.2f mm", d)).monospacedDigit().foregroundStyle(Self.color(d))
                        } else {
                            Text("sin detectar").foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .font(.callout)
            if let e = report.meanAbsoluteError {
                Text("Error medio: \(String(format: "%.2f", e)) mm · \(report.checkedAt.formatted(date: .omitted, time: .shortened))")
                    .font(.callout.weight(.semibold))
            }
            ForEach(report.notes, id: \.self) { note in
                Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.top, 4)
    }

    static func color(_ d: Double) -> Color { abs(d) <= 0.2 ? .green : abs(d) <= 0.5 ? .orange : .red }
}
