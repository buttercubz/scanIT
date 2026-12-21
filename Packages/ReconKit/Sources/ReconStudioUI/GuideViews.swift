import ScanCore
import SwiftUI

/// "ReconStudio Guide" window: the Mac steps and, with the picker at the top, the iPhone ones.
struct StudioGuideView: View {
    enum Device: String, CaseIterable, Identifiable {
        case mac = "On the Mac"
        case iPhone = "On the iPhone"
        var id: String { rawValue }

        var steps: [GuideStep] {
            switch self {
            case .mac: Guide.mac
            case .iPhone: Guide.iPhone(hasLiDAR: nil)
            }
        }
    }

    @ViewState private var device: Device = .mac
    @ViewState private var selection: Int? = 0

    var body: some View {
        let steps = device.steps
        let current = min(selection ?? 0, steps.count - 1)
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                Picker("Guide", selection: $device) {
                    ForEach(Device.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(10)
                List(selection: $selection) {
                    ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                        Label("\(index + 1). \(step.title)", systemImage: step.symbol).tag(index)
                    }
                }
                .listStyle(.sidebar)
            }
            .frame(width: 260)
            Divider()
            VStack(spacing: 0) {
                ScrollView {
                    GuideStepDetail(step: steps[current], number: current + 1, total: steps.count)
                        .padding(28)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Divider()
                HStack {
                    Button("Back") { selection = current - 1 }.disabled(current == 0)
                    Spacer()
                    Text("Step \(current + 1) of \(steps.count)").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    // No Return shortcut: the window opens on its own at launch and, if the user was typing in another app,
                    // each Return advanced a step.
                    Button("Next") { selection = current + 1 }
                        .disabled(current >= steps.count - 1)
                }
                .padding(12)
            }
        }
        .frame(minWidth: 760, minHeight: 500)
        .onChange(of: device) { selection = 0 }
    }
}

private struct GuideStepDetail: View {
    let step: GuideStep
    let number: Int
    let total: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                Image(systemName: step.symbol).font(.system(size: 34)).foregroundStyle(.tint).frame(width: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Step \(number) of \(total)").font(.caption).foregroundStyle(.secondary)
                    Text(step.title).font(.title2.bold())
                }
            }
            Text(markdown(step.text)).font(.body)
            ForEach(step.points, id: \.self) { point in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: "circle.fill").font(.system(size: 5)).foregroundStyle(.secondary)
                    Text(markdown(point)).fixedSize(horizontal: false, vertical: true)
                }
            }
            if let note = step.note {
                Label { Text(markdown(note)).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "info.circle") }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .textSelection(.enabled)
    }

    private func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text)) ?? AttributedString(text)
    }
}

/// Help › ReconStudio Guide (⌘?).
struct GuideCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About ReconStudio") { Self.showAbout() }
        }
        CommandGroup(replacing: .help) {
            Button("ReconStudio Guide") { openWindow(id: StudioGuideView.windowID) }
                .keyboardShortcut("?", modifiers: .command)
        }
    }

    /// The system's panel, with the commit next to the build number and a link to the code.
    static func showAbout() {
        let link = NSAttributedString(string: "github.com/buttercubz/scanIT", attributes: [
            .link: URL(string: "https://github.com/buttercubz/scanIT")!, .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)])
        var options: [NSApplication.AboutPanelOptionKey: Any] = [.credits: link]
        if let current = AppVersion.current { options[.version] = current.buildText }
        NSApplication.shared.orderFrontStandardAboutPanel(options: options)
        NSApplication.shared.activate()
    }
}

extension StudioGuideView {
    static let windowID = "guide"
}
