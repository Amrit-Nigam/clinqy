import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// A lightweight renderer for prose and fenced code in answers. Links to local files and
/// custom URL schemes are inert. A model reply must not be able to launch a Clinqy command.
struct WorkspaceReplyView: View {
    private let blocks: [WorkspaceMarkup]

    private let size: CGFloat

    init(_ text: String, size: CGFloat = 14) {
        blocks = WorkspaceMarkup.parse(text)
        self.size = size
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(blocks.indices, id: \.self) { index in
                switch blocks[index] {
                case .code(let language, let body):
                    WorkspaceCodeBlock(text: body, language: language, size: size)
                case .prose(let text):
                    prose(text)
                case .heading(let text):
                    prose(text).font(.system(size: size + 2, weight: .semibold))
                        .padding(.top, index > 0 ? 5 : 0)
                        .accessibilityAddTraits(.isHeader)
                case .rule:
                    Divider().padding(.vertical, 4)
                case .quote(let text):
                    prose(text).foregroundStyle(.secondary)
                        .padding(.leading, 12).padding(.vertical, 3)
                        .overlay(alignment: .leading) { Capsule().fill(WorkspacePalette.tint.opacity(0.55)).frame(width: 3) }
                case .table(let table):
                    WorkspaceReplyTable(table: table, size: size)
                }
            }
        }
        .font(.system(size: size))
        .environment(\.openURL, OpenURLAction { url in
            guard validReplyLink(url) else { return .discarded }
            return .systemAction
        })
    }

    private func prose(_ text: String) -> some View {
        Text(replyText(text)).lineSpacing(3).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private func validReplyLink(_ url: URL) -> Bool {
    ["https", "http"].contains(url.scheme?.lowercased() ?? "") && url.host?.isEmpty == false &&
        url.user == nil && url.password == nil
}

private func replyText(_ text: String) -> AttributedString {
    let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
    guard var value = try? AttributedString(markdown: text, options: options) else { return AttributedString(text) }
    let invalid = value.runs.compactMap { run in run.link.map(validReplyLink) == false ? run.range : nil }
    for range in invalid { value[range].link = nil }
    return value
}

private struct WorkspaceReplyTable: View {
    let table: WorkspaceMarkup.Table
    let size: CGFloat
    @State private var expanded = false
    @State private var available: CGFloat = 0
    private var widths: [CGFloat] {
        let weights = table.header.indices.map { column in
            let longest = ([table.header] + table.rows).map { $0[column].prefix(32).count }.max() ?? 0
            return min(225, max(90, CGFloat(longest) * 7.3 + 26)) * size / 14
        }
        // Reserve a readable width for each column first so increasing a short
        // column to its minimum can never push its neighbour off the right edge.
        let floor: CGFloat = 80 * size / 14
        let flexible = max(0, min(720, available - 2) - CGFloat(weights.count) * floor)
        let total = weights.reduce(0) { $0 + $1 - floor }
        return weights.map { floor + flexible * ($0 - floor) / max(1, total) }
    }

    var body: some View {
        let sizes = widths
        VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal) {
                VStack(spacing: 0) {
                    row(table.header, sizes: sizes, header: true).background(WorkspacePalette.fill)
                    ForEach(0..<(expanded ? table.rows.count : min(6, table.rows.count)), id: \.self) { i in
                        Divider()
                        row(table.rows[i], sizes: sizes, header: false)
                    }
                }
                .background(WorkspacePalette.paper, in: RoundedRectangle(cornerRadius: 9))
                .clipShape(RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(WorkspacePalette.line))
            }
            .background(GeometryReader { geo in
                Color.clear.onAppear { available = geo.size.width }
                    .onChange(of: geo.size.width) { available = geo.size.width }
            })
            HStack {
                if table.rows.count > 6 {
                    Button(expanded ? "Show fewer" : "Show all \(table.rows.count) rows") { expanded.toggle() }
                        .buttonStyle(.link)
                } else {
                    Text("\(table.rows.count) \(table.rows.count == 1 ? "row" : "rows")").foregroundStyle(.secondary)
                }
                Spacer()
                ReplyCopyButton(title: "Copy table", text: table.spreadsheetText)
                    .help("Copy all rows with tabs between columns for a spreadsheet")
            }.font(.caption)
        }
    }

    private func row(_ values: [String], sizes: [CGFloat], header: Bool) -> some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(values.indices, id: \.self) { i in
                let side = table.alignments[i]
                Text(replyText(values[i]))
                    .font(.system(size: size - 1, weight: header ? .semibold : .regular)).monospacedDigit()
                    .textSelection(.enabled).lineSpacing(2)
                    .multilineTextAlignment(side == .right ? .trailing : side == .left ? .leading : .center)
                    .padding(.horizontal, 10)
                    .frame(width: sizes[i], alignment: side == .right ? .trailing : side == .left ? .leading : .center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(header ? Text(verbatim: values[i]) : Text(verbatim: table.header[i] + ", " + values[i]))
            }
        }.padding(.vertical, 9)
    }
}

