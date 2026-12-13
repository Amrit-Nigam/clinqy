import SwiftUI

/// A local snapshot. Avoid duplicating a workspace task in the task list and its own chat.
struct WorkspaceDay {
    let waiting: [WorkspaceThread]
    let working: [WorkspaceThread]
    let unread: [WorkspaceThread]
    let drafts: [WorkspaceThread]
    let review: [TaskStore.Record]
    let running: [TaskStore.Record]
    let finished: [TaskStore.Record]
    let upcoming: [Scheduler.Item]
    let suggestions: [WorkspaceRoutine]
    var decisions: Int { waiting.count + review.count }
    var live: Int { working.count + running.count }

    @MainActor init(threads: [WorkspaceThread], records: [TaskStore.Record], schedules: [Scheduler.Item],
                    now: Date, routines: Bool, dismissed: Set<String>) {
        let active = threads.filter { !$0.archived }.sorted { $0.updatedAt > $1.updatedAt }
        waiting = active.filter { $0.question != nil }
        working = active.filter { $0.busy && $0.question == nil }
        unread = active.filter { !$0.busy && $0.unread }
        drafts = active.filter { !$0.busy && !$0.unread && (!$0.draft.isEmpty || !$0.attachments.isEmpty || $0.savedRequests?.isEmpty == false) }
        let represented = Set(active.compactMap(\.activeTask))
        let open = records.filter { !$0.state.terminal && !represented.contains($0.id) && $0.parentID == nil }
            .sorted { $0.updatedAt > $1.updatedAt }
        func needsReview(_ record: TaskStore.Record) -> Bool {
            record.requiresReview || record.state == .waiting || record.state == .needsAttention
        }
        review = open.filter(needsReview)
        running = open.filter { !needsReview($0) }
        let calendar = Calendar.current
        finished = records.filter {
            $0.parentID == nil && $0.state.terminal && $0.state != .cancelled &&
                calendar.isDate($0.updatedAt, inSameDayAs: now)
        }.sorted { $0.updatedAt > $1.updatedAt }
        let nextDay = calendar.date(byAdding: .day, value: 1, to: now) ?? now
        upcoming = schedules.filter { !$0.isPaused && $0.next <= nextDay }.sorted { $0.next < $1.next }
        if routines {
            let automated = Set(records.filter { $0.dispatchKey?.hasPrefix("schedule") == true }.map(\.id))
            suggestions = active.flatMap { WorkspaceRoutine.suggestions(in: $0, excluding: automated, now: now) }
                .filter { routine in
                    !dismissed.contains(routine.id.uuidString) &&
                    !schedules.contains { $0.workspaceID == routine.owner && $0.request == routine.prompt }
                }.sorted { $0.last > $1.last }
        } else { suggestions = [] }
    }
}

struct WorkspaceToday: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var controller: WorkspaceController
    @ObservedObject private var store = TaskStore.shared
    @State private var schedules: [Scheduler.Item] = []
    @AppStorage("clinqy.today.suggestRoutines") private var routines = false
    @AppStorage("clinqy.today.dismissed") private var dismissed = ""

    var body: some View {
        TimelineView(.everyMinute) { context in
            let day = WorkspaceDay(threads: model.threads, records: store.records, schedules: schedules,
                                   now: context.date, routines: routines,
                                   dismissed: Set(dismissed.split(separator: ",").map(String.init)))
            TodayContent(model: model, controller: controller, day: day, now: context.date,
                         routines: $routines, issue: store.storageError ?? Scheduler.storageError) { id in
                dismissed = (dismissed.split(separator: ",").suffix(49).map(String.init) + [id.uuidString]).joined(separator: ",")
            }
        }
        .onAppear { schedules = Scheduler.all }
        .onReceive(NotificationCenter.default.publisher(for: Scheduler.didChange)) { _ in schedules = Scheduler.all }
    }
}

