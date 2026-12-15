import AppKit
import SwiftUI

@MainActor
final class WorkspaceController: NSObject, ObservableObject, NSWindowDelegate {
    enum Destination { case chats, today, saved, connections, voice, talk, telegram, schedules }

    @Published var search: WorkspaceSearchRequest?
    @Published var savedDraft: SavedDraft?
    @Published var scheduleDraft: ScheduleDraft?
    let model: WorkspaceModel
    @Published var destination: Destination = .chats {
        didSet {
            if oldValue == .talk && destination != .talk { talk?.suspend(clear: true) }
            updateVisibility()
        }
    }
    private var window: NSWindow?
    weak var talk: TalkSession?
    var pendingTalkQuestion: String?
    var talkActive: Bool { destination == .talk && window?.isKeyWindow == true && window?.isVisible == true }

    func showTalk() {
        destination = .talk
        present()
    }
    private lazy var notch = WorkspaceNotchController(model: model) { [weak self] id in
        if let id { self?.model.select(id) }
        self?.show()
    }
    var notchFrame: NSRect? { notch.visibleFrame }
    var onNotchFrameChange: () -> Void {
        get { notch.onFrameChange }
        set { notch.onFrameChange = newValue }
    }

    init(model: WorkspaceModel) {
        self.model = model
        super.init()
    }

    func show() {
        destination = .chats
        present()
    }

    func showSearch(_ query: String = "") {
        guard search == nil, !Safety.screenLocked else { return }
        talk?.suspend()
        present()
        search = WorkspaceSearchRequest(query: query, model: model)
    }

    @discardableResult
    func open(_ shortcut: WorkspaceShortcut, text: String = "") -> Bool {
        guard !Safety.screenLocked else { return false }
        switch shortcut {
        case .ask, .draft, .draw:
            let mode: WorkspaceReplyMode = shortcut == .ask ? .ask : shortcut == .draw ? .draw : .draft
            if let current = model.selected, current.messages.isEmpty, current.draft.isEmpty, current.attachments.isEmpty,
               !current.busy, !current.archived, current.automaticTitle == true {
                model.chooseMode(mode)
                model.draft = text
            } else {
                guard model.create(name: "New chat", instructions: "", memory: "", mode: mode, starter: text) else {
                    show()
                    return false
                }
            }
            show()
        case .find: showSearch(text)
        case .guide: GuideController.shared.show(text)
        case .live:
            // Let the nonactivating command bar restore the target app before taking key focus.
            DispatchQueue.main.async { LiveCompanion.shared.show(text) }
        case .snip:
            guard text.count <= 2000, Secrets.mask(text) == text else {
                model.error = "Remove credentials and keep the screen question under 2,000 characters."
                show()
                return false
            }
            talk?.suspend()
            notch.collapse()
            return ScreenTextController.shared.start(self, question: text)
        case .today: showToday()
        case .saved: showSaved()
        case .note:
            if savedDraft != nil && !text.isEmpty { showSaved(); return false }
            showSaved(SavedDraft(text: text))
        case .chats: show()
        case .notch:
            if !text.isEmpty {
                guard model.create(name: "New chat", instructions: "", memory: "", mode: .ask, starter: text) else {
                    show()
                    return false
                }
            }
            focusNotch()
        case .schedule: showSchedules(draft: ScheduleDraft(request: text))
        case .talk:
            if !text.isEmpty {
                if let talk, destination == .talk {
                    guard talk.typeQuestion(text) else { showTalk(); return false }
                } else {
                    guard pendingTalkQuestion == nil else { return false }
                    pendingTalkQuestion = text
                }
            }
            showTalk()
        case .voice: showVoice()
        case .connections: showConnections()
        case .telegram: showTelegram()
        }
        return true
    }

    func focusNotch() {
        guard !Safety.screenLocked else { return }
        // Let the command panel finish returning focus before making the notch key.
        DispatchQueue.main.async { [weak self] in
            guard let self, !Safety.screenLocked else { return }
            guard self.notch.visibleFrame != nil else { self.show(); return }
            self.notch.focusComposer()
            if !self.notch.interactive { self.show() }
        }
    }

    func showSaved(_ draft: SavedDraft? = nil) {
        if savedDraft == nil { savedDraft = draft }
        destination = .saved
        present()
    }

