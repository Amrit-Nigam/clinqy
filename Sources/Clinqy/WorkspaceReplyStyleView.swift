import SwiftUI

struct WorkspaceReplyStyleView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: WorkspaceModel
    let original: WorkspaceThread
    private let initialDefault: WorkspaceReplyStyle
    @State private var style: WorkspaceReplyStyle
    @State private var useForNew = false
    @State private var showPrompt = false
    @State private var problem: String?

    init(model: WorkspaceModel, original: WorkspaceThread) {
        self.model = model
        self.original = original
        initialDefault = model.defaultStyle
        _style = State(initialValue: original.style)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                WorkspaceAvatar(name: original.name, size: 40)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Reply preferences").font(.title2.bold())
                    Text("Future replies in \(original.name)").foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Menu("Reset") {
                    Button("Use new chat defaults") { style = initialDefault }
                    Button("Set everything to automatic") { style = .init() }
                }.fixedSize()
            }
            Grid(alignment: .leading, horizontalSpacing: 15, verticalSpacing: 12) {
                control("Length", choice: $style.length)
                control("Tone", choice: $style.tone)
                control("Structure", choice: $style.layout)
                GridRow {
                    Text("Language")
                    Picker("Reply language", selection: $style.language) {
                        ForEach(WorkspaceReplyStyle.Language.allCases, id: \.self) { language in
                            Text(language.rawValue).tag(language)
                        }
                    }.labelsHidden().frame(width: 192)
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(showPrompt ? "Style sent to the model" : "Example in English").font(.headline)
                    Spacer()
                    Button(showPrompt ? "Show example" : "Show instructions") { showPrompt.toggle() }
                        .buttonStyle(.link).font(.callout)
                }
                ScrollView {
                    Text(verbatim: showPrompt ? style.instruction ?? "Automatic. No extra style instructions." : example)
                        .textSelection(.enabled).lineSpacing(3).frame(maxWidth: .infinity, alignment: .leading)
                }.frame(height: 94)
            }
            .padding(14)
            .background(WorkspacePalette.paper, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(WorkspacePalette.line))
            VStack(alignment: .leading, spacing: 5) {
                Toggle("Also use these preferences for new chats", isOn: $useForNew)
                Text("Current default · \(initialDefault.label)").foregroundStyle(.secondary).font(.callout)
                    .lineLimit(1).padding(.leading, 21)
            }
            if let problem { Text(problem).font(.callout).foregroundStyle(.red) }
            Divider()
            HStack {
                Text("Your request takes priority.").foregroundStyle(.secondary).font(.callout)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save preferences") {
                    if model.saveStyle(for: original.id, original: original.style, updated: style,
                                       replacingDefault: useForNew ? initialDefault : nil) { dismiss() }
                    else { problem = model.error }
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(24).frame(width: 546).background(WorkspacePalette.canvas)
    }

    private func control<T: CaseIterable & Hashable & RawRepresentable>(_ title: String, choice: Binding<T>) -> some View where T.RawValue == String {
        GridRow {
            Text(title)
            Picker(title, selection: choice) {
                ForEach(Array(T.allCases), id: \.self) { item in Text(item.rawValue).tag(item) }
            }.labelsHidden().pickerStyle(.segmented)
        }
    }

    /// No chat data, provider request or account access is needed for the example.
    private var example: String {
        let lead: String
        switch style.tone {
        case .automatic: lead = "Keep the review to 30 minutes."
        case .plain: lead = "You need half an hour."
        case .warm: lead = "Let’s keep it to a relaxed half hour."
        case .formal: lead = "Allow 30 minutes for the review."
        }
        var lines: [String]
        switch style.length {
        case .short: lines = ["Compare the drafts.", "Pick one."]
        case .automatic: lines = ["Compare the two drafts.", "Choose one and agree on the next edit."]
        case .detailed: lines = ["Spend 20 minutes comparing the drafts against one goal, like readability.",
                                 "Use the last 10 minutes to choose a draft and assign the next edit."]
        }
        switch style.layout {
        case .automatic: return ([lead] + lines).joined(separator: " ")
        case .answer: return lead + "\n\n" + lines.joined(separator: " ")
        case .steps: return lead + "\n" + lines.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
        case .bullets: return lead + "\n" + lines.map { "• " + $0 }.joined(separator: "\n")
        }
    }
}
