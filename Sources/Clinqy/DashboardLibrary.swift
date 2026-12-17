import AppKit
import SwiftUI

/// The dashboard prepares drafts and links to the workspace's existing editors.
/// Visiting a page never starts a recording, schedules a run or contacts a service.
@MainActor
struct DashboardLibrary: View {
    enum Section { case skills, automations, memory, connections }
    let section: Section
    let launch: (WorkspaceShortcut, String) -> Void
    var manageProvider: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            switch section {
            case .skills: SkillLibrary(launch: launch)
            case .automations: ScheduleLibrary()
            case .memory: MemoryLibrary()
            case .connections: ConnectionLibrary(launch: launch, manageProvider: manageProvider)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(Brand.text)
    }
}

private struct LibraryRow<Action: View>: View {
    let symbol: String
    let title: String
    let detail: String
    @ViewBuilder let action: () -> Action

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: symbol).foregroundStyle(Brand.blue).font(.system(size: 17))
                .frame(width: 22).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: title).font(.system(size: 15, weight: .semibold))
                Text(verbatim: detail).font(.system(size: 13)).foregroundStyle(Brand.soft).lineSpacing(2)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            action().fixedSize()
        }
    }
}

private extension View {
    func libraryPanel() -> some View {
        padding(18).frame(maxWidth: .infinity, alignment: .leading)
            .background(Brand.raised, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Brand.line))
    }
}

@MainActor
private struct SkillLibrary: View {
    let launch: (WorkspaceShortcut, String) -> Void
    @ObservedObject private var skills = Skills.shared
    @State private var problem = ""

    var body: some View {
        Text("Review a skill, then open an editable request in a new chat. Nothing runs until you send it.")
            .foregroundStyle(Brand.soft)
        if !problem.isEmpty { Text(problem).foregroundStyle(.orange) }
        VStack(alignment: .leading, spacing: 16) {
            LibraryRow(symbol: "map", title: "Plan a trip",
                       detail: "Group nearby sights into a five-day itinerary and check the finished note.") {
                Button("Try with Japan") {
                    prepare("Plan five days in Tokyo, Lake Kawaguchi and Kyoto. Group nearby stops together, save one new Apple Note titled “Five days in Japan” and verify all five days.")
                }.brand(primary: true)
            }
            Divider().overlay(Brand.line)
            Text("Template · Creates one note in Apple Notes when you run it")
                .font(Brand.mono(11)).foregroundStyle(Brand.soft)
        }.libraryPanel()
        Text("Learned skills").font(.headline)
        if skills.isLearning { ProgressView("Learning a skill…").controlSize(.small) }
        if let error = skills.lastError { Text(Secrets.mask(error)).foregroundStyle(.orange) }
        if skills.all.isEmpty {
            Text("Skills you teach Clinqy with Watch & Learn will appear here.")
                .foregroundStyle(Brand.soft)
        }
        ForEach(skills.all) { skill in
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(skill.steps.indices, id: \.self) { index in
                        Text(verbatim: "\(index + 1). " + Secrets.mask(skill.steps[index]))
                    }
                    Button("Prepare request") { prepare("Use the skill “\(skill.name)”.") }
                        .brand().disabled(Secrets.mask(skill.name) != skill.name)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 10)
            } label: {
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: Secrets.mask(skill.name)).font(.headline)
                    Text(verbatim: Secrets.mask(skill.summary)).foregroundStyle(Brand.soft)
                }
            }.libraryPanel()
        }
    }

    private func prepare(_ request: String) {
        guard !Safety.screenLocked, Voice.shared.draftOwner == nil else {
            problem = "Finish dictation or unlock your Mac before opening a new chat."
            return
        }
        guard WorkspaceModel.shared.create(name: "New chat", instructions: "", memory: "", mode: .act, starter: request) else {
            problem = "Couldn’t save a new chat. Please try again."
            return
        }
        problem = ""
        launch(.chats, "")
    }
}

@MainActor
private struct ScheduleLibrary: View {
    @State private var items = Scheduler.all

    var body: some View {
        LibraryRow(symbol: "calendar", title: "Schedules", detail: "Clinqy runs saved schedules while it’s open on this Mac.") {
            Button("Manage schedules") { review(nil) }.brand()
        }
        if let error = Scheduler.storageError {
            Text(Secrets.mask(error)).foregroundStyle(.orange)
        } else if !items.isEmpty {
            VStack(spacing: 16) {
                ForEach(items) { item in
                    LibraryRow(symbol: item.isPaused ? "pause.circle" : "clock",
                               title: String(Secrets.mask(item.request).prefix(110)),
                               detail: Scheduler.describe(item)) {
                        Button("Review") { review(ScheduleDraft(original: item)) }.brand()
                    }
                }
            }.libraryPanel()
        }
        VStack(alignment: .leading, spacing: 15) {
            Label("Morning project brief", systemImage: "sun.max").font(.headline)
            Text("Weekdays at 9 AM · Local time").font(Brand.mono(12)).foregroundStyle(Brand.blue)
            Text("Choose a source for project updates and review the request, timing and destination before saving.")
                .foregroundStyle(Brand.soft)
            Button("Review routine") {
                guard let (next, rule) = Scheduler.parse("every weekday at 9am") else { return }
                var item = Scheduler.Item(request: "Draft a brief with recent progress, blockers and next steps. Ask me which project source to use if I haven’t specified one. Don’t edit files or send messages.",
                                          next: next, rule: rule, missedRunPolicy: .skipAfterTwoHours)
                item.pinTime(to: .current)
                review(ScheduleDraft(example: item))
            }.brand(primary: true)
        }.libraryPanel()
        .onReceive(NotificationCenter.default.publisher(for: Scheduler.didChange)) { _ in items = Scheduler.all }
    }

