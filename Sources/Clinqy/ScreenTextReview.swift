import AppKit
import SwiftUI

struct ScreenTextReview: View {
    let image: CGImage?
    @State var text: String
    @State var question: String
    let redacted: Bool
    let problem: String?
    let needsPermission: Bool
    let controller: WorkspaceController
    let retry: () -> Void
    let dismiss: () -> Void

    @State private var intent: ScreenTextIntent = .explain
    @State private var language = ""
    @State private var issue: String?
    @State private var copied = false
    @State private var speechSource = UUID().uuidString

    private var usable: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.count <= WorkspaceSaved.limit &&
            Secrets.mask(text) == text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "text.viewfinder").font(.system(size: 22, weight: .medium)).foregroundStyle(WorkspacePalette.tint)
                Text("Read from Screen").font(.title2.bold())
                Spacer()
                Button("Select again", action: retry)
            }
            if let problem {
                Text(problem).lineSpacing(3).frame(maxHeight: .infinity, alignment: .center)
                HStack {
                    if needsPermission {
                        Button("Request access") { _ = CGRequestScreenCaptureAccess() }
                        Button("Open Settings") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    }
                    Spacer()
                    Button("Close", action: dismiss).keyboardShortcut(.cancelAction)
                }
            } else {
                if let image {
                    Image(decorative: image, scale: 1)
                        .resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: 105)
                        .background(WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 9))
                }
                if redacted {
                    Label("Possible credentials hidden. Review the text before using it.", systemImage: "lock.shield")
                        .foregroundStyle(.orange).font(.callout)
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Recognized text").font(.headline)
                        SpeakReplyButton(source: speechSource, text: text).disabled(!usable)
                        Spacer()
                        Button {
                            guard usable, !Safety.screenLocked else { return }
                            NSPasteboard.general.clearContents()
                            copied = NSPasteboard.general.setString(text, forType: .string)
                            if !copied { issue = "Couldn’t copy to the clipboard." }
                        } label: {
                            Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        }.buttonStyle(.link).disabled(!usable)
                        Button("Save for later…") {
                            guard usable, !Safety.screenLocked else { return }
                            guard controller.savedDraft == nil else {
                                issue = "Finish the open Saved note first."
                                return
                            }
                            controller.showSaved(.init(text: text, origin: .mac))
                            dismiss()
                        }.buttonStyle(.link).disabled(!usable).keyboardShortcut("s", modifiers: .command)
                    }
                    TextEditor(text: $text).font(.system(size: 14)).lineSpacing(3)
                        .scrollContentBackground(.hidden).padding(8).frame(minHeight: 78)
                        .background(WorkspacePalette.paper, in: RoundedRectangle(cornerRadius: 9))
                        .overlay(RoundedRectangle(cornerRadius: 9).stroke(WorkspacePalette.line))
                        .accessibilityLabel("Review and edit recognized text")
                        .onChange(of: text) { copied = false; issue = nil; stopReading() }
                }
                Picker("Use text for", selection: $intent) {
                    ForEach(ScreenTextIntent.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented).labelsHidden()
                if intent == .translate {
                    TextField("Translate into… (default English)", text: $language)
                } else {
                    TextField(intent == .explain ? "Ask a question about this text (optional)" : "Add instructions (optional)", text: $question)
                }
                if let issue {
                    Text(issue).font(.callout).foregroundStyle(.orange)
                } else if !usable && !text.isEmpty {
                    Text("Check for private credentials or shorten the text to 20,000 characters.").font(.callout).foregroundStyle(.orange)
                } else {
                    Text("Check for recognition errors. Only the edited text goes into the draft.").font(.callout).foregroundStyle(.secondary)
                }
                Divider()
                HStack {
                    Label("Read on this Mac", systemImage: "lock").foregroundStyle(.secondary).font(.callout)
                    Spacer()
                    Button("Discard", action: dismiss).keyboardShortcut(.cancelAction)
                    Button("Open \(intent.mode.rawValue) draft…", action: prepare)
                        .keyboardShortcut(.defaultAction).disabled(!usable)
                }
            }
        }
        .padding(22).background(WorkspacePalette.canvas)
        .onDisappear { stopReading() }
    }

    private func stopReading() {
        if ReplySpeaker.shared.source == speechSource { ReplySpeaker.shared.stop() }
    }

    private func prepare() {
        guard !Safety.screenLocked, usable else { return }
        guard Voice.shared.draftOwner == nil else { issue = "Finish dictating before opening another chat."; return }
        guard let starter = intent.starter(text, question: intent == .translate ? language : question) else {
            issue = "Remove credentials and keep instructions under 2,000 characters."
            return
        }
        let model = controller.model
        guard model.create(name: "New chat", instructions: "", memory: "", mode: intent.mode, starter: starter) else {
            issue = model.error
            return
        }
        controller.show()
        dismiss()
    }
}
