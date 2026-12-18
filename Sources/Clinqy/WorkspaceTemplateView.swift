import AppKit
import Combine
import SwiftUI

@MainActor
struct WorkspaceTemplateView: View {
    @ObservedObject private var controller: WorkspaceController
    @ObservedObject private var store: WorkspaceSaved
    @ObservedObject private var voice = Voice.shared
    @Environment(\.dismiss) private var dismiss
    @State private var values: [String: String] = [:]
    @State private var mode: WorkspaceReplyMode?
    @State private var saveIssue: String?

    private let original: WorkspaceSaved.Entry
    private let parsed: Result<WorkspaceTemplate, Error>
    private static let modes: [WorkspaceReplyMode] = [.ask, .draft, .draw]

    init(controller: WorkspaceController, store: WorkspaceSaved, original: WorkspaceSaved.Entry) {
        self.controller = controller
        self.store = store
        self.original = original
        parsed = Result { try WorkspaceTemplate(original.text) }
    }

    private var accessIssue: String? {
        if Safety.screenLocked { return "Unlock your Mac to use this template." }
        if voice.busy || voice.draftOwner != nil { return "Finish dictation before opening a new chat." }
        if !store.entries.contains(where: { $0.id == original.id && $0.revision == original.revision }) {
            return "The saved note changed. Reopen the template to use its latest version."
        }
        return nil
    }

    var body: some View {
        let access = accessIssue
        let template = try? parsed.get()
        let preview = access == nil ? template?.preview(values: values) : nil
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Use as template").font(.title2.weight(.semibold))
                Text("Review the request, then open it as an unsent draft in a new chat.").foregroundStyle(.secondary)
            }
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if access == nil, let template {
                        ForEach(template.fields, id: \.self) { field in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: field).font(.callout.weight(.medium))
                                TextField(field, text: Binding(
                                    get: { values[field, default: ""] },
                                    set: { values[field] = $0; saveIssue = nil }
                                ), axis: .vertical)
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                                .lineLimit(1...4)
                            }
                        }
                    }
                    if let text = preview?.text {
                        VStack(alignment: .leading, spacing: 7) {
                            Text("Request preview").font(.headline)
                            Text(verbatim: text)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12)
                                .background(WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                    if let issue = access ?? parseIssue ?? preview?.issue?.localizedDescription ?? saveIssue {
                        Label(issue, systemImage: "exclamationmark.triangle")
                            .font(.callout).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack {
                Picker("New chat mode", selection: $mode) {
                    Text("Choose a mode").tag(nil as WorkspaceReplyMode?)
                    ForEach(Self.modes, id: \.self) { option in
                        Text(option.rawValue).tag(Optional(option))
                    }
                }.fixedSize()
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button("Open unsent draft") { openDraft() }
                    .buttonStyle(.borderedProminent)
                    .tint(WorkspacePalette.button)
                    .disabled(mode == nil || preview?.text == nil || preview?.issue != nil)
            }
        }
        .padding(24)
        .frame(width: 550, height: 500)
        .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.screenIsLocked"))
            .receive(on: DispatchQueue.main)) { _ in
            dismiss()
        }
    }

    private var parseIssue: String? {
        if case .failure(let error) = parsed { return error.localizedDescription }
        return nil
    }

    private func openDraft() {
        if let issue = accessIssue { saveIssue = issue; return }
        guard let mode, Self.modes.contains(mode), let template = try? parsed.get() else { return }
        let preview = template.preview(values: values)
        guard preview.issue == nil, let text = preview.text else { return }
        if controller.model.create(name: "New chat", instructions: "", memory: "", mode: mode, starter: text) {
            dismiss()
            controller.show()
        } else {
            saveIssue = controller.model.error ?? "Couldn’t open a new chat."
        }
    }
}
