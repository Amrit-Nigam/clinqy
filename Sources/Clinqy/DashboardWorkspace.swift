import SwiftUI
import AppKit

struct DashboardChats: View {
    let launch: (WorkspaceShortcut, String) -> Void
    let project: () -> Void
    @ObservedObject private var workspace = WorkspaceModel.shared
    @State private var examples = false

    private var recent: [WorkspaceThread] {
        Array(workspace.threads.filter { !$0.archived && ($0.busy || !$0.messages.isEmpty || !$0.draft.isEmpty) }
            .sorted { $0.updatedAt > $1.updatedAt }.prefix(6))
    }

    var body: some View {
        VStack(spacing: 16) {
            CompanionFace(mood: .idle, width: 90, interactive: true)
            Text("What can I do for you?").font(Brand.pixel(26))
            HStack {
                Button("Ask a question") { launch(.ask, "") }.brand(primary: true)
                Button("Write a draft") { launch(.draft, "") }.brand()
                Button("Examples") { examples = true }.brand()
            }
        }.frame(maxWidth: .infinity).padding(.vertical, 14)
        HStack {
            Text("Recent chats").font(.headline)
            Spacer()
            Button("All chats") { launch(.chats, "") }.dashboardLink()
        }
        if recent.isEmpty {
            Text("Conversations and drafts will appear here.").foregroundStyle(Brand.soft)
        } else {
            ForEach(recent) { thread in
                Button {
                    guard !Safety.screenLocked, Voice.shared.draftOwner == nil else { return }
                    workspace.select(thread.id)
                    launch(.chats, "")
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: thread.busy ? "waveform" : "bubble.left").foregroundStyle(Brand.blue)
                        Text(thread.name).lineLimit(1)
                        Spacer()
                        if thread.busy { Text("Working").foregroundStyle(Brand.blue) }
                        else if !thread.draft.isEmpty { Text("Draft").foregroundStyle(Brand.soft) }
                        Text(thread.updatedAt, style: .relative).foregroundStyle(Brand.soft).font(.caption)
                        Image(systemName: "chevron.right").foregroundStyle(Brand.soft)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                Divider()
            }
        }
        HStack {
            Button("Search workspace") { launch(.find, "") }.dashboardLink()
            Spacer()
            Button("Explore a codebase", action: project).dashboardLink()
        }.sheet(isPresented: $examples) {
            WorkspaceExamples { mode, text in launch(mode == .draw ? .draw : .draft, text) }
        }
    }
}

struct DashboardProjects: View {
    @ObservedObject private var walkthrough = ProjectWalkthrough.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("Local · Read only", systemImage: "lock").font(Brand.mono(12)).foregroundStyle(Brand.green)
            HStack(spacing: 24) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Explore a codebase").font(Brand.pixel(25))
                    Text("Choose a JavaScript or TypeScript folder containing package.json. Clinqy checks the entry file, nearby imports and startup scripts on this Mac.")
                        .foregroundStyle(Brand.soft).fixedSize(horizontal: false, vertical: true).lineSpacing(3)
                }
                Spacer()
                Image(systemName: "folder.badge.gearshape").font(.system(size: 58, weight: .light)).foregroundStyle(Brand.blue)
                    .padding(.horizontal, 12).accessibilityHidden(true)
            }
            Button(walkthrough.result == nil && walkthrough.failure == nil ? "Choose folder…" : "Show walkthrough") {
                guard !Safety.screenLocked else { return }
                walkthrough.open()
            }.brand(primary: true)
        }.dashboardSurface()
        Text("Nothing runs and no files go to a model. Linked files and files over 512 KB are skipped.")
            .font(.callout).foregroundStyle(Brand.soft)
        if let result = walkthrough.result {
            HStack {
                Text(result.folder.lastPathComponent).font(.headline)
                Spacer()
                Text("\(result.files.count) files inspected").font(Brand.mono(12)).foregroundStyle(Brand.soft)
            }
        }
    }
}

struct DashboardSettings: View {
    @AppStorage(PlaybackMode.key) private var playback = false
    @AppStorage(PlaybackMode.preferenceKey) private var preference = PlaybackMode.Preference.automatic
    let show: (String) -> Void
    let launch: (WorkspaceShortcut, String) -> Void
    let setup: (OnboardingModel.Step?) -> Void
    @AppStorage(WorkspaceLaunch.key) private var initial = WorkspaceLaunch.dashboard

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Text("On launch").font(.headline)
                Spacer()
                Picker("On launch", selection: $initial) {
                    ForEach(WorkspaceLaunch.allCases, id: \.self) { page in Text(page.rawValue).tag(page) }
                }.labelsHidden().frame(width: 185)
            }
            Divider()
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text("Playback mode").font(.headline)
                    if preference == .automatic {
                        Text(playback ? "Active" : "Idle")
                            .font(.caption.weight(.medium)).foregroundStyle(playback ? Brand.blue : Brand.soft)
                    }
                    Spacer()
                    Picker("Playback mode", selection: Binding(get: { preference }, set: { value in
                        (NSApp.delegate as? AppDelegate)?.setPlaybackPreference(value)
                    })) {
                        ForEach(PlaybackMode.Preference.allCases, id: \.self) { option in
                            Text(option.title).tag(option)
                        }
                    }.labelsHidden().frame(width: 185)
                }
                Text(playbackDetail)
                    .font(.callout).foregroundStyle(Brand.soft).fixedSize(horizontal: false, vertical: true)
            }
            if let center = (NSApp.delegate as? AppDelegate)?.companion {
                Divider()
                CompanionSettings(center: center).disabled(playback)
            }
        }.dashboardSurface()
        VStack(spacing: 13) {
            link("AI & Model", "cpu") { show("AI & Model") }
            link("Background work", "rectangle.stack") { show("Background") }
            link("Keyboard shortcuts", "keyboard") { show("Shortcuts") }
            link("Voice and playback", "waveform") { launch(.voice, "") }
        }.dashboardSurface()
        VStack(spacing: 13) {
            link("Guided setup", "wand.and.stars") { setup(nil) }
            link("Mac permissions", "lock.shield") { setup(.permissions) }
            link("Browser extension", "globe") { setup(.browser) }
            link("Coding agents", "terminal") { setup(.agents) }
        }.dashboardSurface()
    }

    private var playbackDetail: String {
        switch preference {
        case .automatic:
            return "When macOS reports video playback, Clinqy hides overlays and pauses Mac screenshots and Live sharing. Overlays return 12 seconds after playback stops."
        case .on:
            return "Mac screenshots and Live window sharing are paused. The cursor companion, floating face and notch stay hidden."
        case .off:
            return "Video playback won’t pause screenshots or hide overlays."
        }
    }

    private func link(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon).foregroundStyle(Brand.blue).frame(width: 20)
                Text(title)
                Spacer()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(Brand.soft)
            }.frame(minHeight: 24).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

private struct CompanionSettings: View {
    @ObservedObject var center: CompanionCenter

    var body: some View {
        HStack(spacing: 14) {
            CompanionFace(mood: center.mood, width: 68, interactive: true)
            VStack(alignment: .leading, spacing: 4) {
                Text("Floating companion").font(.headline)
                Text("Drag it anywhere on your desktop.").foregroundStyle(Brand.soft).font(.callout)
            }
            Spacer()
            Toggle("Floating companion", isOn: Binding(get: { center.floating }, set: { enabled in
                if enabled != center.floating { center.toggleFloating() }
            })).toggleStyle(.switch).labelsHidden()
        }
    }
}
