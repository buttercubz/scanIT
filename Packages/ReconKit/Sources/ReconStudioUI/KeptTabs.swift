import SwiftUI

/// Tabs that, once seen, stay mounted: switching from one to another is just showing and hiding.
///
/// With a `switch`, every change destroyed the whole view and built the other at the very moment the glass picker had to
/// start moving: 220–290 ms of busy main thread (about 30 dropped frames) between Model, Photos and Diagnosis, and 30–85 ms
/// in the inspector panels.
struct KeptTabs<Tab: Hashable, Data: Equatable & Sendable, Content: View>: View {
    let tabs: [Tab]
    let selected: Tab
    /// What the content depends on. While it doesn't change, showing or hiding a tab recomputes none of them: SwiftUI can't
    /// compare a whole scan and was rebuilding the viewer and the 100 photos twice on every change.
    let data: Data
    /// The ones that prepare themselves, hidden, once the window has been quiet for a moment: so not even the first visit
    /// stutters.
    var prepared: [Tab] = []
    @ViewBuilder let content: (Tab) -> Content

    @ViewState private var mounted: Set<Tab> = []
    /// The one on screen. It runs one step behind the picker, which is already moving when the content changes.
    @ViewState private var shown: Tab?

    var body: some View {
        let visible = shown ?? selected
        // On an empty background: its size doesn't count toward the window's. Inside a stack, every change measured all of
        // them again.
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
            // It has to be built: better once the glass has arrived than halfway through the movement.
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

/// Two layouts depending on the available width. `ViewThatFits` does the same without being told the width, but it measures
/// both in full every time something changes in the window: it was half of what switching tabs took.
struct ByWidth<Wide: View, Narrow: View>: View {
    /// From this width up, the first one.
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
