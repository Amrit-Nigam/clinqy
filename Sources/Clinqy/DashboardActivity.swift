import AppKit
import Combine
import SwiftUI

/// Top-level requests from the local ledger. Each parallel job stays under its parent.
struct DashboardActivity: View {
    enum Mode { case metrics, overviewList, history }
    let mode: Mode
    var showHistory: () -> Void = {}
    @State private var query = ""
    @State private var filter = CompanionTasks.Filter.all
    @State private var limit = 12
    @FocusState private var searching: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var activity: CompanionTasks.Activity?
    @State private var selection: CompanionTasks.Row?
    @State private var error: String?
    @State private var locked = false

    var body: some View {
        // The separate snapshot command must never open the user's task database.
        // TaskStore performs crash recovery when first initialized.
        if CommandLine.arguments.dropFirst().first?.drop(while: { $0 == "-" }) == "onboarding-snapshot" {
            content(.init(total: 0, active: 0, verified: 0, current: [], recent: []))
        } else {
            live
        }
    }

    @ViewBuilder
    private func content(_ state: CompanionTasks.Activity) -> some View {
        switch mode {
        case .metrics: metrics(state)
        case .overviewList: overview(state)
        case .history: tasks(state)
        }
    }

    private var live: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let activity {
                content(activity)
            } else if mode == .metrics, let error {
                Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .sheet(item: $selection) { row in WorkspaceTaskDetail(taskID: row.id) }
        .onAppear { locked = Safety.screenLocked; refresh() }
        .onReceive(TaskStore.shared.objectWillChange
            .merge(with: RunSupervisor.shared.changes.map { _ in () })
            .receive(on: DispatchQueue.main)
            .throttle(for: .milliseconds(120), scheduler: DispatchQueue.main, latest: true)) { _ in refresh() }
        .onReceive(DistributedNotificationCenter.default().publisher(for: .init("com.apple.screenIsLocked"))) { _ in
            locked = true
            refresh()
        }
        .onReceive(DistributedNotificationCenter.default().publisher(for: .init("com.apple.screenIsUnlocked"))) { _ in
            locked = false
            refresh()
        }
        .task(id: locked) {
            // The session can briefly report locked after the unlock notification.
            guard !locked && Safety.screenLocked else { return }
            while Safety.screenLocked {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
            refresh()
        }
    }

    private func refresh() {
        guard !locked, !Safety.screenLocked else {
            activity = nil
            error = nil
            selection = nil
            query = ""
            return
        }
        error = TaskStore.shared.storageError
        activity = error == nil ? CompanionTasks.activity(store: .shared, supervisor: .shared, recentLimit: mode == .history ? .max : 3) : nil
    }

    private func metrics(_ state: CompanionTasks.Activity) -> some View {
        VStack(spacing: 19) {
            HStack {
                Text("Task activity")
                Spacer()
                Text("On this Mac · grouped by task")
            }
            .font(Brand.mono(11.5, .medium)).foregroundStyle(Brand.soft)
            .help("Recent local tasks and unfinished work. Parallel workers count under their parent task.")
            HStack(spacing: 10) {
                metric("Tasks", state.total)
                metric("Active", state.active)
                metric("Steps verified", state.verified)
            }
        }
    }

    private func metric(_ title: String, _ count: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(count.formatted()).font(Brand.mono(23, .semibold)).monospacedDigit()
                .contentTransition(.numericText())
                .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: count)
            Text(title).font(Brand.mono(12)).foregroundStyle(Brand.soft)
                .lineLimit(1).minimumScaleFactor(0.8)
        }
        .padding(16)
        .frame(maxWidth: .infinity, minHeight: 89, alignment: .leading)
        .background(panel)
        .accessibilityElement(children: .combine)
    }

    private var panel: some View {
        RoundedRectangle(cornerRadius: 8).fill(Brand.raised)
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Brand.line))
    }

    private func open(_ row: CompanionTasks.Row) {
        guard !locked, !Safety.screenLocked else { return }
        selection = row
    }

    private func overview(_ state: CompanionTasks.Activity) -> some View {
        let rows = state.current.isEmpty ? state.recent : state.current
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(state.current.isEmpty ? "Recent tasks" : "Current tasks").font(.headline)
                Spacer()
                Button("View all", action: showHistory).dashboardLink().accessibilityLabel("View all tasks")
            }
            if rows.isEmpty {
                Text("Start a task from Chats to follow its progress here.")
                    .font(.callout).foregroundStyle(Brand.soft).padding(.vertical, 10)
            } else {
                taskList(Array(rows.prefix(3)))
            }
        }
    }

    private func tasks(_ state: CompanionTasks.Activity) -> some View {
        let current = state.current.filter { filter.matches($0, active: true, query: query) }
        let recent = state.recent.filter { filter.matches($0, active: false, query: query) }
        let rows = current + recent
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(Brand.soft)
                TextField("Search task titles, status or ID", text: $query)
                    .textFieldStyle(.plain).focused($searching)
                    .onExitCommand { if query.isEmpty { searching = false } else { query = "" } }
                if !query.isEmpty {
                    Button { query = ""; searching = true } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(Brand.soft).accessibilityLabel("Clear task search")
                }
                Button("⌘F") { searching = true }.buttonStyle(.plain).keyboardShortcut("f")
                    .font(Brand.mono(11)).foregroundStyle(Brand.soft).accessibilityLabel("Find a task")
                Divider().frame(height: 17)
                Picker("Task filter", selection: $filter) {
                    ForEach(CompanionTasks.Filter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden().frame(width: 142)
            }
            .padding(.horizontal, 12).frame(height: 43)
            .background(panel)
            .onChange(of: query) { _, _ in limit = 12 }
            .onChange(of: filter) { _, _ in limit = 12 }
            if rows.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: emptySymbol).font(.title2).foregroundStyle(Brand.soft)
                    Text(emptyTitle).font(.headline)
                    if !query.isEmpty || filter != .all {
                        Button("Show all tasks") { query = ""; filter = .all }.dashboardLink()
                    } else {
                        Text("Open Chats to start a task. Its progress will appear here.")
                            .font(.callout).foregroundStyle(Brand.soft)
                    }
                }.frame(maxWidth: .infinity).padding(.vertical, 26)
            } else {
                HStack {
                    Text("Task history").font(.headline)
                    Spacer()
                    Text("Showing \(min(limit, rows.count)) of \(rows.count)")
                        .font(Brand.mono(11)).foregroundStyle(Brand.soft)
                }
                taskList(Array(rows.prefix(limit)))
                if rows.count > limit {
                    Button("Show \(min(12, rows.count - limit)) more") { limit += 12 }
                        .dashboardLink().frame(maxWidth: .infinity).padding(.vertical, 6)
                }
            }
        }
    }

    private var emptySymbol: String {
        query.isEmpty ? (filter == .review ? "checkmark.circle" : "tray") : "magnifyingglass"
    }

    private var emptyTitle: String {
        if !query.isEmpty { return "No matching tasks" }
        switch filter {
        case .all: return "No tasks yet"
        case .review: return "Nothing needs review"
        case .active: return "No active tasks"
        case .completed: return "No completed tasks yet"
        }
    }

    private func taskList(_ rows: [CompanionTasks.Row]) -> some View {
        LazyVStack(spacing: 0) {
            ForEach(rows) { row in
                if row.id != rows.first?.id { Divider().overlay(Brand.line).padding(.leading, 48) }
                DashboardTaskRow(row: row, expanded: mode == .history) { open(row) }
            }
        }.background(panel)
    }
}

