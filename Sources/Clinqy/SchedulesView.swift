import AppKit
import SwiftUI

struct ScheduleDraft: Identifiable {
    let id = UUID()
    var original: Scheduler.Item?
    var example: Scheduler.Item?
    var owner: UUID?
    var request = ""
    var sourceReply: ScheduledReply?
    var fromConversation = false
    var resumeWhenSaved = false
}

struct SchedulesView: View {
    @ObservedObject var model: WorkspaceModel
    @Binding var editor: ScheduleDraft?
    @State private var items: [Scheduler.Item] = []
    @State private var removing: Scheduler.Item?
    @State private var runningExtra: Scheduler.Item?
    @State private var problem: String?
    @State private var feedback: String?
    @State private var missedNotice: String?
    @ObservedObject private var tasks = TaskStore.shared
    @State private var showHistory = false

    private var history: [TaskStore.Record] {
        tasks.records.filter {
            $0.dispatchKey?.hasPrefix("schedule:") == true || $0.dispatchKey?.hasPrefix("schedule-now:") == true
        }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Schedules", systemImage: "calendar").font(.title2.weight(.semibold))
                Spacer()
                Button { editor = ScheduleDraft() } label: { Label("New schedule", systemImage: "plus") }
                    .buttonStyle(.borderedProminent).tint(WorkspacePalette.button)
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                    .help("Create a new schedule (⇧⌘N)")
            }
            .padding(.horizontal, 24).frame(height: 65)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Picker("View", selection: $showHistory) {
                        Text("Schedules").tag(false)
                        Text("Recent runs").tag(true)
                    }.pickerStyle(.segmented).labelsHidden()
                    if !showHistory {
                        Text("Schedules run while Clinqy is open. Choose a chat for text-only answers or drafts, or use a background task to work with apps.")
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    if let problem {
                        Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    } else if let feedback {
                        Label(feedback, systemImage: "checkmark.circle").foregroundStyle(.secondary)
                    }
                    if let missedNotice {
                        Label(missedNotice, systemImage: "clock.badge.exclamationmark")
                            .font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if showHistory {
                        recentRuns
                    } else if items.isEmpty && problem == nil {
                        empty
                    } else {
                        section("Upcoming", items.filter { !$0.isPaused })
                        section("Paused", items.filter(\.isPaused))
                    }
                }
                .frame(maxWidth: 690, alignment: .leading)
                .padding(24).frame(maxWidth: .infinity)
            }
        }
        .onAppear { reload() }
        .onChange(of: showHistory) { if showHistory { feedback = nil } }
        .onReceive(NotificationCenter.default.publisher(for: Scheduler.didChange)) { _ in reload() }
        .sheet(item: $editor) { draft in
            ScheduleEditor(model: model, draft: draft) { saved in
                showHistory = false
                feedback = saved.isPaused ? "Saved as a paused schedule." : "Saved. Next run " + saved.display(saved.next)
            }
        }
        .alert("Remove this schedule?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { item in
            Button("Remove", role: .destructive) {
                guard Scheduler.all.contains(item) else {
                    reload()
                    problem = Scheduler.storageError ?? "This schedule changed. Review it again before removing it."
                    return
                }
                if Scheduler.remove(item.id) { feedback = "Schedule removed. Existing tasks are unchanged." }
                else { problem = Scheduler.storageError ?? "Couldn’t remove this schedule." }
            }
            Button("Cancel", role: .cancel) {}
        } message: { item in Text("Future runs of “\(item.request.prefix(100))” will stop. Tasks already queued or running are separate.") }
        .confirmationDialog("Run an extra copy?", isPresented: Binding(
            get: { runningExtra != nil }, set: { if !$0 { runningExtra = nil } }
        ), presenting: runningExtra) { item in
            Button("Run extra copy") { runNow(item) }
        } message: { item in
            Text("An automatic run is due soon or was just queued. This adds one extra run of “\(item.request.prefix(100))”.")
        }
    }

    @ViewBuilder private var recentRuns: some View {
        if history.isEmpty {
            ContentUnavailableView("No tasks queued yet", systemImage: "clock",
                                   description: Text("Queued runs appear here with their status and result."))
        } else {
            ForEach(history.prefix(40)) { item in
                VStack(alignment: .leading, spacing: 9) {
                    HStack {
                        Image(systemName: item.taskStatusIcon).foregroundStyle(item.taskStatusColor)
                        Text(item.taskStatusTitle)
                            .fontWeight(.medium)
                        Text(item.scheduledReply?.rawValue ?? "Background").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Text(item.shortID).font(.caption.monospaced()).foregroundStyle(.secondary)
                        TaskDisclosureButton(taskID: item.id)
                    }
                    Text(item.request).lineLimit(2)
                    Text(item.state.terminal ? item.result ?? item.stage : item.stage).font(.callout).foregroundStyle(.secondary)
                        .lineLimit(4).textSelection(.enabled)
                    HStack {
                        Text(item.updatedAt, format: .dateTime.month(.abbreviated).day().hour().minute())
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        if let owner = item.workspaceID, let thread = model.thread(owner), !thread.archived {
                            Button("Open " + thread.name) {
                                model.select(owner)
                                (NSApp.delegate as? AppDelegate)?.showWorkspace()
                            }.lineLimit(1)
                        }
                    }
                }
                .padding(16).background(WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 12))
            }
        }
    }

    private func reload() {
        items = Scheduler.all.sorted { $0.next < $1.next }
        problem = Scheduler.storageError
        missedNotice = Scheduler.lastNotice
        feedback = nil
    }

    private var empty: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("Start with a routine").font(.headline)
            Text("Choose an example to edit. It runs only after you save it.")
                .font(.callout).foregroundStyle(.secondary)
            example("Morning briefing", icon: "sun.max", request: "Summarize today’s calendar and highlight the first meeting I need to prepare for. Keep the summary here.")
            example("Project check-in", icon: "list.bullet.clipboard", request: "Review my project notes and list the three most important open decisions. Don’t change the files.")
            example("Weekly recap", icon: "calendar", request: "Draft a weekly recap of progress, blockers and open questions. Leave it here for me to review.")
        }
        .padding(.top, 12)
    }

    private func example(_ title: String, icon: String, request: String) -> some View {
        Button {
            let phrase = icon == "calendar" ? "every Friday at 4pm" : icon == "sun.max" ? "every morning" : "every weekday at 9am"
            guard let (first, rule) = Scheduler.parse(phrase) else { return }
            editor = ScheduleDraft(example: Scheduler.Item(request: request, next: first, rule: rule, missedRunPolicy: .skipAfterTwoHours))
        } label: {
            HStack(spacing: 14) {
                Image(systemName: icon).font(.title2).foregroundStyle(WorkspacePalette.tint).frame(width: 30)
                VStack(alignment: .leading, spacing: 5) {
                    Text(title).fontWeight(.semibold)
                    Text(request).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }
            .padding(16).background(WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder private func section(_ title: String, _ records: [Scheduler.Item]) -> some View {
        if !records.isEmpty {
            Text(title).font(.headline)
            ForEach(records) { item in
                let owner = item.workspaceID.flatMap { model.thread($0) }
                let unavailable = item.workspaceID != nil && (owner == nil || owner?.archived == true)
                let name = owner?.name ?? (unavailable ? "Unavailable agent" : "Clinqy")
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        WorkspaceAvatar(name: name, size: 23)
                        Text(name).fontWeight(.medium).lineLimit(1)
                        Text(item.rule.label.capitalized).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button(item.isPaused ? "Resume" : "Pause") { setPaused(item) }
                            .disabled(item.isPaused && unavailable)
                        Menu {
                            Button("Edit…") { editor = ScheduleDraft(original: item) }
                            Button(item.hasNearbyOccurrence(at: Date()) ? "Run extra copy…" : "Run now") {
                                if item.hasNearbyOccurrence(at: Date()) { runningExtra = item }
                                else { runNow(item) }
                            }
                            .disabled(unavailable || item.isPaused)
                            Button("Duplicate…") { editor = ScheduleDraft(example: item) }
                            Divider()
                            Button("Remove…", role: .destructive) { removing = item }
                        } label: { Image(systemName: "ellipsis.circle").font(.title3) }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .accessibilityLabel("Schedule actions")
                    }
                    Text(item.request).lineLimit(4).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    Label(item.reply.map { $0.rawValue + (item.includeChatHistory == true ? " · Text only with recent messages" : " · Text only") } ?? "Background task",
                          systemImage: item.reply.map { $0 == .ask ? "text.bubble" : "pencil.line" } ?? "gearshape")
                        .font(.caption).foregroundStyle(.secondary)
                    if unavailable { Text("Restore this agent or choose another one before the next run.").foregroundStyle(.orange) }
                    if !item.isPaused {
                        Label(item.display(item.next), systemImage: "clock").font(.callout).foregroundStyle(WorkspacePalette.tint)
                    }
                    Text(item.policy.label + (item.end.map { " · Ends " + item.display($0) } ?? ""))
                        .font(.caption).foregroundStyle(.secondary)
                    if let last = item.lastRun {
                        Text("Last queued " + item.display(last)).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(16).background(WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 12))
            }
        }
    }

    private func setPaused(_ item: Scheduler.Item) {
        var update = item
        if item.isPaused {
            guard let resumed = item.resuming(at: Date()) else {
                editor = ScheduleDraft(original: item, resumeWhenSaved: true)
                return
            }
            update = resumed
        } else { update.paused = true }
        if !Scheduler.save(update, replacing: item) {
            reload()
            problem = Scheduler.storageError ?? "This schedule changed. Check its new time before trying again."
        } else {
            feedback = item.isPaused ? "Resumed. Next run " + update.display(update.next) : "Automatic runs paused."
        }
    }

    private func runNow(_ item: Scheduler.Item) {
        guard !Safety.screenLocked, let delegate = NSApp.delegate as? AppDelegate else {
            problem = "Unlock the Mac and try again."
            return
        }
        feedback = nil
        guard Scheduler.all.contains(item) else {
            reload()
            problem = Scheduler.storageError ?? "The schedule changed. Check Recent runs before adding another run."
            return
        }
        problem = delegate.runSchedule(item.id)
        if problem == nil { showHistory = true }
    }
}

private struct ScheduleEditor: View {
    @ObservedObject var model: WorkspaceModel
    let draft: ScheduleDraft
    let didSave: (Scheduler.Item) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var request: String
    @State private var owner: UUID?
    @State private var reply: ScheduledReply?
    @State private var history: Bool
    @State private var when: Date
    @State private var rule: Scheduler.Repeat
    @State private var policy: Scheduler.MissedRunPolicy
    @State private var zoneID: String
    @State private var ends: Bool
    @State private var end: Date
    @State private var phrase = ""
    @State private var problem: String?
    @State private var paused: Bool
    @FocusState private var requestFocused: Bool

    init(model: WorkspaceModel, draft: ScheduleDraft, didSave: @escaping (Scheduler.Item) -> Void) {
        self.model = model
        self.draft = draft
        self.didSave = didSave
        let original = draft.original ?? draft.example
        let start = original?.next ?? Calendar.current.date(bySetting: .second, value: 0, of: Date().addingTimeInterval(3600)) ?? Date().addingTimeInterval(3600)
        _request = State(initialValue: original?.request ?? draft.request)
        _owner = State(initialValue: original?.workspaceID ?? draft.owner)
        let initialMode = draft.owner.flatMap { model.thread($0)?.mode }
        let chatMode = initialMode.flatMap { ScheduledReply(rawValue: $0.rawValue) }
        let defaultReply = draft.fromConversation ? (draft.sourceReply ?? .ask) : (initialMode == .draw ? .ask : chatMode)
        _reply = State(initialValue: original == nil ? defaultReply : original?.reply)
        _history = State(initialValue: original?.includeChatHistory == true)
        _when = State(initialValue: start)
        _rule = State(initialValue: original?.rule ?? .none)
        _policy = State(initialValue: original?.policy ?? .skipAfterTwoHours)
        _zoneID = State(initialValue: original?.zone.identifier ?? TimeZone.current.identifier)
        _ends = State(initialValue: original?.end != nil)
        _end = State(initialValue: original?.end ?? start.addingTimeInterval(30 * 86400))
        _paused = State(initialValue: draft.original?.isPaused == true && !draft.resumeWhenSaved)
    }

    private var zone: TimeZone { TimeZone(identifier: zoneID) ?? .current }
    private var item: Scheduler.Item {
        var value = draft.original ?? draft.example ?? Scheduler.Item(request: "", next: when, rule: rule)
        if draft.original == nil {
            value.id = draft.id
            value.lastRun = nil
        }
        value.setTiming(when, rule: rule, zone: zone)
        value.request = request.trimmingCharacters(in: .whitespacesAndNewlines)
        value.workspaceID = owner
        value.missedRunPolicy = policy
        value.end = ends && rule != .none ? end : nil
        value.paused = paused
        value.reply = reply
        value.includeChatHistory = reply == nil ? nil : history
        return value
    }

    private var timingChanged: Bool {
        guard let original = draft.original else { return true }
        return when != original.next || rule != original.rule || zoneID != original.zone.identifier
    }

    private func proposedSchedule(at now: Date) -> Scheduler.Item? {
        let schedule = item
        if draft.original?.isPaused == true, !schedule.isPaused, !timingChanged {
            return schedule.resuming(at: now)
        }
        return schedule
    }

    private var pendingTime: Bool {
        !phrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var heading: String {
        if draft.resumeWhenSaved { return "Reschedule to resume" }
        return draft.original == nil ? "New schedule" : "Edit schedule"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(heading).font(.title2.weight(.semibold))
            ScrollView {
                fields
                    .padding(.vertical, 3)
                    .padding(.horizontal, 2)
            }
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            } else if pendingTime {
                Text("Apply or clear the typed time before saving.").font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                if request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text("Enter a request to continue.").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(draft.resumeWhenSaved && !paused ? "Save and resume" : "Save schedule", action: save)
                    .buttonStyle(.borderedProminent).tint(WorkspacePalette.button)
                    .keyboardShortcut(.return, modifiers: .command)
                    .help("Save schedule (⌘Return)")
                    .disabled(pendingTime || request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24).frame(width: 550, height: 598).environment(\.timeZone, zone)
        .onAppear { requestFocused = request.isEmpty }
        .onChange(of: item) { problem = nil }
        .onChange(of: phrase) { problem = nil }
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: 14) {
            TextField("What should Clinqy do?", text: $request, axis: .vertical).lineLimit(2...4)
                .textFieldStyle(.roundedBorder)
                .focused($requestFocused)
            if draft.fromConversation {
                Text("The schedule uses this request’s text. Add any details it needs from the conversation or attachments.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if draft.sourceReply == nil && reply == .ask {
                    Text("Scheduled text replies support Ask and Draft. This request starts in Ask.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Picker("Run with", selection: $owner) {
                Text("Clinqy · main assistant").tag(Optional<UUID>.none).disabled(reply != nil)
                ForEach(model.threads.filter { !$0.archived }) { thread in
                    Text(thread.name + " · chat").tag(Optional(thread.id))
                }
                if let owner, model.thread(owner)?.archived != false {
                    Text(model.thread(owner).map { $0.name + " · archived" } ?? "Unavailable agent")
                        .tag(Optional(owner)).disabled(true)
                }
            }
            .onChange(of: owner) { previous, current in
                history = false
                if draft.original == nil, previous == nil, current != nil, reply == nil { reply = .ask }
            }
            if owner != nil {
                Picker("Mode", selection: $reply) {
                    Text("Ask").tag(Optional(ScheduledReply.ask))
                    Text("Draft").tag(Optional(ScheduledReply.draft))
                    Text("Background task").tag(Optional<ScheduledReply>.none)
                }.pickerStyle(.segmented)
                Text("Each run uses the agent’s name, preferences and saved notes.")
                    .font(.caption).foregroundStyle(.secondary)
                if reply != nil {
                    Toggle("Include recent chat messages", isOn: $history)
                        .font(.callout)
                    Text("To use the main assistant, choose Background task first.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Divider()
            Text("Timing").font(.headline)
            HStack {
                TextField("Try “every Monday at 9am”", text: $phrase)
                    .textFieldStyle(.roundedBorder).onSubmit { interpret() }
                if pendingTime {
                    Button { phrase = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .accessibilityLabel("Clear typed time").help("Keep the current date and time")
                }
                Button("Apply time", action: interpret)
                    .disabled(!pendingTime)
            }
            DatePicker(draft.original == nil ? "First run" : "Next run", selection: $when,
                       displayedComponents: [.date, .hourAndMinute])
            Picker("Repeat", selection: $rule) {
                ForEach(Scheduler.Repeat.allCases, id: \.self) { option in Text(option.label.capitalized).tag(option) }
            }
            Picker("Time zone", selection: $zoneID) {
                ForEach(Array(Set(TimeZone.knownTimeZoneIdentifiers + [zoneID])).sorted(), id: \.self) { id in
                    Text(id.replacingOccurrences(of: "_", with: " ")).tag(id)
                }
            }
            if rule != .none {
                HStack {
                    Toggle("End after", isOn: $ends)
                    if ends { DatePicker("End date", selection: $end, displayedComponents: [.date, .hourAndMinute]).labelsHidden() }
                }
            }
            Picker("If missed", selection: $policy) {
                ForEach(Scheduler.MissedRunPolicy.allCases, id: \.self) { option in Text(option.label).tag(option) }
            }
            if draft.original != nil { Toggle("Paused", isOn: $paused) }
            TimelineView(.periodic(from: .now, by: 60)) { context in preview(at: context.date) }
        }
    }

    private func preview(at now: Date) -> some View {
        let schedule = proposedSchedule(at: now)
        return VStack(alignment: .leading, spacing: 6) {
            Text(paused ? "Paused" : rule == .none ? "Scheduled for" : "Next runs").font(.headline)
            if paused {
                Text(rule == .none ? "If the scheduled time passes, choose a new time to resume."
                     : "Resuming starts at the next future time.")
                    .font(.callout).foregroundStyle(.secondary)
            } else if let schedule {
                let dates = schedule.upcoming()
                if dates.isEmpty {
                    Text("The end time must include the first run.").font(.callout).foregroundStyle(.orange)
                } else if schedule.next <= now {
                    Text("Choose a future run time.").font(.callout).foregroundStyle(.orange)
                }
                ForEach(dates, id: \.self) { date in
                    Label(schedule.display(date), systemImage: "clock")
                        .font(.callout).foregroundStyle(date <= now ? Color.orange : Color.primary)
                }
                if let hour = schedule.localHour, let minute = schedule.localMinute, rule != .hourly, rule != .none,
                   schedule.calendar.component(.hour, from: schedule.next) != hour ||
                   schedule.calendar.component(.minute, from: schedule.next) != minute {
                    Text("The clock change shifts the next run. Later runs return to their usual time.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Text("Choose a new run time to resume.").font(.callout).foregroundStyle(.orange)
            }
            Text(reply == nil ? "Works with apps in the background. Review requests for permission in Clinqy." :
                 "Writes a text reply in the selected chat.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(13).background(WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 10))
    }

    private func interpret() {
        guard let result = Scheduler.parse(phrase, zone: zone) else {
            problem = "Try “in 20 minutes”, “tomorrow at 8” or “every weekday at 9am”."
            return
        }
        when = result.0
        rule = result.1
        phrase = ""
        problem = nil
    }

    private func save() {
        let now = Date()
        guard !pendingTime else {
            problem = "Apply or clear the typed time before saving."
            return
        }
        guard let schedule = proposedSchedule(at: now) else { problem = "Choose a new run time to resume."; return }
        guard schedule.next > now || (!timingChanged && schedule.isPaused) else {
            problem = "Choose a run time in the future."
            return
        }
        guard schedule.end.map({ $0 >= schedule.next }) ?? true else { problem = "The end time must include the first run."; return }
        guard schedule.request == Secrets.mask(schedule.request) else { problem = "Remove private credentials from this task."; return }
        if reply != nil && !WorkspaceTextReply.supported(by: Provider.current) {
            problem = "Choose a provider that supports text-only replies in Settings."
            return
        }
        if let owner, model.thread(owner)?.archived != false { problem = "Choose an active agent."; return }
        guard Scheduler.save(schedule, replacing: draft.original) else {
            problem = Scheduler.storageError ?? "This schedule changed. Close the editor and reopen the latest version."
            return
        }
        didSave(schedule)
        dismiss()
    }
}
