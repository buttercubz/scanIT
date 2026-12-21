import AppKit
import PDFKit
import ScanCore
import SwiftUI

/// Calibration sheet assistant on the Mac: print it at actual size, measure A–B and C–D and keep it saved. The measurements
/// are remembered across sessions (it is the same sheet) and automatic processing uses them on its own.
struct SheetWizardSheet: View {
    @Environment(StudioModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @ViewState private var step = 0
    @ViewState private var paper: CalibrationSheet.Paper = .a4
    /// Measurements on opening: "Cancel" restores them (the fields write directly to the Mac's settings).
    @ViewState private var original: (String, String, SheetMeasureMethod?)?

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                ForEach(0..<3) { i in
                    Capsule().fill(i <= step ? Color.accentColor : Color.secondary.opacity(0.25)).frame(height: 4)
                }
            }
            .padding([.horizontal, .top], 24)

            HStack(alignment: .top, spacing: 28) {
                MacSheetIllustration(paper: paper, highlight: step >= 1)
                    .frame(width: 230)
                VStack(alignment: .leading, spacing: 14) {
                    switch step {
                    case 0: printStep
                    case 1: measureStep(model)
                    default: doneStep
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(24)

            Divider()
            HStack {
                Button("Cancel") {
                    if let original {
                        model.sheetMeasuredHorizontal = original.0
                        model.sheetMeasuredVertical = original.1
                        model.sheetMethod = original.2
                    }
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Spacer()
                if step > 0 { Button("Back") { step -= 1 } }
                switch step {
                case 0: Button("I already printed it") { step = 1 }.buttonStyle(.borderedProminent)
                case 1:
                    Button("Next") { step = 2 }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.sheetInfo.printCheck?.isUsable != true)
                default: Button("Done") { dismiss() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                }
            }
            .padding(16)
        }
        .frame(width: 640, height: 470)
        .onAppear { original = (model.sheetMeasuredHorizontal, model.sheetMeasuredVertical, model.sheetMethod) }
    }

    private var printStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            Header(number: 1, title: "Print it at actual size", symbol: "printer")
            Picker("Paper", selection: $paper) {
                ForEach(CalibrationSheet.Paper.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Label("Print at **100%** (“actual size”). Never “fit to page”.", systemImage: "1.magnifyingglass")
            Label("Plain matte paper; stick it flat to the table.", systemImage: "doc.plaintext")
            HStack {
                Button { printSheet() } label: { Label("Print…", systemImage: "printer") }
                    .buttonStyle(.glassProminent)
                Button("Save PDF…") { model.saveSheetPDF(paper: paper) }
                    .buttonStyle(.glass)
            }
            .controlSize(.large)
        }
    }

    private func measureStep(_ model: StudioModel) -> some View {
        @Bindable var model = model
        return VStack(alignment: .leading, spacing: 14) {
            Header(number: 2, title: "Measure A–B and C–D", symbol: "ruler")
            Text("With calipers or a ruler, from center to center of the crosses (nominal 140 mm). Any deviation is how much your printer stretches or shrinks the paper.")
                .foregroundStyle(.secondary)
            Form {
                TextField("A–B (horizontal, mm)", text: $model.sheetMeasuredHorizontal)
                TextField("C–D (vertical, mm)", text: $model.sheetMeasuredVertical)
                SheetMethodPicker()
            }
            .formStyle(.grouped)
            .frame(height: model.sheetInfo.isMeasured ? 150 : 110)
            if let check = model.sheetInfo.printCheck {
                Label(check.message, systemImage: check.isUsable ? (isSuspicious(check) ? "exclamationmark.triangle.fill" : "checkmark.circle.fill") : "xmark.octagon.fill")
                    .foregroundStyle(check.isUsable ? (isSuspicious(check) ? .orange : .green) : .red)
            }
        }
    }

    private var doneStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            Header(number: 3, title: "Sheet saved", symbol: "checkmark.seal")
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                GridRow { Text("A–B").foregroundStyle(.secondary); Text(model.sheetMeasuredHorizontal + " mm") }
                GridRow { Text("C–D").foregroundStyle(.secondary); Text(model.sheetMeasuredVertical + " mm") }
                GridRow { Text("Accuracy").foregroundStyle(.secondary); Text("±\(ScalePrecision.percent(model.sheetInfo.relativeUncertainty)) on the scale") }
            }
            Label("Put the part inside the dotted box without covering the codes. The iPhone recognizes it when you point at it and the Mac uses it automatically.",
                  systemImage: "rectangle.dashed")
            Label("They are saved on this Mac for all sessions. If you measure the sheet on the iPhone, its measurements arrive automatically with each scan.",
                  systemImage: "iphone")
                .foregroundStyle(.secondary)
        }
    }

    private func isSuspicious(_ c: SheetPrintCheck) -> Bool {
        if case .suspicious = c { return true }
        return false
    }

    /// Print the PDF at actual size (not scaled to the page).
    private func printSheet() {
        let url = FileManager.default.temporaryDirectory.appending(path: "scanIT-calibration-sheet-\(paper.rawValue).pdf")
        guard (try? CalibrationSheet.writePDF(to: url, paper: paper)) != nil, let document = PDFDocument(url: url) else {
            model.say("Could not prepare the sheet for printing")
            return
        }
        let info = NSPrintInfo.shared.copy() as? NSPrintInfo ?? NSPrintInfo()
        info.horizontalPagination = .clip
        info.verticalPagination = .clip
        info.isHorizontallyCentered = true
        info.isVerticallyCentered = true
        guard let operation = document.printOperation(for: info, scalingMode: .pageScaleNone, autoRotate: false) else { return }
        operation.jobTitle = "scanIT · calibration sheet"
        operation.run()
    }
}

