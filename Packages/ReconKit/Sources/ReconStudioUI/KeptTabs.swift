import SwiftUI

/// Pestañas que, una vez vistas, se quedan montadas: cambiar de una a otra es enseñar y ocultar.
///
/// Con un `switch`, cada cambio destruía la vista entera y construía la otra en el mismo instante en que el selector de cristal
/// tenía que empezar a moverse: 220–290 ms de hilo principal ocupado (unos 30 fotogramas perdidos) entre Modelo, Fotos y
/// Diagnóstico, y 30–85 ms en los paneles del inspector.
struct KeptTabs<Tab: Hashable, Data: Equatable & Sendable, Content: View>: View {
    let tabs: [Tab]
    let selected: Tab
    /// De qué depende el contenido. Mientras no cambie, enseñar u ocultar una pestaña no recalcula ninguna: SwiftUI no sabe comparar
    /// un escaneo entero y rehacía el visor y las 100 fotos dos veces en cada cambio.
    let data: Data
    /// Las que se preparan solas, ocultas, cuando la ventana lleva un momento tranquila: así tampoco la primera visita da un tirón.
    var prepared: [Tab] = []
    @ViewBuilder let content: (Tab) -> Content

    @ViewState private var mounted: Set<Tab> = []
    /// La que se ve. Va un paso por detrás del selector, que ya se está moviendo cuando cambia el contenido.
    @ViewState private var shown: Tab?

    var body: some View {
        let visible = shown ?? selected
        // Sobre un fondo vacío: su tamaño no cuenta para el de la ventana. Dentro de una pila, cada cambio volvía a medirlas todas.
        Color.clear.overlay { ZStack {
            ForEach(tabs.filter { $0 == visible || mounted.contains($0) }, id: \.self) { tab in
                Kept(data: data) { content(tab) }
                    .equatable()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .opacity(tab == visible ? 1 : 0)
                    .allowsHitTesting(tab == visible)
                    .accessibilityHidden(tab != visible)
            }
        } }
        .task(id: selected) {
            guard shown != selected else { return }
            // Hay que construirla: mejor cuando el cristal ya ha llegado que a mitad del movimiento.
            if shown != nil, !mounted.contains(selected) {
                try? await Task.sleep(for: .milliseconds(180))
                if Task.isCancelled { return }
            }
            mounted.insert(selected)
            shown = selected
        }
        .task {
            for tab in prepared {
                try? await Task.sleep(for: .milliseconds(1500))
                if Task.isCancelled { return }
                mounted.insert(tab)
            }
        }
    }
}

private struct Kept<Data: Equatable & Sendable, Content: View>: View, Equatable {
    nonisolated let data: Data
    let content: () -> Content
    nonisolated static func == (a: Self, b: Self) -> Bool { a.data == b.data }
    var body: some View { content() }
}

/// Dos diseños según el ancho que hay. `ViewThatFits` hace lo mismo sin decirle el ancho, pero mide los dos enteros cada vez que
/// cambia algo en la ventana: era la mitad de lo que tardaba cambiar de pestaña.
struct ByWidth<Wide: View, Narrow: View>: View {
    /// A partir de este ancho, el primero.
    let from: CGFloat
    @ViewBuilder let wide: () -> Wide
    @ViewBuilder let narrow: () -> Narrow
    @ViewState private var isWide = false

    var body: some View {
        Group { if isWide { wide() } else { narrow() } }
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: Bool.self, of: isAtLeast(from)) { isWide = $0 }
    }
}

private func isAtLeast(_ width: CGFloat) -> @Sendable (GeometryProxy) -> Bool { { $0.size.width >= width } }
