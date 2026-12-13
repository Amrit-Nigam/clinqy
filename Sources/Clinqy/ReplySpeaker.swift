import AppKit
import AVFoundation
import SwiftUI

@MainActor
final class ReplySpeaker: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    static let shared = ReplySpeaker()
    @Published private(set) var source: String?
    @Published private(set) var paused = false
    @Published private(set) var caption = ""
    @Published private(set) var progress = 0.0
    @Published private(set) var sentence = 0
    private var navigation: SpeechNavigation?
    private var offset = 0
    private var automatic = false
    var sentenceCount: Int { navigation?.count ?? 0 }
    private let synth = AVSpeechSynthesizer()
    private var current: AVSpeechUtterance?
    private var completion: (() -> Void)?
    private var panel: NSPanel?
    private var monitor: Timer?
    private(set) var generation = 0
    var microphoneBusy: () -> Bool = { false }
    var enabled: Bool { UserDefaults.standard.bool(forKey: "speakLocalAnswers") }
    var followUp: Bool {
        !["off", "0", "no", "false"].contains((Config.value("FOLLOW_UP") ?? "on").lowercased()) &&
        !UserDefaults.standard.bool(forKey: "disableVoiceFollowUp")
    }

    private override init() {
        super.init()
        synth.delegate = self
    }

    @discardableResult
    func play(_ raw: String, source: String, automatic: Bool = false, previewVoice: AVSpeechSynthesisVoice? = nil, finished: (() -> Void)? = nil) -> Bool {
        guard !Safety.screenLocked, !microphoneBusy(), !automatic || (enabled && !Safety.micInUse) else { return false }
        let text = ReplySpeech.prepare(raw, automatic: automatic)
        guard !text.isEmpty else { return false }
        stop()
        let line = AVSpeechUtterance(string: text)
        let prefs = UserDefaults.standard
        line.voice = previewVoice ?? Self.voice(for: text, prefs: prefs)
        let speed = prefs.float(forKey: "replySpeed")
        line.rate = AVSpeechUtteranceDefaultSpeechRate * (speed == 0 ? 1 : min(1.4, max(0.7, speed)))
        navigation = SpeechNavigation(text)
        self.automatic = automatic
        current = line
        self.source = source
        completion = finished
        caption = ReplySpeech.caption(text, at: NSRange(location: 0, length: 0))
        present()
        monitor = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if Safety.screenLocked || self.microphoneBusy() || (automatic && (!self.enabled || Safety.micInUse)) {
                    self.stop()
                }
            }
        }
        synth.speak(line)
        return true
    }

    static func voice(for text: String, prefs: UserDefaults, language: String? = nil) -> AVSpeechSynthesisVoice? {
        if language == nil, let id = prefs.string(forKey: "replyVoice"), !id.isEmpty,
           let fixed = AVSpeechSynthesisVoice(identifier: id) { return fixed }
        let fallback = ReplyLanguage.fallback(input: SpeechModel.language, system: Locale.current.identifier(.bcp47))
        let detected = language ?? ReplyLanguage.detect(text, fallback: fallback)
        let saved = prefs.dictionary(forKey: ReplyLanguage.key) as? [String: String] ?? [:]
        if let id = saved[ReplyLanguage.base(detected)], let voice = AVSpeechSynthesisVoice(identifier: id),
           ReplyLanguage.base(voice.language) == ReplyLanguage.base(detected) { return voice }
        let installed = Set(AVSpeechSynthesisVoice.speechVoices().map(\.language)).sorted()
        guard let locale = ReplyLanguage.choose(detected, installed: installed, preferred: [fallback] + Locale.preferredLanguages)
        else { return nil }
        return AVSpeechSynthesisVoice(language: locale)
    }

    /// Keep the source and completion intact. In particular, cancelling the old
    /// utterance must never advance a walkthrough or reopen a hands-free mic.
    func jump(to number: Int) {
        guard !paused, let old = current, let navigation, let part = navigation.remainder(from: number) else { return }
        guard !Safety.screenLocked, !microphoneBusy(), !automatic || (enabled && !Safety.micInUse) else { stop(); return }
        let replacement = AVSpeechUtterance(string: part.text)
        replacement.voice = old.voice
        replacement.rate = old.rate
        current = replacement
        offset = part.offset
        sentence = number
        progress = Double(offset) / Double(max(1, navigation.length))
        caption = ReplySpeech.caption(navigation.text, at: NSRange(location: offset, length: 0))
        synth.stopSpeaking(at: .immediate)
        synth.speak(replacement)
    }

    func togglePause() {
        if paused {
            if synth.continueSpeaking() { paused = false }
        } else if synth.pauseSpeaking(at: .immediate) { paused = true }
    }

    func stop() {
        clear()
        synth.stopSpeaking(at: .immediate)
    }

    private func clear() {
        generation &+= 1
        monitor?.invalidate()
        monitor = nil
        panel?.orderOut(nil)
        current = nil
        navigation = nil
        offset = 0
        sentence = 0
        automatic = false
        completion = nil
        paused = false
        caption = ""
        progress = 0
        source = nil
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, willSpeakRangeOfSpeechString range: NSRange, utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            guard let self, self.current === utterance else { return }
            guard let navigation = self.navigation, range.location != NSNotFound,
                  range.location <= navigation.length - self.offset else { return }
            let position = NSRange(location: self.offset + range.location, length: range.length)
            guard Range(position, in: navigation.text) != nil else { return }
            self.caption = ReplySpeech.caption(navigation.text, at: position)
            let index = navigation.sentence(at: position.location)
            if self.sentence != index { self.sentence = index }
            self.progress = Double(NSMaxRange(position)) / Double(max(1, navigation.length))
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            guard let self, self.current === utterance else { return }
            let done = self.completion
            self.clear()
            done?()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            guard self?.current === utterance else { return }
            self?.clear()
        }
    }

    private func present() {
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main else { return }
        let frame = screen.visibleFrame
        let width = min(sentenceCount > 1 ? 530 : 465, frame.width - 24)
        if panel == nil {
            let hud = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            hud.sharingType = .none
            hud.isOpaque = false
            hud.backgroundColor = .clear
            hud.hasShadow = true
            hud.hidesOnDeactivate = false
            hud.level = .floating
            hud.isMovableByWindowBackground = true
            hud.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            hud.contentView = NSHostingView(rootView: ReplyPlaybackHUD(speaker: self))
            panel = hud
        }
        panel?.setFrame(NSRect(x: frame.midX - width/2, y: frame.minY + 24, width: width, height: 86), display: true)
        panel?.orderFrontRegardless()
    }
}