    private func review(_ draft: ScheduleDraft?) {
        (NSApp.delegate as? AppDelegate)?.reviewDashboardSchedules(draft)
    }
}

@MainActor
private struct MemoryLibrary: View {
    @State private var visible: [Memory.Fact]?
    @State private var removal: Memory.Fact?
    @State private var problem = ""

    var body: some View {
        LibraryRow(symbol: "bookmark", title: "Saved preferences",
                   detail: "Clinqy can include relevant facts in requests to your model. Each chat also has its own notes.") {
            Button(visible == nil ? "Show preferences" : "Hide preferences") {
                guard !Safety.screenLocked else { return }
                visible = visible == nil ? Memory.entries : nil
                problem = ""
            }.brand()
        }
        if !problem.isEmpty { Text(problem).foregroundStyle(.orange) }
        if let visible {
            if visible.isEmpty {
                Text("No saved preferences.").foregroundStyle(Brand.soft)
            }
            ForEach(visible.indices, id: \.self) { index in
                let fact = visible[index]
                LibraryRow(symbol: "text.alignleft", title: Secrets.mask(fact.text),
                           detail: fact.scope.map { Secrets.mask($0.name) } ?? "General") {
                    Button("Remove…") { removal = fact }.brand()
                }.libraryPanel()
            }
        }
        Divider().overlay(Brand.line)
        LibraryRow(symbol: "doc.text", title: "Memory file",
                   detail: "Edit memory.md on this Mac. Use one preference per line.") {
            Button("Open file") {
                guard !Safety.screenLocked else { return }
                (NSApp.delegate as? AppDelegate)?.openMemory()
            }.brand()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            visible = nil
            removal = nil
        }
        .alert("Remove this preference?", isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
               presenting: removal) { fact in
            Button("Remove", role: .destructive) { remove(fact) }
            Button("Cancel", role: .cancel) {}
        } message: { fact in
            Text("“\(Secrets.mask(fact.text))” will leave active memory. Earlier versions stay in local memory history.")
        }
    }

    private func remove(_ fact: Memory.Fact) {
        guard !Safety.screenLocked else { return }
        // Memory.remove matches by text across scopes. Refuse ambiguous or stale edits.
        let current = Memory.entries
        guard current == visible, current.filter({ $0.text == fact.text }) == [fact],
              Secrets.mask(fact.text) == fact.text else {
            visible = current
            problem = "The preference changed, is repeated or includes hidden text. Review the memory file to edit it."
            return
        }
        problem = Memory.remove(fact.text) ? "" : "Clinqy couldn’t update the memory file."
        visible = Memory.entries
    }
}

@MainActor
private struct ConnectionLibrary: View {
    let launch: (WorkspaceShortcut, String) -> Void
    let manageProvider: (() -> Void)?
    @ObservedObject private var bot = Telegram.shared
    @ObservedObject private var services = ServiceConnections.shared

    private var telegramStatus: String {
        switch bot.linkState {
        case .paused: return "Paused"
        case .offline: return bot.configured ? "Offline" : "Connect a private bot chat to this Mac."
        case .connecting: return "Connecting…"
        case .retrying: return "Can’t reach the bot. Retrying…"
        case .online:
            guard bot.fileRecipient != nil else { return "Bot online · Pair a private chat" }
            if bot.access == .files { return "Online · Files only" }
            return Telegram.mirrorsAllRuns ? "Online · Shares eligible Mac task updates" : "Online · Telegram tasks only"
        }
    }

    var body: some View {
        LibraryRow(symbol: "paperplane", title: "Telegram", detail: telegramStatus) {
            Button("Open Telegram settings") { launch(.telegram, "") }.brand()
        }.libraryPanel()
        LibraryRow(symbol: "link", title: "Services and tools",
                   detail: services.accountsReadable && services.serversReadable
                   ? "Service accounts · \(services.accounts.count)     MCP servers · \(services.mcp.count)"
                   : "Some connection settings couldn’t be read.") {
            Button("Manage connections") { launch(.connections, "") }.brand()
        }.libraryPanel()
        if let manageProvider {
            Divider().overlay(Brand.line)
            LibraryRow(symbol: "cpu", title: "AI provider", detail: Provider.current.displayName) {
                Button("Manage provider", action: manageProvider).brand()
            }
        }
    }
}
