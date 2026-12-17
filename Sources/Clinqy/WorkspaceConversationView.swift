import AppKit
import QuickLook
import Quartz
import QuickLookThumbnailing
import SwiftUI
import UniformTypeIdentifiers

struct WorkspaceConversationView: View {
    @ObservedObject var model: WorkspaceModel
    let thread: WorkspaceThread
    @Binding var query: String
    @State private var selectedMatch: UUID?
    var edit: () -> Void

    @ObservedObject private var voice = Voice.shared
    @State private var choosingFiles = false
    @State private var fileMode = WorkspaceReplyMode.ask
    @State private var filePrompt: String?
    @State private var isDropTarget = false
    @State private var editingReply: WorkspaceMessage?
    @State private var reading: WorkspaceMessage?
    @State private var styling: WorkspaceThread?
    @State private var branching: WorkspaceModel.Branch?
    @State private var savedCopy: SavedDraft?
    private struct ReviewTarget: Identifiable {
        let id = UUID()
        let thread: WorkspaceThread
        let provider: Provider
        let modelID: String

        @MainActor init(_ thread: WorkspaceThread) {
            self.thread = thread
            let selected = Provider.current
            provider = selected
            modelID = Brain.defaultModel(for: selected)
        }
    }
    @State private var review: ReviewTarget?
    @State private var notes: WorkspaceNoteReview?
    @State private var clearing: UUID?
    @State private var followLatest = true
    @State private var demo = false
    @State private var preview: URL?
    @State private var expandedPreview: URL?
    @FocusState private var composerFocused: Bool

