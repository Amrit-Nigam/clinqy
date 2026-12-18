import AppKit
import SwiftUI

struct WorkspaceDayPlanView: View {
    let controller: WorkspaceController
    @ObservedObject private var model: WorkspaceModel
    private let day: WorkspaceDay
    @ObservedObject private var center: DailyBriefCenter
    @ObservedObject private var saved: WorkspaceSaved
    @State private var date: Date
    @State private var schedules: [Scheduler.Item]
    @State private var plan = WorkspaceDayPlan()
    @State private var status: String?
    @Environment(\.dismiss) private var dismiss

    private typealias Entry = WorkspaceDayPlan.Entry
    private typealias Source = WorkspaceDayPlan.Source

    init(controller: WorkspaceController, model: WorkspaceModel, day: WorkspaceDay, center: DailyBriefCenter, now: Date) {
        self.controller = controller
        self.day = day
        _model = ObservedObject(wrappedValue: model)
        _center = ObservedObject(wrappedValue: center)
        _saved = ObservedObject(wrappedValue: model.saved)
        _date = State(initialValue: now)
        _schedules = State(initialValue: day.upcoming)
    }

    var body: some View {
        TimelineView(.everyMinute) { _ in
            let available = choices(at: Date(), schedules: schedules)
            content(available)
                .onChange(of: available) { _, current in reconcile(current) }
        }
        .padding(22)
        .frame(width: 680, height: 540)
        .onAppear { schedules = Scheduler.all }
        .onReceive(NotificationCenter.default.publisher(for: Scheduler.didChange)) { _ in schedules = Scheduler.all }
    }

