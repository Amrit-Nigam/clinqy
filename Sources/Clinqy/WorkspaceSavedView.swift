import AppKit
import SwiftUI

struct SavedDraft: Identifiable {
    let id = UUID()
    var text: String
    var origin: WorkspaceSaved.Origin = .mac
    var original: WorkspaceSaved.Entry?
}

struct WorkspaceSavedView: View {
    @ObservedObject var controller: WorkspaceController
    @ObservedObject var store: WorkspaceSaved
    @State private var query = ""
    @State private var done = false
    @State private var remove: WorkspaceSaved.Entry?
    @State private var template: WorkspaceSaved.Entry?
    @State private var copied: String?
    @State private var problem: String?
    @FocusState private var search: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                WorkspaceIconButton(symbol: "chevron.left", label: "Back to Today") { controller.destination = .today }
                Text("Saved").font(.title2.weight(.semibold))
                Spacer()
                Menu("Templates") {
                    Button("Project update…") {
                        newTemplate("Draft a concise project update for {{audience}}. Summarize progress on {{project}}, the main risk and the next decision. Use only these notes: {{notes}}")
                    }
                    Button("Study a topic…") {
                        newTemplate("Teach me {{topic}} at a {{level}} level. Give a practical example, then ask two questions to check my understanding.")
                    }
                    Button("Compare options…") {
                        newTemplate("Compare {{first option}} and {{second option}} for {{goal}}. Explain the trade-offs in a table. Flag anything uncertain.")
                    }
                }.fixedSize().help("Start a reusable Saved note with fill-in fields")
                Button { controller.savedDraft = SavedDraft(text: "") } label: {
                    Label("Save a note", systemImage: "plus")
                }.buttonStyle(.borderedProminent).tint(WorkspacePalette.button)
            }
            .padding(.horizontal, 24).frame(height: 65)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 15) {
                    Text("Personal copies on this Mac. Open a copy in a new chat when you want to use it with a model.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        TextField("Find saved text", text: $query)
                            .textFieldStyle(.roundedBorder).focused($search)
                            .onExitCommand { query = ""; search = false }
                        Picker("List", selection: $done) {
                            Text("Open (\(store.openCount))").tag(false)
                            Text("Done").tag(true)
                        }.labelsHidden().pickerStyle(.segmented).fixedSize()
                    }
                    if let issue = problem ?? store.issue {
                        Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    }
                    if let issue = store.reminderIssue {
                        Label(issue, systemImage: "bell.slash").foregroundStyle(.secondary)
                    }
                    if store.unreadable > 0 {
                        Text("Some saved items couldn’t be read. The originals are still on disk.").foregroundStyle(.orange)
                    }
                    let entries = store.matches(query, done: done)
                    if entries.isEmpty {
                        ContentUnavailableView {
                            Label(!query.isEmpty ? "No matching notes" : done ? "Nothing marked done" : "Save something for later", systemImage: "bookmark")
                        } description: {
                            Text(!query.isEmpty ? "Try another phrase or switch lists." : done ? "Mark an open note done to keep it here." : "Type /note in the command bar, right-click a chat message, or send /note with some text from a paired phone in Tasks & files mode.")
                        }
                        .padding(.top, 35)
                    }
                    ForEach(entries) { entry in card(entry) }
                }.frame(maxWidth: 650, alignment: .leading).padding(24).frame(maxWidth: .infinity)
            }
            .id(done)
        }
        .sheet(item: $template) { selected in
            WorkspaceTemplateView(controller: controller, store: store, original: selected)
        }
        .sheet(item: $controller.savedDraft) { draft in
            SavedNoteEditor(store: store, draft: draft) {
                done = draft.original?.done ?? false
                query = ""
                problem = nil
            }
        }
        .alert("Delete saved copy?", isPresented: Binding(get: { remove != nil }, set: { if !$0 { remove = nil } }), presenting: remove) { entry in
            Button("Delete", role: .destructive) { store.remove(entry) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in Text("This removes the local copy. Source messages and any drafts you created stay where they are.") }
        .background { Button("Find saved text") { search = true }.keyboardShortcut("f", modifiers: .command).hidden() }
    }

    private func newTemplate(_ sample: String) {
        guard !Safety.screenLocked, controller.savedDraft == nil else { return }
        controller.savedDraft = SavedDraft(text: sample)
    }

    private func card(_ entry: WorkspaceSaved.Entry) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Button {
                    store.change(entry) { $0.done.toggle() }
                } label: {
                    Image(systemName: entry.done ? "checkmark.circle.fill" : "circle").font(.title3)
                }.help(entry.done ? "Move back to Open" : "Mark done").accessibilityLabel(entry.done ? "Reopen" : "Mark done")
                Text(entry.origin.rawValue).font(.callout.weight(.medium))
                Text(entry.created, format: .dateTime.month(.abbreviated).day().hour().minute())
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button { store.change(entry) { $0.pinned.toggle() } } label: {
                    Image(systemName: entry.pinned ? "pin.fill" : "pin")
                }.accessibilityLabel(entry.pinned ? "Unpin" : "Pin")
                Button {
                    NSPasteboard.general.clearContents()
                    if NSPasteboard.general.setString(entry.text, forType: .string) { copied = entry.id }
                } label: { Image(systemName: copied == entry.id ? "checkmark" : "doc.on.doc") }
                .accessibilityLabel("Copy full note").help("Copy full note")
                .task(id: copied) {
                    guard copied == entry.id else { return }
                    do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
                    copied = nil
                }
                Button { remove = entry } label: { Image(systemName: "trash") }.accessibilityLabel("Delete saved copy")
            }.buttonStyle(.plain)
            Text(verbatim: entry.text).lineSpacing(3).lineLimit(6).textSelection(.enabled)
            if let time = entry.reminder, !entry.done {
                HStack(spacing: 7) {
                    Image(systemName: "bell")
                    Text(time, format: .dateTime.month(.abbreviated).day().hour().minute())
                    Spacer()
                    Button("Clear reminder") { store.change(entry) { $0.reminder = nil } }.buttonStyle(.link)
                }.font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Button("Open & edit…") { controller.savedDraft = SavedDraft(text: entry.text, origin: entry.origin, original: entry) }
                Spacer()
                Menu("Use in a new chat") {
                    Button("Ask…") { open(entry, mode: .ask) }
                    Button("Draft…") { open(entry, mode: .draft) }
                    Button("Draw…") { open(entry, mode: .draw) }
                    Divider()
                    Button("Use as template…") { template = entry }
                }.fixedSize()
            }
        }.padding(15).frame(maxWidth: .infinity, alignment: .leading)
            .background(WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 12))
    }

    private func open(_ entry: WorkspaceSaved.Entry, mode: WorkspaceReplyMode) {
        guard !Safety.screenLocked else { return }
        guard Voice.shared.draftOwner == nil else { problem = "Finish dictating first."; return }
        guard store.entries.contains(entry) else { problem = "This note changed. Open it again."; return }
        let model = controller.model
        let quote = WorkspaceInput.quoted(entry.text)
        if model.create(name: "New chat", instructions: "", memory: "", mode: mode, starter: quote + "\n\n") {
            controller.show()
        } else { problem = model.error }
    }
}

