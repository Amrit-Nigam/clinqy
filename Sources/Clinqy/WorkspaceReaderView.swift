import AppKit
import SwiftUI

/// Keep a stable snapshot while the chat behind the reader can continue updating.
struct WorkspaceReaderView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: WorkspaceModel
    let message: WorkspaceMessage
    let agent: String
    private let sections: [WorkspaceReadingSection]
    @State private var index = 0
    @State private var query = ""
    @State private var saving: SavedDraft?
    @State private var copied: Int?
    @State private var issue: String?
    @AppStorage("workspaceReaderTextSize") private var size = 17
    @FocusState private var finding: Bool

    init(model: WorkspaceModel, message: WorkspaceMessage, agent: String) {
        self.model = model
        self.message = message
        self.agent = agent
        sections = WorkspaceReadingSection.split(message.text)
    }

    private var source: String { "reader-\(message.id)-\(index)" }
    private var matches: [Int] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return sections.compactMap { term.isEmpty || $0.text.localizedStandardContains(term) ? $0.id : nil }
    }

    var body: some View {
        let visible = matches
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                WorkspaceAvatar(name: agent, size: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: agent).font(.headline).lineLimit(1)
                    Text(message.date, format: .dateTime.month().day().hour().minute()).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                sizing
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(.horizontal, 20).padding(.vertical, 14)
            Divider()
            if sections.count > 1 {
                navigation(visible)
                Divider()
            }
            if visible.contains(index) {
                let current = sections[index]
                ScrollView {
                    WorkspaceReplyView(current.text, size: CGFloat(min(24, max(14, size))))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 35).padding(.vertical, 25)
                }
                .id(index)
                .background(WorkspacePalette.paper)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "text.magnifyingglass").font(.title).foregroundStyle(.secondary)
                    Text("No matching sections").font(.headline)
                    Button("Clear search") { query = "" }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            if let issue { Text(issue).font(.caption).foregroundStyle(.orange).padding(.top, 5) }
            if visible.contains(index) { tools(sections[index]) }
        }
        .frame(width: 620, height: 518)
        .background(WorkspacePalette.canvas)
        .sheet(item: $saving) { draft in SavedNoteEditor(store: model.saved, draft: draft) }
        .onChange(of: query) {
            if matches.isEmpty && ReplySpeaker.shared.source == source { ReplySpeaker.shared.stop() }
            if let first = matches.first, !matches.contains(index) { index = first }
        }
        .onChange(of: index) { old, _ in
            if ReplySpeaker.shared.source == "reader-\(message.id)-\(old)" { ReplySpeaker.shared.stop() }
            copied = nil
            issue = nil
        }
        .onDisappear { if ReplySpeaker.shared.source == source { ReplySpeaker.shared.stop() } }
    }

    private var sizing: some View {
        HStack(spacing: 0) {
            Button { size = max(14, min(size, 24) - 1) } label: {
                Image(systemName: "textformat.size.smaller").frame(width: 28, height: 24)
            }.disabled(size <= 14).keyboardShortcut("-", modifiers: .command)
                .help("Smaller text").accessibilityLabel("Smaller text")
            Button("\(min(24, max(14, size)))") { size = 17 }
                .frame(width: 32).font(.callout.monospacedDigit()).keyboardShortcut("0", modifiers: .command)
                .help("Reset text size").accessibilityLabel("Reset text size")
            Button { size = min(24, max(size, 14) + 1) } label: {
                Image(systemName: "textformat.size.larger").frame(width: 28, height: 24)
            }.disabled(size >= 24).keyboardShortcut("=", modifiers: .command)
                .help("Larger text").accessibilityLabel("Larger text")
        }.buttonStyle(.plain).padding(2).background(WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 7))
    }

    private func navigation(_ visible: [Int]) -> some View {
        let position = visible.firstIndex(of: index) ?? 0
        return HStack(spacing: 9) {
            if !visible.isEmpty {
                Picker("Section", selection: $index) {
                    ForEach(visible, id: \.self) { i in
                        Text(verbatim: "\(i + 1). \(sections[i].title)").lineLimit(1).tag(i)
                    }
                }.labelsHidden().frame(maxWidth: .infinity)
            } else { Spacer() }
            HStack(spacing: 5) {
                Button { finding = true } label: { Image(systemName: "magnifyingglass") }
                    .buttonStyle(.plain).keyboardShortcut("f", modifiers: .command).accessibilityLabel("Find section")
                TextField("Filter sections", text: $query).textFieldStyle(.plain).focused($finding)
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel("Clear search")
                }
            }.padding(6).frame(width: 162).background(WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 7))
            Text("\(visible.isEmpty ? 0 : position + 1) of \(visible.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            Button {
                if position > 0 { index = visible[position - 1] }
            } label: { Image(systemName: "chevron.left") }
                .disabled(position == 0).keyboardShortcut("[", modifiers: .command).accessibilityLabel("Previous section")
            Button {
                if position + 1 < visible.count { index = visible[position + 1] }
            } label: { Image(systemName: "chevron.right") }
                .disabled(position + 1 >= visible.count).keyboardShortcut("]", modifiers: .command).accessibilityLabel("Next section")
        }.padding(.horizontal, 20).padding(.vertical, 11)
    }

    private func tools(_ current: WorkspaceReadingSection) -> some View {
        HStack(spacing: 14) {
            SpeakReplyButton(source: source, text: current.text)
            Button {
                guard !Safety.screenLocked else { return }
                NSPasteboard.general.clearContents()
                copied = NSPasteboard.general.setString(current.text, forType: .string) ? index : nil
            } label: {
                Label(copied == index ? "Copied" : (sections.count == 1 ? "Copy reply" : "Copy section"),
                      systemImage: copied == index ? "checkmark" : "doc.on.doc")
            }
            Button { saving = SavedDraft(text: current.text, origin: .chat) } label: {
                Label("Save for later", systemImage: "bookmark")
            }
            Spacer()
            Button("Ask in new chat…") {
                guard !Safety.screenLocked else { return }
                let quoted = WorkspaceInput.quoted(current.text)
                if model.create(name: "New chat", instructions: "", memory: "", mode: .ask, starter: quoted + "\n\n") {
                    dismiss()
                } else { issue = model.error }
            }.help("Open an unsent draft with just this section quoted")
            .disabled(Voice.shared.draftOwner != nil)
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 20).padding(.vertical, 14)
    }
}
