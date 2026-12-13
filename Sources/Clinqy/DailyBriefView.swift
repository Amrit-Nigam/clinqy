import SwiftUI

struct DailyBriefView: View {
    @ObservedObject var center: DailyBriefCenter
    @ObservedObject var model: WorkspaceModel
    let controller: WorkspaceController
    @State private var configuring = false
    @State private var expanded = false
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Label("Daily brief", systemImage: "sun.horizon").font(.headline)
                Spacer()
                if center.settings.enabled {
                    if center.loading { ProgressView().controlSize(.mini) }
                    else {
                        Button { center.refresh() } label: { Image(systemName: "arrow.clockwise") }
                            .buttonStyle(.plain).foregroundStyle(.secondary)
                            .accessibilityLabel("Refresh daily brief")
                    }
                }
                Button(center.settings.enabled ? "Sources…" : "Set up…") { configuring = true }
            }
            if !center.settings.enabled {
                Text("Pick calendars and reminder lists for meeting prep, conflicts and priorities. Clinqy checks them locally when your Mac is unlocked.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                if let issue = center.issue ?? problem {
                    Label(issue, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
                } else if !center.ideas.isEmpty {
                    DailyIdeasView(ideas: center.ideas, expanded: $expanded, open: open, hide: center.hide)
                } else if !center.loading {
                    Text(center.updated == nil ? "Your brief starts at \(hourLabel(center.settings.hour))." :
                            center.hiddenCount > 0 ? "Nothing else needs attention in your brief." : "No upcoming meetings or due reminders in your selected sources.")
                        .foregroundStyle(.secondary).font(.callout)
                }
                HStack {
                    if let updated = center.updated {
                        Text("Checked \(updated.formatted(date: .omitted, time: .shortened)) · On this Mac")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if center.hiddenCount > 0 {
                        Button("Restore hidden (\(center.hiddenCount))") { center.restore() }.buttonStyle(.link).font(.caption)
                    }
                }
            }
        }
        .padding(16).background(WorkspacePalette.tint.opacity(0.055), in: RoundedRectangle(cornerRadius: 12))
        .sheet(isPresented: $configuring) { BriefSettingsView(center: center, draft: center.settings) }
    }

    private func open(_ idea: DailyBrief.Idea) {
        guard !Safety.screenLocked, center.ideas.contains(idea), idea.expires > Date() else {
            center.refresh()
            return
        }
        let mode: WorkspaceReplyMode = idea.kind == .conflict || idea.kind == .prepare ? .draft : .ask
        if model.create(name: "New chat", instructions: "", memory: "", mode: mode, starter: idea.prompt) {
            controller.show()
        } else { problem = model.error }
    }
}

struct DailyIdeasView: View {
    let ideas: [DailyBrief.Idea]
    @Binding var expanded: Bool
    let open: (DailyBrief.Idea) -> Void
    let hide: (DailyBrief.Idea, Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            ForEach(ideas.prefix(expanded ? ideas.count : 2)) { idea in
                Divider()
                HStack(alignment: .top, spacing: 11) {
                    Image(systemName: icon(idea.kind))
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(idea.kind == .conflict ? Color.orange : WorkspacePalette.tint)
                        .frame(width: 23, height: 20)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(idea.title).fontWeight(.semibold)
                        Text(verbatim: idea.detail).font(.callout).foregroundStyle(.secondary)
                            .lineLimit(3).fixedSize(horizontal: false, vertical: true)
                        Button { open(idea) } label: {
                            Label(idea.action + "…", systemImage: "square.and.pencil")
                        }.buttonStyle(.link).help("Open a new unsent text request for review")
                    }
                    Spacer(minLength: 6)
                    Menu {
                        if idea.expires.timeIntervalSinceNow > 3600 {
                            Button("Snooze for an hour") { hide(idea, true) }
                        }
                        Button("Hide for today") { hide(idea, false) }
                    } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("Snooze or hide")
                }
            }
            if ideas.count > 2 {
                Button(expanded ? "Show less" : "See all \(ideas.count) suggestions") { expanded.toggle() }
                    .buttonStyle(.link)
            }
            Text("Review each request before sending. Nothing is changed in Calendar or Reminders.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func icon(_ kind: DailyBrief.Idea.Kind) -> String {
        switch kind {
        case .conflict: return "calendar.badge.exclamationmark"
        case .priorities: return "checklist"
        case .prepare: return "calendar"
        case .focus: return "timer"
        }
    }
}