/// The drawn sheet; while measuring, with crosses A–D and the two distances marked.
struct MacSheetIllustration: View {
    let paper: CalibrationSheet.Paper
    var highlight: Bool

    var body: some View {
        Image(decorative: CalibrationSheet.renderImage(paper: paper, pixelsPerMM: 2), scale: 1)
            .resizable()
            .scaledToFit()
            .overlay { if highlight { MacCheckMarks(paper: paper) } }
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
    }
}

private struct MacCheckMarks: View {
    let paper: CalibrationSheet.Paper

    private struct Mark: Identifiable {
        let id: String
        let point: SIMD2<Double>
    }

    private static let marks = [Mark(id: "A", point: CalibrationSheet.checkA), Mark(id: "B", point: CalibrationSheet.checkB),
                                Mark(id: "C", point: CalibrationSheet.checkC), Mark(id: "D", point: CalibrationSheet.checkD)]

    var body: some View {
        GeometryReader { geo in
            Path { path in
                path.move(to: position(CalibrationSheet.checkA, geo.size))
                path.addLine(to: position(CalibrationSheet.checkB, geo.size))
                path.move(to: position(CalibrationSheet.checkC, geo.size))
                path.addLine(to: position(CalibrationSheet.checkD, geo.size))
            }
            .stroke(Color.orange, style: StrokeStyle(lineWidth: 2, dash: [5, 3]))
            ForEach(Self.marks) { mark in
                Text(mark.id)
                    .font(.caption.bold())
                    .foregroundStyle(.white)
                    .frame(width: 18, height: 18)
                    .background(Color.orange, in: Circle())
                    .position(position(mark.point, geo.size))
            }
        }
    }

    private func position(_ v: SIMD2<Double>, _ size: CGSize) -> CGPoint {
        let n = CalibrationSheet.normalizedPoint(v, paper: paper)
        return CGPoint(x: n.x * size.width, y: n.y * size.height)
    }
}

private struct Header: View {
    let number: Int
    let title: String
    let symbol: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).font(.title2).foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 0) {
                Text("Step \(number) of 3").font(.caption).foregroundStyle(.secondary)
                Text(title).font(.title2.bold())
            }
        }
    }
}