struct SavedNoteEditor: View {
    @ObservedObject var store: WorkspaceSaved
    @State var draft: SavedDraft
    var saved: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var issue: String?
    @State private var reminder: Date?

    init(store: WorkspaceSaved, draft: SavedDraft, saved: @escaping () -> Void = {}) {
        self.store = store
        _draft = State(initialValue: draft)
        _reminder = State(initialValue: draft.original?.reminder)
        self.saved = saved
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(draft.original == nil ? "Save for later" : "Edit saved note", systemImage: "bookmark")
                .font(.title2.weight(.semibold))
            Text("This copy stays in Today → Saved on this Mac. Agents won’t see it unless you share it in a request.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if draft.text.contains("{{") {
                Label("After saving, choose Use in a new chat → Use as template to fill the fields.", systemImage: "text.badge.plus")
                    .font(.callout).foregroundStyle(WorkspacePalette.tint).fixedSize(horizontal: false, vertical: true)
            }
            TextEditor(text: $draft.text).font(.body).scrollContentBackground(.hidden)
                .frame(height: reminder == nil ? 190 : 128).padding(9).background(WorkspacePalette.paper, in: RoundedRectangle(cornerRadius: 10))
                .focused($focused).accessibilityLabel("Note")
            if draft.original?.done != true {
                HStack {
                    Toggle("Remind me", isOn: Binding(
                        get: { reminder != nil },
                        set: { reminder = $0 ? Date().addingTimeInterval(3600) : nil }
                    ))
                    Spacer()
                    if let time = reminder {
                        DatePicker("Reminder time", selection: Binding(get: { time }, set: { reminder = $0 }),
                                   displayedComponents: [.date, .hourAndMinute]).labelsHidden()
                    }
                }
                if reminder != nil {
                    HStack {
                        Button("In 15 minutes") { reminder = Date().addingTimeInterval(900) }
                        Button("In an hour") { reminder = Date().addingTimeInterval(3600) }
                        Button("Tomorrow at 9") {
                            let calendar = Calendar.current
                            if let tomorrow = calendar.date(byAdding: .day, value: 1, to: Date()) {
                                reminder = calendar.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow)
                            }
                        }
                    }
                    Text("Shows in Today. If notifications are enabled, the banner hides your note.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let warning = issue ?? (draft.text.isEmpty ? nil : WorkspaceSaved.validation(draft.text)) {
                Text(warning).font(.callout).foregroundStyle(.orange)
            }
            HStack {
                Text("\(draft.text.count) / 20,000").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    if let reminder, reminder != draft.original?.reminder, reminder <= Date() {
                        issue = "Choose a future time or turn off the reminder."
                        return
                    }
                    let ok: Bool
                    if let original = draft.original {
                        ok = store.change(original) { $0.text = draft.text; $0.reminder = reminder }
                    } else { ok = store.capture(draft.text, origin: draft.origin, reminder: reminder) }
                    if ok { saved(); dismiss() }
                    else { issue = store.issue ?? "Couldn’t save. Keep a copy before closing." }
                }.keyboardShortcut(.return, modifiers: .command).buttonStyle(.borderedProminent)
                    .disabled(WorkspaceSaved.validation(draft.text) != nil)
            }
        }.frame(width: 438).padding(22)
            .onAppear { focused = true }
            .onChange(of: draft.text) { issue = nil }
            .onChange(of: reminder) { issue = nil }
    }
}