private func hourLabel(_ hour: Int) -> String {
    let date = Calendar.current.date(bySettingHour: hour, minute: 0, second: 0, of: Date()) ?? Date()
    return date.formatted(date: .omitted, time: .shortened)
}

private struct BriefSettingsView: View {
    @ObservedObject var center: DailyBriefCenter
    @State var draft: DailyBrief.Settings
    @Environment(\.dismiss) private var dismiss
    @State private var calendars: [DailyBriefCenter.Source]?
    @State private var lists: [DailyBriefCenter.Source]?
    @State private var issue: String?
    @State private var requesting = false
    @State private var request: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Label("Your daily brief", systemImage: "sun.horizon").font(.title2.weight(.semibold))
            Text("macOS asks for full access. The brief only reads selected sources on this Mac. It uses timed events today and incomplete reminders due today or in the previous seven days.")
                .fixedSize(horizontal: false, vertical: true).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    sources("Calendars", values: calendars, selection: $draft.calendars, reminders: false)
                    Divider()
                    sources("Reminder lists", values: lists, selection: $draft.lists, reminders: true)
                }.padding(13)
            }.frame(height: 218).background(WorkspacePalette.paper, in: RoundedRectangle(cornerRadius: 10))
            Picker("Show daily from", selection: $draft.hour) {
                ForEach(0..<24, id: \.self) { hour in Text(hourLabel(hour)).tag(hour) }
            }.fixedSize()
            Toggle("Show the number of suggestions in the notch", isOn: $draft.showAtNotch)
            if let issue { Text(issue).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            HStack {
                if center.settings.enabled {
                    Button("Turn off") { center.apply(.init()); dismiss() }
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save brief") { center.apply(draft); dismiss() }
                    .keyboardShortcut(.defaultAction).disabled(!draft.enabled || requesting)
            }
        }
        .padding(24).frame(width: 492)
        .onDisappear { request?.cancel() }
    }

    private func sources(_ label: String, values: [DailyBriefCenter.Source]?, selection: Binding<Set<String>>, reminders: Bool) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(label).font(.headline)
                Text("\(selection.wrappedValue.count) selected").font(.caption).foregroundStyle(.secondary)
                Spacer()
                if !selection.wrappedValue.isEmpty {
                    Button("Clear") { selection.wrappedValue.removeAll() }.buttonStyle(.link)
                }
                Button(values == nil ? "Choose…" : "Refresh") { load(reminders) }.disabled(requesting)
            }
            if let values {
                if values.isEmpty { Text("No sources available.").font(.callout).foregroundStyle(.secondary) }
                ForEach(values) { source in
                    Toggle(isOn: Binding(get: { selection.wrappedValue.contains(source.id) }, set: { on in
                        if on { selection.wrappedValue.insert(source.id) }
                        else { selection.wrappedValue.remove(source.id) }
                    })) {
                        HStack {
                            Text(source.name).lineLimit(1)
                            Spacer()
                            Text(source.account).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
            }
        }
    }

    private func load(_ reminders: Bool) {
        guard !requesting else { return }
        requesting = true
        issue = nil
        request = Task {
            defer { requesting = false }
            do {
                let values = try await center.choices(reminders: reminders)
                guard !Task.isCancelled, !Safety.screenLocked else { return }
                let available = Set(values.map(\.id))
                if reminders {
                    lists = values
                    draft.lists.formIntersection(available)
                } else {
                    calendars = values
                    draft.calendars.formIntersection(available)
                }
            } catch {
                if !Task.isCancelled { issue = error.localizedDescription }
            }
        }
    }
}
