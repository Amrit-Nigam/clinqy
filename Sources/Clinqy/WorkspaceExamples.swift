import SwiftUI

/// Local, inspectable examples. A user can leave with an editable request, never a running task.
struct WorkspaceExamples: View {
    let prepare: (WorkspaceReplyMode, String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var choice = Example.cube
    @State private var inspection = VisualInspection(visual: .cube)
    @State private var expanded = false
    @State private var speechID = UUID().uuidString

    private enum Example: String, CaseIterable {
        case cube = "3D", compare = "Chart", steps = "Steps", draft = "Draft"

        var request: String {
            switch self {
            case .cube: return "Show a triangular pyramid in 3D. Explain how its faces and vertices connect."
            case .compare: return "Chart how far I was above or below my reading target each day. Monday +15 minutes, Tuesday −5, Wednesday +25, Thursday +10."
            case .steps: return "Break a 30-minute study session into three steps and explain how I can check my progress."
            case .draft: return "Draft a short email inviting the team to a 15-minute design review on Friday. Leave the time and room as placeholders."
            }
        }

        var visual: WorkspaceVisual? {
            switch self {
            case .cube: return .cube
            case .compare: return .sampleChart
            case .steps: return .sampleSteps
            case .draft: return nil
            }
        }
    }

    private let sample = """
    **Subject** Friday design review

    Hi team,

    Can we meet for 15 minutes on Friday at [time] in [room]? Bring the latest version of your design and one question you’d like feedback on.

    We’ll choose a direction together and leave with a clear next step.
    """

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Try Clinqy").font(.title2.weight(.semibold))
                Spacer()
                Label("Local examples", systemImage: "lock").font(.caption).foregroundStyle(.secondary)
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Picker("Example", selection: Binding(get: { choice }, set: { next in
                guard next != choice else { return }
                inspection = VisualInspection(visual: next.visual)
                stopSpeech()
                choice = next
            })) {
                ForEach(Example.allCases, id: \.self) { item in Text(item.rawValue).tag(item) }
            }.labelsHidden().pickerStyle(.segmented)
            Group {
                if let visual = choice.visual {
                    VisualCard(visual: visual, inspection: $inspection, layout: .example, expand: { expanded = true })
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            HStack {
                                Label("Sample reply", systemImage: "pencil.line").font(.headline)
                                Spacer()
                                SpeakReplyButton(source: speechID, text: sample)
                            }
                            WorkspaceReplyView(sample)
                            Text("Click the pencil next to a reply in your chat to edit a local copy and compare versions.")
                                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }.id(choice)
            Divider()
            HStack {
                Text("Open an editable example request.").font(.callout)
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button {
                    let mode: WorkspaceReplyMode = choice == .draft ? .draft : .draw
                    let request = choice.request
                    dismiss()
                    prepare(mode, request)
                } label: { Label(choice == .draft ? "Open in Draft" : "Open in Draw", systemImage: "arrow.up.right") }
                    .buttonStyle(.borderedProminent).tint(WorkspacePalette.button)
            }
        }.padding(20).frame(width: 594, height: 610)
            .onDisappear(perform: stopSpeech)
            .sheet(isPresented: $expanded) {
                if let visual = choice.visual { VisualSheet(visual: visual, inspection: $inspection) }
            }
    }

    private func stopSpeech() {
        if ReplySpeaker.shared.source == speechID { ReplySpeaker.shared.stop() }
    }
}
