import SwiftUI
import Speech

struct VoiceInputView: View {
    @ObservedObject private var model = SpeechModel.shared
    @ObservedObject private var voice = Voice.shared
    @AppStorage("voiceLanguage") private var language = Config.value("VOICE_LANGUAGE") ?? "auto"
    @AppStorage(VoiceWord.key) private var vocabulary = Data()
    @State private var practiceID = UUID()
    @State private var sample = ""
    @State private var showWords = false
    @State private var tried = false
    @State private var additional = [String]()

    private var practicing: Bool { voice.draftOwner == practiceID }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Speech input", systemImage: "mic").font(.headline)
            Picker("Language", selection: $language) {
                ForEach(SpeechModel.languages, id: \.code) { entry in
                    Text(entry.name).tag(entry.code)
                }
                if !additional.isEmpty {
                    Divider()
                    ForEach(additional, id: \.self) { id in
                        Text(Locale.current.localizedString(forIdentifier: id) ?? id).tag(id)
                    }
                }
                if !additional.contains(language) && !SpeechModel.languages.contains(where: { $0.code == language }) {
                    Text(language).tag(language)
                }
            }
            .disabled(voice.busy)
            .onChange(of: language) { tried = false; sample = ""; model.prepare() }
            HStack(spacing: 8) {
                if case .downloading = model.state { ProgressView().controlSize(.small) }
                Text(model.statusText ?? (model.isReady ? "Mac speech model ready" : "Using on-device Apple dictation when available"))
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if case .failed = model.state { Button("Retry") { model.prepare() } }
            }
            HStack {
                Button {
                    if practicing { voice.stop(); return }
                    tried = true
                    sample = ""
                    voice.dictateDraft(for: practiceID) { sample = $0 }
                } label: {
                    Label(practicing ? "Stop" : "Test microphone", systemImage: practicing ? "stop.fill" : "mic")
                }
                .disabled(practicing ? !voice.isListening && !voice.starting : voice.busy)
                Button {
                    showWords = true
                } label: {
                    Label("Custom words (\(VoiceWord.decode(vocabulary).count))", systemImage: "character.book.closed")
                }
                .disabled(voice.busy)
                Spacer(minLength: 0)
                if practicing {
                    Button("Cancel") { voice.cancelDraft(for: practiceID) }.buttonStyle(.borderless)
                } else if !sample.isEmpty {
                    Button("Clear") { sample = "" }.buttonStyle(.borderless)
                }
            }
            if practicing {
                ProgressView(value: Double(voice.level), total: 1).tint(WorkspacePalette.tint)
                Text(voice.starting ? "Opening the microphone…" : voice.isTranscribing ? "Finishing…" :
                     voice.transcript.isEmpty ? "Listening…" : voice.transcript)
                    .lineLimit(4).font(.callout)
            } else if tried, let error = voice.error {
                Text(error).foregroundStyle(.orange).font(.callout)
            } else if !sample.isEmpty {
                Text(verbatim: sample).font(.callout).textSelection(.enabled)
            }
            Text("Microphone tests stay here. They never start a task. Changing the language may download a speech model from Apple.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .task {
            var supported = Set<Locale>()
            if #available(macOS 26.0, *) {
                supported.formUnion(await DictationTranscriber.supportedLocales)
                if SpeechTranscriber.isAvailable { supported.formUnion(await SpeechTranscriber.supportedLocales) }
            } else {
                supported = SFSpeechRecognizer.supportedLocales().filter {
                    SFSpeechRecognizer(locale: $0)?.supportsOnDeviceRecognition == true
                }
            }
            guard !Task.isCancelled else { return }
            let ids = Set(supported.map { $0.identifier(.bcp47).lowercased() }).subtracting(["hi-in", "en-in"])
            additional = ids.sorted {
                (Locale.current.localizedString(forIdentifier: $0) ?? $0).localizedStandardCompare(
                    Locale.current.localizedString(forIdentifier: $1) ?? $1) == .orderedAscending
            }
        }
        .onDisappear { voice.cancelDraft(for: practiceID); sample = "" }
        .sheet(isPresented: $showWords) { VoiceWordsEditor(vocabulary: $vocabulary) }
    }
}

private struct VoiceWordsEditor: View {
    @Binding var vocabulary: Data
    @Environment(\.dismiss) private var dismiss
    @State private var spelling = ""
    @State private var heard = ""
    @State private var trial = ""
    @State private var error: String?
    private var entries: [VoiceWord] { VoiceWord.decode(vocabulary) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Custom words").font(.title2.weight(.semibold))
                Spacer()
                Text("\(entries.count) / 60").foregroundStyle(.secondary).monospacedDigit()
            }
            Text("Teach Clinqy how to spell a name or a phrase. An optional mishearing replaces those exact words in Mac voice requests and dictation. Leave out private details.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .bottom) {
                VStack(alignment: .leading) {
                    Text("Write").font(.caption.weight(.medium))
                    TextField("Clinqy", text: $spelling)
                }
                VStack(alignment: .leading) {
                    Text("When you hear").font(.caption.weight(.medium))
                    TextField("Clinky (optional)", text: $heard)
                }
                Button("Add", action: add)
                    .disabled(spelling.isEmpty || entries.count >= 60)
                    .buttonStyle(.borderedProminent).tint(WorkspacePalette.button)
            }
            if let error { Text(error).font(.caption).foregroundStyle(.orange) }
            ScrollView {
                LazyVStack(spacing: 0) {
                    if entries.isEmpty {
                        Text("Your saved words will appear here.").foregroundStyle(.secondary).padding(.vertical, 34)
                    }
                    ForEach(entries) { entry in
                        HStack {
                            Text(entry.spelling).fontWeight(.medium)
                            if !entry.heard.isEmpty {
                                Text("heard as “\(entry.heard)”").foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            WorkspaceIconButton(symbol: "trash", label: "Remove \(entry.spelling)") {
                                save(entries.filter { $0.id != entry.id })
                            }
                        }
                        .padding(.horizontal, 12).padding(.vertical, 5)
                        Divider()
                    }
                }
            }
            .background(WorkspacePalette.fill, in: RoundedRectangle(cornerRadius: 9))
            TextField("Test an example sentence", text: $trial)
            if !trial.isEmpty {
                Text(verbatim: VoiceWord.apply(to: trial, words: entries)).textSelection(.enabled).lineLimit(3)
            }
            HStack {
                Text("Changes are saved on this Mac.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.padding(22).frame(width: 490, height: 475)
    }

    private func add() {
        guard let entry = VoiceWord.create(spelling: spelling, heard: heard, existing: entries) else {
            error = "Use distinct words up to 50 characters. Check for duplicates and punctuation."
            return
        }
        save([entry] + entries)
        spelling = ""
        heard = ""
    }

    private func save(_ values: [VoiceWord]) {
        guard let data = try? JSONEncoder().encode(values) else { error = "Couldn’t save the dictionary."; return }
        vocabulary = data
        error = nil
    }
}