private struct ReplyPlaybackHUD: View {
    @ObservedObject var speaker: ReplySpeaker
    @AppStorage("hideReplyCaptions") var hideCaptions = false
    var body: some View {
        HStack(spacing: 13) {
            Image(systemName: "waveform").font(.title2).foregroundStyle(WorkspacePalette.tint)
            VStack(alignment: .leading, spacing: 6) {
                Text(hideCaptions ? (speaker.paused ? "Paused" : "Clinqy is speaking") : speaker.caption)
                    .font(.system(size: 13, weight: .medium)).lineLimit(2).frame(height: 36, alignment: .leading)
                HStack(spacing: 8) {
                    ProgressView(value: speaker.progress).progressViewStyle(.linear).tint(WorkspacePalette.tint)
                    if speaker.sentenceCount > 1 {
                        Text("\(speaker.sentence + 1)/\(speaker.sentenceCount)").monospacedDigit().font(.caption2)
                            .foregroundStyle(.secondary).fixedSize()
                            .accessibilityLabel("Sentence \(speaker.sentence + 1) of \(speaker.sentenceCount)")
                    }
                }
            }
            if speaker.sentenceCount > 1 {
                WorkspaceIconButton(symbol: "backward.end.fill", label: speaker.sentence == 0 ? "Restart reply" : "Previous sentence") {
                    speaker.jump(to: max(0, speaker.sentence - 1))
                }.disabled(speaker.paused)
            }
            WorkspaceIconButton(symbol: speaker.paused ? "play.fill" : "pause.fill",
                                label: speaker.paused ? "Resume" : "Pause", action: speaker.togglePause)
            if speaker.sentenceCount > 1 {
                WorkspaceIconButton(symbol: "forward.end.fill", label: "Next sentence") {
                    speaker.jump(to: speaker.sentence + 1)
                }.disabled(speaker.paused || speaker.sentence + 1 >= speaker.sentenceCount)
            }
            WorkspaceIconButton(symbol: "stop.fill", label: "Stop speaking", action: speaker.stop)
        }
        .padding(.horizontal, 16).frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(WorkspacePalette.line))
        .padding(4)
    }
}

struct SpeakReplyButton: View {
    let source: String
    let text: String
    @ObservedObject private var speaker = ReplySpeaker.shared

    var body: some View {
        let playing = source == speaker.source
        let label = playing ? "Stop speaking" : "Read aloud"
        Button {
            if playing { speaker.stop() } else { speaker.play(text, source: source) }
        } label: {
            Image(systemName: playing ? "stop.fill" : "speaker.wave.2")
                .font(.system(size: 12)).frame(width: 21, height: 21).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(label).accessibilityLabel(label)
    }
}
