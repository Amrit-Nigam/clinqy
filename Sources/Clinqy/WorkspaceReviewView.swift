import SwiftUI

struct WorkspaceReviewView: View {
    @ObservedObject var model: WorkspaceModel
    let original: WorkspaceThread
    let provider: Provider
    let modelID: String
    @Environment(\.dismiss) private var dismiss
    @State private var documents: WorkspaceDocuments.Input?
    @State private var history = true
    @State private var attempt = 0
    @State private var preferences = true
    @State private var instructions = false
    @State private var issue: String?

    private var request: String { original.draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        let input = documents.map { WorkspaceInput.make(original, request: request, documents: $0,
                                                        history: history, preferences: preferences) }
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Label("Review before sending", systemImage: "doc.text.magnifyingglass").font(.title2.weight(.semibold))
                Spacer()
                Text(original.mode.rawValue).font(.headline).foregroundStyle(WorkspacePalette.tint)
            }
            HStack {
                Text(provider.displayName).fontWeight(.medium)
                let name = provider.model(modelID)
                Text(name.isEmpty ? "Default model" : name)
                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(name)
            }
            VStack(alignment: .leading, spacing: 8) {
                if !original.messages.isEmpty {
                    Toggle("Earlier messages in this chat", isOn: $history)
                }
                Toggle("Agent name, style, instructions and saved notes", isOn: $preferences)
                Text("These choices apply once. Your request and reply stay in this chat.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let input {
                if !input.sources.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(input.sources) { source in
                                HStack {
                                    Text("D\(source.id)  " + source.file.lastPathComponent)
                                        .lineLimit(1).truncationMode(.middle).help(source.file.lastPathComponent)
                                    Spacer()
                                    Text(source.coverage).foregroundStyle(.secondary)
                                }.font(.caption)
                            }
                        }
                    }.frame(height: CGFloat(min(input.sources.count, 4)) * 20)
                        .accessibilityLabel("Included document excerpts")
                }
                Picker("Preview", selection: $instructions) {
                    Text("Request and context").tag(false)
                    Text("Clinqy instructions").tag(true)
                }.pickerStyle(.segmented).labelsHidden()
                ScrollView {
                    Text(verbatim: instructions ? WorkspaceTextReply.system(original.mode) : input.text)
                        .font(.system(size: 12, design: .monospaced)).lineSpacing(3)
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
                .id(instructions)
                .accessibilityLabel(instructions ? "Clinqy instructions" : "Request and selected context")
                .background(WorkspacePalette.paper, in: RoundedRectangle(cornerRadius: 10))
                if !original.attachments.isEmpty {
                    Text("File edits after opening this preview are excluded. Reopen to include them.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            } else if issue == nil {
                ProgressView("Preparing a local preview…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Spacer()
                if !original.attachments.isEmpty, !request.isEmpty, request == Secrets.mask(request) {
                    Button("Read files again") { issue = nil; attempt += 1 }
                }
            }
            if let issue {
                Label(issue, systemImage: "exclamationmark.triangle")
                    .font(.callout).lineLimit(4).help(issue).textSelection(.enabled)
            }
            HStack {
                if let input {
                    Text("\(input.text.count) request characters").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Back to chat") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Send reviewed text") {
                    guard let input, !Safety.screenLocked, !Voice.shared.busy else {
                        issue = "Finish voice input or unlock your Mac before sending."
                        return
                    }
                    let turn = WorkspaceInput.Review(original: original, input: input, providerID: provider.rawValue, modelID: modelID)
                    if model.sendReviewed(turn) { dismiss() }
                    else { issue = model.error ?? "Reopen this preview to check the current draft and provider." }
                }
                .disabled(input == nil || original.mode == .act || model.selected != original)
                .help("Send this reviewed request (⌘Return)")
                .buttonStyle(.borderedProminent).keyboardShortcut(.return, modifiers: .command)
            }
        }
        .padding(22).frame(width: 560, height: 570)
        .onChange(of: model.selected == original) {
            if model.selected != original { issue = "The chat changed. Go back and review the current draft." }
        }
        .task(id: attempt) {
            guard !request.isEmpty, request == Secrets.mask(request), original.mode != .act else {
                issue = "Add a request without private keys or passwords."
                return
            }
            let files = original.attachments
            let question = request
            let reading = Task.detached(priority: .userInitiated) { try WorkspaceDocuments.collect(files, question: question) }
            do {
                let snapshot = try await withTaskCancellationHandler { try await reading.value } onCancel: { reading.cancel() }
                try Task.checkCancellation()
                documents = snapshot
            } catch {
                if !Task.isCancelled { issue = error.localizedDescription }
            }
        }
    }
}
