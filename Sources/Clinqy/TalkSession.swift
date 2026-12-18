import AppKit
import Combine

/// Temporary spoken Q&A. Dictation always returns to this owner and only the text provider
/// can consume a question. The command bar's voice action callback is never installed here.
@MainActor
final class TalkSession: ObservableObject {
    enum Phase: Equatable { case ready, listening, review, countdown(Int), answering, speaking }
    @Published private(set) var phase = Phase.ready
    @Published private(set) var turns = [TalkTurn]()
    @Published private(set) var question = ""
    @Published private(set) var issue: String?
    @Published private(set) var remaining = 0
    @Published private(set) var liveAnswer = ""
    @Published var handsFree = false
    let provider: Provider
    let modelID: String
    let owner = UUID()
    var voiceID: String { "talk-" + owner.uuidString }
    weak var workspace: WorkspaceController?
    private var operation: Task<Void, Never>?
    private var revision = UUID()
    private var voice: Voice { .shared }
    private var speaker: ReplySpeaker { .shared }
    private var active: Bool { workspace?.talkActive == true && !Safety.screenLocked }
    private var providerCurrent: Bool {
        Provider.current == provider && Brain.defaultModel(for: provider) == modelID && WorkspaceTextReply.supported(by: provider)
    }

    init() {
        let selected = Provider.current
        provider = selected
        modelID = Brain.defaultModel(for: selected)
    }

    func suspend(clear: Bool = false) {
        revision = UUID()
        operation?.cancel()
        operation = nil
        remaining = 0
        handsFree = false
        if voice.draftOwner == owner { voice.cancelDraft(for: owner) }
        if speaker.source == voiceID || turns.contains(where: { speaker.source == $0.id.uuidString }) { speaker.stop() }
        if clear {
            question = ""
            turns = []
            issue = nil
        }
        liveAnswer = ""
        phase = question.isEmpty ? .ready : .review
    }

    @discardableResult
    func typeQuestion(_ initial: String = "") -> Bool {
        guard phase == .ready, remaining == 0, !Safety.screenLocked else { return false }
        handsFree = false
        issue = nil
        question = initial
        phase = .review
        return true
    }

    func edit(_ value: String) {
        if case .countdown = phase { suspend() }
        guard phase == .review else { return }
        question = value
        issue = nil
    }

    func discard() {
        suspend()
        question = ""
        issue = nil
        phase = .ready
    }

    func start() {
        guard phase == .ready || phase == .speaking else { return }
        if phase == .speaking { suspend() }
        remaining = handsFree ? TalkPolicy.roundLimit : 0
        listen()
    }

    private func listen() {
        guard active, providerCurrent else {
            suspend()
            issue = "Reopen Talk with a model that supports text-only replies."
            return
        }
        guard !voice.busy, !Safety.micInUse, speaker.source == nil else {
            suspend()
            issue = "Finish the current recording, call or playback first."
            return
        }
        revision = UUID()
        let id = revision
        issue = nil
        phase = .listening
        voice.dictateDraft(for: owner) { [weak self] text in
            guard let self, id == self.revision, self.phase == .listening else { return }
            self.recognized(text, id: id)
        }
        guard phase == .listening else { return }
        // A noisy room must not leave the mic open indefinitely.
        operation = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
            guard let self, id == self.revision, self.phase == .listening else { return }
            self.suspend()
            self.issue = "Recording stopped after a minute. Try a shorter question."
        }
    }

    func finishListening() {
        guard phase == .listening, voice.draftOwner == owner, voice.isListening else { return }
        voice.stop()
    }

    func ownershipChanged() {
        if phase == .listening, voice.draftOwner != owner {
            suspend()
            issue = "Listening stopped. Start again when you’re ready."
        } else if phase == .speaking, speaker.source != voiceID {
            suspend()
        }
    }

    private func recognized(_ text: String, id: UUID) {
        operation?.cancel()
        guard active else { suspend(); return }
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if TalkPolicy.shouldStop(clean) { discard(); return }
        question = clean
        phase = .review
        if let warning = voice.error ?? TalkPolicy.problem(clean) {
            suspend()
            issue = warning
            return
        }
        guard handsFree, remaining > 0 else { return }
        let pending = TalkPolicy.Pending(id: id, transcript: clean, provider: provider.rawValue, model: modelID)
        phase = .countdown(TalkPolicy.delay)
        operation = Task { [weak self] in
            for second in stride(from: TalkPolicy.delay, through: 1, by: -1) {
                guard self?.revision == id else { return }
                self?.phase = .countdown(second)
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
            guard let self, self.revision == id else { return }
            guard self.handsFree, !self.voice.busy, !Safety.micInUse,
                  pending.accepts(id: self.revision, text: self.question, provider: Provider.current.rawValue,
                                  model: Brain.defaultModel(for: self.provider), active: self.active, remaining: self.remaining) else {
                self.suspend()
                return
            }
            self.phase = .review
            self.send()
        }
    }

    func send() {
        guard phase == .review, active else { return }
        guard providerCurrent else { suspend(); issue = "The model changed. Reopen Talk to use it."; return }
        let request = question.trimmingCharacters(in: .whitespacesAndNewlines)
        if let problem = TalkPolicy.problem(request) { issue = problem; return }
        if TalkPolicy.shouldStop(request) { discard(); return }
        revision = UUID()
        let id = revision
        phase = .answering
        issue = nil
        remaining = max(0, remaining - 1)
        let prompt = TalkPolicy.prompt(question: request, turns: turns)
        let provider = self.provider
        let model = modelID
        operation = Task { [weak self] in
            do {
                let answer = try await WorkspaceTextReply.respond(prompt: prompt, mode: .ask, provider: provider, requestedModel: model) { [weak self] value in
                    Task { @MainActor [weak self] in
                        guard let self, self.revision == id, self.phase == .answering, self.active else { return }
                        self.liveAnswer = String(value.suffix(900))
                    }
                }
                guard let self, self.revision == id, !Task.isCancelled, self.active else { return }
                self.turns.append(TalkTurn(question: request, answer: answer))
                self.question = ""
                self.liveAnswer = ""
                self.speak(answer, id: id)
            } catch {
                guard let self, self.revision == id, !Task.isCancelled else { return }
                self.suspend()
                self.issue = "Couldn’t finish the reply. Your question is ready to edit or retry."
            }
        }
    }

    private func speak(_ answer: String, id: UUID) {
        phase = .speaking
        guard active, !voice.busy, !Safety.micInUse, speaker.source == nil,
              speaker.play(answer, source: voiceID, finished: { [weak self] in
                  guard let self, self.revision == id else { return }
                  self.phase = .ready
                  guard self.handsFree, self.remaining > 0, self.active,
                        !ReplySpeech.containsPrivateDetails(answer) else { self.suspend(); return }
                  self.operation = Task { [weak self] in
                      do { try await Task.sleep(for: .milliseconds(650)) } catch { return }
                      guard let self, self.revision == id, self.active, self.phase == .ready, self.handsFree else { return }
                      self.listen()
                  }
              }) else { suspend(); return }
    }
}
