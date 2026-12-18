import ScanCore
import SwiftUI

/// Guía de uso paso a paso. Se abre sola la primera vez (y cuando cambia `Guide.version`) y con el botón «?».
struct GuideView: View {
    @Environment(\.dismiss) private var dismiss
    let steps: [GuideStep]
    @State private var page = 0

    var body: some View {
        NavigationStack {
            TabView(selection: $page) {
                ForEach(Array(steps.enumerated()), id: \.element.id) { index, step in
                    GuideStepPage(step: step, number: index + 1, total: steps.count).tag(index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .always))
            .indexViewStyle(.page(backgroundDisplayMode: .always))
            .safeAreaInset(edge: .bottom) {
                HStack {
                    if page > 0 {
                        Button("Anterior") { withAnimation { page -= 1 } }
                    }
                    Spacer()
                    if page < steps.count - 1 {
                        Button("Siguiente") { withAnimation { page += 1 } }.buttonStyle(.borderedProminent)
                    } else {
                        Button("Empezar a escanear") { dismiss() }.buttonStyle(.borderedProminent)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 12)
                .background(.bar)
            }
            .navigationTitle("Cómo se usa")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button(role: .close) { dismiss() } }
        }
    }
}

private struct GuideStepPage: View {
    let step: GuideStep
    let number: Int
    let total: Int

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Image(systemName: step.symbol)
                    .font(.system(size: 48))
                    .foregroundStyle(.tint)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 12)
                    .accessibilityHidden(true)
                Text("Paso \(number) de \(total)").font(.caption).foregroundStyle(.secondary)
                Text(step.title).font(.title2.bold())
                Text(guideMarkdown(step.text))
                ForEach(step.points, id: \.self) { point in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Image(systemName: "circle.fill").font(.system(size: 6)).foregroundStyle(.secondary)
                        Text(guideMarkdown(point))
                    }
                }
                if let note = step.note {
                    Label { Text(guideMarkdown(note)) } icon: { Image(systemName: "info.circle") }
                        .font(.callout)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 56) // deja sitio a los puntos de página
        }
    }
}

/// Los textos de la guía llevan Markdown en línea (`**negrita**`).
func guideMarkdown(_ text: String) -> AttributedString {
    (try? AttributedString(markdown: text)) ?? AttributedString(text)
}
