import Foundation

/// A conversation exists only while Talk is open. Its requests do not borrow active chat
/// state, screen context, saved preferences, clipboard contents or the last Mac action.
struct TalkTurn: Equatable, Identifiable {
    let id = UUID()
    let question: String
    let answer: String
}

enum TalkPolicy {
    static let roundLimit = 6
    static let delay = 3

    static func problem(_ value: String) -> String? {
        let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty { return "I didn’t catch any words. Try again." }
        if clean.count > 3000 { return "Shorten your question to 3,000 characters." }
        if ReplySpeech.containsPrivateDetails(clean) {
            return "Remove private codes or keys before sending."
        }
        return nil
    }

    static func shouldStop(_ value: String) -> Bool {
        let words = value.lowercased().split { !$0.isLetter }.joined(separator: " ")
        return ["stop", "cancel", "stop listening", "stop talking", "end conversation", "never mind", "nevermind"].contains(words)
    }

    static func prompt(question: String, turns: [TalkTurn]) -> String {
        var parts = ["You are in Talk, a spoken Q&A session. Match the language of the question. Answer naturally in a few sentences unless the user asks for more. Avoid tables and formatting. Do not take actions or claim to see the screen."]
        for turn in turns.suffix(4) {
            parts.append("Earlier question: " + turn.question.prefix(1200))
            parts.append("Earlier answer: " + turn.answer.prefix(2200))
        }
        parts.append("Current question: " + question)
        return Secrets.mask(parts.joined(separator: "\n\n"))
    }

    /// Only a fresh, unchanged transcript from the currently visible session can be auto-sent.
    struct Pending: Equatable {
        let id: UUID
        let transcript: String
        let provider: String
        let model: String

        func accepts(id: UUID, text: String, provider: String, model: String, active: Bool, remaining: Int) -> Bool {
            active && remaining > 0 && self.id == id && transcript == text && self.provider == provider &&
                self.model == model && TalkPolicy.problem(text) == nil && !TalkPolicy.shouldStop(text)
        }
    }
}