    var body: some View {
        GeometryReader { bounds in
            HStack(spacing: 0) {
                let sideBySide = bounds.size.width >= 720
                if preview == nil || sideBySide {
                    VStack(spacing: 0) {
                        header
                        Divider()
                        conversation
                        composer(compact: bounds.size.width < 470 || (preview != nil && bounds.size.width * 0.58 < 470))
                    }
                    .frame(maxWidth: .infinity)
                }
                if let file = preview {
                    if sideBySide { Divider() }
                    VStack(spacing: 0) {
                        HStack {
                            Text(file.lastPathComponent).font(.headline).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            WorkspaceIconButton(symbol: "arrow.up.left.and.arrow.down.right", label: "Expand preview") {
                                expandedPreview = file
                            }
                            WorkspaceIconButton(symbol: "xmark", label: "Close preview") { preview = nil }
                        }
                        .padding(.horizontal, 12)
                        .frame(height: 65)
                        Divider()
                        WorkspaceFilePreview(file: file).id(file)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .frame(width: sideBySide ? bounds.size.width * 0.42 : bounds.size.width)
                }
            }
        }
        .fileImporter(isPresented: $choosingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            defer { filePrompt = nil }
            guard model.selectedID == thread.id, !Safety.screenLocked else { return }
            switch result {
            case .success(let files):
                if add(files), let filePrompt, model.draft.isEmpty {
                    model.chooseMode(fileMode)
                    model.draft = filePrompt
                    composerFocused = true
                }
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError { model.error = error.localizedDescription }
            }
            if model.error != nil {
                composerFocused = true
            }
        }
        .dropDestination(for: URL.self) { files, _ in
            add(files)
        } isTargeted: { targeted in
            isDropTarget = targeted
        }
        .overlay {
            if isDropTarget {
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(WorkspacePalette.tint, style: StrokeStyle(lineWidth: 2, dash: [7, 4]))
                    .padding(7)
                    .allowsHitTesting(false)
            }
        }
        .quickLookPreview($expandedPreview)
        .sheet(item: $editingReply) { message in
            WorkspaceReplyEditor(model: model, threadID: thread.id, message: message, folder: thread.folder)
        }
        .sheet(item: $reading) { message in
            WorkspaceReaderView(model: model, message: message, agent: thread.name)
        }
        .sheet(item: $styling) { snapshot in
            WorkspaceReplyStyleView(model: model, original: snapshot)
        }
        .sheet(item: $branching) { branch in
            WorkspaceBranchView(model: model, review: branch)
        }
        .sheet(item: $review) { snapshot in
            WorkspaceReviewView(model: model, original: snapshot.thread, provider: snapshot.provider, modelID: snapshot.modelID)
        }
        .sheet(item: $savedCopy) { draft in SavedNoteEditor(store: model.saved, draft: draft) }
        .sheet(item: $notes) { review in WorkspaceNotesView(model: model, review: review) }
        .alert("Clear messages with \(thread.name)?", isPresented: Binding(
            get: { clearing != nil }, set: { if !$0 { clearing = nil } }
        ), presenting: clearing) { last in
            Button("Clear messages", role: .destructive) {
                if !model.clearMessages(thread.id, through: last) {
                    model.error = "The conversation changed or couldn’t be saved. Your messages are still here."
                } else {
                    selectedMatch = nil
                    preview = nil
                    query = ""
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This removes messages, local edit versions and pending note suggestions from this chat. Saved notes, drafts, documents, schedules, task records and logs stay on your Mac.")
        }
        .onAppear {
            if query.isEmpty && thread.messages.isEmpty && !thread.archived && thread.question == nil {
                composerFocused = true
            }
        }
        .onDisappear { voice.cancelDraft(for: thread.id) }
        .onChange(of: thread.id) { oldID, _ in voice.cancelDraft(for: oldID) }
        .onChange(of: thread.question) { if thread.question != nil { voice.cancelDraft(for: thread.id) } }
        .onChange(of: thread.archived) { if thread.archived { voice.cancelDraft(for: thread.id) } }
    }

    private var header: some View {
        HStack(spacing: 11) {
            WorkspaceAvatar(name: thread.name, size: 35)
            VStack(alignment: .leading, spacing: 4) {
                Text(thread.name).font(.system(size: 17, weight: .semibold)).lineLimit(1)
                if thread.archived {
                    Label("Archived", systemImage: "archivebox").font(.caption).foregroundStyle(.secondary)
                } else if thread.busy {
                    Label(thread.question == nil ? "Working" : "Waiting for you",
                          systemImage: thread.question == nil ? "circle.dotted" : "exclamationmark.circle")
                        .font(.caption)
                        .foregroundStyle(thread.question == nil ? Color.secondary : .orange)
                } else if thread.replyStyle != nil {
                    Button { styling = thread } label: {
                        Text(thread.style.label).lineLimit(1).font(.caption).foregroundStyle(WorkspacePalette.tint)
                    }.buttonStyle(.plain).help("Reply preferences").accessibilityLabel("Reply preferences, " + thread.style.label)
                }
            }
            Spacer(minLength: 8)
            if !thread.archived {
                Button { notes = WorkspaceNoteReview(thread: thread) } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "note.text")
                        if let count = thread.proposedNotes?.count, count > 0 {
                            Text(String(count)).font(.caption.bold()).foregroundStyle(WorkspacePalette.tint)
                        }
                    }.frame(minWidth: 22, minHeight: 24)
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .accessibilityLabel("Agent notes").help("Review this agent’s notes")
            }
            if let requests = thread.savedRequests, !requests.isEmpty {
                Menu {
                    ForEach(requests, id: \.self) { request in
                        Menu(String(request.prefix(60))) {
                            Button("Move to composer") {
                                if model.takeRequest(request, from: thread.id) { composerFocused = true }
                            }
                            .disabled(!thread.draft.isEmpty || !thread.attachments.isEmpty || thread.busy || thread.archived || voice.draftOwner != nil)
                            Button("Copy") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(request, forType: .string)
                            }
                            Button("Discard", role: .destructive) {
                                model.takeRequest(request, from: thread.id, discard: true)
                            }
                        }
                    }
                } label: {
                    Label("Drafts (\(requests.count))", systemImage: "tray.full")
                }
                .fixedSize()
                .help("Saved requests from the command bar")
            }
            Menu {
                Button("Edit agent…", action: edit)
                Button("Reply preferences…") { styling = thread }.disabled(thread.archived)
                Button("Schedule a task…") {
                    (NSApp.delegate as? AppDelegate)?.scheduleForAgent(thread.id, request: thread.draft)
                }
                .disabled(thread.archived)
                Button(thread.pinned ? "Unpin chat" : "Pin chat") { model.togglePin(thread.id) }
                Button(thread.archived ? "Unarchive chat" : "Archive chat") { model.toggleArchive(thread.id) }
                Divider()
                if let last = thread.messages.last(where: { !$0.failed && !$0.text.isEmpty }) {
                    Button("Branch into new chat…") {
                        branching = WorkspaceModel.Branch(thread: thread, through: last.id)
                    }.disabled(voice.draftOwner != nil)
                }
                Button("Save transcript…", action: saveTranscript)
                    .disabled(thread.messages.isEmpty)
                Button("Open agent folder") { NSWorkspace.shared.open(thread.folder) }
                Divider()
                Button("Clear messages…", role: .destructive) { clearing = thread.messages.last?.id }
                    .disabled(thread.messages.isEmpty || thread.busy)
            } label: {
                Image(systemName: "ellipsis.circle").font(.system(size: 17))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Chat options")
            .accessibilityLabel("Chat options")
        }
        .padding(.horizontal, 24)
        .frame(height: 65)
    }

    private func saveTranscript() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "Clinqy conversation.txt"
        panel.message = "Save messages and attachment names. Drafts, agent settings and attached files are excluded."
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        do { try thread.transcript().write(to: destination, atomically: true, encoding: .utf8) }
        catch { model.error = error.localizedDescription }
    }

