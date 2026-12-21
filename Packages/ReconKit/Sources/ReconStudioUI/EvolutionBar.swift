import ReconEngine
import SwiftUI

/// Walk through the moments of the part, over the viewer: from the scan to the current one, draft by draft. With "What
/// changed", additions and removals are painted.
struct EvolutionBar: View {
    @Environment(StudioModel.self) private var model
    /// The chosen moment is already visible (while it isn't, it is being prepared).
    let ready: Bool
    /// Summary of the change being viewed.
    let change: Evolution.Difference?

    var body: some View {
        let steps = model.evolutionSteps, view = model.evolution
        let index = steps.firstIndex { $0.id == view?.step } ?? 0
        if let view, steps.indices.contains(index) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 12) {
                    HStack(spacing: 2) {
                        button("Previous", "backward.frame.fill", disabled: index == 0) { model.evolution?.playing = false; model.moveEvolution(-1) }
                        button(view.playing ? "Stop" : "See how it evolves", view.playing ? "pause.fill" : "play.fill", disabled: steps.count < 2) { togglePlay(index, steps) }
                            .font(.title3)
                        button("Next", "forward.frame.fill", disabled: index == steps.count - 1) { model.evolution?.playing = false; model.moveEvolution(1) }
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(steps[index].title).font(.callout.weight(.semibold)).lineLimit(1)
                            if !ready { ProgressView().controlSize(.mini) }
                        }
                        Text(Self.detail(steps, index)).font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                    button("Return to the current part", "xmark", disabled: false) { model.evolution = nil }
                }
                EvolutionTrack(steps: steps, index: index) { i in
                    model.evolution?.playing = false
                    model.evolution?.step = steps[i].id
                }
                HStack(spacing: 12) {
                    Picker("What is shown", selection: Binding(get: { view.mode }, set: { model.evolution?.mode = $0 })) {
                        Text("Shape").tag(StudioModel.EvolutionView.Mode.shape)
                        Text("What changed").tag(StudioModel.EvolutionView.Mode.change)
                        Text("Since the start").tag(StudioModel.EvolutionView.Mode.total)
                    }
                    .pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
                    if view.mode != .shape { legend(index) }
                    Spacer(minLength: 0)
                    Text("\(index + 1) of \(steps.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            .padding(14)
            .frame(maxWidth: 620)
            .glassEffect(in: .rect(cornerRadius: 18))
        }
    }

    private func togglePlay(_ index: Int, _ steps: [EvolutionStep]) {
        if model.evolution?.playing == true { model.evolution?.playing = false; return }
        if index == steps.count - 1 { model.evolution?.step = steps[0].id }
        model.evolution?.playing = true
    }

    private func button(_ title: String, _ symbol: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 26, height: 24).contentShape(.rect) }
            .buttonStyle(.plain).disabled(disabled).opacity(disabled ? 0.35 : 1).help(title).accessibilityLabel(title)
    }

    @ViewBuilder private func legend(_ index: Int) -> some View {
        if index == 0 {
            Text("This is the starting point").font(.caption).foregroundStyle(.secondary)
        } else {
            HStack(spacing: 8) {
                swatch(.orange, "added"); swatch(.blue, "removed")
                if let change, ready {
                    Text(change.changedFraction < 0.002 ? "no changes" : String(format: "%.0f%% of the surface", max(1, change.changedFraction * 100))).foregroundStyle(.secondary)
                }
            }
            .font(.caption).lineLimit(1)
        }
    }
    private func swatch(_ color: Color, _ name: String) -> some View {
        HStack(spacing: 4) { Circle().fill(color).frame(width: 8, height: 8); Text(name) }
    }

    /// The same for the demo video: without who or the time.
    static func demoDetail(_ steps: [EvolutionStep], _ step: EvolutionStep) -> String {
        var out: [String] = []
        if let e = step.photoError { out.append(String(format: "%.2f mm from the photos", e)) }
        if let m = step.sizeMillimeters, m.count == 3 { out.append(String(format: "%.1f × %.1f × %.1f mm", m[0], m[1], m[2])) }
        return out.joined(separator: " · ")
    }

    /// Who, how closely it matches the photos (and whether it improved) and size.
    static func detail(_ steps: [EvolutionStep], _ i: Int) -> String {
        let s = steps[i]
        var out: [String] = []
        if s.id != "E0" { out.append("\(s.author ?? "The AI") · \(s.date.formatted(date: .omitted, time: .shortened))" + (s.isDraft ? " · draft" : "")) }
        if let e = s.photoError {
            let before = steps[..<i].last { $0.photoError != nil }?.photoError
            out.append(before.map { abs($0 - e) >= 0.005 ? String(format: "photo error %.2f → %.2f mm", $0, e) : nil }.flatMap { $0 } ?? String(format: "photo error %.2f mm", e))
        }
        if let m = s.sizeMillimeters, m.count == 3 { out.append(String(format: "%.1f × %.1f × %.1f mm", m[0], m[1], m[2])) }
        return out.joined(separator: " · ")
    }
}

/// The moments on one line: large for the changes that get printed, small for the drafts. It can be dragged.
struct EvolutionTrack: View {
    let steps: [EvolutionStep]
    let index: Int
    let select: (Int) -> Void

    var body: some View {
        GeometryReader { g in
            let w = max(1, g.size.width - 16), n = max(1, steps.count - 1), x = { (i: Int) in 8 + w * CGFloat(i) / CGFloat(n) }
            ZStack(alignment: .topLeading) {
                Capsule().fill(.quaternary).frame(width: w, height: 3).offset(x: 8, y: 10.5)
                Capsule().fill(.tint).frame(width: max(0, x(index) - 8), height: 3).offset(x: 8, y: 10.5)
                ForEach(Array(steps.enumerated()), id: \.element.id) { i, s in
                    let size: CGFloat = i == index ? 16 : s.isDraft ? 7 : 11
                    Circle()
                        .fill(i <= index ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                        .overlay { if i == index { Circle().strokeBorder(.white, lineWidth: 2) } }
                        .frame(width: size, height: size)
                        .position(x: x(i), y: 12)
                        .help(s.title)
                }
            }
            .contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                let i = min(max(Int(((v.location.x - 8) / w * CGFloat(n)).rounded()), 0), steps.count - 1)
                if i != index { select(i) }
            })
        }
        .frame(height: 24)
        .accessibilityElement()
        .accessibilityLabel("Moments of the part")
        .accessibilityValue("\(index + 1) of \(steps.count): \(steps[index].title)")
        .accessibilityAdjustableAction { d in
            let i = index + (d == .increment ? 1 : -1)
            if steps.indices.contains(i) { select(i) }
        }
    }
}