private struct ReplyCopyButton: View {
    let title: String
    let text: String
    @State private var copied = false
    var body: some View {
        Button {
            guard !Safety.screenLocked else { return }
            NSPasteboard.general.clearContents()
            copied = NSPasteboard.general.setString(text, forType: .string)
        } label: {
            Label(copied ? "Copied" : title, systemImage: copied ? "checkmark" : "doc.on.doc").font(.caption)
        }
        .buttonStyle(.borderless)
        .task(id: copied) {
            if copied { try? await Task.sleep(for: .seconds(1.5)); copied = false }
        }
    }
}

private struct WorkspaceCodeBlock: View {
    let text: String
    let language: String
    let size: CGFloat
    @State private var wrap: Bool?
    @State private var narrow = false
    private var wrapped: Bool { wrap ?? narrow }
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(verbatim: language.isEmpty ? "Code" : language).font(.caption.weight(.medium)).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Button(wrapped ? "Unwrap" : "Wrap") { wrap = !wrapped }.buttonStyle(.borderless).font(.caption)
                    .accessibilityLabel(wrapped ? "Show code lines without wrapping" : "Wrap long code lines")
                ReplyCopyButton(title: "Copy code", text: text)
            }
            Divider()
            if wrapped {
                code.fixedSize(horizontal: false, vertical: true)
            } else {
                ScrollView(.horizontal) { code.fixedSize() }
            }
        }
        .padding(12).background(WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 10))
        .background(GeometryReader { geometry in
            Color.clear.onChange(of: geometry.size.width, initial: true) { narrow = geometry.size.width < 430 }
        })
    }

    private var code: some View {
        Text(verbatim: text).font(.system(size: size - 2, design: .monospaced)).lineSpacing(3).textSelection(.enabled)
    }
}

/// A local editor. Kept versions live with the message but do not become conversation history.
struct WorkspaceReplyEditor: View {
    private enum Layout: String, CaseIterable { case edit = "Edit", compare = "Compare", changes = "Changes", preview = "Preview" }
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: WorkspaceModel
    let threadID: UUID
    let folder: URL
    @State private var message: WorkspaceMessage
    @State private var text: String
    @State private var selected: UUID?
    @State private var layout: Layout = .edit
    @State private var exported: String?
    @State private var copied = false
    @State private var confirming = false
    @State private var deleting = false
    @State private var replacing = false
    @State private var issue: String?
    private var source: String { "edit-" + message.id.uuidString }
    private var versions: [WorkspaceMessage.Version] { message.versions ?? [] }
    private var full: Bool { versions.count == WorkspaceMessage.versionLimit }
    private var base: String { versions.first { $0.id == selected }?.text ?? message.text }
    private var dirty: Bool { text != base && text != exported }
    private var writable: Bool { model.thread(threadID)?.archived == false }