    private func searchBar(_ matches: [UUID]) -> some View {
        let index = selectedMatch.flatMap { matches.firstIndex(of: $0) } ?? max(0, matches.count - 1)
        return HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            Text(verbatim: query).lineLimit(1)
            Spacer(minLength: 4)
            Text(matches.isEmpty ? "No matching messages" : "\(index + 1) of \(matches.count)")
                .monospacedDigit().foregroundStyle(.secondary)
            if matches.count > 1 {
                Button { selectedMatch = matches[(index + matches.count - 1) % matches.count] } label: {
                    Image(systemName: "chevron.up")
                }
                .keyboardShortcut("g", modifiers: [.command, .shift]).accessibilityLabel("Previous result")
                Button { selectedMatch = matches[(index + 1) % matches.count] } label: {
                    Image(systemName: "chevron.down")
                }
                .keyboardShortcut("g", modifiers: [.command]).accessibilityLabel("Next result")
            }
            Button("Done") { query = "" }
        }
        .font(.callout)
        .padding(.horizontal, 22)
        .frame(height: 36)
        .background(WorkspacePalette.tint.opacity(0.06))
    }

    @ViewBuilder private var conversation: some View {
        let matches = thread.matches(query)
        if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { searchBar(matches) }
        GeometryReader { geometry in
            ScrollViewReader { reader in
                ScrollView {
                    if thread.messages.isEmpty && !thread.busy {
                        WorkspaceWelcomeView(thread: thread, compact: geometry.size.height < 335 || geometry.size.width < 470) { mode, prompt, attach in
                            guard model.selectedID == thread.id, model.draft.isEmpty, model.selected?.busy == false, !thread.archived, voice.draftOwner == nil, !Safety.screenLocked else { return }
                            if attach && model.attachments.isEmpty {
                                fileMode = mode
                                filePrompt = prompt
                                choosingFiles = true
                            } else {
                                model.chooseMode(mode, inBackground: mode == .act ? true : nil)
                                model.draft = prompt
                                composerFocused = true
                            }
                        }
                        .frame(maxWidth: 680)
                        .frame(maxWidth: .infinity, minHeight: max(0, geometry.size.height))
                    } else {
                        LazyVStack(alignment: .leading, spacing: 22) {
                            ForEach(thread.messages) { message in
                                WorkspaceMessageRow(message: message, agentName: thread.speakerLabel, compact: geometry.size.height < 370 || geometry.size.width < 470, edit: { editingReply = message }, read: { reading = message },
                                                    reuse: thread.busy || thread.archived ? nil : reuseSource) { preview = $0 }
                                    .background {
                                        if selectedMatch == message.id {
                                            RoundedRectangle(cornerRadius: 10)
                                                .fill(WorkspacePalette.tint.opacity(0.09))
                                                .overlay(RoundedRectangle(cornerRadius: 10).stroke(WorkspacePalette.tint.opacity(0.55)))
                                                .padding(-8)
                                        }
                                    }
                                    .id(message.id)
                                    .contextMenu {
                                        if !message.text.isEmpty {
                                            Button("Copy message") {
                                                NSPasteboard.general.clearContents()
                                                NSPasteboard.general.setString(message.text, forType: .string)
                                            }
                                            if !message.isUser, message.visual == nil {
                                                Button("Open in Reader…") { reading = message }
                                            }
                                            if !message.isUser, !thread.archived {
                                                Button("Reply preferences…") { styling = thread }
                                            }
                                            Button("Edit a copy…") { editingReply = message }
                                            if message.isUser, let mode = message.responseMode, message.taskID != nil,
                                               !thread.archived, !message.text.contains("[redacted]") {
                                                Button("Schedule this request…") {
                                                    (NSApp.delegate as? AppDelegate)?.scheduleForAgent(thread.id, request: message.text,
                                                        sourceReply: ScheduledReply(rawValue: mode.rawValue), fromConversation: true)
                                                }
                                            }
                                            if !message.failed {
                                                Button(message.isUser ? "Edit in new chat…" : "Branch from here…") {
                                                    branching = WorkspaceModel.Branch(thread: thread, through: message.id)
                                                }.disabled(voice.draftOwner != nil)
                                            }
                                            Button("Save for later…") {
                                                savedCopy = SavedDraft(text: message.text, origin: .chat)
                                            }
                                            Button("Review as agent note…") {
                                                notes = WorkspaceNoteReview(thread: thread, excerpt: message.text)
                                            }.disabled(thread.archived || message.text.count > 6000)
                                            Button(message.isUser ? "Reuse request" : "Quote in reply") {
                                                let quoted = WorkspaceInput.quoted(message.text)
                                                model.draft = message.isUser ? message.text : quoted + "\n\n"
                                                composerFocused = true
                                            }
                                            .disabled(!model.draft.isEmpty || thread.archived || thread.busy || voice.draftOwner != nil)
                                        }
                                    }
                            }
                            if let last = thread.messages.last, last.failed && !last.isUser && !thread.archived && !thread.busy {
                                recovery(for: last)
                            }
                            let suggestions = thread.suggestions
                            if !suggestions.isEmpty {
                                LazyVGrid(columns: [GridItem(.adaptive(minimum: 155, maximum: 235), spacing: 8)],
                                          alignment: .leading, spacing: 8) {
                                    ForEach(suggestions) { suggestion in
                                        Button {
                                            guard !Safety.screenLocked, model.selectedID == thread.id, voice.draftOwner == nil,
                                                  model.selected?.messages.last?.id == thread.messages.last?.id,
                                                  model.selected?.suggestions.contains(where: { $0.title == suggestion.title && $0.prompt == suggestion.prompt }) == true else { return }
                                            model.draft = suggestion.prompt
                                            composerFocused = true
                                        } label: {
                                            Label(suggestion.title, systemImage: "arrow.turn.down.right")
                                                .font(.caption.weight(.medium)).lineLimit(2).frame(maxWidth: .infinity)
                                        }
                                        .buttonStyle(.bordered)
                                        .disabled(voice.draftOwner != nil)
                                        .help(suggestion.prompt)
                                        .accessibilityHint("Fills the composer for editing.")
                                    }
                                }
                            }
                            if thread.busy {
                                if let question = thread.question {
                                    WorkspaceQuestionCard(question: question, options: thread.options, sensitive: thread.sensitive) {
                                        guard !Safety.screenLocked, let active = model.thread(thread.id),
                                              active.activeTask == thread.activeTask, active.question == question,
                                              active.options == thread.options, active.sensitive == thread.sensitive else { return }
                                        model.answer(thread.id, text: $0)
                                    }
                                    .id(question)
                                } else if !thread.partialReply.isEmpty {
                                    VStack(alignment: .leading, spacing: 9) {
                                        HStack {
                                            WorkspaceAvatar(name: thread.speakerLabel, size: 24)
                                            Text(thread.speakerLabel).font(.subheadline.weight(.semibold))
                                            ProgressView().controlSize(.mini)
                                        }
                                        Text(verbatim: thread.partialReply)
                                            .font(.system(size: 14)).lineSpacing(3)
                                            .fixedSize(horizontal: false, vertical: true)
                                            .textSelection(.enabled)
                                    }
                                } else {
                                    if let active = thread.activeTask, (thread.messages.last?.responseMode ?? .act) == .act {
                                        WorkspaceLiveTaskView(task: active, name: thread.speakerLabel, status: thread.status)
                                    } else {
                                        WorkspaceProgressView(name: thread.speakerLabel, status: thread.status)
                                    }
                                }
                            }
                            Color.clear.frame(height: 1).id("latest")
                        }
                        .background {
                            GeometryReader { content in
                                Color.clear.preference(key: WorkspaceBottom.self, value: content.frame(in: .named(thread.id)).maxY)
                            }
                        }
                        .frame(maxWidth: 710)
                        .padding(.horizontal, geometry.size.width < 470 ? 16 : 27)
                        .padding(.top, 23)
                        .frame(maxWidth: .infinity)
                    }
                }
                .coordinateSpace(name: thread.id)
                .defaultScrollAnchor(thread.messages.isEmpty ? .top : .bottom)
                .onPreferenceChange(WorkspaceBottom.self) { bottom in
                    let near = bottom <= geometry.size.height + 70
                    if near != followLatest { followLatest = near }
                }
                .overlay(alignment: .bottom) {
                    if !followLatest && query.isEmpty && !thread.messages.isEmpty {
                        Button {
                            followLatest = true
                            reader.scrollTo("latest", anchor: .bottom)
                        } label: {
                            Label(thread.question == nil ? "Latest" : "Waiting for you", systemImage: thread.question == nil ? "arrow.down" : "questionmark.bubble")
                                .font(.callout.weight(.medium)).padding(.horizontal, 12).padding(.vertical, 7)
                                .background(.regularMaterial, in: Capsule()).shadow(color: .black.opacity(0.1), radius: 4)
                        }.buttonStyle(.plain).padding(.bottom, 10)
                    }
                }
                .onChange(of: followLatest) {
                    if followLatest && query.isEmpty { reader.scrollTo("latest", anchor: .bottom) }
                }
                .onChange(of: thread.partialReply.utf8.count) {
                    if followLatest && query.isEmpty { reader.scrollTo("latest", anchor: .bottom) }
                }
                .onChange(of: query, initial: true) { selectedMatch = matches.last }
                .onChange(of: selectedMatch) {
                    if let selectedMatch { reader.scrollTo(selectedMatch, anchor: .center) }
                    else { reader.scrollTo("latest", anchor: .bottom) }
                }
                .onChange(of: thread.messages.last?.id) {
                    if query.isEmpty {
                        if followLatest { reader.scrollTo("latest", anchor: .bottom) }
                    } else if selectedMatch == nil { selectedMatch = matches.last }
                }
                .onChange(of: thread.question) {
                    if thread.question != nil && followLatest && query.isEmpty { reader.scrollTo("latest", anchor: .bottom) }
                }
            }
        }
    }

    @ViewBuilder private func recovery(for message: WorkspaceMessage) -> some View {
        if let source = thread.recoverableTextRequest {
            Button {
                guard model.selectedID == thread.id, model.selected?.recoverableTextRequest == source,
                      !Safety.screenLocked, voice.draftOwner == nil, let mode = source.responseMode else { return }
                model.chooseMode(mode)
                model.draft = source.text
                if !source.files.isEmpty { model.error = "Reattach any files you want to include before sending." }
                composerFocused = true
            } label: { Label("Edit original request", systemImage: "arrow.uturn.backward") }
                .disabled(voice.draftOwner != nil)
                .help("Restore the request text for editing. You choose when to send.")
        } else if (message.responseMode ?? .act) == .act, message.taskID != nil {
            Button(action: model.openTasks) {
                Label("Check task progress before retrying", systemImage: "checklist")
            }.buttonStyle(.link).font(.callout)
        }
    }

    private func composer(compact: Bool) -> some View {
        let ready = model.canSend && voice.draftOwner == nil && model.selectedID == thread.id
        return VStack(alignment: .leading, spacing: compact ? 8 : 10) {
            if let error = model.error {
                HStack(spacing: 8) {
                    Label(error, systemImage: "exclamationmark.circle").font(.caption).lineLimit(3).help(error).textSelection(.enabled)
                    Spacer(minLength: 0)
                    Button {
                        model.error = nil
                    } label: {
                        Image(systemName: "xmark").font(.caption)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss error")
                }
                .padding(9)
                .foregroundStyle(Color.orange)
                .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
            }

            if !model.attachments.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(model.attachments, id: \.self) { url in
                            HStack(spacing: 6) {
                                Button { preview = url } label: {
                                    Label(url.lastPathComponent, systemImage: "doc")
                                        .lineLimit(1)
                                }
                                .buttonStyle(.plain)
                                Button {
                                    model.attachments.removeAll { $0 == url }
                                } label: {
                                    Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).frame(width: 18, height: 18).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Remove \(url.lastPathComponent)")
                            }
                            .font(.caption)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }
                .scrollIndicators(.hidden)
            }

            HStack(spacing: 6) {
                Label(thread.composerExplanation, systemImage: thread.mode == .act ? "macwindow" : "bubble.left")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if thread.mode == .draw && !thread.busy && !thread.archived {
                    Spacer(minLength: 0)
                    Button("Try a cube") { demo = true }.buttonStyle(.link).font(.caption).fixedSize()
                        .help("Open a local example without sending a request")
                        .sheet(isPresented: $demo) { VisualSheet(visual: .cube) }
                }
            }
            if !thread.busy && !thread.archived {
                HStack {
                    Text(Brain.sessionConflict(thread.id, isolated: thread.mode != .act)
                         ?? (Brain.ownsSession(thread.id) ? "Continue session" : "Start session on send"))
                    if Brain.ownsSession(thread.id) {
                        Button("End session") {
                            model.endSession(thread.id)
                        }.buttonStyle(.link)
                        .help("Close the model session. Chat history stays available. Use a new chat for a blank context.")
                    }
                }.font(.caption).foregroundStyle(.secondary)
            }
            if voice.draftOwner == thread.id {
                HStack(spacing: 8) {
                    Image(systemName: "waveform").foregroundStyle(WorkspacePalette.tint)
                    Text(voice.starting ? "Opening microphone…" : voice.isTranscribing ? "Finishing…" :
                         voice.transcript.isEmpty ? "Listening…" : voice.transcript)
                        .font(.callout).lineLimit(3)
                    Spacer()
                    Button("Discard") { voice.cancelDraft(for: thread.id) }
                        .buttonStyle(.borderless)
                }
                .padding(9)
                .background(WorkspacePalette.tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }
            TextField(composerPlaceholder, text: Binding(
                get: { model.thread(thread.id)?.draft ?? "" },
                set: { if model.selectedID == thread.id && !Safety.screenLocked { model.draft = $0 } }
            ), axis: .vertical)
                .font(.system(size: 14))
                .lineLimit(2...(compact ? 4 : 6))
                .textFieldStyle(.plain)
                .focused($composerFocused)
                .accessibilityLabel("Message to " + thread.name + ", " + thread.composerModeName)
                .accessibilityHint("Press Command Return to send. Press Return to start a new line.")
                .disabled(thread.archived || thread.question != nil)

            HStack(spacing: compact ? 6 : 8) {
                WorkspaceIconButton(symbol: "paperclip", label: "Attach files") { filePrompt = nil; choosingFiles = true }
                    .disabled(thread.archived || thread.busy)
                modePicker
                    .disabled(thread.archived || thread.busy)
                if thread.mode != .act && !thread.busy && !thread.archived {
                    Button {
                        guard let current = model.selected, current.id == thread.id, current.mode != .act,
                              !current.busy, !Safety.screenLocked else { return }
                        review = ReviewTarget(current)
                    } label: {
                        Label("Preview", systemImage: "doc.text.magnifyingglass").font(.callout)
                    }
                    .buttonStyle(.plain).foregroundStyle(WorkspacePalette.tint)
                    .disabled(!model.canSend || voice.busy)
                    .keyboardShortcut(.return, modifiers: [.command, .shift])
                    .accessibilityLabel("Preview request and context")
                    .help("Choose which context to include (⇧⌘Return)")
                }
                Spacer(minLength: 0)
                if !thread.archived && thread.question == nil {
                    dictationButton
                }
                if thread.busy {
                    Button {
                        model.stop(thread.id)
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                    }
                    .buttonStyle(.bordered)
                    .help("Stop this task")
                }
                Button {
                    guard model.selectedID == thread.id, voice.draftOwner == nil, !Safety.screenLocked,
                          model.selected?.activeTask == thread.activeTask else { return }
                    model.send()
                    if model.error == nil && model.draft.isEmpty {
                        followLatest = true
                        query = ""
                    }
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 14, weight: .bold))
                        .frame(width: 30, height: 29)
                }
                .buttonStyle(.plain)
                .foregroundStyle(ready ? .white : Color.secondary)
                .background(ready ? WorkspacePalette.button : WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
                .disabled(!ready)
                .keyboardShortcut(.return, modifiers: [.command])
                .accessibilityLabel(thread.busy && thread.mode == .act ? "Update running task" : "Send message")
                .help("Send message (⌘Return)")
            }
        }
        .padding(13)
        .background(WorkspacePalette.canvas.opacity(0.67), in: RoundedRectangle(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(isDropTarget || composerFocused ? WorkspacePalette.tint.opacity(0.65) : WorkspacePalette.line)
        }
        .frame(maxWidth: 710)
        .padding(.horizontal, compact ? 12 : 24)
        .padding(.top, compact ? 7 : 13)
        .padding(.bottom, compact ? 12 : 20)
        .frame(maxWidth: .infinity)
    }

    private var dictationButton: some View {
        let recording = voice.draftOwner == thread.id
        return WorkspaceIconButton(symbol: recording ? "checkmark" : "mic", label: recording ? "Finish dictation" : "Dictate a draft") {
            if recording {
                voice.stop()
                return
            }
            guard !Safety.screenLocked, !voice.busy else { return }
            ReplySpeaker.shared.stop()
            let owner = thread.id
            voice.dictateDraft(for: owner) { text in
                guard model.selectedID == owner, model.selected?.archived == false, !Safety.screenLocked else { return }
                guard !text.isEmpty else {
                    model.error = voice.error ?? "I couldn’t hear any words. Try again."
                    return
                }
                let existing = model.draft
                model.draft = existing + (existing.isEmpty || existing.last?.isWhitespace == true ? "" : " ") + text
                composerFocused = true
            }
        }
        .disabled(recording ? !voice.isListening : voice.busy)
    }

    private var modePicker: some View {
        let name = thread.composerModeName
        let icon = thread.mode == .act ? (thread.background ? "rectangle.on.rectangle" : "macwindow") :
            (thread.mode == .ask ? "text.bubble" : thread.mode == .draw ? "cube" : "pencil.line")
        return Menu {
            Section("Without Mac actions") {
                Button { model.chooseMode(.ask) } label: {
                    Label("Ask", systemImage: thread.mode == .ask ? "checkmark" : "text.bubble")
                }
                Button { model.chooseMode(.draft) } label: {
                    Label("Draft", systemImage: thread.mode == .draft ? "checkmark" : "pencil.line")
                }
                Button { model.chooseMode(.draw) } label: {
                    Label("Draw", systemImage: thread.mode == .draw ? "checkmark" : "cube")
                }
            }
            Section("Take action") {
                Button { model.chooseMode(.act, inBackground: true) } label: {
                    Label("Background", systemImage: thread.mode == .act && thread.background ? "checkmark" : "rectangle.on.rectangle")
                }
                Button { model.chooseMode(.act, inBackground: false) } label: {
                    Label("Foreground", systemImage: thread.mode == .act && !thread.background ? "checkmark" : "macwindow")
                }
            }
        } label: {
            Label(name, systemImage: icon).font(.caption.weight(.semibold))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.visible)
        .fixedSize()
        .padding(.horizontal, 7)
        .frame(height: 29)
        .background(WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityLabel("Response mode, " + name)
        .accessibilityHint(thread.composerExplanation)
        .help("Choose how Clinqy responds")
    }

    private var composerPlaceholder: String {
        if thread.archived { return "Archived chat" }
        if thread.question != nil { return "Reply above to continue…" }
        if thread.mode != .act {
            if thread.busy { return "Prepare your next message…" }
            if thread.mode == .draw { return "What should I draw or explain?" }
            return thread.mode == .ask ? "Ask a question…" : "What should I write?"
        }
        return thread.busy ? "Send a follow-up…" : "Message \(thread.name)…"
    }

    @discardableResult
    private func add(_ urls: [URL]) -> Bool {
        guard model.selectedID == thread.id, model.selected?.archived == false, model.selected?.busy == false else { return false }
        let valid = urls.map(\.standardizedFileURL).filter { url in
            url.isFileURL && (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }
        if valid.count != urls.count {
            model.error = "Choose files that are available on this Mac."
        }
        let existing = model.attachments
        let additions = valid.filter { !existing.contains($0) }
        if !additions.isEmpty {
            model.attachments = existing + additions
        }
        return !valid.isEmpty
    }

    private func reuseSource(_ file: URL) {
        guard model.selectedID == thread.id, let current = model.selected else { return }
        guard current.mode != .act || (current.draft.isEmpty && current.attachments.isEmpty) else {
            model.error = "Choose Ask or Draft before adding this document to your current request."
            return
        }
        if add([file]) {
            if current.mode == .act { model.chooseMode(.ask) }
            composerFocused = true
        }
    }
}

private struct WorkspaceFilePreview: NSViewRepresentable {
    let file: URL
    func makeNSView(context: Context) -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: .normal)!
        view.autostarts = false
        view.previewItem = file as NSURL
        return view
    }
    func updateNSView(_ view: QLPreviewView, context: Context) {}
    static func dismantleNSView(_ view: QLPreviewView, coordinator: ()) { view.close() }
}

