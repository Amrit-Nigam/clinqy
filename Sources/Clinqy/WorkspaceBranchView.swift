import SwiftUI

struct WorkspaceBranchView: View {
    @ObservedObject var model: WorkspaceModel
    let review: WorkspaceModel.Branch
    @Environment(\.dismiss) private var dismiss
    @State private var includePrevious = false
    @State private var mode: WorkspaceReplyMode
    @State private var draft: String
    @State private var issue: String?

    init(model: WorkspaceModel, review: WorkspaceModel.Branch) {
        self.model = model
        self.review = review
        _mode = State(initialValue: review.mode)
        _draft = State(initialValue: review.message.isUser ? review.message.text : "")
    }

    var body: some View {
        let history = review.history(includePrevious: includePrevious)
        VStack(alignment: .leading, spacing: 14) {
            Label(review.message.isUser ? "Edit in a new chat" : "Branch from here", systemImage: "arrow.triangle.branch")
                .font(.title2.weight(.semibold))
            Text("Your original chat stays intact. The new chat gets its own folder and starts without files, notes, agent settings or edit versions.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !review.previous.isEmpty {
                Toggle("Include earlier messages (\(review.previous.count))", isOn: $includePrevious)
            }
            if !history.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            ForEach(history) { message in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(message.isUser ? "You" : "Clinqy").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                    Text(verbatim: message.visual?.summary ?? message.text)
                                        .textSelection(.enabled).lineSpacing(2).frame(maxWidth: .infinity, alignment: .leading)
                                }.id(message.id)
                            }
                        }.padding(12)
                    }
                    .onChange(of: includePrevious) { proxy.scrollTo(history.first?.id, anchor: .top) }
                }
                .frame(maxHeight: 165)
                .background(WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 10))
            }
            HStack {
                Text("Draft").font(.headline)
                Spacer()
                Picker("Mode", selection: $mode) {
                    ForEach([WorkspaceReplyMode.ask, .draft, .draw], id: \.self) { choice in
                        Text(choice.rawValue).tag(choice)
                    }
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            TextEditor(text: $draft).font(.system(size: 14)).scrollContentBackground(.hidden)
                .padding(9).background(WorkspacePalette.paper, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(WorkspacePalette.line))
                .accessibilityLabel("Unsent draft")
            if let issue {
                Label(issue, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
            }
            HStack {
                Text("Nothing is sent.").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Create chat") {
                    guard !Safety.screenLocked else { return }
                    if model.branch(review, includePrevious: includePrevious, mode: mode, draft: draft) {
                        dismiss()
                    } else { issue = model.error }
                }
                .buttonStyle(.borderedProminent).tint(WorkspacePalette.button)
                .disabled(history.isEmpty && draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(22)
        .frame(width: 510, height: 502)
    }
}