    init(model: WorkspaceModel, threadID: UUID, message: WorkspaceMessage, folder: URL) {
        self.model = model
        self.threadID = threadID
        self.folder = folder
        _message = State(initialValue: message)
        _selected = State(initialValue: message.versions?.last?.id)
        _text = State(initialValue: message.versions?.last?.text ?? message.text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text("Edit a copy").font(.title2.weight(.semibold))
                Spacer()
                Picker("View", selection: $layout) {
                    ForEach(Layout.allCases, id: \.self) { item in Text(item.rawValue).tag(item) }
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
                SpeakReplyButton(source: source, text: text)
            }
            HStack {
                Menu {
                    Button("Original message") { select(nil) }
                    ForEach(Array(versions.enumerated().reversed()), id: \.element.id) { index, version in
                        Button("Version \(index + 1) · \(version.date.formatted(date: .abbreviated, time: .standard))") {
                            select(version)
                        }
                    }
                } label: {
                    if let index = versions.firstIndex(where: { $0.id == selected }) {
                        Label("Version \(index + 1)", systemImage: "clock.arrow.circlepath")
                    } else { Label("Original", systemImage: "doc.text") }
                }
                .disabled(dirty || versions.isEmpty).fixedSize()
                .help(dirty ? "Keep or revert changes before switching versions." : "Open another version")
                if selected != nil && writable {
                    Button { deleting = true } label: { Image(systemName: "trash") }
                        .accessibilityLabel("Delete this version").disabled(dirty)
                }
                Spacer()
                Button("Revert") { text = base; issue = nil }.disabled(text == base)
                if writable {
                    Button(full ? "Keep version…" : "Keep version") {
                        if full { replacing = true } else { keep() }
                    }.disabled(text == base).keyboardShortcut("s", modifiers: [.command])
                }
            }
            HStack(spacing: 12) {
                if layout == .compare {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Original message").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                        ScrollView {
                            Text(verbatim: message.text).font(.system(size: 14)).lineSpacing(4)
                                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(12)
                        }.background(WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 10))
                    }
                }
                if layout == .changes {
                    WorkspaceDiffView(original: message.text, edited: text)
                } else if layout == .preview {
                    ScrollView {
                        WorkspaceReplyView(text).frame(maxWidth: .infinity, alignment: .leading).padding(13)
                    }.background(WorkspacePalette.paper, in: RoundedRectangle(cornerRadius: 10))
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        if layout == .compare {
                            Text("Editable copy").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                        }
                        TextEditor(text: $text)
                            .font(.system(size: layout == .compare ? 14 : 15)).lineSpacing(4)
                            .scrollContentBackground(.hidden)
                            .padding(10)
                            .background(WorkspacePalette.paper, in: RoundedRectangle(cornerRadius: 10))
                            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(WorkspacePalette.line))
                            .accessibilityLabel("Editable reply")
                    }
                }
            }
            if let issue { Text(issue).foregroundStyle(.orange).font(.callout) }
            else {
                Text(writable ? "Keep up to eight versions on this Mac. Only the original goes into model requests and chat transcripts." : "This chat is archived. You can still copy or export your edits.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Text("\(text.split(whereSeparator: \.isWhitespace).count) words · \(text.count) characters")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Close") {
                    if dirty { confirming = true } else { dismiss() }
                }.keyboardShortcut(.cancelAction)
                Menu(exported == text ? "Saved" : "Save as…") {
                    Button("Plain text…") { export(markdown: false) }
                    Button("Markdown…") { export(markdown: true) }
                    Divider()
                    Button("Save to Today → Saved") {
                        if model.saved.capture(text, origin: .chat) {
                            exported = text
                            issue = nil
                        } else { issue = model.saved.issue ?? "Couldn’t save to Today." }
                    }
                }.fixedSize().disabled(text.isEmpty)
                Button {
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString(text, forType: .string)
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.borderedProminent).tint(WorkspacePalette.button).disabled(text.isEmpty)
            }
        }
        .padding(20).frame(width: 625, height: 482)
        .interactiveDismissDisabled(dirty)
        .onChange(of: text) {
            copied = false
            issue = nil
            if ReplySpeaker.shared.source == source { ReplySpeaker.shared.stop() }
        }
        .onDisappear { if ReplySpeaker.shared.source == source { ReplySpeaker.shared.stop() } }
        .alert("Discard your changes?", isPresented: $confirming) {
            Button("Keep editing", role: .cancel) {}
            Button("Discard", role: .destructive) { dismiss() }
        } message: { Text("The original message and kept versions will stay in your chat.") }
        .alert("Replace the oldest version?", isPresented: $replacing) {
            Button("Cancel", role: .cancel) {}
            Button("Replace Version 1", role: .destructive) {
                if let oldest = versions.first { keep(replacing: oldest.id) }
            }
        } message: {
            Text("All eight slots are full. Keeping this edit will remove Version 1 and leave the original message intact. Choose Cancel and Save as… to keep all versions.")
        }
        .alert("Delete this version?", isPresented: $deleting) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                guard let version = selected,
                      let result = model.editVersion(in: threadID, message: message, removing: version) else {
                    issue = model.error ?? "Couldn’t delete this version."
                    return
                }
                message = result
                select(result.versions?.last)
            }
        } message: { Text("The original and other versions will stay in your chat.") }
    }

    private func select(_ version: WorkspaceMessage.Version?) {
        selected = version?.id
        text = version?.text ?? message.text
        issue = nil
    }

    private func keep(replacing version: UUID? = nil) {
        guard let result = model.editVersion(in: threadID, message: message, keeping: text, removing: version) else {
            issue = model.error ?? "Couldn’t keep this version."
            return
        }
        message = result
        select(result.versions?.last)
    }

    private func export(markdown: Bool) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [markdown ? UTType(filenameExtension: "md") ?? .plainText : .plainText]
        panel.nameFieldStringValue = markdown ? "Draft.md" : "Draft.txt"
        panel.directoryURL = folder
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        do {
            try text.write(to: destination, atomically: true, encoding: .utf8)
            exported = text
            issue = nil
        } catch { issue = error.localizedDescription }
    }
}
