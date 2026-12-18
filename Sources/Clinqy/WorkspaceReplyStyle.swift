import Foundation

/// Presentation choices only. A style can never contain instructions from a reply,
/// change capabilities or opt a chat into sending any additional source material.
struct WorkspaceReplyStyle: Codable, Equatable {
    enum Length: String, CaseIterable, Codable {
        case automatic = "Auto", short = "Short", detailed = "Detailed"
    }
    enum Tone: String, CaseIterable, Codable {
        case automatic = "Auto", plain = "Plain language", warm = "Warm", formal = "Formal"
    }
    enum Layout: String, CaseIterable, Codable {
        case automatic = "Auto", answer = "Answer first", steps = "Steps", bullets = "Bullets"
    }
    enum Language: String, CaseIterable, Codable {
        case automatic = "Match request", english = "English", hindi = "Hindi", hinglish = "Hinglish"
        case arabic = "Arabic", bengali = "Bengali", chinese = "Chinese", dutch = "Dutch", french = "French"
        case german = "German", hebrew = "Hebrew", indonesian = "Indonesian", italian = "Italian"
        case japanese = "Japanese", korean = "Korean", marathi = "Marathi", polish = "Polish"
        case portuguese = "Portuguese", russian = "Russian", spanish = "Spanish", tamil = "Tamil"
        case telugu = "Telugu", turkish = "Turkish", urdu = "Urdu"
    }
    var length: Length = .automatic
    var tone: Tone = .automatic
    var layout: Layout = .automatic
    var language: Language = .automatic

    var label: String {
        let items = [length == .automatic ? nil : length.rawValue,
                     tone == .automatic ? nil : tone.rawValue,
                     layout == .automatic ? nil : layout.rawValue,
                     language == .automatic ? nil : language.rawValue].compactMap { $0 }
        return items.isEmpty ? "Automatic" : items.joined(separator: " · ")
    }

    var instruction: String? {
        guard self != Self() else { return nil }
        var pieces = ["Reply style for user-facing prose only. Preserve the requested output, all required formats, citations and safety rules."]
        switch length {
        case .automatic: break
        case .short: pieces.append("Keep it brief and omit repetition.")
        case .detailed: pieces.append("Include useful context and a concrete example when helpful.")
        }
        switch tone {
        case .automatic: break
        case .plain: pieces.append("Use plain language and explain unfamiliar terms.")
        case .warm: pieces.append("Use a warm, conversational tone.")
        case .formal: pieces.append("Use a professional, formal tone.")
        }
        switch layout {
        case .automatic: break
        case .answer: pieces.append("Lead with the answer, then explain.")
        case .steps: pieces.append("Use numbered steps for instructions.")
        case .bullets: pieces.append("Use bullets for distinct points.")
        }
        switch language {
        case .automatic: break
        case .hinglish: pieces.append("Prefer conversational Hindi mixed with English, written in Latin script.")
        default: pieces.append("Prefer \(language.rawValue) unless the request specifies another language.")
        }
        return pieces.joined(separator: " ")
    }
}
