import AppKit
import SwiftUI

extension Telegram {
    func bindWorkspace(_ workspace: WorkspaceController) {
        saveAgentDraft = { [weak workspace] raw in
            guard let model = workspace?.model, let target = model.addressed(raw), !target.request.isEmpty else { return false }
            model.saveRequest(target.request, for: target.id)
            return !model.unsaved.contains(target.id) && model.thread(target.id)?.savedRequests?.contains(target.request) == true
        }
        openScheduleDraft = { [weak workspace] proposal in
            guard let workspace, workspace.scheduleDraft == nil else { return false }
            workspace.showSchedules(draft: ScheduleDraft(example: proposal))
            return true
        }
    }
}

struct RemoteTelegramView: View {
    @ObservedObject private var desk = RemoteFileDesk.shared
    @ObservedObject private var bot = Telegram.shared
    private var recipient: String? { bot.fileRecipient }
    private var chat: Int64? { bot.chatID }
    @State private var selected: URL?
    @State private var chooseFor: String?
    @State private var clear = false
    @State private var disconnect = false
    @State private var sample = ""
    @State private var matches: [RemoteDocuments.Candidate] = []
    @State private var localFeedback: String?
    @State private var searching = false
    @State private var searchID = UUID()
    @State private var showCommands = false
    @State private var reviewFailed = false

    private var connectionNote: String {
        switch bot.linkState {
        case .offline: return bot.configured ? "Bot offline. Check your connection and bot token." : "Connect a bot to request work from your phone."
        case .paused: return "Choose an access mode to reconnect."
        case .connecting: return "Connecting to Telegram…"
        case .retrying: return "Can’t reach the bot. Retrying automatically."
        case .online:
            if recipient == nil { return "Bot connected. Pair a private chat to continue." }
            if bot.access == .files, desk.grant?.recipient != recipient { return "Connected. Choose a Work folder below to start finding files." }
            return bot.access == .files ? "Connected for Work folder requests." : "Connected for tasks and files."
        }
    }

