import SwiftUI

/// The AppKit field editor consumes arrow keys before SwiftUI sees them. Route only unmodified
/// navigation keys while a current, visible list owns the text field. IME composition stays native.
@MainActor
final class CommandShortcutKeys: ObservableObject {
    @Published var index = 0
    var visibleInput: String?
    var choices: [CommandChoice] = []
    var selected: CommandChoice? { choices.indices.contains(index) ? choices[index] : choices.first }

    func display(_ matches: [CommandChoice], for input: String) {
        let old = visibleInput == input ? selected?.id : nil
        visibleInput = input
        choices = matches
        index = matches.firstIndex { $0.id == old } ?? 0
    }

    func clear() {
        visibleInput = nil
        choices = []
        index = 0
    }

    func handle(_ event: NSEvent, agent: Agent) -> Bool {
        guard event.type == .keyDown, visibleInput == agent.input, !choices.isEmpty,
              event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
              agent.newTaskMode || (!agent.isRunning && agent.question == nil) else { return false }
        switch event.keyCode {
        case 125, 126:
            // Once a command has a payload, leave cursor movement to the field editor.
            if choices.count == 1, WorkspaceShortcut.parse(agent.input) != nil { return false }
            index = CommandChoice.index(index, moving: event.keyCode == 125 ? 1 : -1, count: choices.count)
            return true
        case 48:
            guard let selected else { return false }
            switch selected.action {
            case .fill(let value): agent.input = value
            case .open(let value):
                guard value != agent.input else { return false }
                agent.input = value
            }
            return true
        default: return false
        }
    }
}

struct CommandShortcutsView: View {
    @ObservedObject var chats: WorkspaceModel
    @ObservedObject var keys: CommandShortcutKeys
    let input: String
    let choose: (CommandChoice.Action) -> Void