    func showToday() {
        destination = .today
        present()
    }

    func showSchedules(draft: ScheduleDraft? = nil) {
        scheduleDraft = draft
        destination = .schedules
        present()
    }

    func showTelegram() {
        destination = .telegram
        present()
    }

    func showVoice() {
        destination = .voice
        present()
    }

    func showConnections() {
        destination = .connections
        present()
    }

    func hide() {
        talk?.suspend()
        Voice.shared.cancelDraft()
        model.isVisible = false
        window?.orderOut(nil)
        notch.collapse()
    }

    func startNotch() { notch.start() }
    func setNotchEnabled(_ enabled: Bool) { notch.setEnabled(enabled) }

    func windowWillClose(_ notification: Notification) {
        talk?.suspend()
        Voice.shared.cancelDraft()
        model.isVisible = false
    }

    func windowDidMiniaturize(_ notification: Notification) {
        talk?.suspend()
        Voice.shared.cancelDraft()
        model.isVisible = false
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        updateVisibility()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        updateVisibility()
    }

    func windowDidResignKey(_ notification: Notification) {
        talk?.suspend()
        model.isVisible = false
    }

    private func updateVisibility() {
        model.isVisible = destination == .chats && window?.isKeyWindow == true && window?.isMiniaturized == false
    }

    private func present() {
        if window == nil {
            let view = WorkspaceRootView(controller: self, model: model)
            let workspace = NSWindow(contentViewController: NSHostingController(rootView: view))
            workspace.title = "Clinqy"
            workspace.titlebarAppearsTransparent = true
            workspace.isReleasedWhenClosed = false
            workspace.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            workspace.titleVisibility = .hidden
            workspace.isMovableByWindowBackground = true
            workspace.contentMinSize = NSSize(width: 660, height: 480)
            workspace.setContentSize(NSSize(width: 1010, height: 685))
            workspace.center()
            workspace.setFrameAutosaveName("Clinqy Workspace")
            workspace.delegate = self
            window = workspace
        }
        notch.collapse()
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        updateVisibility()
    }
}

enum WorkspacePalette {
    static let button = Color(red: 0.12, green: 0.39, blue: 0.88)
    static let tint = Color(nsColor: NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
            return NSColor(srgbRed: 0.44, green: 0.70, blue: 1, alpha: 1)
        }
        return NSColor(srgbRed: 0.09, green: 0.35, blue: 0.80, alpha: 1)
    })
    static let canvas = Color(nsColor: .windowBackgroundColor)
    static let paper = Color(nsColor: .textBackgroundColor)
    static let line = Color.primary.opacity(0.10)
    static let fill = Color.primary.opacity(0.055)

    static func avatar(_ name: String) -> Color {
        let colors = [tint, Color(red: 0.07, green: 0.52, blue: 0.46),
                      Color(red: 0.73, green: 0.29, blue: 0.23),
                      Color(red: 0.34, green: 0.41, blue: 0.70)]
        let index = name.utf8.reduce(0) { ($0 + Int($1)) % colors.count }
        return colors[index]
    }
}

struct WorkspaceAvatar: View {
    let name: String
    var size: CGFloat = 30

    var body: some View {
        let tint = WorkspacePalette.avatar(name)
        ZStack {
            if ["clinqy", "new chat"].contains(name.lowercased()) {
                Image(nsImage: NSApp.applicationIconImage).resizable().interpolation(.high)
                    .scaledToFit().scaleEffect(1.15)
            } else {
                RoundedRectangle(cornerRadius: size * 0.30)
                    .fill(LinearGradient(colors: [tint.opacity(0.38), tint.opacity(0.17)], startPoint: .topLeading, endPoint: .bottomTrailing))
                Text(String(name.prefix(1)).uppercased()).font(.system(size: size * 0.46, weight: .semibold))
                    .foregroundStyle(Color.primary.opacity(0.86))
            }
        }
        .foregroundStyle(tint)
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct WorkspaceIconButton: View {
    let symbol: String
    let label: String
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 30, height: 29)
                .background(WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }
}

private struct WorkspaceRootView: View {
    @ObservedObject var controller: WorkspaceController
    @ObservedObject var model: WorkspaceModel
    @State private var query = ""
    @State private var archived = false
    @State private var editing: WorkspaceAgentDraft?
    @State private var deleting: WorkspaceThread?
    @State private var pendingSearch: WorkspaceSearch.Target?
    private struct TaskSelection: Identifiable { let id: UUID }
    @State private var inspectedTask: TaskSelection?
    @FocusState private var searchFocused: Bool