private struct WorkspaceWelcomeView: View {
    let thread: WorkspaceThread
    let compact: Bool
    let start: (WorkspaceReplyMode, String, Bool) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var resting = true
    @State private var examples = false

    private var title: String {
        if thread.archived { return "This chat is archived" }
        if thread.speakerLabel == "Clinqy" || thread.name == "New chat" { return "What can I help with?" }
        return "Work with \(thread.name)"
    }

    var body: some View {
        VStack(spacing: compact ? 7 : 12) {
            WorkspaceAvatar(name: thread.name, size: compact ? 44 : 74)
                .rotationEffect(.degrees(resting ? 0 : -9))
                .offset(y: resting ? 0 : -4)
                .onHover { hovering in
                    guard !reduceMotion else { return }
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.62)) { resting = !hovering }
                }
            Text(title).font(.system(size: compact ? 20 : 26, weight: .semibold)).multilineTextAlignment(.center)
                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            if thread.archived {
                Text("Unarchive this chat from the menu above to write a message.").font(.callout).foregroundStyle(.secondary)
            } else if !thread.draft.isEmpty {
                Text("Your draft is ready to edit. Press ⌘Return to send.").font(.callout).foregroundStyle(.secondary)
            } else {
                Text("Choose an example to edit, or type your own request.")
                    .font(.system(size: 13)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: compact ? 154 : 190, maximum: 245), spacing: 10)], spacing: 10) {
                    if thread.mode == .draw {
                        starter("Explore in 3D", "Rotate a structure", "cube", .draw, "Show a triangular pyramid in 3D and explain its vertices.")
                        starter("Compare values", "Draw a chart", "chart.bar", .draw, "Compare these values in a chart: ")
                        starter("Explain a process", "Walk through the steps", "arrow.triangle.branch", .draw, "Break this down into steps: ")
                        starter("From a file", "Choose a document", "doc.text", .draw, "Make a visual explanation of the main ideas in this document.", attach: true)
                    } else {
                        starter("Ask a question", "Get an explanation in chat", "text.bubble", .ask, "What’s the difference between a goal and a habit? Give me an example.")
                        starter("Draft a reply", "Write something to review", "pencil.line", .draft, "Draft a short reply thanking a teammate for their feedback.")
                        starter("Summarize a file", "Choose a document", "doc.text", .ask, "Summarize the attached file and list the key takeaways.", attach: true)
                        starter("Run a task", "Work in the background", "rectangle.on.rectangle", .act, "Find three beginner-friendly guides to learning Swift and compare them.")
                    }
                }
                .padding(.top, compact ? 0 : 8).frame(maxWidth: 504)
                Button { examples = true } label: {
                    Label("Try local examples", systemImage: "cube")
                        .font(.callout.weight(.medium))
                }.buttonStyle(.link)
                    .sheet(isPresented: $examples) {
                        WorkspaceExamples { mode, prompt in start(mode, prompt, false) }
                    }
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
    }

    private func starter(_ title: String, _ subtitle: String, _ symbol: String, _ mode: WorkspaceReplyMode, _ text: String, attach: Bool = false) -> some View {
        Button { start(mode, text, attach) } label: {
            HStack(spacing: 10) {
                Image(systemName: symbol).font(.system(size: 16, weight: .medium))
                    .foregroundStyle(WorkspacePalette.tint).frame(width: 23)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: 12.5, weight: .semibold)).lineLimit(2)
                    if !compact { Text(subtitle).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(2) }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12).frame(maxWidth: .infinity, minHeight: compact ? 44 : 61, alignment: .leading)
            .background(WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 11))
            .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(WorkspacePalette.line))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(subtitle)
        .accessibilityLabel(title + ", " + (mode == .act ? "Background" : mode.rawValue))
        .accessibilityHint(attach ? "Choose a file and edit the draft before sending." : "Fills the composer without sending.")
    }
}

