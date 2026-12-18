import AppKit
import PDFKit
import ScanCore
import SwiftUI

/// Asistente de la hoja de calibración en el Mac: imprimirla a tamaño real, medir A–B y C–D y dejarla guardada.
/// Las medidas se recuerdan entre sesiones (es la misma hoja) y el proceso automático las usa solo.
struct SheetWizardSheet: View {
    @Environment(StudioModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @ViewState private var step = 0
    @ViewState private var paper: CalibrationSheet.Paper = .a4
    /// Medidas al abrir: «Cancelar» las restaura (los campos escriben directamente en los ajustes del Mac).
    @ViewState private var original: (String, String)?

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
                Button("Cancelar") {
                    if let original {
                        model.sheetMeasuredHorizontal = original.0
                        model.sheetMeasuredVertical = original.1
                    }
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Spacer()
                if step > 0 { Button("Anterior") { step -= 1 } }
                switch step {
                case 0: Button("Ya la tengo impresa") { step = 1 }.buttonStyle(.borderedProminent)
                case 1:
                    Button("Siguiente") { step = 2 }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.sheetInfo.printCheck?.isUsable != true)
                default: Button("Hecho") { dismiss() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                }
            }
            .padding(16)
        }
        .frame(width: 640, height: 470)
        .onAppear { original = (model.sheetMeasuredHorizontal, model.sheetMeasuredVertical) }
    }

    private var printStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            Header(number: 1, title: "Imprímela a tamaño real", symbol: "printer")
            Picker("Papel", selection: $paper) {
                ForEach(CalibrationSheet.Paper.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Label("Imprime al **100 %** («tamaño real»). Nunca «ajustar a la página».", systemImage: "1.magnifyingglass")
            Label("Papel normal y mate; pégala plana a la mesa.", systemImage: "doc.plaintext")
            HStack {
                Button { printSheet() } label: { Label("Imprimir…", systemImage: "printer") }
                    .buttonStyle(.glassProminent)
                Button("Guardar PDF…") { model.saveSheetPDF(paper: paper) }
                    .buttonStyle(.glass)
            }
            .controlSize(.large)
        }
    }

    private func measureStep(_ model: StudioModel) -> some View {
        @Bindable var model = model
        return VStack(alignment: .leading, spacing: 14) {
            Header(number: 2, title: "Mide A–B y C–D", symbol: "ruler")
            Text("Con el calibre, de centro a centro de las cruces (nominal 140 mm). Lo que se desvíen es lo que tu impresora estira o encoge el papel.")
                .foregroundStyle(.secondary)
            Form {
                TextField("A–B (horizontal, mm)", text: $model.sheetMeasuredHorizontal)
                TextField("C–D (vertical, mm)", text: $model.sheetMeasuredVertical)
            }
            .formStyle(.grouped)
            .frame(height: 110)
            if let check = model.sheetInfo.printCheck {
                Label(check.message, systemImage: check.isUsable ? (isSuspicious(check) ? "exclamationmark.triangle.fill" : "checkmark.circle.fill") : "xmark.octagon.fill")
                    .foregroundStyle(check.isUsable ? (isSuspicious(check) ? .orange : .green) : .red)
            }
        }
    }

    private var doneStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            Header(number: 3, title: "Hoja guardada", symbol: "checkmark.seal")
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                GridRow { Text("A–B").foregroundStyle(.secondary); Text(model.sheetMeasuredHorizontal + " mm") }
                GridRow { Text("C–D").foregroundStyle(.secondary); Text(model.sheetMeasuredVertical + " mm") }
                GridRow { Text("Precisión").foregroundStyle(.secondary); Text("±0,2 % en la escala") }
            }
            Label("Pon la pieza dentro del recuadro punteado sin tapar los códigos. El iPhone la reconoce al apuntar y el Mac la usa sola.",
                  systemImage: "rectangle.dashed")
            Label("Quedan guardadas en este Mac para todas las sesiones. Si mides la hoja en el iPhone, sus medidas llegan solas con cada escaneo.",
                  systemImage: "iphone")
                .foregroundStyle(.secondary)
        }
    }

    private func isSuspicious(_ c: SheetPrintCheck) -> Bool {
        if case .suspicious = c { return true }
        return false
    }

    /// Imprime el PDF a tamaño real (sin escalar a la página).
    private func printSheet() {
        let url = FileManager.default.temporaryDirectory.appending(path: "scanIT-hoja-calibracion-\(paper.rawValue).pdf")
        guard (try? CalibrationSheet.writePDF(to: url, paper: paper)) != nil, let document = PDFDocument(url: url) else {
            model.say("No se pudo preparar la hoja para imprimir")
            return
        }
        let info = NSPrintInfo.shared.copy() as? NSPrintInfo ?? NSPrintInfo()
        info.horizontalPagination = .clip
        info.verticalPagination = .clip
        info.isHorizontallyCentered = true
        info.isVerticallyCentered = true
        guard let operation = document.printOperation(for: info, scalingMode: .pageScaleNone, autoRotate: false) else { return }
        operation.jobTitle = "scanIT · hoja de calibración"
        operation.run()
    }
}

/// La hoja dibujada; al medir, con las cruces A–D y las dos distancias marcadas.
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
                Text("Paso \(number) de 3").font(.caption).foregroundStyle(.secondary)
                Text(title).font(.title2.bold())
            }
        }
    }
}
