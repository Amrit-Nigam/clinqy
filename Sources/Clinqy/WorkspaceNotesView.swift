import SwiftUI

struct WorkspaceNoteReview: Identifiable {
    let id = UUID()
    let thread: WorkspaceThread
    var excerpt = ""
}

struct WorkspaceNotesView: View {
    @ObservedObject var model: WorkspaceModel
    let review: WorkspaceNoteReview
    @State private var memory: String
    @State private var proposed: [String]
    @State private var reviewed = Set<String>()
    @State private var issue: String?
    @Environment(\.dismiss) private var dismiss
    @FocusState private var editing: Bool

    init(model: WorkspaceModel, review: WorkspaceNoteReview) {
        self.model = model
        self.review = review
        _memory = State(initialValue: review.thread.memory)
        var proposals = review.thread.proposedNotes ?? []
        if !review.excerpt.isEmpty && !proposals.contains(review.excerpt) { proposals.insert(review.excerpt, at: 0) }
        _proposed = State(initialValue: proposals)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                WorkspaceAvatar(name: review.thread.name, size: 32)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Agent notes").font(.title2.weight(.semibold))
                    Text(review.thread.name).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Text("Saved notes go to the model with future requests in this chat, including scheduled runs. Leave out passwords, keys and sensitive details.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !proposed.isEmpty {
                VStack(alignment: .leading, spacing: 7) {
                    Text("For review").font(.headline)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 9) {
                            ForEach(proposed, id: \.self) { note in
                                VStack(alignment: .leading, spacing: 10) {
                                    Text(verbatim: note).font(.callout).textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                    HStack {
                                        Button("Add to notes") {
                                            let separator = memory.isEmpty || memory.hasSuffix("\n") ? "" : "\n"
                                            memory += separator + note
                                            reviewNote(note)
                                            editing = true
                                        }.disabled(memory.count + note.count + (memory.isEmpty || memory.hasSuffix("\n") ? 0 : 1) > 6000)
                                        Button("Dismiss") { reviewNote(note) }
                                    }.controlSize(.small)
                                }
                                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                                .background(WorkspacePalette.tint.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
                            }
                        }
                    }.frame(height: 128)
                }
            }
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text("Notes for future requests").font(.headline)
                    Spacer()
                    Text("\(memory.count) / 6,000").font(.caption.monospacedDigit())
                        .foregroundStyle(memory.count > 6000 ? Color.orange : .secondary)
                }
                TextEditor(text: $memory)
                    .font(.body).focused($editing).scrollContentBackground(.hidden)
                    .frame(height: 140).padding(8)
                    .background(WorkspacePalette.paper, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(WorkspacePalette.line))
                    .accessibilityLabel("Notes for this agent")
            }
            if let issue { Text(issue).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Text("Changes apply when saved.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save notes", action: save).keyboardShortcut(.defaultAction)
                    .disabled(memory.count > 6000 || (reviewed.isEmpty && memory == review.thread.memory))
            }
        }
        .padding(24).frame(width: 490)
    }

    private func reviewNote(_ value: String) {
        if review.thread.proposedNotes?.contains(value) == true { reviewed.insert(value) }
        proposed.removeAll { $0 == value }
    }

    private func save() {
        guard Secrets.mask(memory) == memory else {
            issue = "Remove passwords or access keys before saving."
            return
        }
        guard model.saveNotes(for: review.thread.id, original: review.thread.memory, revised: memory, reviewed: reviewed) else {
            issue = model.error ?? "The notes changed or the chat is no longer active. Copy any edits and reopen Notes."
            return
        }
        dismiss()
    }
}
