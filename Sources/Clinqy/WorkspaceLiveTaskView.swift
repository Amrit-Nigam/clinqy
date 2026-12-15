import Combine
import SwiftUI

/// Show evidence-backed progress for the specific run that owns this chat.
struct WorkspaceLiveTaskView: View {
    let task: UUID
    let name: String
    let status: String
    @ObservedObject private var store = TaskStore.shared
    @State private var entry: RunSupervisor.Entry?
    @State private var expanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let record = store.record(task)
        let current = entry?.id == task ? entry : nil
        let steps = (record?.checklist ?? []).filter { $0.supersededAt == nil }
        let count = steps.filter(\.complete).count
        let state = record?.state ?? .running
        let paused = !state.terminal && current?.control.isPaused == true
        let title = paused ? current?.control.label : record?.taskStatusTitle
        let active = state == .running && !paused
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                if paused {
                    Image(systemName: current?.control == .paused ? "pause.circle.fill" : "hand.raised.fill").foregroundStyle(.orange)
                } else if !active, let record {
                    Image(systemName: record.taskStatusIcon).foregroundStyle(record.taskStatusColor)
                } else if reduceMotion {
                    Image(systemName: "circle.dotted").foregroundStyle(WorkspacePalette.tint)
                } else { ProgressView().controlSize(.small) }
                Text(active ? "\(name) is working" : title ?? state.label)
                    .font(.subheadline.weight(.semibold)).lineLimit(2)
                Spacer(minLength: 2)
                if let record, !state.terminal {
                    Text(current?.startedAt ?? record.createdAt, style: .timer)
                        .monospacedDigit().font(.caption).foregroundStyle(.secondary)
                        .fixedSize().help(current == nil ? "Time since this task was queued" : "Elapsed time for this attempt")
                }
                TaskDisclosureButton(taskID: task)
            }
            if paused {
                Text(current?.control == .takenOver ? "Make your changes, then hand back so Clinqy can check the window again."
                     : "Resume to continue from the current step.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if let reason = record?.reviewReason, record?.awaitingStartReview == true {
                Text(reason).font(.callout).foregroundStyle(.orange)
            } else {
                let detail = state.terminal ? record?.result ?? record?.stage : !status.isEmpty ? status : record?.stage
                if let detail, !detail.isEmpty {
                    Text(verbatim: detail).font(.callout).lineLimit(4).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
            }
            if !steps.isEmpty {
                Button { expanded.toggle() } label: {
                    HStack(spacing: 10) {
                        ProgressView(value: Double(count), total: Double(steps.count)).progressViewStyle(.linear)
                            .tint(WorkspacePalette.tint)
                        Text("\(count) of \(steps.count) verified").font(.caption).foregroundStyle(.secondary)
                        Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption2)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityLabel(expanded ? "Hide checklist" : "Show checklist")
                    .accessibilityValue("\(count) of \(steps.count) verified")
                if expanded {
                    ForEach(steps) { step in
                        Label(step.title, systemImage: step.complete ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(step.complete ? Color.secondary : .primary)
                            .font(.callout).textSelection(.enabled)
                    }
                }
            } else if let record, record.completedSteps > 0 {
                Text(record.completedSteps == 1 ? "1 completed step" : "\(record.completedSteps) completed steps")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let current, !state.terminal, state != .queued {
                TaskRunControls(task: task, control: current.control)
            }
        }
        .padding(13).frame(maxWidth: .infinity, alignment: .leading)
        .background(WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 11))
        .onChange(of: task, initial: true) {
            expanded = false
            entry = RunSupervisor.shared.entry(task)
        }
        .onReceive(RunSupervisor.shared.changes.filter { $0 == task }.receive(on: DispatchQueue.main)) { _ in
            entry = RunSupervisor.shared.entry(task)
        }
    }
}