struct TodayContent: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var controller: WorkspaceController
    let day: WorkspaceDay
    let now: Date
    @Binding var routines: Bool
    let issue: String?
    var dismissSuggestion: (UUID) -> Void
    @State private var detail: TaskStore.Record?
    @State private var showAll = false
    @State private var planningDay = false

    private var summary: String {
        var text: [String] = []
        if day.decisions > 0 { text.append(day.decisions == 1 ? "1 needs your input" : "\(day.decisions) need your input") }
        if day.live > 0 { text.append("\(day.live) in progress") }
        if !day.unread.isEmpty { text.append(day.unread.count == 1 ? "1 new reply" : "\(day.unread.count) chats with new replies") }
        if text.isEmpty { return "No replies waiting for you." }
        return text.joined(separator: "   ·   ")
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("Today").font(.title2.weight(.semibold))
                Spacer()
                SavedLink(controller: controller, store: model.saved)
                Text(now, format: .dateTime.weekday(.abbreviated).month(.abbreviated).day())
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                Menu {
                    Toggle("Suggest routines from repeated text requests", isOn: $routines)
                    Divider()
                    Button("Tasks & Recovery", action: model.openTasks)
                    Button("New schedule…") { controller.showSchedules(draft: ScheduleDraft()) }
                } label: { Image(systemName: "ellipsis.circle").font(.title3) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("Today options")
            }
            .padding(.horizontal, 24).frame(height: 65)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    HStack(spacing: 11) {
                        Image(systemName: day.decisions > 0 ? "hand.raised.fill" :
                            day.live > 0 ? "waveform" : day.unread.isEmpty ? "checkmark.circle.fill" : "bubble.left.fill")
                            .font(.title2).foregroundStyle(day.decisions > 0 ? Color.orange : WorkspacePalette.tint)
                        Text(summary).font(.system(size: 15, weight: .medium))
                        Spacer(minLength: 0)
                        Button { planningDay = true } label: {
                            Label("Plan my day…", systemImage: "list.bullet.clipboard")
                        }
                        .fixedSize()
                        .help("Make a checklist from selected reminders, drafts, brief ideas and schedules")
                    }
                    if let issue { Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                    if day.decisions > 0 {
                        group("Needs your input") {
                            ForEach(day.waiting) { chat($0, caption: "Reply in chat", icon: "hand.raised.fill") }
                            ForEach(day.review) { task($0) }
                        }
                    }
                    if !day.unread.isEmpty {
                        group("New replies") {
                            ForEach(day.unread) { thread in
                                let excerpt = thread.messages.last(where: { !$0.isUser })?.text ?? "Open conversation"
                                chat(thread, caption: String(WorkspaceMarkup.inertPreview(String(excerpt.prefix(480))).characters), icon: "circle.fill")
                            }
                        }
                    }
                    if day.live > 0 {
                        group("In progress") {
                            ForEach(day.working) { chat($0, caption: $0.status, icon: "waveform") }
                            ForEach(day.running) { task($0) }
                        }
                    }
                    SavedFollowUps(controller: controller, store: model.saved, now: now)
                    DailyBriefView(center: .shared, model: model, controller: controller)
                    if !day.upcoming.isEmpty {
                        group("Next 24 hours") {
                            ForEach(day.upcoming) { item in
                                row(item.request, caption: scheduleCaption(item), icon: "calendar", tint: WorkspacePalette.tint) {
                                    controller.showSchedules(draft: ScheduleDraft(original: item))
                                }
                            }
                        }
                    }
                    if !day.drafts.isEmpty {
                        group("Continue writing") {
                            ForEach(day.drafts) { thread in
                                chat(thread, caption: thread.draft.isEmpty ?
                                     (thread.attachments.first?.lastPathComponent ?? "Saved requests") : Secrets.mask(thread.draft), icon: "pencil")
                            }
                        }
                    }
                    if let idea = day.suggestions.first {
                        group("Suggested routine") {
                            VStack(alignment: .leading, spacing: 9) {
                                Text(idea.prompt).fontWeight(.medium).lineLimit(3)
                                Text("You asked \(model.thread(idea.owner)?.name ?? "this chat") on \(idea.dayCount) different days. Review a text-only schedule for this request.")
                                    .font(.callout).foregroundStyle(.secondary)
                                HStack {
                                    Button("Review schedule…") { schedule(idea) }.buttonStyle(.borderedProminent)
                                    Button("Dismiss") { dismissSuggestion(idea.id) }
                                }
                            }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    if !day.finished.isEmpty {
                        group("Task results") {
                            ForEach(day.finished.prefix(showAll ? day.finished.count : 4)) { task($0) }
                            if day.finished.count > 4 {
                                Button(showAll ? "Show less" : "Show all \(day.finished.count)") { showAll.toggle() }
                                    .buttonStyle(.link).padding(12)
                            }
                        }
                    }
                    if day.live == 0 && day.decisions == 0 && day.unread.isEmpty && day.upcoming.isEmpty && day.drafts.isEmpty {
                        starters
                    }
                    if !routines {
                        Toggle("Suggest routines from repeated Ask and Draft requests", isOn: $routines)
                            .font(.callout).foregroundStyle(.secondary)
                            .help("Clinqy checks recent messages locally. You review and save each schedule yourself.")
                    }
                }
                .frame(maxWidth: 660, alignment: .leading)
                .padding(25).frame(maxWidth: .infinity)
            }
        }
        .sheet(isPresented: $planningDay) {
            WorkspaceDayPlanView(controller: controller, model: model, day: day, center: .shared, now: now)
        }
        .sheet(item: $detail) { item in WorkspaceTaskDetail(taskID: item.id) }
    }

    private var starters: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("What would you like to do?").font(.title3.weight(.semibold))
            Text("Pending decisions, new replies and upcoming schedules appear here.").foregroundStyle(.secondary)
            HStack {
                Button("Ask a question") {
                    if model.create(name: "New chat", instructions: "", memory: "", mode: .ask) { controller.show() }
                }.buttonStyle(.borderedProminent)
                Button("New schedule…") { controller.showSchedules(draft: ScheduleDraft()) }
                Button("Guide me") { GuideController.shared.show() }
            }
            if let error = model.error { Text(error).foregroundStyle(.orange) }
        }
        .padding(18).frame(maxWidth: .infinity, alignment: .leading)
        .background(WorkspacePalette.tint.opacity(0.065), in: RoundedRectangle(cornerRadius: 12))
    }

    private func scheduleCaption(_ item: Scheduler.Item) -> String {
        let time = item.next <= now ? "Due now" : item.next.formatted(date: Calendar.current.isDate(item.next, inSameDayAs: now) ? .omitted : .abbreviated, time: .shortened)
        let owner = item.workspaceID.flatMap { model.thread($0)?.name } ?? "Clinqy"
        return [time, owner, item.reply?.rawValue ?? "Background"].joined(separator: "  ·  ")
    }

    private func schedule(_ idea: WorkspaceRoutine) {
        let calendar = Calendar.current
        let hour = calendar.component(.hour, from: idea.last)
        guard let next = calendar.nextDate(after: Date(), matching: DateComponents(hour: hour, minute: 0),
                                           matchingPolicy: .nextTime), model.thread(idea.owner)?.archived == false,
              let mode = ScheduledReply(rawValue: idea.mode.rawValue) else { return }
        let item = Scheduler.Item(request: idea.prompt, next: next, rule: .daily, workspaceID: idea.owner,
                                  reply: mode, missedRunPolicy: .skipAfterTwoHours)
        controller.showSchedules(draft: ScheduleDraft(example: item))
    }

    private func group<Rows: View>(_ title: String, @ViewBuilder rows: () -> Rows) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title).font(.headline)
            VStack(alignment: .leading, spacing: 1) { rows() }
                .background(WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 12))
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func chat(_ thread: WorkspaceThread, caption: String, icon: String) -> some View {
        row(thread.name, caption: thread.sensitive ? "Private input needed" : caption, icon: icon,
            tint: thread.question == nil ? WorkspacePalette.tint : .orange) {
            guard model.thread(thread.id)?.archived == false else { return }
            model.select(thread.id)
            controller.destination = .chats
        }
    }

    private func task(_ item: TaskStore.Record) -> some View {
        let label = item.source == .telegram ? "Telegram task · " + item.shortID : item.request
        let caption = item.requiresReview ? "Review before starting" : item.state.label
        let attention = item.requiresReview || [.waiting, .needsAttention, .interrupted, .failed].contains(item.state)
        return row(label, caption: caption + "  ·  " + item.updatedAt.formatted(date: .omitted, time: .shortened),
            icon: attention ? "exclamationmark.circle" : item.state == .succeeded ? "checkmark.circle" : "clock",
            tint: attention ? .orange : item.state == .succeeded ? .green : WorkspacePalette.tint) { detail = item }
    }

    private func row(_ title: String, caption: String, icon: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.system(size: icon == "circle.fill" ? 8 : 15))
                    .foregroundStyle(tint).frame(width: 20)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: title).font(.system(size: 13, weight: .medium)).lineLimit(1)
                    Text(verbatim: caption).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: 6)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14).padding(.vertical, 12).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