    private func content(_ available: [Entry]) -> some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack(alignment: .firstTextBaseline) {
                Label("Plan my day", systemImage: "list.bullet.clipboard")
                    .font(.title2.weight(.semibold))
                Spacer()
                Text(date, format: .dateTime.weekday(.wide).month(.abbreviated).day())
                    .font(.callout).foregroundStyle(.secondary)
            }
            Text("Choose what goes into your checklist. Copy it or open a new Ask draft to review before sending.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 0) {
                choicesPanel(available)
                    .frame(width: 302)
                Divider()
                planPanel
            }
            .background(WorkspacePalette.paper, in: RoundedRectangle(cornerRadius: 12))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(WorkspacePalette.line))
            if let status {
                Text(status).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Copy checklist") { export(openDraft: false) }.disabled(plan.entries.isEmpty)
                Button("Open Ask draft") { export(openDraft: true) }
                    .buttonStyle(.borderedProminent).tint(WorkspacePalette.button)
                    .disabled(plan.entries.isEmpty)
            }
        }
    }

    private func choicesPanel(_ available: [Entry]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            panelHeader("Add from Today")
            if available.isEmpty {
                emptyPanel("No items available", detail: "Current brief ideas, due reminders, upcoming schedules and local draft excerpts appear here.")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ForEach(Source.allCases, id: \.self) { source in
                            let entries = available.filter { $0.id.source == source }
                            if !entries.isEmpty { group(source, entries: entries) }
                        }
                    }
                    .padding(13)
                }
            }
        }
    }

    private var planPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            panelHeader("Your checklist", count: plan.entries.count)
            if plan.entries.isEmpty {
                emptyPanel("Choose your first item", detail: "Reorder or remove items here before copying or opening the draft.")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 9) {
                        ForEach(Array(plan.entries.enumerated()), id: \.element.id) { index, entry in
                            selectedRow(entry, first: index == 0, last: index == plan.entries.count - 1)
                        }
                    }
                    .padding(13)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func panelHeader(_ title: String, count: Int? = nil) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                if let count, count > 0 {
                    Text(count == WorkspaceDayPlan.selectionLimit ? "\(count) selected · Limit reached" : "\(count) selected")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(12)
            Divider()
        }
    }

    private func emptyPanel(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.callout.weight(.medium))
            Text(detail).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func group(_ source: Source, entries: [Entry]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(groupName(source)).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            ForEach(entries) { entry in
                let selected = plan.entries.contains(where: { $0.id == entry.id })
                Toggle(isOn: Binding(get: { selected }, set: { include in
                    if include { plan.include(entry) }
                    else { plan.remove(entry.id) }
                    status = nil
                })) {
                    entryText(entry, lineLimit: 2)
                }
                .toggleStyle(.checkbox)
                .disabled(!selected && plan.entries.count >= WorkspaceDayPlan.selectionLimit)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(selected ? WorkspacePalette.tint.opacity(0.11) : WorkspacePalette.fill,
                            in: RoundedRectangle(cornerRadius: 7))
            }
        }
    }

    private func selectedRow(_ entry: Entry, first: Bool, last: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text(entry.id.source.rawValue).font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Button { plan.move(entry.id, earlier: true); status = nil } label: { Image(systemName: "arrow.up") }
                    .disabled(first).help("Move earlier").accessibilityLabel("Move earlier")
                Button { plan.move(entry.id, earlier: false); status = nil } label: { Image(systemName: "arrow.down") }
                    .disabled(last).help("Move later").accessibilityLabel("Move later")
                Button { plan.remove(entry.id); status = nil } label: { Image(systemName: "xmark") }
                    .help("Remove from checklist").accessibilityLabel("Remove from checklist")
            }
            .buttonStyle(.borderless).foregroundStyle(.secondary)
            entryText(entry, lineLimit: nil)
        }
        .padding(9)
        .background(WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 7))
    }

    private func entryText(_ entry: Entry, lineLimit: Int?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: entry.title).font(.callout).lineLimit(lineLimit)
                .fixedSize(horizontal: false, vertical: true)
            if let detail = entry.detail {
                Text(verbatim: detail).font(.caption).foregroundStyle(.secondary).lineLimit(lineLimit)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func groupName(_ source: Source) -> String {
        switch source {
        case .brief: "Daily brief"
        case .reminder: "Saved reminders"
        case .schedule: "Next 24 hours"
        case .draft: "Local draft excerpts"
        }
    }

    private func choices(at now: Date, schedules: [Scheduler.Item]) -> [Entry] {
        let calendar = Calendar.current
        guard !Safety.screenLocked, calendar.isDate(date, inSameDayAs: now),
              let tomorrow = calendar.dateInterval(of: .day, for: now)?.end,
              let nextDay = calendar.date(byAdding: .day, value: 1, to: now) else { return [] }

        var result: [Entry] = []
        if center.settings.enabled, center.issue == nil, let updated = center.updated,
           calendar.isDate(updated, inSameDayAs: now), updated <= now, now.timeIntervalSince(updated) < 15 * 60 {
            result += center.ideas.filter { $0.expires > now }.compactMap {
                Entry(source: .brief, key: $0.id, title: $0.title, detail: $0.detail)
            }
        }
        if saved.available {
            result += saved.due(through: tomorrow.addingTimeInterval(-0.001)).prefix(8).compactMap { note in
                Entry(source: .reminder, key: note.id, title: note.text,
                      detail: note.reminder?.formatted(.dateTime.month(.abbreviated).day().hour().minute()))
            }
        }
        let upcoming = schedules.filter { schedule in
            guard !schedule.isPaused, schedule.next <= nextDay, schedule.end.map({ $0 >= now }) ?? true,
                  !schedule.isTooLate(at: now) else { return false }
            return schedule.workspaceID.map { model.thread($0)?.archived == false } ?? true
        }
        result += upcoming.prefix(8).compactMap { schedule in
            let mode = schedule.reply?.rawValue ?? "Background task"
            let owner = schedule.workspaceID.flatMap { model.thread($0)?.name } ?? "Clinqy"
            return Entry(source: .schedule, key: schedule.id.uuidString, title: schedule.request,
                         detail: [schedule.display(schedule.next), owner, mode].joined(separator: " · "))
        }
        let drafts = day.drafts.lazy.compactMap { draft -> Entry? in
            guard let thread = model.thread(draft.id), !thread.archived, !thread.busy, !thread.sensitive else { return nil }
            return Entry(source: .draft, key: draft.id.uuidString, title: thread.draft, detail: thread.name)
        }
        result += drafts.prefix(8)
        return result
    }

    private func reconcile(_ available: [Entry]) {
        if plan.discardUnavailable(in: available) {
            status = "Some selected items changed or expired. Review the updated checklist."
        }
    }

    private func export(openDraft: Bool) {
        let now = Date()
        guard !Safety.screenLocked else { status = "Unlock your Mac to use the checklist."; return }
        guard Calendar.current.isDate(date, inSameDayAs: now) else {
            status = "Open the planner again to make today’s checklist."
            return
        }
        let current = choices(at: now, schedules: Scheduler.all)
        guard !plan.discardUnavailable(in: current) else {
            status = "Some selected items changed or expired. Review the updated checklist."
            return
        }
        if openDraft {
            guard Voice.shared.draftOwner == nil else { status = "Finish dictating before opening a new chat."; return }
            guard let prompt = plan.askPrompt(for: date) else { status = "Check the selected items before opening a draft."; return }
            guard model.create(name: "New chat", instructions: "", memory: "", mode: .ask, starter: prompt) else {
                status = model.error ?? "Couldn’t open a new Ask draft."
                return
            }
            dismiss()
            controller.show()
        } else if let checklist = plan.checklist(for: date) {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            status = pasteboard.setString(checklist, forType: .string) ? "Checklist copied." : "Couldn’t copy the checklist."
        }
    }
}
