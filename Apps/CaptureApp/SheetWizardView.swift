import ScanCore
import SwiftUI
import UIKit

/// Asistente de la hoja de calibración: imprimirla a tamaño real, medir A–B y C–D con el calibre y guardarla.
/// Se hace una vez por hoja impresa; las medidas viajan con cada escaneo y el Mac las usa para la escala (±0,2 %).
struct SheetWizardView: View {
    @Environment(CaptureModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var step = 0
    @State private var horizontal = ""
    @State private var vertical = ""
    @State private var pdfURL: URL?
    @State private var printError: String?
    @FocusState private var focused: Field?

    enum Field { case horizontal, vertical }

    private var info: CalibrationSheetInfo {
        func parse(_ s: String) -> Double? { Double(s.replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: .whitespaces)) }
        return CalibrationSheetInfo(measuredHorizontalMillimeters: parse(horizontal), measuredVerticalMillimeters: parse(vertical))
    }

    var body: some View {
        NavigationStack {
            TabView(selection: $step) {
                printStep.tag(0)
                measureStep.tag(1)
                doneStep.tag(2)
            }
            // «Paso N de 3» y los botones de abajo ya dicen dónde estás: sin puntos que tapen el texto.
            .tabViewStyle(.page(indexDisplayMode: .never))
            // Mientras se teclea manda la barra del teclado («Siguiente campo» / «OK»); la de pasos taparía su «OK».
            .safeAreaInset(edge: .bottom) { if focused == nil { navigation } }
            .navigationTitle("Hoja de calibración")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button(role: .close) { dismiss() } }
            .onAppear {
                if let p = model.sheetProfile {
                    horizontal = p.measuredHorizontalMillimeters.map { Self.format($0) } ?? ""
                    vertical = p.measuredVerticalMillimeters.map { Self.format($0) } ?? ""
                }
                makePDF()
            }
            .onChange(of: model.sheetPaper) { makePDF() }
        }
    }

    // MARK: Pasos

    private var printStep: some View {
        @Bindable var model = model
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                StepHeader(number: 1, title: "Imprímela a tamaño real", symbol: "printer")
                Picker("Papel", selection: $model.sheetPaper) {
                    ForEach(CalibrationSheet.Paper.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }
                .pickerStyle(.segmented)
                SheetIllustration(paper: model.sheetPaper, highlight: false)
                    .frame(maxHeight: 280)
                    .frame(maxWidth: .infinity)
                Tip(symbol: "1.magnifyingglass", text: "En el diálogo de impresión elige **tamaño real** o **100 %**. Nunca «ajustar a la página».")
                Tip(symbol: "doc.plaintext", text: "Papel normal y mate; pégala plana a la mesa, sin arrugas.")
                GlassEffectContainer(spacing: 12) {
                    HStack(spacing: 12) {
                        Button { printSheet() } label: { Label("Imprimir…", systemImage: "printer").lineLimit(1).frame(maxWidth: .infinity) }
                            .buttonStyle(.glassProminent)
                        if let pdfURL {
                            ShareLink(item: pdfURL) { Label("Compartir", systemImage: "square.and.arrow.up").lineLimit(1).frame(maxWidth: .infinity) }
                                .buttonStyle(.glass)
                        }
                    }
                    .controlSize(.large)
                }
                if let printError { Text(printError).font(.footnote).foregroundStyle(.red) }
                Text("También desde el Mac: ReconStudio › Archivo › Guardar hoja de calibración.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 60)
        }
    }

    private var measureStep: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                StepHeader(number: 2, title: "Mide A–B y C–D", symbol: "ruler")
                Text("Con el calibre, de centro a centro de las cruces. Las dos deberían dar unos 140 mm; lo que se desvíen es lo que tu impresora estira o encoge el papel.")
                    .font(.callout).foregroundStyle(.secondary)
                VStack(spacing: 10) {
                    MeasureField(label: "A–B (horizontal)", text: $horizontal, focused: $focused, field: .horizontal)
                    MeasureField(label: "C–D (vertical)", text: $vertical, focused: $focused, field: .vertical)
                }
                .padding(14)
                .glassEffect(in: RoundedRectangle(cornerRadius: 20))
                if let check = info.printCheck {
                    Label(check.message, systemImage: Self.symbol(check))
                        .font(.callout)
                        .foregroundStyle(Self.color(check))
                }
                // Debajo de los campos: con el teclado abierto lo que importa es ver lo que escribes.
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
                    Button("Siguiente campo") { focused = .vertical }
                }
                Spacer()
                Button("OK") { focused = nil }.bold()
            }
        }
    }

    private var doneStep: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                StepHeader(number: 3, title: "Listo para escanear", symbol: "checkmark.seal")
                if let check = info.printCheck, check.isUsable {
                    VStack(alignment: .leading, spacing: 8) {
                        LabeledContent("Papel", value: model.sheetPaper.displayName)
                        LabeledContent("A–B", value: horizontal + " mm")
                        LabeledContent("C–D", value: vertical + " mm")
                        LabeledContent("Precisión de la escala", value: "±0,2 %")
                    }
                    .padding(14)
                    .glassEffect(in: RoundedRectangle(cornerRadius: 20))
                    Tip(symbol: "rectangle.dashed", text: "Pon la pieza **dentro del recuadro punteado**, sin tapar los códigos de las esquinas.")
                    Tip(symbol: "viewfinder", text: "Al apuntar, la app reconoce la hoja y te lo confirma antes de empezar.")
                    Tip(symbol: "arrow.trianglehead.2.clockwise.rotate.90", text: "Si volteas la pieza para la base, retira la hoja: ya no estaría fija respecto a la pieza.")
                } else {
                    ContentUnavailableView("Faltan las medidas", systemImage: "ruler",
                                           description: Text("Vuelve al paso anterior y escribe A–B y C–D en milímetros."))
                }
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 60)
        }
    }

    private var navigation: some View {
        HStack {
            if step > 0 { Button("Anterior") { withAnimation { step -= 1 } } }
            Spacer()
            switch step {
            case 0: Button("Ya la tengo impresa") { withAnimation { step = 1 } }.buttonStyle(.borderedProminent)
            case 1:
                Button("Siguiente") { focused = nil; withAnimation { step = 2 } }
                    .buttonStyle(.borderedProminent)
                    .disabled(info.printCheck?.isUsable != true)
            default:
                Button("Guardar hoja") {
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

    // MARK: Impresión

    private func makePDF() {
        let url = FileManager.default.temporaryDirectory.appending(path: "scanIT-hoja-calibracion-\(model.sheetPaper.rawValue).pdf")
        do {
            try CalibrationSheet.writePDF(to: url, paper: model.sheetPaper)
            pdfURL = url
        } catch {
            pdfURL = nil
            printError = "No se pudo crear el PDF: \(error.localizedDescription)"
        }
    }

    private func printSheet() {
        guard let pdfURL else { makePDF(); return }
        let controller = UIPrintInteractionController.shared
        let info = UIPrintInfo.printInfo()
        info.jobName = "scanIT · hoja de calibración"
        info.outputType = .grayscale
        controller.printInfo = info
        // Un PDF del tamaño del papel sale a tamaño real; no se ofrece «ajustar» para no escalarlo.
        controller.printingItem = pdfURL
        controller.present(animated: true) { _, completed, error in
            if let error { printError = error.localizedDescription }
            if completed { withAnimation { step = 1 } }
        }
    }

    // MARK: Formato

    /// Con el separador decimal del teclado del dispositivo («,» o «.»); al leer se aceptan los dos.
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

/// La hoja dibujada, con A–B y C–D marcados cuando toca medir.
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
            .accessibilityLabel(highlight ? "Hoja con las cruces A, B, C y D: A–B horizontal abajo, C–D vertical a la izquierda" : "Hoja de calibración")
    }
}

/// Las cruces de control A, B, C y D y las dos distancias a medir.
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
                Text("Paso \(number) de 3").font(.caption).foregroundStyle(.secondary)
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