private struct WorkspaceBottom: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

private struct WorkspaceMessageRow: View {
    let message: WorkspaceMessage
    let agentName: String
    let compact: Bool
    var edit: () -> Void
    var read: () -> Void
    var reuse: ((URL) -> Void)?
    var preview: (URL) -> Void
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if message.isUser {
                HStack {
                    Spacer(minLength: 0)
                    VStack(alignment: .trailing, spacing: 7) {
                        if !message.text.isEmpty {
                            Text(message.text)
                                .font(.system(size: 14))
                                .textSelection(.enabled)
                                .padding(.vertical, 10)
                                .padding(.horizontal, 13)
                                .background(WorkspacePalette.tint.opacity(0.105), in: RoundedRectangle(cornerRadius: 14))
                        }
                        ForEach(message.files, id: \.self) { file in
                            Button { preview(file) } label: {
                                Label(file.lastPathComponent, systemImage: "paperclip").lineLimit(1)
                            }
                            .buttonStyle(.bordered)
                            .font(.caption)
                        }
                    }
                }
            } else {
                HStack(spacing: 8) {
                    WorkspaceAvatar(name: agentName, size: 24)
                    Text(agentName).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                    Text(message.date, format: .dateTime.hour().minute()).font(.caption).foregroundStyle(.secondary)
                    if let mode = message.responseMode, mode != .act {
                        Text(mode.rawValue).font(.caption).foregroundStyle(.secondary)
                    }
                    if !message.text.isEmpty {
                        SpeakReplyButton(source: message.id.uuidString, text: message.text).foregroundStyle(.secondary)
                        if message.visual == nil, !compact || message.text.count > 700 {
                            Button(action: read) {
                                Image(systemName: "book").font(.system(size: 12)).frame(width: 21, height: 21)
                            }
                            .buttonStyle(.plain).foregroundStyle(.secondary)
                            .help("Open in Reader").accessibilityLabel("Open in Reader")
                        }
                        Button(action: edit) {
                            HStack(spacing: 1) {
                                Image(systemName: "square.and.pencil").font(.system(size: 12)).frame(width: 21, height: 21)
                                if let count = message.versions?.count { Text(String(count)).font(.caption) }
                            }
                        }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .help("Edit a copy or review local versions").accessibilityLabel("Edit a copy or review local versions")
                        Button {
                            let pasteboard = NSPasteboard.general
                            pasteboard.clearContents()
                            copied = pasteboard.setString(message.text, forType: .string)
                        } label: {
                            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 12)).frame(width: 21, height: 21).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .help(copied ? "Copied" : "Copy reply").accessibilityLabel(copied ? "Copied" : "Copy reply")
                        .task(id: copied) {
                            if copied {
                                try? await Task.sleep(for: .seconds(1.5))
                                copied = false
                            }
                        }
                    }
                    if let taskID = message.taskID, (message.responseMode ?? .act) == .act {
                        TaskDisclosureButton(taskID: taskID)
                    }
                    if message.failed {
                        Image(systemName: "exclamationmark.circle.fill")
                            .foregroundStyle(.orange)
                            .accessibilityLabel("Task did not complete")
                    }
                }
                if !message.text.isEmpty {
                    WorkspaceReplyView(message.text)
                }
                if let visual = message.visual { WorkspaceVisualView(visual: visual, compact: compact) }
                if let sources = message.sources, !sources.isEmpty {
                    WorkspaceSourceList(sources: sources, answer: message.text, preview: preview, reuse: reuse)
                }
                if !message.files.isEmpty {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 165), spacing: 9)], alignment: .leading, spacing: 9) {
                        ForEach(message.files, id: \.self) { file in
                            WorkspaceDocumentTile(file: file) { preview(file) }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

}

private struct WorkspaceDocumentTile: View {
    let file: URL
    var open: () -> Void
    @State private var thumbnail: NSImage?
    @State private var snippet: String?
    private static let textExtensions: Set<String> = ["txt", "md", "markdown", "csv", "tsv", "json", "log"]

    var body: some View {
        Button(action: open) {
            VStack(spacing: 0) {
                ZStack {
                    WorkspacePalette.fill
                    if let snippet, !snippet.isEmpty {
                        Text(snippet)
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(6)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                            .padding(9)
                    } else if let thumbnail {
                        Image(nsImage: thumbnail)
                            .resizable()
                            .scaledToFit()
                            .padding(5)
                    } else {
                        Image(systemName: "doc")
                            .font(.system(size: 22, weight: .light))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(height: 70)
                HStack(spacing: 6) {
                    Text(file.lastPathComponent).lineLimit(1)
                    Spacer(minLength: 0)
                    Image(systemName: "arrow.up.right")
                        .foregroundStyle(.secondary)
                }
                .font(.caption)
                .padding(8)
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8).strokeBorder(WorkspacePalette.line)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Preview \(file.lastPathComponent)")
        .contextMenu {
            Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
        }
        .task(id: file) {
            guard file.isFileURL else { return }
            let contentType = try? file.resourceValues(forKeys: [.contentTypeKey]).contentType
            if contentType?.conforms(to: .text) == true || Self.textExtensions.contains(file.pathExtension.lowercased()) {
                snippet = await Task.detached(priority: .utility) {
                    guard let handle = try? FileHandle(forReadingFrom: file) else { return nil as String? }
                    defer { try? handle.close() }
                    guard let data = try? handle.read(upToCount: 1_024) else { return nil }
                    return String(decoding: data, as: UTF8.self)
                }.value
            }
            guard snippet?.isEmpty != false else { return }
            let request = QLThumbnailGenerator.Request(fileAt: file, size: CGSize(width: 230, height: 96), scale: 2,
                                                       representationTypes: [.thumbnail, .lowQualityThumbnail])
            thumbnail = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).nsImage
        }
    }
}

private struct WorkspaceProgressView: View {
    let name: String
    let status: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 10) {
            if reduceMotion {
                Image(systemName: "circle.dotted").foregroundStyle(WorkspacePalette.tint)
            } else {
                ProgressView().controlSize(.small)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text("\(name) is working").font(.subheadline.weight(.semibold))
                if !status.isEmpty {
                    Text(status).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct WorkspaceQuestionCard: View {
    let question: String
    let options: [String]
    let sensitive: Bool
    var answer: (String) -> Void

    @State private var reply = ""
    private var canReply: Bool { !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(options.isEmpty ? "Waiting for your answer" : "Waiting for your decision",
                  systemImage: "exclamationmark.bubble")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.orange)
            Text(question).font(.system(size: 13)).textSelection(.enabled).accessibilityAddTraits(.isHeader)
            if options.isEmpty || sensitive {
                HStack {
                    if sensitive {
                        SecureField("Enter on this Mac", text: $reply)
                            .accessibilityLabel("Private answer")
                            .textFieldStyle(.roundedBorder)
                            .onSubmit(submit)
                    } else {
                        TextField("Your answer", text: $reply)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit(submit)
                    }
                    Button("Reply", action: submit)
                        .buttonStyle(.borderedProminent)
                        .disabled(!canReply)
                }
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 105), spacing: 6)], alignment: .leading, spacing: 6) {
                    ForEach(options.indices, id: \.self) { index in
                        Button { answer(options[index]) } label: {
                            Text(options[index]).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.085), in: RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Color.orange.opacity(0.24)) }
    }

    private func submit() {
        guard canReply else { return }
        let response = reply
        reply = ""
        answer(response)
    }
}
