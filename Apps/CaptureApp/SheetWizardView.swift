import ScanCore
import SwiftUI
import UIKit

/// Calibration sheet assistant: print it at actual size, measure A–B and C–D and save it. This is done once per printed
/// sheet; the measurements travel with each scan and the Mac uses them for the scale (±0.2% with calipers).
struct SheetWizardView: View {
    @Environment(CaptureModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var step = 0
    @State private var horizontal = ""
    @State private var vertical = ""
    @State private var method = SheetMeasureMethod.ruler
    @State private var pdfURL: URL?
    @State private var printError: String?
    @FocusState private var focused: Field?

    enum Field { case horizontal, vertical }

    private var info: CalibrationSheetInfo {
        func parse(_ s: String) -> Double? { Double(s.replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: .whitespaces)) }
        return CalibrationSheetInfo(measuredHorizontalMillimeters: parse(horizontal), measuredVerticalMillimeters: parse(vertical), method: method)
    }

    var body: some View {
        NavigationStack {
            TabView(selection: $step) {
                printStep.tag(0)
                measureStep.tag(1)
                doneStep.tag(2)
            }
            // "Step N of 3" and the buttons below already say where you are: no dots covering the text.
            .tabViewStyle(.page(indexDisplayMode: .never))
            // While typing, the keyboard bar is in charge ("Next field" / "OK"); the step bar would cover its "OK".
            .safeAreaInset(edge: .bottom) { if focused == nil { navigation } }
            .navigationTitle("Calibration sheet")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button(role: .close) { dismiss() } }
            .onAppear {
                if let p = model.sheetProfile {
                    horizontal = p.measuredHorizontalMillimeters.map { Self.format($0) } ?? ""
                    vertical = p.measuredVerticalMillimeters.map { Self.format($0) } ?? ""
                    method = p.method ?? .ruler
                }
                makePDF()
            }
            .onChange(of: model.sheetPaper) { makePDF() }
        }
    }

    // MARK: Steps

    private var printStep: some View {
        @Bindable var model = model
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                StepHeader(number: 1, title: "Print it at actual size", symbol: "printer")
                Picker("Paper", selection: $model.sheetPaper) {
                    ForEach(CalibrationSheet.Paper.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }
                .pickerStyle(.segmented)
                SheetIllustration(paper: model.sheetPaper, highlight: false)
                    .frame(maxHeight: 280)
                    .frame(maxWidth: .infinity)
                Tip(symbol: "1.magnifyingglass", text: "In the print dialog choose **actual size** or **100%**. Never “fit to page”.")
                Tip(symbol: "doc.plaintext", text: "Plain matte paper; tape it flat to the table, without creases.")
                GlassEffectContainer(spacing: 12) {
                    HStack(spacing: 12) {
                        Button { printSheet() } label: { Label("Print…", systemImage: "printer").lineLimit(1).frame(maxWidth: .infinity) }
                            .buttonStyle(.glassProminent)
                        if let pdfURL {
                            ShareLink(item: pdfURL) { Label("Share", systemImage: "square.and.arrow.up").lineLimit(1).frame(maxWidth: .infinity) }
                                .buttonStyle(.glass)
                        }
                    }
                    .controlSize(.large)
                }
                if let printError { Text(printError).font(.footnote).foregroundStyle(.red) }
                Text("Also from the Mac: ReconStudio › File › Calibration sheet…")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 60)
        }
    }

    private var measureStep: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                StepHeader(number: 2, title: "Measure A–B and C–D", symbol: "ruler")
                Text("With calipers or a ruler, from center to center of the crosses. Both should read about 140 mm; whatever they are off by is how much your printer stretches or shrinks the paper.")
                    .font(.callout).foregroundStyle(.secondary)
                VStack(spacing: 10) {
                    MeasureField(label: "A–B (horizontal)", text: $horizontal, focused: $focused, field: .horizontal)
                    MeasureField(label: "C–D (vertical)", text: $vertical, focused: $focused, field: .vertical)
                    Picker("Measured with", selection: $method) {
                        Text(SheetMeasureMethod.ruler.displayName).tag(SheetMeasureMethod.ruler)
                        Text(SheetMeasureMethod.calipers.displayName).tag(SheetMeasureMethod.calipers)
                        if method == .estimated { Text(SheetMeasureMethod.estimated.displayName).tag(SheetMeasureMethod.estimated) }
                    }
                    .pickerStyle(.segmented)
                    // Typing over a calculated size makes it a measured one.
                    .onChange(of: focused) { if focused != nil, method == .estimated { method = .ruler } }
                }
                .padding(14)
                .glassEffect(in: RoundedRectangle(cornerRadius: 20))
                if let check = info.printCheck {
                    Label(check.message, systemImage: Self.symbol(check))
                        .font(.callout)
                        .foregroundStyle(Self.color(check))
                }
                if let calculated = model.calculatedSheet, method != .estimated {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("According to the camera, they measure about **\(SheetSizeEvidence.describe(calculated))** (±1.5%). If you have nothing to measure with, you can start with that.")
                            .font(.callout)
                        Button("Use \(SheetSizeEvidence.describe(calculated)) (calculated)") {
                            focused = nil
                            horizontal = calculated.measuredHorizontalMillimeters.map { Self.format($0) } ?? ""
                            vertical = calculated.measuredVerticalMillimeters.map { Self.format($0) } ?? ""
                            method = .estimated
                        }
                        .buttonStyle(.glass)
                    }
                }
                // Below the fields: with the keyboard open, what matters is seeing what you type.
                SheetIllustration(paper: model.sheetPaper, highlight: true)
                    .frame(maxHeight: 260)
                    .frame(maxWidth: .infinity)
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 60)
        }
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                if focused == .horizontal {
                    Button("Next field") { focused = .vertical }
                }
                Spacer()
                Button("OK") { focused = nil }.bold()
            }
        }
    }

    private var doneStep: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                StepHeader(number: 3, title: "Ready to scan", symbol: "checkmark.seal")
                if let check = info.printCheck, check.isUsable {
                    VStack(alignment: .leading, spacing: 8) {
                        LabeledContent("Paper", value: model.sheetPaper.displayName)
                        LabeledContent("A–B", value: horizontal + " mm")
                        LabeledContent("C–D", value: vertical + " mm")
                        LabeledContent("Scale accuracy", value: "±" + ScalePrecision.percent(info.relativeUncertainty))
                    }
                    .padding(14)
                    .glassEffect(in: RoundedRectangle(cornerRadius: 20))
                    Tip(symbol: "rectangle.dashed", text: "Put the part **inside the dotted box**, without covering the codes in the corners.")
                    RisersControl()
                        .padding(14)
                        .glassEffect(in: RoundedRectangle(cornerRadius: 20))
                    Tip(symbol: "viewfinder", text: "When you aim, the app recognizes the sheet and confirms it before starting.")
                    Tip(symbol: "arrow.trianglehead.2.clockwise.rotate.90", text: "If you flip the part to get the base, remove the sheet: it would no longer be fixed relative to the part.")
                } else {
                    ContentUnavailableView("Measurements missing", systemImage: "ruler",
                                           description: Text("Go back to the previous step and enter A–B and C–D in millimeters."))
                }
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 60)
        }
    }

    private var navigation: some View {
        HStack {
            if step > 0 { Button("Back") { withAnimation { step -= 1 } } }
            Spacer()
            switch step {
            case 0: Button("I've already printed it") { withAnimation { step = 1 } }.buttonStyle(.borderedProminent)
            case 1:
                Button("Next") { focused = nil; withAnimation { step = 2 } }
                    .buttonStyle(.borderedProminent)
                    .disabled(info.printCheck?.isUsable != true)
            default:
                Button("Save sheet") {
                    model.sheetProfile = info
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(info.printCheck?.isUsable != true)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
        .background(.bar)
    }

    // MARK: Printing

    private func makePDF() {
        let url = FileManager.default.temporaryDirectory.appending(path: "scanIT-calibration-sheet-\(model.sheetPaper.rawValue).pdf")
        do {
            try CalibrationSheet.writePDF(to: url, paper: model.sheetPaper)
            pdfURL = url
        } catch {
            pdfURL = nil
            printError = "Couldn't create the PDF: \(error.localizedDescription)"
        }
    }

    private func printSheet() {
        guard let pdfURL else { makePDF(); return }
        let controller = UIPrintInteractionController.shared
        let info = UIPrintInfo.printInfo()
        info.jobName = "scanIT · calibration sheet"
        info.outputType = .grayscale
        controller.printInfo = info
        // A PDF the size of the paper prints at actual size; "fit" is not offered so it doesn't get scaled.
        controller.printingItem = pdfURL
        controller.present(animated: true) { _, completed, error in
            if let error { printError = error.localizedDescription }
            if completed { withAnimation { step = 1 } }
        }
    }

    // MARK: Format

    /// With the decimal separator of the device's keyboard ("," or "."); both are accepted when reading.
    static func format(_ v: Double) -> String { v.formatted(.number.precision(.fractionLength(2)).grouping(.never)) }

    static func symbol(_ c: SheetPrintCheck) -> String {
        switch c {
        case .exact, .normal: "checkmark.circle.fill"
        case .suspicious: "exclamationmark.triangle.fill"
        case .invalid: "xmark.octagon.fill"
        }
    }

    static func color(_ c: SheetPrintCheck) -> Color {
        switch c {
        case .exact, .normal: .green
        case .suspicious: .orange
        case .invalid: .red
        }
    }
}

/// The drawn sheet, with A–B and C–D marked when it is time to measure.
/// Whether the part goes on risers, and how high they are.
struct RisersControl: View {
    @Environment(CaptureModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 16) {
            Toggle(isOn: $model.usesRisers) { Label("The part goes on risers", systemImage: "square.3.layers.3d.down.left") }
            if model.usesRisers {
                // Steps of 0.2: a standard brick is 9.6 mm.
                Stepper(value: $model.riserHeight, in: Risers.allowedHeights, step: 0.2) {
                    LabeledContent("Height", value: String(format: "%.1f mm", model.riserHeight))
                }
            }
            Text("Three equal posts under it (printed, or three equal bricks) keep the paper from sticking to the base in the model. On the Mac: File › Save risers to print…")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }
}

struct SheetIllustration: View {
    let paper: CalibrationSheet.Paper
    var highlight: Bool

    var body: some View {
        Image(decorative: CalibrationSheet.renderImage(paper: paper, pixelsPerMM: 2), scale: 1)
            .resizable()
            .scaledToFit()
            .overlay { if highlight { CheckMarks(paper: paper) } }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .shadow(color: .black.opacity(0.3), radius: 8, y: 3)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isImage)
            .accessibilityLabel(highlight ? "Sheet with crosses A, B, C and D: A–B horizontal at the bottom, C–D vertical on the left" : "Calibration sheet")
    }
}

/// The control crosses A, B, C and D and the two distances to measure.
private struct CheckMarks: View {
    let paper: CalibrationSheet.Paper

    private struct Mark: Identifiable {
        let id: String
        let point: SIMD2<Double>
    }

    private static let marks = [Mark(id: "A", point: CalibrationSheet.checkA), Mark(id: "B", point: CalibrationSheet.checkB),
                                Mark(id: "C", point: CalibrationSheet.checkC), Mark(id: "D", point: CalibrationSheet.checkD)]

    var body: some View {
        GeometryReader { geo in
            lines(in: geo.size)
            ForEach(Self.marks) { mark in
                Text(mark.id)
                    .font(.caption.bold())
                    .foregroundStyle(.white)
                    .frame(width: 20, height: 20)
                    .background(Color.orange, in: Circle())
                    .position(position(mark.point, in: geo.size))
            }
        }
    }

    private func lines(in size: CGSize) -> some View {
        Path { path in
            path.move(to: position(CalibrationSheet.checkA, in: size))
            path.addLine(to: position(CalibrationSheet.checkB, in: size))
            path.move(to: position(CalibrationSheet.checkC, in: size))
            path.addLine(to: position(CalibrationSheet.checkD, in: size))
        }
        .stroke(Color.orange, style: StrokeStyle(lineWidth: 2, dash: [5, 3]))
    }

    private func position(_ v: SIMD2<Double>, in size: CGSize) -> CGPoint {
        let n = CalibrationSheet.normalizedPoint(v, paper: paper)
        return CGPoint(x: n.x * size.width, y: n.y * size.height)
    }
}

private struct StepHeader: View {
    let number: Int
    let title: String
    let symbol: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.title2).foregroundStyle(.tint).frame(width: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text("Step \(number) of 3").font(.caption).foregroundStyle(.secondary)
                Text(title).font(.title2.bold())
            }
        }
        .padding(.top, 8)
    }
}

private struct Tip: View {
    let symbol: String
    let text: String

    var body: some View {
        Label { Text((try? AttributedString(markdown: text)) ?? AttributedString(text)) } icon: { Image(systemName: symbol).foregroundStyle(.tint) }
            .font(.callout)
    }
}

private struct MeasureField: View {
    let label: String
    @Binding var text: String
    var focused: FocusState<SheetWizardView.Field?>.Binding
    let field: SheetWizardView.Field

    var body: some View {
        HStack {
            Text(label)
            Spacer()
            TextField(SheetWizardView.format(140), text: $text)
                .keyboardType(.decimalPad)
                .multilineTextAlignment(.trailing)
                .font(.title3.monospacedDigit())
                .frame(width: 110)
                .focused(focused, equals: field)
            Text("mm").foregroundStyle(.secondary)
        }
    }
}