    private var chats: [WorkspaceThread] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return model.threads.filter { thread in
            thread.archived == archived && (search.isEmpty ||
                thread.name.localizedStandardContains(search) ||
                thread.latestMatch(search) != nil)
        }
    }

    var body: some View {
        HSplitView {
            GeometryReader { frame in sidebar(compact: frame.size.height < 665) }
                .frame(minWidth: 188, idealWidth: 220, maxWidth: 247, maxHeight: .infinity)
                .background(WorkspacePalette.tint.opacity(0.035))
            VStack(spacing: 0) {
                if !model.unsaved.isEmpty {
                    storageNotice("Some chats have unsaved changes. Keep Clinqy open.", button: "Retry save", action: model.flush)
                }
                if model.unreadableCount > 0 {
                    storageNotice("Couldn’t read \(model.unreadableCount) saved chat(s). The original data is still on disk.", button: "Show folder") {
                        NSWorkspace.shared.open(model.storageFolder)
                    }
                }
                switch controller.destination {
                case .saved:
                    WorkspaceSavedView(controller: controller, store: model.saved)
                case .today:
                    WorkspaceToday(model: model, controller: controller)
                case .schedules:
                    SchedulesView(model: model, editor: $controller.scheduleDraft)
                case .telegram:
                    RemoteTelegramView()
                case .voice:
                    VoiceSettingsView(openTalk: { controller.destination = .talk })
                case .talk:
                    TalkView(controller: controller)
                case .connections:
                    ConnectionsView(prepare: { request in
                        if model.create(name: "New chat", instructions: "", memory: "", mode: .act, starter: request) {
                            archived = false
                            query = ""
                        }
                        controller.destination = .chats
                    })
                case .chats:
                    if let thread = model.selected {
                        WorkspaceConversationView(model: model, thread: thread, query: $query) {
                            beginEditing(WorkspaceAgentDraft(thread: thread))
                        }
                        .id(thread.id)
                    } else {
                        ContentUnavailableView {
                            Label("No chat selected", systemImage: "bubble.left.and.bubble.right")
                        } description: {
                            if let error = model.error { Text(error) }
                        } actions: {
                            Button("New chat", action: newChat).buttonStyle(.borderedProminent)
                        }
                    }
                }
            }
            .frame(minWidth: 425, maxWidth: .infinity, maxHeight: .infinity)
            .background(WorkspacePalette.paper)
            .padding(.top, 27)
        }
        .background(WorkspacePalette.canvas)
        .tint(WorkspacePalette.tint)
        .sheet(item: $controller.search, onDismiss: openSearchResult) { request in
            WorkspaceSearchView(index: request.index, query: request.query) { pendingSearch = $0 }
        }
        .sheet(item: $inspectedTask) { task in WorkspaceTaskDetail(taskID: task.id) }
        .sheet(item: $editing) { draft in
            WorkspaceAgentEditor(draft: draft) { saved in
                let normalized = saved.name.trimmingCharacters(in: .whitespacesAndNewlines)
                if model.threads.contains(where: { !$0.archived && $0.id != saved.threadID && $0.name.caseInsensitiveCompare(normalized) == .orderedSame }) {
                    return "Choose a distinct name so @ mentions reach the right agent."
                }
                if normalized.contains(":") { return "Choose a name without a colon for @ mentions." }
                if saved.instructions != Secrets.mask(saved.instructions) || saved.memory != Secrets.mask(saved.memory) || normalized != Secrets.mask(normalized) {
                    return "Remove passwords and access tokens before saving."
                }
                if let id = saved.threadID {
                    guard model.update(id, name: saved.name, instructions: saved.instructions, memory: saved.memory) else {
                        return model.error ?? "This chat is no longer available."
                    }
                } else {
                    guard model.create(name: saved.name, instructions: saved.instructions, memory: saved.memory, mode: saved.mode,
                                       starter: saved.starter) else { return model.error ?? "Couldn’t create this chat." }
                    archived = false
                    query = ""
                }
                return nil
            }
        }
        .alert("Delete chat?", isPresented: Binding(
            get: { deleting != nil },
            set: { if !$0 { deleting = nil } }
        ), presenting: deleting) { thread in
            Button("Delete", role: .destructive) { model.delete(thread.id) }
            Button("Cancel", role: .cancel) {}
        } message: { thread in
            Text("The conversation with \(thread.name) will be removed from Clinqy.")
        }
        .background {
            if controller.destination != .saved {
                Button("Search chats") {
                    controller.destination = .chats
                    searchFocused = true
                }
                .keyboardShortcut("f", modifiers: [.command])
                .hidden()
            }
            Button("Open Saved") { controller.showSaved() }
                .keyboardShortcut("3", modifiers: .command).hidden()
            Button("Focus notch") { controller.focusNotch() }
                .keyboardShortcut("j", modifiers: .command).hidden()
        }
    }

