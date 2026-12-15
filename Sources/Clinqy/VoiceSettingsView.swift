import AVFoundation
import SwiftUI

struct VoiceSettingsView: View {
    var openTalk: () -> Void = {}
    @AppStorage("speakLocalAnswers") private var speak = false
    @AppStorage("disableVoiceFollowUp") private var disableFollowUp = false
    @AppStorage("hideReplyCaptions") private var hideCaptions = false
    @AppStorage("replySpeed") private var speed = 1.0
    @AppStorage("reviewDictation") private var reviewDictation = false
    @ObservedObject private var speaker = ReplySpeaker.shared
    private var canFollowUp: Bool {
        !["off", "0", "no", "false"].contains((Config.value("FOLLOW_UP") ?? "on").lowercased())
    }

    private var talkHint: String {
        let key = Config.value("TALK_HOTKEY") ?? Config.value("HOTKEY") ?? "⌃⌥"
        if ["off", "none", "disabled"].contains(key.lowercased()) {
            return "Push to talk is off. Open Talk for a conversation, or Live to work with a window."
        }
        return "Hold \(key) and release to start a task. Open Talk for conversation only, or Live to work with a window."
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Voice", systemImage: "waveform").font(.title2.weight(.semibold))
                Spacer()
                Button { LiveCompanion.shared.show() } label: {
                    Label("Live", systemImage: "waveform.and.magnifyingglass")
                }
                .help("Open Live to ask about a window or give a command")
                Button(action: openTalk) { Label("Open Talk", systemImage: "waveform.circle") }
                    .buttonStyle(.borderedProminent).tint(WorkspacePalette.button)
                    .help("Have a voice conversation without starting a Mac task")
            }
            .padding(.horizontal, 24).frame(height: 65)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text(talkHint)
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    VoiceInputView()
                    Divider()
                    VStack(spacing: 16) {
                        option("Speak replies", "Read a short answer after a live voice request. Requests from Telegram and scheduled tasks stay silent.", $speak)
                        Divider()
                        option("Show live captions", "Show the current words alongside pause and stop controls.", Binding(get: { !hideCaptions }, set: { hideCaptions = !$0 }))
                        Divider()
                        option("Listen for a follow-up", canFollowUp ? "After the answer, listen for five seconds. Silence closes the microphone." : "FOLLOW_UP is turned off in your configuration.",
                               Binding(get: { canFollowUp && !disableFollowUp }, set: { disableFollowUp = !$0 })).disabled(!canFollowUp)
                    }
                    .padding(18).background(WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 14))
                    Text("Playback").font(.headline)
                    ReplyVoicePicker()
                    HStack {
                        Text("Speed")
                        Slider(value: $speed, in: 0.7...1.4, step: 0.05).accessibilityLabel("Speaking rate")
                        Text("\(speed, specifier: "%.2f")×").monospacedDigit().frame(width: 50)
                        Button("Reset") { speed = 1 }
                    }
                    Text("Playback uses macOS speech voices. Starting the microphone or locking your Mac stops playback. With spoken replies on, people nearby may hear the answer.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Divider()
                    Label("Dictation", systemImage: "text.cursor").font(.headline)
                    option("Always review before copying", "Use \(Config.value("DICTATE_HOTKEY") ?? "fn+ctrl") for dictation. When off, Clinqy inserts text only into the original, unchanged field. Unsupported fields always open a local review.", $reviewDictation)
                }
                .frame(maxWidth: 570, alignment: .leading)
                .padding(24).frame(maxWidth: .infinity)
            }
        }
        .onDisappear { if speaker.source == "preview" { speaker.stop() } }
    }

    private func option(_ title: String, _ detail: String, _ value: Binding<Bool>) -> some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).fontWeight(.medium)
                Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Toggle(title, isOn: value).labelsHidden().toggleStyle(.switch).tint(WorkspacePalette.button)
        }
    }
}

struct ReplyVoicePicker: View {
    @AppStorage("replyVoice") private var fixed = ""
    @State private var language = ""
    @State private var voices: [AVSpeechSynthesisVoice] = []
    @State private var choices: [String: String] = [:]
    @State private var unavailable = false
    @ObservedObject private var speaker = ReplySpeaker.shared

    private var languages: [String] {
        Set(voices.map { ReplyLanguage.base($0.language) }).sorted { name($0) < name($1) }
    }
    private var matches: [AVSpeechSynthesisVoice] {
        voices.filter { ReplyLanguage.base($0.language) == language }
    }
    private func name(_ code: String) -> String {
        Locale.current.localizedString(forIdentifier: code) ?? code
    }
    private func stop() {
        if speaker.source == "preview" { speaker.stop() }
        unavailable = false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Voice", selection: $fixed) {
                Text("Match the reply language").tag("")
                if !fixed.isEmpty && !voices.contains(where: { $0.identifier == fixed }) { Text("Unavailable voice").tag(fixed) }
                ForEach(voices, id: \.identifier) { voice in
                    Text("\(voice.name) · \(name(voice.language))").tag(voice.identifier)
                }
            }
            .onChange(of: fixed) { stop() }
            if fixed.isEmpty && !language.isEmpty {
                Text("Clinqy detects each reply’s language on this Mac. Choose a preferred voice for any language below.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Picker("Language", selection: $language) {
                    ForEach(languages, id: \.self) { code in Text(name(code)).tag(code) }
                }.onChange(of: language) { stop() }
                Picker("Preferred voice", selection: Binding(
                    get: { matches.first(where: { $0.identifier == choices[language] })?.identifier ?? "" },
                    set: { id in
                        stop()
                        choices[language] = id.isEmpty ? nil : id
                        UserDefaults.standard.set(choices, forKey: ReplyLanguage.key)
                    }
                )) {
                    Text("macOS default").tag("")
                    ForEach(matches, id: \.identifier) { item in
                        Text("\(item.name) · \(name(item.language))").tag(item.identifier)
                    }
                }
            }
            let preview = speaker.source == "preview"
            HStack {
                Button {
                    if preview { stop(); return }
                    let voice = fixed.isEmpty
                        ? ReplySpeaker.voice(for: "", prefs: .standard, language: language)
                        : voices.first(where: { $0.identifier == fixed })
                    guard let voice else { unavailable = true; return }
                    unavailable = !speaker.play(ReplyLanguage.sample(voice.language), source: "preview", previewVoice: voice)
                } label: {
                    Label(preview ? "Stop preview" : "Preview voice", systemImage: preview ? "stop.fill" : "play.fill")
                }.disabled(voices.isEmpty)
                if fixed.isEmpty && !choices.isEmpty {
                    Text("\(choices.count) saved").font(.caption).foregroundStyle(.secondary)
                }
            }
            if unavailable {
                Text("Can’t play the preview. Finish recording or choose an available voice.").font(.callout).foregroundStyle(.secondary)
            }
        }.onAppear {
            voices = AVSpeechSynthesisVoice.speechVoices().sorted { ($0.language, $0.name, $0.identifier) < ($1.language, $1.name, $1.identifier) }
            choices = UserDefaults.standard.dictionary(forKey: ReplyLanguage.key) as? [String: String] ?? [:]
            let code = ReplyLanguage.base(ReplyLanguage.fallback(input: SpeechModel.language, system: Locale.current.identifier(.bcp47)))
            language = languages.contains(code) ? code : languages.first ?? ""
        }
    }
}