private struct SavedLink: View {
    let controller: WorkspaceController
    @ObservedObject var store: WorkspaceSaved

    var body: some View {
        Button { controller.showSaved() } label: {
            Label(store.openCount == 0 ? "Saved" : "Saved (\(store.openCount))", systemImage: "bookmark")
                .lineLimit(1)
        }.help("Open saved notes (⌘3)")
    }
}

private struct SavedFollowUps: View {
    let controller: WorkspaceController
    @ObservedObject var store: WorkspaceSaved
    let now: Date
    @State private var expanded = false
    @State private var issue: String?

    var body: some View {
        let deadline = Calendar.current.dateInterval(of: .day, for: now)?.end.addingTimeInterval(-0.001) ?? now
        let notes = store.due(through: deadline)
        if !notes.isEmpty || issue != nil {
            VStack(alignment: .leading, spacing: 10) {
                Text("Saved reminders").font(.headline)
                if let issue { Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                ForEach(notes.prefix(expanded ? notes.count : 3)) { entry in
                    if let time = entry.reminder {
                        HStack(spacing: 11) {
                            Button {
                                issue = store.change(entry) { $0.done = true } ? nil : store.issue
                            } label: { Image(systemName: "circle").font(.title3) }
                            .buttonStyle(.plain).help("Mark done").accessibilityLabel("Mark done")
                            Button {
                                controller.showSaved(SavedDraft(text: entry.text, origin: entry.origin, original: entry))
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(verbatim: entry.text).lineLimit(2).multilineTextAlignment(.leading)
                                    Text(time, format: .dateTime.month(.abbreviated).day().hour().minute())
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(time <= now ? Color.orange : .secondary)
                                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                            Menu {
                                Button("In 15 minutes") { snooze(entry, 900) }
                                Button("In an hour") { snooze(entry, 3600) }
                                Button("Tomorrow at this time") {
                                    if let next = Calendar.current.date(byAdding: .day, value: 1, to: Date()) {
                                        issue = store.change(entry) { $0.reminder = next } ? nil : store.issue
                                    }
                                }
                            } label: { Image(systemName: "clock.arrow.circlepath") }
                            .menuStyle(.borderlessButton).fixedSize().help("Snooze").accessibilityLabel("Snooze")
                        }.padding(12).background(WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 10))
                    }
                }
                if notes.count > 3 {
                    Button(expanded ? "Show fewer" : "Show all \(notes.count) reminders") { expanded.toggle() }.buttonStyle(.link)
                }
            }
        }
    }

    private func snooze(_ entry: WorkspaceSaved.Entry, _ seconds: TimeInterval) {
        issue = store.change(entry) { $0.reminder = Date().addingTimeInterval(seconds) } ? nil : store.issue
    }
}