    private func storageNotice(_ message: String, button: String, action: @escaping () -> Void) -> some View {
        HStack {
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button(button, action: action)
        }
        .font(.callout).padding(10).background(.orange.opacity(0.12))
    }

    private func sidebar(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: compact ? 9 : 14) {
            HStack(spacing: 8) {
                WorkspaceAvatar(name: "Clinqy", size: 25)
                Text("Clinqy").font(.system(size: 15, weight: .semibold))
                Spacer()
                WorkspaceIconButton(symbol: "command", label: "Search Clinqy (⌘K)") { controller.showSearch() }
                    .keyboardShortcut("k", modifiers: [.command])
                WorkspaceIconButton(symbol: "square.and.pencil", label: "New chat (⌘N)", action: newChat)
                    .keyboardShortcut("n", modifiers: [.command])
            }
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search chats", text: $query)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onSubmit {
                        guard let first = chats.first else { return }
                        model.select(first.id)
                        controller.destination = .chats
                        searchFocused = false
                    }
                    .onExitCommand { query = ""; searchFocused = false }
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
            }
            .font(.system(size: 12))
            .padding(.horizontal, 9)
            .frame(height: 30)
            .background(WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 7))

            VStack(spacing: 2) {
                sidebarLink("Today", icon: "sun.max", selected: controller.destination == .today, count: model.inboxCount) {
                    controller.destination = .today
                }
                .keyboardShortcut("1", modifiers: .command)
                sidebarLink("Chats", icon: "bubble.left.and.bubble.right", selected: controller.destination == .chats) {
                    controller.destination = .chats
                }
                .keyboardShortcut("2", modifiers: .command)
                sidebarLink("Saved", icon: "bookmark", selected: controller.destination == .saved) {
                    controller.destination = .saved
                }
                .help("Saved notes and reminders (⌘3)")
                sidebarLink("Schedules", icon: "calendar", selected: controller.destination == .schedules) {
                    controller.destination = .schedules
                }
                sidebarLink("Live Companion", icon: "waveform.and.magnifyingglass") { controller.open(.live) }
                    .keyboardShortcut("l", modifiers: [.command, .shift])
                    .help("Ask by voice or share a window for help with your Mac (⇧⌘L)")
                if compact {
                    Menu {
                        Button("Guide me") { GuideController.shared.show() }
                        Button("Voice") { controller.destination = .voice }
                        Button("Telegram") { controller.destination = .telegram }
                        Button("Connections") { controller.destination = .connections }
                    } label: {
                        Label(compactDestination, systemImage: "ellipsis.circle").font(.system(size: 12, weight: .medium))
                    }.menuStyle(.borderlessButton).frame(height: 27).padding(.horizontal, 8)
                } else {
                    sidebarLink("Guide me", icon: "cursorarrow.rays") { GuideController.shared.show() }
                    sidebarLink("Voice", icon: "waveform", selected: controller.destination == .voice || controller.destination == .talk) {
                        controller.destination = .voice
                    }
                    sidebarLink("Telegram", icon: "paperplane", selected: controller.destination == .telegram) {
                        controller.destination = .telegram
                    }
                    sidebarLink("Connections", icon: "link", selected: controller.destination == .connections) {
                        controller.destination = .connections
                    }
                }
            }

            HStack(spacing: 5) {
                Text(archived ? "Archived" : "Conversations")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Menu {
                    Button("New chat", action: newChat)
                    Button("New agent") { beginEditing(WorkspaceAgentDraft()) }
                    Divider()
                    Button(archived ? "Show active chats" : "Show archived chats") { archived.toggle() }
                } label: {
                    Image(systemName: "ellipsis").frame(width: 22, height: 18)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Conversation options")
                .accessibilityLabel("Conversation options")
            }
            .padding(.horizontal, 5)

            ScrollView {
                LazyVStack(spacing: 3) {
                    if chats.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(query.isEmpty ? (archived ? "No archived chats" : "No conversations yet") : "No matching chats")
                                .foregroundStyle(.secondary)
                            if !query.isEmpty {
                                Button("Search all of Clinqy") { controller.showSearch(query) }
                            } else if archived {
                                Button("Show active chats") { archived = false }
                            } else {
                                Button("Start a chat", action: newChat)
                            }
                        }
                        .buttonStyle(.link).font(.caption)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8).padding(.vertical, 5)
                    }
                    ForEach(chats) { thread in
                        threadRow(thread)
                    }
                }
            }
            VStack(spacing: 2) {
                Divider().padding(.bottom, 6)
                if !compact {
                    sidebarLink("New agent", icon: "plus.circle") { beginEditing(WorkspaceAgentDraft()) }
                }
                sidebarLink("Tasks & Recovery", icon: "checklist", action: model.openTasks)
                sidebarLink("Settings", icon: "gearshape", action: model.openSettings)
            }
        }
        .padding(.horizontal, 13)
        .padding(.top, 38)
        .padding(.bottom, 12)
        .frame(maxHeight: .infinity)
    }

    private var compactDestination: String {
        switch controller.destination {
        case .voice, .talk: return "Voice"
        case .telegram: return "Telegram"
        case .connections: return "Connections"
        default: return "More"
        }
    }

    private func sidebarLink(_ title: String, icon: String, selected: Bool = false, count: Int = 0, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .frame(width: 19)
                    .foregroundStyle(selected ? WorkspacePalette.tint : Color.secondary)
                Text(title).lineLimit(1)
                Spacer(minLength: 0)
                if count > 0 {
                    Text(count > 99 ? "99+" : String(count))
                        .font(.system(size: 10, weight: .semibold)).foregroundStyle(WorkspacePalette.tint)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(WorkspacePalette.tint.opacity(0.1), in: Capsule())
                        .accessibilityLabel("\(count) updates")
                }
            }
            .font(.system(size: 12, weight: selected ? .semibold : .medium))
            .padding(.horizontal, 7)
            .frame(height: 29)
            .background(selected ? WorkspacePalette.tint.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func threadRow(_ thread: WorkspaceThread) -> some View {
        let selected = model.selectedID == thread.id && controller.destination == .chats
        return Button {
            model.select(thread.id)
            controller.destination = .chats
        } label: {
            HStack(spacing: 7) {
                WorkspaceAvatar(name: thread.name, size: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(thread.name)
                        .lineLimit(1)
                        .font(.system(size: 12, weight: selected || thread.unread ? .semibold : .regular))
                    if let excerpt = thread.latestMatch(query) {
                        Text(verbatim: excerpt).lineLimit(2).font(.caption).foregroundStyle(.secondary)
                    } else if thread.busy {
                        Text(thread.status)
                            .lineLimit(1)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    } else if !thread.draft.isEmpty || !thread.attachments.isEmpty || thread.savedRequests?.isEmpty == false {
                        Label("Draft", systemImage: "pencil").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 1)
                if thread.pinned { Image(systemName: "pin.fill").font(.system(size: 9)).foregroundStyle(.secondary) }
                if thread.unread {
                    Circle().fill(WorkspacePalette.tint)
                        .frame(width: 6, height: 6)
                        .accessibilityLabel("Unread")
                }
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 5)
            .frame(minHeight: 34)
            .background(selected ? WorkspacePalette.tint.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Edit agent…") { beginEditing(WorkspaceAgentDraft(thread: thread)) }
            Button(thread.pinned ? "Unpin" : "Pin") { model.togglePin(thread.id) }
            Button(thread.unread ? "Mark as read" : "Mark as unread") { model.toggleUnread(thread.id) }
            Button(thread.archived ? "Unarchive" : "Archive") { model.toggleArchive(thread.id) }
                .disabled(thread.busy)
            Divider()
            Button("Delete chat…", role: .destructive) { deleting = thread }
                .disabled(thread.busy)
        }
    }

    private func openSearchResult() {
        defer { pendingSearch = nil }
        guard let pendingSearch, !Safety.screenLocked else { return }
        switch pendingSearch {
        case .shortcut(let action):
            if action == .ask || action == .draft || action == .draw || action == .chats { archived = false; query = "" }
            controller.open(action)
        case .chat(let id, let term):
            guard let thread = model.thread(id) else { return }
            archived = thread.archived
            model.select(id)
            query = term
            controller.destination = .chats
        case .schedule(let id):
            controller.showSchedules(draft: Scheduler.all.first(where: { $0.id == id }).map { ScheduleDraft(original: $0) })
        case .saved(let id):
            let note = model.saved.entries.first(where: { $0.id == id })
            controller.showSaved(note.map { SavedDraft(text: $0.text, origin: $0.origin, original: $0) })
        case .task(let id):
            inspectedTask = TaskSelection(id: id)
        }
    }

    private func beginEditing(_ draft: WorkspaceAgentDraft) {
        controller.destination = .chats
        editing = draft
    }

    private func newChat() {
        query = ""
        archived = false
        controller.destination = .chats
        model.create(name: "New chat", instructions: "", memory: "")
    }
}

private struct WorkspaceAgentDraft: Identifiable {
    let id = UUID()
    var threadID: UUID?
    var name = ""
    var instructions = ""
    var memory = ""
    var mode: WorkspaceReplyMode = .act
    var starter = ""

    init() {}

    init(thread: WorkspaceThread) {
        threadID = thread.id
        name = thread.name
        instructions = thread.instructions
        memory = thread.memory
    }
}

private struct WorkspaceAgentEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var draft: WorkspaceAgentDraft
    @State private var issue: String?
    var save: (WorkspaceAgentDraft) -> String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                WorkspaceAvatar(name: draft.name.isEmpty ? "Clinqy" : draft.name, size: 42)
                Text(draft.threadID == nil ? "New agent" : "Edit agent")
                    .font(.title2.weight(.semibold))
            }
            if draft.threadID == nil {
                HStack {
                    Menu("Start from a template") {
                        ForEach(WorkspaceAgentPreset.all) { preset in
                            Button {
                                draft.name = preset.name
                                draft.instructions = preset.instructions
                                draft.mode = preset.mode
                                draft.starter = preset.starter
                                issue = nil
                            } label: { Label(preset.name, systemImage: preset.symbol) }
                        }
                    }
                    .fixedSize()
                    Spacer()
                    Picker("Start in", selection: $draft.mode) {
                        Text("Background").tag(WorkspaceReplyMode.act)
                        Text("Ask").tag(WorkspaceReplyMode.ask)
                        Text("Draft").tag(WorkspaceReplyMode.draft)
                        Text("Draw").tag(WorkspaceReplyMode.draw)
                    }
                    .fixedSize()
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Name").font(.subheadline.weight(.semibold))
                TextField("e.g. Research assistant", text: $draft.name)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Agent name")
            }
            editor("Instructions", hint: "How this agent should approach its work.", text: $draft.instructions)
            editor("Memory", hint: "Facts this agent should use in future replies. Leave out passwords and keys.", text: $draft.memory)
            if !draft.starter.isEmpty {
                TextField("Optional starting draft", text: $draft.starter)
                    .textFieldStyle(.roundedBorder).accessibilityLabel("Starting draft")
                Text("This opens as an unsent message.").font(.caption).foregroundStyle(.secondary)
            }
            if let issue { Text(issue).foregroundStyle(.orange).font(.callout) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save agent") {
                    issue = save(draft)
                    if issue == nil { dismiss() }
                }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24)
        .frame(width: 480)
    }

    private func editor(_ title: String, hint: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.subheadline.weight(.semibold))
                Spacer()
                Text("\(text.wrappedValue.count) / 6,000").font(.caption.monospacedDigit())
                    .foregroundStyle(text.wrappedValue.count > 6000 ? Color.orange : .secondary)
            }
            Text(hint).font(.caption).foregroundStyle(.secondary)
            TextEditor(text: text)
                .font(.body)
                .scrollContentBackground(.hidden)
                .frame(height: 76)
                .padding(6)
                .background(WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityLabel(title)
        }
    }
}