    var body: some View {
        let choices = CommandChoice.matches(input, chats: chats.threads)
        VStack(alignment: .leading, spacing: 9) {
            if input.hasPrefix("@"), input.contains(":") {
                if let target = chats.addressed(input), let chat = chats.thread(target.id) {
                    let mode = chat.mode == .act ? (chat.background ? "Background" : "Foreground") : chat.mode.rawValue
                    let hold = chat.busy || chat.question != nil || !chat.draft.isEmpty || !chat.attachments.isEmpty || Voice.shared.draftOwner == chat.id
                    let verb = target.request.isEmpty ? "Open chat" : hold ? "Save to Drafts" : "Send message"
                    HStack {
                        Label(chat.name, systemImage: target.request.isEmpty ? "bubble.left" : hold ? "pencil" : "paperplane")
                            .font(.system(size: 13, weight: .medium)).lineLimit(1).truncationMode(.middle).help(chat.name)
                        Spacer()
                        Text(mode).foregroundStyle(.secondary)
                        Text("↩ " + verb).fontWeight(.semibold)
                    }.font(.callout)
                    Text(!target.request.isEmpty && hold
                         ? "This chat has work in progress. Your message will wait in Drafts."
                         : "Only the message after the colon goes to this chat.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("No unique chat found. Type @ and choose an active chat.").font(.callout)
                }
            } else if choices.isEmpty {
                Button("No matching agent · Open chats") { choose(.open("/chats")) }.buttonStyle(.plain)
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(spacing: 3) {
                            ForEach(Array(choices.enumerated()), id: \.element.id) { index, item in
                                row(item, selected: index == keys.index).id(item.id)
                            }
                        }
                    }
                    .frame(maxHeight: min(175, CGFloat(choices.count) * 35))
                    .scrollBounceBehavior(.basedOnSize)
                    .onChange(of: keys.index) {
                        if let item = keys.selected { reader.scrollTo(item.id) }
                    }
                    .onChange(of: input) {
                        if let first = choices.first { reader.scrollTo(first.id, anchor: .top) }
                    }
                }
                if WorkspaceShortcut.parse(input) != nil {
                    Text("Return opens the shortcut. Screen and clipboard context stay here.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("↑ ↓  Select     Tab  Complete     Return  Choose")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .foregroundStyle(.white.opacity(0.88))
        .onChange(of: input, initial: true) { keys.display(choices, for: input) }
        .onChange(of: choices) { keys.display(choices, for: input) }
        .onDisappear { keys.clear() }
    }

    private func row(_ item: CommandChoice, selected: Bool) -> some View {
        Button { choose(item.action) } label: {
            HStack(spacing: 10) {
                Image(systemName: item.symbol).frame(width: 18)
                Text(item.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text(item.detail).foregroundStyle(.secondary).lineLimit(1).layoutPriority(1)
                Image(systemName: selected ? "return" : "arrow.up.left").font(.caption).foregroundStyle(.secondary)
            }
            .font(.system(size: 13))
            .padding(.horizontal, 9).frame(height: 32)
            .background(selected ? Color.blue.opacity(0.28) : .white.opacity(0.055), in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(item.title + " · " + item.detail)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.title + ", " + item.detail)
        .accessibilityAddTraits(.isButton)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Fast paths only prepare work. Use the explicit Finder or text selection, never a
/// screenshot or an unrelated clipboard value. Every request opens for review.
struct CommandStarters: View {
    let selection: String?
    let files: [URL]
    let open: (String) -> Void
    let reviewFiles: (String, [URL]) -> Void
    var quickEdit: ((String) -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let selection, !selection.isEmpty {
                let quoted = WorkspaceInput.quoted(selection)
                if let quickEdit {
                    row("pencil.and.outline", "Quick edit…", "Review changes") { quickEdit(selection) }
                }
                row("text.bubble", "Explain this selection", "Ask") {
                    open("/ask Explain this selection in plain language.\n\n" + quoted)
                }
                row("pencil.line", "Rewrite for clarity", "Draft") {
                    open("/draft Make this clearer and more concise without changing its meaning.\n\n" + quoted)
                }
                row("bookmark", "Save selected text for later", "Saved") { open("/note " + selection) }
            } else if !files.isEmpty && files.count <= 5 {
                row("doc.text.magnifyingglass", files.count == 1 ? "Summarize selected file" : "Summarize selected files", "Ask") {
                    reviewFiles("Summarize the key points and cite the supporting passages.", files)
                }
                row("checklist", "Find action items and deadlines", "Ask") {
                    reviewFiles("List action items, owners and deadlines. Flag anything missing and cite each source.", files)
                }
                if files.count > 1 {
                    row("rectangle.split.2x1", "Compare these files", "Ask") {
                        reviewFiles("Compare the selected files and cite the important differences.", files)
                    }
                }
            } else {
                row("waveform", "Open Live Companion", "/live") { open("/live") }
                row("text.bubble", "Ask a question", "/ask") { open("/ask") }
                row("square.and.pencil", "Draft a reply", "/draft") { open("/draft") }
                row("cursorarrow.rays", "Show me how to do something", "/guide") { open("/guide") }
                row("text.viewfinder", "Read text from the screen", "/snip") { open("/snip") }
            }
            if selection?.isEmpty != false || quickEdit == nil {
                row("sun.max", "Catch up on replies and tasks", "/today") { open("/today") }
            }
        }
    }

    private func row(_ symbol: String, _ title: String, _ detail: String, action: @escaping () -> Void) -> some View {
        CommandStarterRow(symbol: symbol, title: title, detail: detail, action: action)
    }
}

private struct CommandStarterRow: View {
    let symbol: String
    let title: String
    let detail: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 11) {
                Image(systemName: symbol).frame(width: 18).foregroundStyle(Color(red: 0.54, green: 0.74, blue: 1))
                Text(title).font(.system(size: 14, weight: .medium)).foregroundStyle(.white.opacity(hovered ? 1 : 0.83))
                Spacer()
                Text(detail).font(.system(size: 11, design: .monospaced)).foregroundStyle(.white.opacity(0.6))
                Image(systemName: "arrow.up.right").font(.caption).foregroundStyle(.white.opacity(0.5))
            }
            .padding(.horizontal, 11).frame(height: 34)
            .background(.white.opacity(hovered ? 0.10 : 0.035), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}