private struct DashboardTaskRow: View {
    let row: CompanionTasks.Row
    let expanded: Bool
    let open: () -> Void
    @State private var hovered = false

    private var symbol: (String, Color) {
        switch row.phase {
        case .verified: return ("checkmark.seal.fill", Brand.green)
        case .finished: return ("checkmark.circle", Brand.green)
        case .stopped: return ("stop.circle", Brand.soft)
        case .failed: return ("xmark.circle", .red)
        case .attention, .unverified: return ("exclamationmark.circle", .orange)
        case .waiting: return ("questionmark.bubble", .orange)
        case .paused: return ("pause.circle", Brand.soft)
        case .queued: return ("clock", Brand.soft)
        case .takenOver: return ("hand.raised", Brand.blue)
        case .running: return ("waveform", Brand.blue)
        }
    }

    var body: some View {
        Button(action: open) {
            HStack(spacing: 12) {
                Image(systemName: symbol.0).font(.system(size: 16))
                    .foregroundStyle(symbol.1).frame(width: 22).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: row.title).font(.system(size: 13.5, weight: .medium))
                        .lineLimit(expanded ? 2 : 1)
                    Text(verbatim: detail).font(.system(size: 12)).foregroundStyle(Brand.soft).lineLimit(2)
                    if expanded && row.total > 0 {
                        ProgressView(value: Double(row.verified), total: Double(row.total))
                            .tint(row.phase == .verified ? Brand.green : Brand.blue).controlSize(.small)
                            .frame(maxWidth: 240).accessibilityHidden(true)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                TimelineView(.periodic(from: row.updatedAt, by: 60)) { context in
                    Text(context.date.timeIntervalSince(row.updatedAt) < 60 ? "Just now" :
                        row.updatedAt.formatted(.relative(presentation: .named, unitsStyle: .abbreviated)))
                }
                .font(.caption).foregroundStyle(Brand.soft)
                .lineLimit(1).frame(maxWidth: 104, alignment: .trailing)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(hovered ? Brand.blue : Brand.soft)
            }
            .padding(.horizontal, 14).padding(.vertical, 10).contentShape(Rectangle())
            .background(hovered ? Brand.blue.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 7))
        }.buttonStyle(.plain).onHover { hovered = $0 }
            .help(row.title + " · " + row.updatedAt.formatted())
    }

    private var detail: String {
        var parts = [row.status.isEmpty ? "Running" : row.status]
        if expanded { parts.append(row.background ? "Background" : "Foreground") }
        if row.total > 0 { parts.append("\(row.verified) of \(row.total) verified") }
        return parts.joined(separator: " · ")
    }
}
