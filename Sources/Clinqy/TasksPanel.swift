import AppKit
import Combine
import SwiftUI

@MainActor
final class TasksPanel {
    static let shared = TasksPanel()
    private var window: NSWindow?
    func show() {
        if window == nil {
            let host = NSHostingController(rootView: TasksView(store: .shared, onDone: { [weak self] in
                self?.window?.performClose(nil)
            }))
            let panel = NSWindow(contentViewController: host)
            panel.title = "Tasks & Recovery"
            panel.contentMinSize = NSSize(width: 470, height: 380)
            panel.setContentSize(NSSize(width: 680, height: 600))
            panel.styleMask = [.titled, .closable, .resizable, .miniaturizable]
            panel.isReleasedWhenClosed = false
            window = panel
        }
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        if window?.isVisible != true { window?.center() }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

extension TaskStore.Record {
    var awaitingStartReview: Bool { state == .queued && requiresReview }

    var taskStatusIcon: String {
        if awaitingStartReview { return "exclamationmark.circle" }
        switch state {
        case .queued: return "clock"
        case .running: return "play.circle"
        case .waiting: return "questionmark.circle"
        case .failed: return "xmark.circle"
        case .cancelled: return "stop.circle"
        case .succeeded: return "checkmark.circle.fill"
        case .needsAttention, .interrupted: return "exclamationmark.circle"
        }
    }

    var taskStatusColor: Color {
        if awaitingStartReview { return .orange }
        switch state {
        case .running, .queued: return WorkspacePalette.tint
        case .succeeded: return .green
        case .failed: return .red
        case .cancelled: return .secondary
        default: return .orange
        }
    }

    var taskStatusTitle: String { awaitingStartReview ? "Review before starting" : state.label }
}

/// A task may also be paused or taken over from Telegram. Observe the same
/// supervisor entry in the chat and recovery panel, including late registrations.
struct TaskRunControls: View {
    let task: UUID
    let control: RunControl

    var body: some View {
        HStack(spacing: 8) {
            if control == .takenOver {
                Button("Hand back") { apply(.handBack) }
                    .help("Check the target again before continuing.")
            } else {
                Button(control.isPaused ? "Resume" : "Pause") { apply(control.isPaused ? .resume : .pause) }
                    .help(control.isPaused ? "Continue this task." : "Wait before the next action.")
                Button("Take over") { apply(.takeOver) }
                    .help("Pause and show the target on your Mac.")
            }
            Spacer(minLength: 0)
            Button("Stop", role: .destructive) {
                guard RunSupervisor.shared.entry(task) != nil else { return }
                (NSApp.delegate as? AppDelegate)?.stopTask(task)
            }
        }.controlSize(.small)
    }

    private func apply(_ command: RunControl.Command) {
        guard RunSupervisor.shared.entry(task)?.control == control else { return }
        if RunSupervisor.shared.apply(command, to: task)?.reveal == true { RunSupervisor.shared.onReveal(task) }
    }
}

struct TasksView: View {
    enum Filter: String, CaseIterable {
        case all = "All"
        case live = "Active"
        case attention = "Needs review"
        case finished = "Completed"
        func includes(_ item: TaskStore.Record) -> Bool {
            switch self {
            case .all: return true
            case .live: return !item.state.terminal && !item.requiresReview
            case .attention: return item.awaitingStartReview || item.pendingAction != nil || item.unverifiedAction != nil ||
                [.needsAttention, .interrupted, .waiting, .failed].contains(item.state)
            case .finished: return item.state == .succeeded
            }
        }
    }

    @ObservedObject var store: TaskStore
    var onDone: () -> Void = {}
    @State private var query = ""
    @State private var filter = Filter.all
    @FocusState private var searchFocused: Bool
    private var visible: [TaskStore.Record] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let taskID = needle.hasPrefix("#") ? String(needle.dropFirst()) : needle
        return store.records.filter { record in
            filter.includes(record) && (needle.isEmpty || record.request.localizedStandardContains(needle) ||
                (!taskID.isEmpty && record.id.uuidString.localizedStandardContains(taskID)) || record.stage.localizedStandardContains(needle) ||
                record.result?.localizedStandardContains(needle) == true ||
                record.outputs?.contains(where: { $0.localizedStandardContains(needle) }) == true)
        }.sorted { left, right in
            if left.state.terminal != right.state.terminal { return !left.state.terminal }
            if left.state == .queued, right.state == .queued { return left.createdAt < right.createdAt }
            if left.state == .queued || right.state == .queued { return right.state == .queued }
            return left.updatedAt > right.updatedAt
        }
    }
    var body: some View {
        let results = visible
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Label("Tasks & Recovery", systemImage: "checklist").font(.title2.weight(.semibold)).lineLimit(1).layoutPriority(1)
                Spacer()
                TextField("Search tasks and results", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .focused($searchFocused)
                    .frame(maxWidth: 204)
                    .onExitCommand {
                        if !query.isEmpty { query = "" }
                        else { onDone() }
                    }
                Button("Done", action: onDone)
                    .keyboardShortcut(.cancelAction)
                    .help("Close Tasks & Recovery without stopping any tasks")
            }
            ViewThatFits(in: .horizontal) {
                filters.pickerStyle(.segmented).labelsHidden().fixedSize(horizontal: true, vertical: false)
                filters.pickerStyle(.menu)
            }
            if !query.isEmpty, !results.isEmpty {
                HStack {
                    Text(results.count == 1 ? "1 match" : "\(results.count) matches").foregroundStyle(.secondary)
                    Spacer()
                    Button("Clear search") { query = ""; searchFocused = true }.buttonStyle(.link)
                }.font(.caption)
            }
            if let error = store.storageError { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if results.isEmpty {
                        ContentUnavailableView {
                            Label(query.isEmpty ? emptyTitle : "No results", systemImage: query.isEmpty ? "checkmark.circle" : "magnifyingglass")
                        } description: {
                            Text(query.isEmpty ? "Tasks appear here as Clinqy works." : "Try a task name, result, filename or task ID.")
                        } actions: {
                            if !query.isEmpty || filter != .all { Button("Show all tasks") { query = ""; filter = .all } }
                        }
                        .padding(.top, 35)
                    }
                    ForEach(results) { item in TaskRecordView(store: store, item: item) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(filter)
        }
        .padding(22).frame(minWidth: 470, minHeight: 380)
        .background {
            Button("Find a task") { searchFocused = true }.keyboardShortcut("f", modifiers: .command).opacity(0).accessibilityHidden(true)
        }
    }

    private var emptyTitle: String {
        switch filter {
        case .all: return "No tasks yet"
        case .live: return "No active tasks"
        case .attention: return "Nothing needs review"
        case .finished: return "No completed tasks yet"
        }
    }

    private var filters: some View {
        Picker("Show tasks", selection: $filter) {
            ForEach(Filter.allCases, id: \.self) { option in
                Text(option.rawValue + " (" + String(store.records.filter(option.includes).count) + ")").tag(option)
            }
        }
    }
}

struct WorkspaceTaskDetail: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = TaskStore.shared
    let taskID: UUID

    var body: some View {
        VStack(spacing: 15) {
            HStack {
                Text("Task details").font(.headline)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            ScrollView {
                if let item = store.record(taskID) {
                    TaskRecordView(store: store, item: item)
                } else {
                    Text("This task is no longer in local history.").foregroundStyle(.secondary)
                }
            }
        }
        .padding(20).frame(width: 560, height: 460)
    }
}

struct TaskDisclosureButton: View {
    let taskID: UUID
    @State private var showing = false

    var body: some View {
        Button { showing = true } label: {
            Image(systemName: "list.bullet.rectangle").font(.system(size: 12)).frame(width: 22, height: 22)
        }
        .buttonStyle(.plain).foregroundStyle(.secondary)
        .accessibilityLabel("Show task details").help("Show task details")
        .sheet(isPresented: $showing) { WorkspaceTaskDetail(taskID: taskID) }
    }
}

private struct TaskRecordView: View {
    @ObservedObject var store: TaskStore
    let item: TaskStore.Record
    @State private var showActions = false
    @State private var copied = false
    @State private var revealIssue: String?

    @State private var control: RunControl?
    @State private var actionIssue: String?
    @State private var showRequest = false

    private var origin: String {
        if let id = item.workspaceID, let thread = WorkspaceModel.shared.thread(id) { return thread.name }
        if item.dispatchKey?.hasPrefix("schedule") == true { return "Schedule" }
        if item.dispatchKey?.hasPrefix("workflow") == true { return "Workflow" }
        return item.source == .telegram ? "Telegram" : "Mac"
    }
    private var recoverable: Bool { [.interrupted, .failed, .cancelled].contains(item.state) }
    @ObservedObject private var telegram = Telegram.shared

    var body: some View {
        let issue = item.state == .queued || recoverable ? store.recoveryIssue(item) : nil
        let paused = !item.state.terminal && control?.isPaused == true
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Image(systemName: paused ? "pause.circle.fill" : item.taskStatusIcon)
                    .foregroundStyle(paused ? Color.orange : item.taskStatusColor)
                Text(paused ? control?.label ?? "Paused" : item.taskStatusTitle)
                    .font(.headline).layoutPriority(1)
                Spacer()
                Text(origin).font(.caption.weight(.medium)).lineLimit(1)
                Text(item.shortID).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                Button {
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString(item.status, forType: .string)
                } label: { Image(systemName: copied ? "checkmark" : "doc.on.doc") }
                .buttonStyle(.plain).help("Copy task summary").accessibilityLabel("Copy task summary")
                .task(id: copied) {
                    if copied { try? await Task.sleep(for: .seconds(1)); copied = false }
                }
            }
            Text(verbatim: item.request).font(.body.weight(.medium)).lineLimit(showRequest ? nil : 5).textSelection(.enabled)
            if item.request.count > 180 || item.request.filter(\.isNewline).count >= 5 {
                Button(showRequest ? "Show less" : "Show full request") { showRequest.toggle() }
                    .buttonStyle(.link).font(.caption)
            }
            if item.stage != item.result { Text(item.stage).foregroundStyle(.secondary).textSelection(.enabled) }
            HStack(spacing: 8) {
                Text(item.background ? "Background" : "Foreground")
                Text("·")
                Text(item.completedSteps == 1 ? "1 completed step" : "\(item.completedSteps) completed steps")
                Spacer()
                Text(item.createdAt, format: .dateTime.month(.abbreviated).day().hour().minute())
            }
            .font(.caption).foregroundStyle(.secondary)
            if let pending = item.pendingAction ?? item.unverifiedAction {
                Label("Outcome needs checking: " + pending + ". No automatic retry.", systemImage: "exclamationmark.circle")
                    .foregroundStyle(.orange)
            }
            if let checklist = item.checklist, !checklist.isEmpty {
                ForEach(checklist) { step in
                    VStack(alignment: .leading, spacing: 3) {
                        Label(step.title, systemImage: step.supersededAt != nil ? "minus.circle" : step.complete ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(step.supersededAt != nil ? Color.secondary : step.complete ? Color.green : Color.primary)
                        if let evidence = step.evidence { Text(evidence).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
                        if let reason = step.supersededReason { Text(reason).font(.caption).foregroundStyle(.secondary) }
                    }
                }
            }
            if !item.openRequirements.isEmpty {
                Text("Still required: " + item.openRequirements.map(\.text).joined(separator: "; ")).font(.caption).textSelection(.enabled)
            }
            if item.awaitingStartReview, let reason = item.reviewReason { Text(reason).foregroundStyle(.orange) }
            if let result = item.result, !result.isEmpty {
                if !item.state.terminal {
                    DisclosureGroup("Previous attempt") { Text(result).textSelection(.enabled) }
                } else { Text(result).textSelection(.enabled) }
            }
            if let outputs = item.outputs, !outputs.isEmpty {
                DisclosureGroup("Output files (\(outputs.count))") {
                    ForEach(outputs, id: \.self) { path in
                        HStack {
                            Text(path).font(.caption).textSelection(.enabled).lineLimit(2).truncationMode(.middle)
                            Spacer()
                            Button("Show in Finder") {
                                guard path.hasPrefix("/"), FileManager.default.fileExists(atPath: path) else {
                                    revealIssue = "This file was moved or removed."
                                    return
                                }
                                revealIssue = nil
                                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                            }.controlSize(.small)
                        }
                    }
                    if let revealIssue { Text(revealIssue).font(.caption).foregroundStyle(.orange) }
                }
            }
            DisclosureGroup("Action evidence", isExpanded: $showActions) {
                if showActions {
                    let entries = store.actionHistory(item.id, limit: 50)
                    if entries.isEmpty { Text("No recorded input actions.").font(.caption).foregroundStyle(.secondary) }
                    ForEach(entries) { entry in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(entry.kind + " · " + entry.state.rawValue).font(.caption.weight(.medium))
                            Text(entry.target).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                            if let evidence = entry.evidence { Text(evidence).font(.caption).textSelection(.enabled) }
                        }.padding(.vertical, 3)
                    }
                }
            }
            if let times = item.phaseTimings, !times.isEmpty {
                DisclosureGroup("Timing") {
                    ForEach(times.keys.sorted(), id: \.self) { name in
                        HStack { Text(name.replacingOccurrences(of: "_", with: " ").capitalized); Spacer(); Text(String(format: "%.2f s", (times[name] ?? 0) / 1000)) }.font(.caption)
                    }
                    Text("Phases can overlap. Total measures elapsed time.").font(.caption).foregroundStyle(.secondary)
                }
            }
            if [.running, .waiting, .needsAttention].contains(item.state), let control, item.scheduledReply == nil {
                TaskRunControls(task: item.id, control: control)
            }
            if let reply = item.scheduledReply {
                HStack {
                    Label(reply.rawValue + " · Text only", systemImage: "text.bubble").font(.caption)
                    Spacer()
                    if item.state == .running {
                        Button("Stop reply", role: .destructive) { (NSApp.delegate as? AppDelegate)?.stopTask(item.id) }
                    }
                }
            }
            if let message = issue ?? actionIssue, !item.awaitingStartReview || message != item.reviewReason {
                Label(message, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if item.state == .queued {
                HStack {
                    Button(item.awaitingStartReview ? "Start reviewed task" : "Start task") {
                        store.requestStart(item.id)
                        if let current = store.record(item.id), current.state == .queued {
                            actionIssue = store.recoveryIssue(current) ?? "Still queued. Check the task before starting it again."
                        }
                    }.disabled(issue != nil)
                    Button("Cancel task", role: .destructive) { store.cancelQueued(item.id) }
                }
            } else if recoverable {
                HStack(spacing: 12) {
                    Button("Inspect and continue") {
                        if !store.requestResume(item.id) {
                            actionIssue = store.storageError ?? "This task changed. Check its latest status before continuing."
                        }
                    }.disabled(issue != nil)
                    Text("Checks the current outcome before continuing.").font(.caption)
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 12))
            .onAppear { control = RunSupervisor.shared.entry(item.id)?.control }
            .onChange(of: item.state) { actionIssue = nil }
            .onReceive(RunSupervisor.shared.changes.filter { [id = item.id] in $0 == id }.receive(on: DispatchQueue.main)) { _ in
                control = RunSupervisor.shared.entry(item.id)?.control
            }
    }
}
