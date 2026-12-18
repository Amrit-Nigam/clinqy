import SwiftUI

struct GuideView: View {
    @ObservedObject var guide: GuideController
    @State private var search = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "cursorarrow.rays").foregroundStyle(WorkspacePalette.tint).accessibilityHidden(true)
                Text(guide.appName.isEmpty ? "Guide me" : guide.appName)
                    .font(.headline).lineLimit(1).accessibilityAddTraits(.isHeader)
                Spacer()
                if guide.walkthrough.current != nil || guide.hasInspectedWindow {
                    Button("Start over") { search = ""; guide.reset() }.buttonStyle(.borderless)
                }
                Button("Done") { guide.close() }.keyboardShortcut(.cancelAction)
            }
            Divider()
            if let issue = guide.issue {
                Label(issue, systemImage: "exclamationmark.circle").font(.callout)
                    .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if let progress = guide.progress {
                HStack {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text(progress).font(.callout)
                    Spacer()
                    Button("Stop") { guide.cancel() }
                }
            }
            if let step = guide.walkthrough.current, !guide.walkthrough.isReviewing {
                stepView(step)
            } else {
                reviewView
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(WorkspacePalette.canvas)
        .tint(WorkspacePalette.tint)
        .onChange(of: guide.hasInspectedWindow) { _, inspected in
            if !inspected { search = "" }
        }
    }

    private var reviewView: some View {
        Group {
            if let followUp = guide.walkthrough.followUp {
                HStack {
                    Text(followUp == .stuck ? "Find another way to do step \(guide.walkthrough.stepNumber)" : "Review for step \(guide.walkthrough.stepNumber + 1)")
                        .font(.callout.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button("Back to step") { guide.returnToStep() }.buttonStyle(.borderless)
                }
            } else {
                TextField("What are you trying to do?", text: $guide.goal, axis: .vertical)
                    .lineLimit(1...3).font(.system(size: 14))
                    .textFieldStyle(.plain).padding(10)
                    .background(WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 9))
                    .disabled(guide.progress != nil)
            }
            if guide.hasInspectedWindow {
                if guide.controls.isEmpty {
                    Spacer()
                    Text("This window has no visible controls with usable Accessibility labels.")
                        .multilineTextAlignment(.center).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                } else {
                    controlList
                }
                if guide.providerCanSuggest {
                    Text("Ask sends your goal, any earlier steps and step feedback, the app name and all \(guide.controls.count) listed control labels to \(guide.providerName). Highlighting stays local.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Button("Refresh controls") { search = ""; guide.inspect() }.disabled(guide.progress != nil)
                    Spacer()
                    Button(askTitle) { guide.suggest() }
                        .buttonStyle(.borderedProminent).tint(WorkspacePalette.button).disabled(!guide.canAsk)
                }
            } else {
                Spacer()
                Image(systemName: "macwindow.on.rectangle").font(.system(size: 33, weight: .light))
                    .frame(maxWidth: .infinity).foregroundStyle(WorkspacePalette.tint).accessibilityHidden(true)
                Text("Bring an app forward and inspect its controls. Choose a control to highlight it while you do the clicking.")
                    .multilineTextAlignment(.center).lineSpacing(2).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button {
                    guide.inspect()
                } label: {
                    Text("Inspect front window").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).tint(WorkspacePalette.button).controlSize(.large)
                .disabled(guide.appName.isEmpty || guide.progress != nil)
                Text("Inspection uses Accessibility on your Mac.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var askTitle: String {
        switch guide.walkthrough.followUp {
        case .completed: return "Ask for next step"
        case .stuck: return "Ask for another way"
        case nil: return "Ask for first step"
        }
    }

    private func stepView(_ step: GuideStep) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Step \(guide.walkthrough.stepNumber)").font(.subheadline.bold()).foregroundStyle(WorkspacePalette.tint)
                        .accessibilityAddTraits(.isHeader)
                    Text(verbatim: step.instruction).font(.system(size: 16, weight: .medium)).lineSpacing(3)
                        .textSelection(.enabled)
                    if let control = guide.stepControl {
                        HStack {
                            Label {
                                Text(verbatim: control.description).fixedSize(horizontal: false, vertical: true)
                            } icon: {
                                Image(systemName: "scope").foregroundStyle(WorkspacePalette.tint)
                            }
                            .font(.callout)
                            Spacer(minLength: 4)
                            Button(guide.activeIndex == control.id ? "Highlight again" : "Highlight") { guide.pointStep() }
                                .disabled(guide.progress != nil)
                                .accessibilityLabel("Highlight \(control.label)")
                        }
                    }
                    Divider()
                    Label("What to look for", systemImage: "checkmark.circle").font(.callout.bold())
                        .accessibilityAddTraits(.isHeader)
                    Text(verbatim: step.checkpoint).lineSpacing(2).foregroundStyle(.secondary)
                    if !guide.walkthrough.completed.isEmpty {
                        DisclosureGroup("Earlier steps") {
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(guide.walkthrough.completed.indices, id: \.self) { index in
                                    Text(verbatim: "\(index + 1). \(guide.walkthrough.completed[index].instruction)")
                                        .font(.callout).textSelection(.enabled)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 6)
                        }
                        .font(.callout)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .id(guide.walkthrough.stepNumber)
            }
            HStack {
                Button("I’m stuck") { search = ""; guide.beginReview(.stuck) }
                    .help("Review the current controls and ask for another way to do this step")
                Spacer()
                Button("I did this") { search = ""; guide.beginReview(.completed) }
                    .buttonStyle(.borderedProminent).tint(WorkspacePalette.button)
                    .help("Review the current controls before asking for the next step")
            }
            Text("Check what you see in the app before continuing.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var controlList: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = guide.controls.filter { query.isEmpty || $0.description.localizedStandardContains(query) }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("Find a control", text: $search).textFieldStyle(.plain)
                if !search.isEmpty {
                    Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel("Clear search")
                }
                Text("\(filtered.count)").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    .accessibilityLabel("\(filtered.count) matching controls")
            }
            Divider()
            ScrollView {
                LazyVStack(spacing: 3) {
                    ForEach(filtered) { row in
                        controlRow(row)
                    }
                    if filtered.isEmpty { Text("No matching controls").foregroundStyle(.secondary).padding() }
                }
            }
        }
    }

    private func controlRow(_ row: GuideControl) -> some View {
        Button {
            guide.point(row.id)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: row.label).lineLimit(2).font(.callout.weight(.medium))
                    Text(row.roleName).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: guide.activeIndex == row.id ? "checkmark.circle.fill" : "scope")
                    .foregroundStyle(WorkspacePalette.tint)
            }
            .padding(7)
            .background(guide.activeIndex == row.id ? WorkspacePalette.tint.opacity(0.15) : .clear,
                        in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(guide.progress != nil)
        .accessibilityLabel("Highlight \(row.label), \(row.roleName)")
        .accessibilityValue(guide.activeIndex == row.id ? "Highlighted" : "")
        .help("Highlight this control")
    }
}