    private var connectionColor: Color {
        if bot.linkState == .retrying { return .orange }
        return bot.linkState == .online && recipient != nil ? .green : .secondary
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Telegram", systemImage: "paperplane").font(.title2.weight(.semibold))
                Spacer()
                if recipient != nil {
                    Label(bot.access.rawValue, systemImage: bot.access == .files ? "folder" : "checklist")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(WorkspacePalette.fill, in: Capsule())
                }
            }
            .padding(.horizontal, 24).frame(height: 65)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    HStack(spacing: 12) {
                        Circle().fill(connectionColor).frame(width: 8, height: 8)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(bot.access == .paused ? "Telegram paused" : recipient == nil ? "No private chat paired" : "Private chat · •••\(String((chat.map(String.init) ?? "").suffix(4)))").fontWeight(.medium)
                            Text(connectionNote).font(.callout).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if bot.access == .paused && (bot.configured || bot.chatID != nil) {
                            Button("Disconnect…", role: .destructive) { disconnect = true }
                        } else if bot.access != .paused {
                            Button(recipient == nil ? "Set up…" : "Manage…") { (NSApp.delegate as? AppDelegate)?.setUpTelegram() }
                        }
                    }
                    .padding(14).background(WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 12))
                    if let until = bot.pairingUntil {
                        HStack {
                            Label("Pairing code expires in", systemImage: "timer")
                            Text(timerInterval: min(Date.now, until)...until, countsDown: true).monospacedDigit()
                            Spacer()
                            Button("Revoke code") { bot.cancelPairing() }
                        }
                        .font(.callout)
                        .task(id: until) {
                            do { try await Task.sleep(for: .seconds(max(0, until.timeIntervalSinceNow))) } catch { return }
                            if bot.pairingUntil == until { bot.cancelPairing() }
                        }
                    }
                    if let issue = bot.setupIssue {
                        Label(issue, systemImage: "exclamationmark.circle").foregroundStyle(.orange).font(.callout)
                    }
                    access
                    if bot.access == .tasks, recipient != nil {
                        commands
                        Divider()
                        voice
                        Divider()
                        workspaceDrafts
                        Divider()
                        TelegramSharingView(bot: bot)
                    }
                    Divider()
                    folder
                    if let issue = desk.issue {
                        Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.callout)
                    }
                    if let grant = desk.grant, grant.recipient == recipient { localSearch(grant) }
                    Text("Choose a dedicated folder without sensitive documents. Telegram chats are cloud chats. Anyone with access to your paired account can request documents and approve uploads.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if !desk.receipts.isEmpty { activity }
                }
                .frame(maxWidth: 600, alignment: .leading)
                .padding(24).frame(maxWidth: .infinity)
            }
        }
        .onChange(of: recipient) { clearSearch(); sample = ""; showCommands = false }
        .onChange(of: desk.grant) { clearSearch(); sample = "" }
        .onChange(of: sample) { clearSearch() }
        .alert("Allow this folder as Work?", isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } }), presenting: selected) { url in
            Button("Allow folder") {
                guard let chooseFor, chooseFor == Telegram.shared.fileRecipient else { return }
                desk.choose(url, recipient: chooseFor)
            }
            Button("Cancel", role: .cancel) {}
        } message: { url in
            Text("\(url.path)\n\nYour paired chat can see matching filenames, sizes and dates, including up to three levels of subfolders. Each document upload requires Send once in Telegram.")
        }
        .alert("Disconnect Telegram?", isPresented: $disconnect) {
            Button("Disconnect", role: .destructive) { (NSApp.delegate as? AppDelegate)?.disconnectTelegram() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Remove the saved bot token and chat, revoke Work access and turn off voice notes. Telegram will stay paused. Existing Telegram messages and local receipts are kept.")
        }
        .alert("Clear transfer history?", isPresented: $clear) {
            Button("Clear history", role: .destructive) { desk.clearReceipts() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("This removes local receipts. Documents already accepted by Telegram stay in the chat.") }
    }

    private var commands: some View {
        DisclosureGroup(isExpanded: $showCommands) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Send these in your paired chat. Reply to a task card to control that task.")
                    .foregroundStyle(.secondary)
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                    command("/ask Summarize this", "Text reply only. Add a file with this caption.")
                    command("/status", "See active tasks and their IDs.")
                    command("/watch", "Get progress changes up to once a minute.")
                    command("/live", "Compact controls without automatic attachments.")
                    command("/watch off", "End progress notices.")
                    command("/live off", "Restore your normal sharing settings.")
                    command("/stop", "Stop the selected task.")
                }
                Text("To choose a task without replying, add its ID. For example, /watch ab12cd34.")
                    .foregroundStyle(.secondary).textSelection(.enabled)
            }
            .padding(.top, 10).font(.callout)
        } label: {
            Label("Commands for your chat", systemImage: "text.bubble").font(.headline)
        }
        .padding(14).background(WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 12))
    }

    private func command(_ example: String, _ detail: String) -> some View {
        GridRow {
            Text(verbatim: example).font(.caption.monospaced()).textSelection(.enabled)
            Text(detail).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var access: some View {
        VStack(alignment: .leading, spacing: 9) {
            Picker("Access", selection: Binding(get: { bot.access }, set: { bot.setAccess($0) })) {
                ForEach(Telegram.Access.allCases, id: \.self) { mode in Text(mode.rawValue).tag(mode) }
            }
            .pickerStyle(.segmented)
            Group {
                switch bot.access {
                case .paused:
                    Text("Remote access is off. Messages received during the pause will be skipped when you resume.")
                case .files:
                    Text("Only private Work searches and one-time document approvals are allowed. Mac control, screenshots and task updates are off.")
                case .tasks:
                    Text("Your phone can run tasks, request screenshots and approve actions. Only /file is restricted to Work. Other tasks can access apps and return files they produce.")
                }
            }
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text("Changing modes stops Telegram tasks and clears pending approvals. Uploads already underway may still arrive.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var workspaceDrafts: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(get: { bot.workspaceDrafts }, set: { bot.enableWorkspaceDrafts($0) })) {
                Label("Workspace drafts", systemImage: "square.and.pencil").font(.headline)
            }
            .toggleStyle(.switch)
            Text("Allow your paired chat to save agent drafts and propose schedules until you quit or change access. Both need review on this Mac before they run.")
                .foregroundStyle(.secondary)
            if bot.workspaceDrafts {
                Text(verbatim: "/agent Name: Prepare a project update\n/schedule tomorrow at 9am | Review my calendar")
                    .font(.caption.monospaced()).textSelection(.enabled)
                if let proposal = bot.scheduleProposal {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Proposed schedule · " + Scheduler.describe(proposal), systemImage: "calendar").fontWeight(.medium)
                        Text("Time zone · " + proposal.zone.identifier).font(.caption).foregroundStyle(.secondary)
                        Text(verbatim: proposal.request).lineLimit(5).textSelection(.enabled)
                        HStack {
                            Button("Review in Schedules…") { reviewFailed = !bot.reviewSchedule() }
                            Button("Discard", role: .destructive) { bot.discardSchedule() }
                        }
                        if reviewFailed {
                            Text("Unlock your Mac and close any open schedule editor to review this proposal.").foregroundStyle(.orange)
                        }
                    }
                    .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
                    .onChange(of: proposal.id) { reviewFailed = false }
                    .onDisappear { reviewFailed = false }
                }
            }
        }
        .font(.callout).fixedSize(horizontal: false, vertical: true)
    }

    private var voice: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(get: { bot.voiceNotes }, set: { bot.enableVoiceNotes($0) })) {
                Label("Voice notes", systemImage: "waveform").font(.headline)
            }
            .toggleStyle(.switch)
            Text("Send a voice note up to a minute long. Clinqy uses on-device recognition and returns the transcript to your private Telegram chat for review. Reply with a correction or choose Ask, Draft, Guide or a new background task.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if bot.voiceNotes, !TelegramVoiceNote.ready {
                Label("On-device speech isn’t available. Check Speech Recognition access and your Voice language on this Mac.", systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var folder: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Work folder", systemImage: "folder").font(.headline)
                Spacer()
                if desk.grant != nil {
                    Button("Revoke", role: .destructive) { desk.revoke() }
                }
                Button(desk.grant == nil ? "Choose folder…" : "Change…") {
                    let picker = NSOpenPanel()
                    picker.canChooseFiles = false
                    picker.canChooseDirectories = true
                    picker.allowsMultipleSelection = false
                    picker.prompt = "Choose Work"
                    chooseFor = Telegram.shared.fileRecipient
                    if picker.runModal() == .OK { selected = picker.url }
                }
                .disabled(recipient == nil || desk.sending)
            }
            if let grant = desk.grant {
                Text(grant.folder.path).font(.callout).textSelection(.enabled).foregroundStyle(.secondary)
                if bot.access != .paused && grant.recipient != recipient {
                    Text("Pairing changed. Choose a folder again to allow access.").foregroundStyle(.orange)
                }
            } else {
                Text("Let your paired chat find documents in one local folder while your Mac is awake, even with the screen locked.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            if desk.sending {
                Label("Uploading an approved document. Revoking access stops future requests.", systemImage: "arrow.up.circle")
            } else if let status = desk.status {
                HStack {
                    Text(status)
                    Spacer()
                    Button("Cancel request") { desk.cancel() }
                }
            }
            if let recipient, desk.grant?.recipient == recipient {
                Divider()
                Text("Try in your private chat").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                Text("/file latest project brief").font(.system(.body, design: .monospaced)).textSelection(.enabled)
                Text("Pick a match, check the filename and size, then tap Send once within two minutes.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if recipient == nil {
                Text(bot.access == .paused ? "Resume Telegram access to manage Work." : "Pair your private chat to choose a Work folder.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(16).background(WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 12))
    }

    private func localSearch(_ grant: RemoteDocuments.Grant) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Try a local search").font(.headline)
            Text("See what your phone could find. Nothing is sent.").font(.callout).foregroundStyle(.secondary)
            HStack {
                TextField("Name or type, e.g. pdf", text: $sample).textFieldStyle(.roundedBorder)
                    .onSubmit { search(grant) }
                Button(searching ? "Searching…" : "Preview") { search(grant) }
                    .disabled(searching || sample.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if let localFeedback { Text(localFeedback).font(.caption).foregroundStyle(.secondary) }
            ForEach(matches, id: \.components) { file in
                Label(file.detail, systemImage: "doc").font(.callout).textSelection(.enabled)
            }
            Text("PDF, text, Markdown, RTF, CSV, Word, Excel, PowerPoint, PNG and JPEG · 20 MB per file")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func clearSearch() {
        searchID = UUID()
        searching = false
        matches = []
        localFeedback = nil
    }

    private func search(_ grant: RemoteDocuments.Grant) {
        guard !searching, !sample.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let id = UUID()
        searchID = id
        let query = RemoteDocuments.query(sample) ?? sample
        searching = true
        matches = []
        localFeedback = nil
        Task {
            defer { if id == searchID { searching = false } }
            do {
                let results = try await Task.detached { try RemoteDocuments.search(query, grant: grant) }.value
                if id == searchID, desk.grant == grant, recipient == grant.recipient { matches = results }
            } catch {
                if id == searchID, desk.grant == grant, recipient == grant.recipient { localFeedback = error.localizedDescription }
            }
        }
    }

    private var activity: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            HStack {
                Text("Transfers").font(.headline)
                Spacer()
                Button("Clear…") { clear = true }.disabled(desk.sending)
            }
            Text("Last seven days, up to 20 recent attempts. A message number confirms Telegram accepted the upload.")
                .font(.callout).foregroundStyle(.secondary)
            ForEach(desk.receipts) { receipt in
                VStack(alignment: .leading, spacing: 4) {
                    Text(receipt.messageID.map { "Accepted · message #\($0)" } ?? (desk.sending && desk.receipts.first?.id == receipt.id ? "Sending…" : "Unconfirmed · check the chat before resending"))
                        .fontWeight(.medium)
                    Text("\(receipt.date.formatted()) · \(receipt.bytes) bytes").font(.caption).foregroundStyle(.secondary)
                    Text(receipt.digest).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                }
            }
        }
    }
}

private struct TelegramSharingView: View {
    @ObservedObject var bot: Telegram
    @State private var mirror = Telegram.mirrorsAllRuns
    @State private var screenshots = Telegram.automaticScreenshots
    @State private var documents = Telegram.taskDocuments
    @State private var confirm = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("What appears on your phone", systemImage: "iphone").font(.headline)
            Toggle("Show other Mac tasks in Telegram", isOn: $mirror)
            Text("Includes status, controls and results for command bar, scheduled and MCP tasks. Workspace conversations stay private.")
            Toggle("Return files created by Telegram tasks", isOn: $documents)
            Text("Allows up to five task files per result. Work folder approvals are separate. Images also require automatic screenshots.")
            Toggle("Include automatic screenshots", isOn: $screenshots)
            Text("Allows task previews, questions and results to include images. You can still ask for a screenshot or an image directly when this is off.")
            HStack {
                Spacer()
                Button("Reset") {
                    mirror = Telegram.mirrorsAllRuns
                    screenshots = Telegram.automaticScreenshots
                    documents = Telegram.taskDocuments
                }
                Button("Apply changes…") { confirm = true }
                    .buttonStyle(.borderedProminent).tint(WorkspacePalette.button)
            }
            .disabled(mirror == Telegram.mirrorsAllRuns && screenshots == Telegram.automaticScreenshots && documents == Telegram.taskDocuments)
        }
        .font(.callout)
        .toggleStyle(.switch)
        .alert("Update Telegram sharing?", isPresented: $confirm) {
            Button("Apply changes") {
                bot.updateSharing(mirror: mirror, screenshots: screenshots, documents: documents)
                mirror = Telegram.mirrorsAllRuns
                screenshots = Telegram.automaticScreenshots
                documents = Telegram.taskDocuments
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This stops active Telegram tasks and clears pending approvals. Existing messages stay in Telegram. Uploads already in progress may still arrive.")
        }
    }
}
