import AppKit
import Combine
import SwiftUI

/// The model usage period applies to provider requests. These rows describe the
/// same recent local task history as Tasks & Recovery, including queued work.
struct DashboardActivity: View {
    enum Mode { case metrics, overviewList, usageList }
    let mode: Mode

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
        case .usageList: tasks(state)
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
            return
        }
        error = TaskStore.shared.storageError
        activity = error == nil ? CompanionTasks.activity(store: .shared, supervisor: .shared) : nil
    }

    private func metrics(_ state: CompanionTasks.Activity) -> some View {
        VStack(spacing: 19) {
            HStack {
                Text("Task activity")
                Spacer()
                Text("Recent on this Mac")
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

    private func summary(_ row: CompanionTasks.Row) -> some View {
        let status = row.status.isEmpty ? "Running" : row.status
        let detail = row.total == 0 ? status : "\(status) · \(row.verified) of \(row.total) steps verified"
        return VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: row.title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
            Text(verbatim: detail).font(Brand.mono(11.5)).foregroundStyle(Brand.soft).lineLimit(2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func overview(_ state: CompanionTasks.Activity) -> some View {
        let rows = state.current.isEmpty ? state.recent : state.current
        return VStack(spacing: 0) {
            ForEach(rows.prefix(3)) { row in
                if row.id != rows.first?.id { Divider().overlay(Brand.line) }
                Button { open(row) } label: {
                    HStack(spacing: 12) {
                        Image(systemName: row.background ? "square.stack" : "macwindow")
                            .frame(width: 22).foregroundStyle(Brand.blue)
                        summary(row)
                        Image(systemName: "chevron.right").foregroundStyle(Brand.soft)
                    }
                    .padding(.vertical, 11).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func tasks(_ state: CompanionTasks.Activity) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(state.current.isEmpty && !state.recent.isEmpty ? "Recent tasks" : "Current tasks")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                if state.total > 0 {
                    Button("All tasks") {
                        if !locked && !Safety.screenLocked { TasksPanel.shared.show() }
                    }.buttonStyle(.plain).foregroundStyle(Brand.blue)
                }
            }
            if state.total == 0 {
                Text("Start a task from Chats to see its progress and verified steps here.")
                    .font(.callout).foregroundStyle(Brand.soft)
            }
            ForEach(state.current.prefix(5)) { row in task(row) }
            if !state.recent.isEmpty && !state.current.isEmpty {
                Divider().overlay(Brand.line)
                Text("Recent tasks").font(.system(size: 15, weight: .semibold))
            }
            ForEach(state.recent) { row in task(row) }
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading).background(panel)
    }

    private func task(_ row: CompanionTasks.Row) -> some View {
        VStack(spacing: 9) {
            HStack {
                summary(row)
                Button("Open") { open(row) }.buttonStyle(.plain).foregroundStyle(Brand.blue)
                    .accessibilityLabel("Open " + row.title)
            }
            if row.total > 0 {
                HStack(spacing: 6) {
                    ForEach(0..<row.total, id: \.self) { index in
                        RoundedRectangle(cornerRadius: 1)
                            .fill(index < row.verified ? (row.phase == .verified ? Brand.green : Brand.blue) : Brand.line)
                    }
                }
                .frame(height: 5).accessibilityHidden(true)
            }
        }
    }
}
