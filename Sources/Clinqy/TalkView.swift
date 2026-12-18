import SwiftUI

struct TalkView: View {
    @ObservedObject var controller: WorkspaceController
    @StateObject private var session = TalkSession()
    @ObservedObject private var voice = Voice.shared
    @ObservedObject private var speaker = ReplySpeaker.shared
    @State private var savedDraft: SavedDraft?
    @State private var clearing = false
    @FocusState private var editing: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                WorkspaceIconButton(symbol: "chevron.left", label: "Back to Voice") { controller.destination = .voice }
                Text("Talk").font(.title2.weight(.semibold))
                Spacer()
                Text(session.provider.displayName).font(.callout).foregroundStyle(.secondary)
                    .lineLimit(1).help(session.modelID)
                if !session.turns.isEmpty {
                    Button("Clear") { session.suspend(); clearing = true }
                }
            }.padding(.horizontal, 22).frame(height: 62)
            Divider()
            GeometryReader { bounds in
                let compact = bounds.size.height < 490 || bounds.size.width < 495
                VStack(spacing: compact ? 10 : 18) {
                    transcript(compact: compact)
                    if let issue = session.issue {
                        Label(issue, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange).font(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                    controls(compact: compact)
                }
                .frame(maxWidth: 590).padding(compact ? 15 : 24).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear {
            session.workspace = controller
            controller.talk = session
            if let initial = controller.pendingTalkQuestion {
                controller.pendingTalkQuestion = nil
                if session.typeQuestion(initial) { editing = true }
            }
        }
        .onDisappear {
            session.suspend(clear: true)
            if controller.talk === session { controller.talk = nil }
        }
        .onChange(of: editing) { if editing, case .countdown = session.phase { session.suspend() } }
        .onChange(of: voice.draftOwner) { session.ownershipChanged() }
        .onChange(of: speaker.source) { session.ownershipChanged() }
        .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.screenIsLocked"))) { _ in session.suspend() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in session.suspend() }
        .sheet(item: $savedDraft) { draft in SavedNoteEditor(store: controller.model.saved, draft: draft) }
        .alert("Clear this conversation?", isPresented: $clearing) {
            Button("Cancel", role: .cancel) {}
            Button("Clear", role: .destructive) { session.suspend(clear: true) }
        } message: { Text("Notes you explicitly saved will stay in Saved.") }
    }

    @ViewBuilder private func transcript(compact: Bool) -> some View {
        if session.turns.isEmpty && session.phase == .ready {
            VStack(spacing: compact ? 10 : 18) {
                TalkWave(level: 0.28, moving: false).frame(height: compact ? 50 : 94)
                Text("What’s on your mind?").font(.system(size: compact ? 22 : 28, weight: .semibold))
                Text("Ask a question and hear the reply. Speech is transcribed on this Mac. Your question and up to four earlier exchanges go to \(session.provider.displayName).")
                    .font(.body).lineSpacing(3).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("No Mac actions. Leaving Talk clears this view.").font(.callout.weight(.medium))
                    .foregroundStyle(WorkspacePalette.tint)
            }.multilineTextAlignment(.center).frame(maxWidth: 425, maxHeight: .infinity)
        } else {
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 20) {
                        ForEach(session.turns) { turn in
                            VStack(alignment: .leading, spacing: 9) {
                                prompt(turn.question)
                                HStack(spacing: 8) {
                                    WorkspaceAvatar(name: "Clinqy", size: 21)
                                    Text("Clinqy").font(.callout.weight(.semibold))
                                    Spacer()
                                    Button {
                                        session.suspend()
                                        savedDraft = SavedDraft(text: turn.answer, origin: .chat)
                                    } label: { Image(systemName: "bookmark") }.help("Save this reply")
                                    Button {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(turn.answer, forType: .string)
                                    } label: { Image(systemName: "doc.on.doc") }.help("Copy reply")
                                    if session.phase == .ready || session.phase == .review {
                                        SpeakReplyButton(source: turn.id.uuidString, text: turn.answer)
                                    }
                                }.buttonStyle(.plain).foregroundStyle(.secondary)
                                Text(verbatim: turn.answer).font(.system(size: 15)).lineSpacing(4).textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        if session.phase == .answering {
                            prompt(session.question)
                            if session.liveAnswer.isEmpty {
                                ProgressView("Thinking…").controlSize(.small)
                            } else {
                                Text(verbatim: session.liveAnswer).lineSpacing(4)
                            }
                        } else if session.phase == .listening, voice.draftOwner == session.owner {
                            Text(voice.transcript.isEmpty ? "Say something…" : voice.transcript)
                                .font(.title3).foregroundStyle(.secondary)
                        }
                        Color.clear.frame(height: 1).id("latest")
                    }.padding(.horizontal, 3)
                }.defaultScrollAnchor(.bottom)
                    .onChange(of: session.phase) { reader.scrollTo("latest", anchor: .bottom) }
                    .onChange(of: session.liveAnswer) { reader.scrollTo("latest", anchor: .bottom) }
                    .onChange(of: voice.transcript) { if session.phase == .listening { reader.scrollTo("latest", anchor: .bottom) } }
            }
        }
    }

    private func prompt(_ text: String) -> some View {
        Text(verbatim: text).textSelection(.enabled).padding(.vertical, 9).padding(.horizontal, 12)
            .background(WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 13))
            .frame(maxWidth: .infinity, alignment: .trailing)
    }

    @ViewBuilder private func controls(compact: Bool) -> some View {
        VStack(spacing: compact ? 10 : 13) {
            switch session.phase {
            case .ready:
                if WorkspaceTextReply.supported(by: session.provider) {
                    if session.remaining > 0 {
                        Button("Stop hands-free", action: { session.suspend() })
                    } else {
                        Toggle("Hands-free", isOn: $session.handsFree).toggleStyle(.switch).controlSize(.small)
                        Text(session.handsFree ? "Sends each transcript after 3 seconds and listens again after the reply. Up to 6 questions. Say “stop” while listening to end." : "Review your words before each question is sent.")
                            .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack {
                            Button(action: session.start) {
                                Label(session.handsFree ? "Start hands-free" : session.turns.isEmpty ? "Start talking" : "Ask another question", systemImage: "mic.fill")
                                    .fontWeight(.medium).padding(.horizontal, 6)
                            }.buttonStyle(.borderedProminent).tint(WorkspacePalette.button).controlSize(.large)
                                .disabled(voice.busy || speaker.source != nil)
                            if !session.handsFree {
                                Button("Type instead") { if session.typeQuestion() { editing = true } }
                                    .controlSize(.large)
                            }
                        }
                    }
                } else {
                    Text("Choose a provider with text-only replies in Settings to use Talk.")
                    Button("Open Settings") { controller.model.openSettings() }
                }
            case .listening:
                if voice.draftOwner == session.owner {
                    TalkWave(level: voice.level, moving: voice.isListening).frame(height: 40)
                    HStack {
                        Button("Cancel") { session.suspend() }.keyboardShortcut(.cancelAction)
                        Button(voice.starting ? "Opening microphone…" : voice.isTranscribing ? "Finishing…" : "Finish speaking",
                               action: session.finishListening).disabled(!voice.isListening)
                            .buttonStyle(.borderedProminent).tint(WorkspacePalette.button)
                    }
                }
            case .review, .countdown:
                if case .countdown(let seconds) = session.phase {
                    HStack {
                        Text("Sending in \(seconds) seconds").monospacedDigit()
                        Spacer()
                        Button("Hold & edit") { session.suspend(); editing = true }
                    }
                }
                TextEditor(text: Binding(get: { session.question }, set: { session.edit($0) }))
                    .font(.body).scrollContentBackground(.hidden).frame(height: compact ? 65 : 90).padding(9)
                    .background(WorkspacePalette.paper, in: RoundedRectangle(cornerRadius: 9))
                    .focused($editing).accessibilityLabel("Review your question")
                HStack {
                    Button("Discard", action: session.discard).keyboardShortcut(.cancelAction)
                    Spacer()
                    if session.phase == .review {
                        Button("Send question", action: session.send).keyboardShortcut(.return, modifiers: .command)
                            .buttonStyle(.borderedProminent).tint(WorkspacePalette.button)
                            .disabled(session.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            case .answering:
                Button("Stop reply") { session.suspend() }.keyboardShortcut(.cancelAction)
            case .speaking:
                ProgressView(value: speaker.progress)
                HStack {
                    Button("Stop") { session.suspend() }.keyboardShortcut(.cancelAction)
                    Button(speaker.paused ? "Resume" : "Pause") { if speaker.source == session.voiceID { speaker.togglePause() } }
                    Button("Interrupt & ask", action: session.start)
                        .buttonStyle(.borderedProminent).tint(WorkspacePalette.button)
                }
            }
        }
        .frame(maxWidth: .infinity).padding(compact ? 12 : 18)
        .background(WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 16))
    }
}

private struct TalkWave: View {
    let level: CGFloat
    let moving: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24, paused: !moving || reduceMotion)) { time in
            let phase = moving && !reduceMotion ? time.date.timeIntervalSinceReferenceDate * 6 : 0
            Canvas { context, size in
                let count = 33
                let width = min(size.width / CGFloat(count), 6)
                let left = (size.width - CGFloat(count) * width) / 2
                for i in 0..<count {
                    let fraction = Double(i) / Double(count - 1)
                    let wave = abs(sin(fraction * .pi * 3 + phase)) * 0.6 + 0.4
                    let amplitude = sin(fraction * .pi) * wave * min(1, 0.25 + Double(level) * 2.4)
                    let height = 4 + (size.height - 4) * amplitude
                    let rect = CGRect(x: left + CGFloat(i) * width, y: (size.height - height) / 2, width: width * 0.62, height: height)
                    context.fill(Path(roundedRect: rect, cornerRadius: width / 2),
                                 with: .color(WorkspacePalette.tint.opacity(0.55 + 0.45 * wave)))
                }
            }
        }.accessibilityHidden(true)
    }
}
