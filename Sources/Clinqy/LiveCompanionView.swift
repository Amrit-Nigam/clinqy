import SwiftUI

@MainActor final class LivePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { LiveCompanion.shared.stop() }

    init(controller: LiveCompanion) {
        let area = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 800, height: 600)
        super.init(contentRect: NSRect(x: area.maxX - 420, y: area.maxY - 384, width: 400, height: 360),
                   styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        level = .floating
        hidesOnDeactivate = false
        isMovableByWindowBackground = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        sharingType = .none
        hasShadow = true
        backgroundColor = .clear
        isOpaque = false
        contentView = NSHostingView(rootView: LiveView(live: controller))
    }
}

private struct LiveView: View {
    @ObservedObject var live: LiveCompanion
    @ObservedObject var voice = Voice.shared
    @FocusState private var focused: Bool

    @Environment(\.colorScheme) private var scheme
    private var tint: Color { scheme == .dark ? Color(red: 0.29, green: 0.89, blue: 0.80) : Color(red: 0.01, green: 0.39, blue: 0.36) }
    private var dictating: Bool { voice.draftOwner == live.voiceID }
    private var recording: Bool { live.listening || dictating }
    private var sharing: Bool { !live.sharing.isEmpty }
    private var canSend: Bool {
        !live.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !live.checkingWindow && !live.connecting
    }
    private var engine: String { live.realtimeEnabled ? "OpenAI Realtime" : live.provider.displayName }
    private var state: String {
        if dictating { return "Listening…" }
        if live.listening && live.status == "Ready" { return "Mic on · listening for speech" }
        return live.status
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            controls
            status
            content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            composer
            Text(live.realtimeEnabled ? "Mic audio and shared images go to OpenAI. The mic turns off after 90 seconds." :
                 "Questions and shared images go to " + engine + ". Exact commands run on this Mac.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(16).frame(width: 400, height: 360)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(.primary.opacity(0.13)))
        .onAppear { focused = true }
    }

    private var header: some View {
        HStack(spacing: 9) {
            Image(systemName: "waveform").font(.system(size: 15, weight: .bold)).foregroundStyle(tint)
                .frame(width: 28, height: 28).background(tint.opacity(0.13), in: RoundedRectangle(cornerRadius: 9))
            Text("Clinqy Live").font(.system(size: 15, weight: .semibold)).lineLimit(1).layoutPriority(1)
            Spacer(minLength: 0)
            Text(live.timing).font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
            Button(action: live.stop) {
                HStack(spacing: 5) {
                    Image(systemName: "stop.fill").font(.system(size: 9))
                    Text("Stop")
                }.padding(.horizontal, 9).padding(.vertical, 5)
                    .background(.primary.opacity(0.08), in: Capsule())
            }
            .buttonStyle(.plain).keyboardShortcut(.cancelAction)
            .help("Stop the conversation, mic and sharing (Esc)")
            Button(action: live.close) { Image(systemName: "xmark.circle.fill").font(.body).foregroundStyle(.secondary) }
                .buttonStyle(.plain).accessibilityLabel("Close Live and stop sharing")
        }
    }

    private var controls: some View {
        HStack(spacing: 6) {
            Menu {
                Button(live.provider.displayName) { if live.realtimeEnabled { live.toggleRealtime() } }
                Button("OpenAI Realtime · billed to API key") {
                    if !live.realtimeEnabled { live.toggleRealtime() }
                }
            } label: { Text(engine).lineLimit(1) }
                .disabled(live.checkingWindow).fixedSize().help("Change provider. Switching ends the current session.")
            Spacer(minLength: 0)
            Button(action: live.toggleSharing) {
                Label(sharing ? "End sharing" : "Share " + (live.frontName.isEmpty ? "window" : live.frontName),
                      systemImage: sharing ? "stop.circle.fill" : "macwindow").lineLimit(1)
            }
            .disabled((!sharing && live.frontName.isEmpty) || live.connecting)
            .help(sharing ? "Stop sharing " + live.sharing + " and end the session." :
                  "Share only the focused window with " + engine + " when you ask. Changing windows ends the session.")
        }
    }

    private var status: some View {
        HStack(spacing: 6) {
            Circle().fill(recording ? Color.red : live.busy ? Color.orange : tint).frame(width: 7, height: 7)
            Text(state).lineLimit(2).help(state).layoutPriority(1)
            Spacer(minLength: 0)
            if sharing {
                Label(live.sharing, systemImage: "rectangle.inset.filled").lineLimit(1)
                    .foregroundStyle(.orange).help("Sharing " + live.sharing)
            }
        }.font(.caption.weight(.medium))
    }

    @ViewBuilder private var content: some View {
        if !live.review.isEmpty {
            VStack(alignment: .leading, spacing: 7) {
                Label("Review action", systemImage: "hand.raised.fill").foregroundStyle(.orange)
                    .font(.caption.weight(.semibold))
                ScrollView {
                    Text(live.review).font(.body.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                    if live.status == "Screen control paused" {
                        Text(live.output).font(.caption).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                HStack {
                    Spacer()
                    Button("Dismiss", action: live.dismissReview)
                    Button("Approve", action: live.approve).buttonStyle(.borderedProminent).disabled(live.busy)
                }
            }.padding(11).background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
        } else if dictating || !live.output.isEmpty || !live.requestText.isEmpty || live.busy {
            ScrollView {
                VStack(alignment: .leading, spacing: 7) {
                    if dictating {
                        Text(voice.transcript.isEmpty ? "Speak now. Tap the mic again to finish." : voice.transcript)
                    } else {
                        if !live.requestText.isEmpty {
                            Text(live.requestText).font(.callout.weight(.medium)).foregroundStyle(.secondary)
                                .lineLimit(3).help(live.requestText)
                        }
                        if live.busy && live.output.isEmpty {
                            ProgressView().controlSize(.small)
                        } else {
                            Text(live.output).lineSpacing(3).textSelection(.enabled)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.id(live.requestText)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text(sharing ? "Ask about this window" : "Try a command")
                    .font(.headline)
                Text(sharing ? "Ask for directions or a suggested action to review." :
                     "Choose an example to edit, or share a window to ask about what you see.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    if sharing {
                        example("Summarize this", "text.alignleft")
                        example("What’s next?", "arrow.right.circle")
                    } else {
                        example("Open Safari", "safari")
                        example("Scroll down", "arrow.down.circle")
                    }
                }.disabled(!live.draft.isEmpty)
            }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(tint.opacity(0.065), in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private func example(_ text: String, _ icon: String) -> some View {
        Button { live.draft = text; focused = true } label: {
            Label(text, systemImage: icon).font(.callout.weight(.medium))
        }.help("Insert an example without sending it")
    }

    private var composer: some View {
        HStack(spacing: 9) {
            TextField("Ask or give a command", text: $live.draft)
                .textFieldStyle(.plain).focused($focused).onSubmit { live.submit() }
            Button(action: live.mic) {
                Image(systemName: recording ? "stop.circle.fill" : "mic.fill")
                    .foregroundStyle(recording ? Color.red : Color.primary).frame(width: 22, height: 25)
            }.buttonStyle(.plain).accessibilityLabel(recording ? "Turn microphone off" : "Speak")
                .disabled(!recording && (live.connecting || live.checkingWindow))
                .help(recording ? "Finish speaking" : live.realtimeEnabled ? "Stream speech to OpenAI" :
                        live.draft.isEmpty ? "Speak a request" : "Dictate into this draft")
            Button(action: live.submit) {
                Image(systemName: "arrow.up.circle.fill").font(.title).foregroundStyle(canSend ? tint : Color.secondary)
            }.buttonStyle(.plain).accessibilityLabel("Send").disabled(!canSend)
                .help(live.busy ? "Interrupt and send (Return)" : "Send (Return)")
        }.padding(.vertical, 8).padding(.horizontal, 11)
            .background(.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(focused ? tint.opacity(0.65) : Color.primary.opacity(0.1)))
    }
}
