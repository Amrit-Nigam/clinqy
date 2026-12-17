import SwiftUI

enum WorkspaceLaunch: String, CaseIterable {
    case dashboard = "Dashboard", today = "Today", chats = "Chats & Agents", menu = "Menu bar only"
    static let key = "clinqy.workspace.launch"
    static var current: Self {
        UserDefaults.standard.string(forKey: key).flatMap(Self.init(rawValue:)) ?? .dashboard
    }
}

/// Entry points to the same destinations as the command bar. No request is sent.
struct WorkspaceLaunchView: View {
    var open: (WorkspaceShortcut, String) -> Void
    let agents: () -> Void
    let setup: () -> Void
    @State private var examples = false

    var body: some View {
        VStack(alignment: .leading, spacing: 19) {
            HStack {
                Text("Workspace").font(.system(size: 15, weight: .semibold))
                Spacer()
                Button(action: setup) {
                    Label("Guided setup", systemImage: "wand.and.stars")
                }.dashboardLink()
            }
            HStack(spacing: 10) {
                Button { open(.chats, "") } label: { tile("bubble.left", "Chats", "Ask or draft") }
                Button(action: agents) { tile("cpu", "Agents", "Track tasks") }
                Button { open(.talk, "") } label: { tile("waveform", "Talk", "Voice chat") }
                Button { examples = true } label: { tile("sparkles", "Examples", "Try a task") }
            }.buttonStyle(LaunchButton())
        }
        .sheet(isPresented: $examples) {
            WorkspaceExamples { mode, request in open(mode == .draw ? .draw : .draft, request) }
        }
    }

    private func tile(_ symbol: String, _ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Image(systemName: symbol).font(.system(size: 17, weight: .medium))
                .foregroundStyle(Brand.blue).frame(height: 22).padding(.bottom, 4)
            Text(title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
            Text(detail).font(Brand.mono(11.5)).foregroundStyle(Brand.soft).lineLimit(1)
        }
        .padding(16).frame(maxWidth: .infinity, minHeight: 106, alignment: .leading)
        .contentShape(Rectangle())
    }

    private struct LaunchButton: ButtonStyle {
        @State private var hovered = false
        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .background(configuration.isPressed ? Brand.blue.opacity(0.18) : hovered ? Brand.blue.opacity(0.09) : Brand.raised,
                            in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(hovered ? Brand.blue : Brand.line))
                .onHover { hovered = $0 }
        }
    }
}
