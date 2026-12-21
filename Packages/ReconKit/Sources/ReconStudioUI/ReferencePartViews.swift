import SwiftUI
import ReconEngine

/// Check accuracy without calipers: print the reference part, scan it and compare it with its design.
struct ReferencePartSection: View {
    @Environment(StudioModel.self) private var model
    let item: StudioModel.SessionItem

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Text("No calipers? Print the reference part (70 × 45 × 12 mm plate with a Ø10 hole and a Ø16 boss), mark dots on all its faces with a marker pen, scan it on the sheet with guided capture and compare it here with its design.")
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
            Label("Reference part", systemImage: "checkmark.seal")
        }
    }

    @ViewBuilder private var buttons: some View {
        Button {
            model.compareWithReference(item)
        } label: {
            Label("Compare with the design", systemImage: "ruler")
        }
        .disabled(model.checkingReference.contains(item.id) || model.selectedIsReconstructing)
        Button("Save the STL to print…") { model.saveReferenceSTL() }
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
                    Text("Dimension"); Text("Design"); Text("Scan"); Text("Difference")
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
                            Text("not detected").foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .font(.callout)
            if let e = report.meanAbsoluteError {
                Text("Mean error: \(String(format: "%.2f", e)) mm · \(report.checkedAt.formatted(date: .omitted, time: .shortened))")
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
