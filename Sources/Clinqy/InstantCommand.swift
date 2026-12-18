import Foundation
import CoreFoundation

/// The whole utterance has to match. Never interpret a prefix of an editing request as navigation.
enum InstantCommand: Equatable {
    case openApp(String), scroll(Int), press(String)

    static let apps = [
        "Safari": "com.apple.Safari", "Google Chrome": "com.google.Chrome", "Finder": "com.apple.finder",
        "Calendar": "com.apple.iCal", "Notes": "com.apple.Notes", "TextEdit": "com.apple.TextEdit",
        "Preview": "com.apple.Preview", "Calculator": "com.apple.calculator", "Music": "com.apple.Music",
        "Mail": "com.apple.mail", "Messages": "com.apple.MobileSMS", "System Settings": "com.apple.systempreferences"
    ]
    static let shortcuts = [
        "back": "cmd+[", "forward": "cmd+]", "zoom in": "cmd+=", "zoom out": "cmd+-",
        "reset zoom": "cmd+0", "find": "cmd+f", "new tab": "cmd+t",
        "next tab": "ctrl+tab", "previous tab": "ctrl+shift+tab"
    ]

    init?(_ request: String) {
        guard request.utf8.count < 100 else { return nil }
        var command = request.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if command.last == "." || command.last == "!" { command.removeLast() }
        switch command {
        case "scroll up": self = .scroll(-1)
        case "scroll down": self = .scroll(1)
        case "go back": self = .press("back")
        case "go forward": self = .press("forward")
        case "open chrome": self = .openApp("Google Chrome")
        default:
            if command.hasPrefix("open "), let app = Self.apps.keys.first(where: { "open " + $0.lowercased() == command }) {
                self = .openApp(app)
            } else if Self.shortcuts[command] != nil {
                self = .press(command)
            } else { return nil }
        }
    }

    var description: String {
        switch self {
        case .openApp(let name): return "Open " + name
        case .press(let key): return key.prefix(1).uppercased() + key.dropFirst()
        case .scroll(let n): return n < 0 ? "Scroll up" : "Scroll down"
        }
    }

    static func endpoint(text: String, quiet: TimeInterval, unchanged: TimeInterval, dictating: Bool) -> Bool {
        guard !text.isEmpty else { return false }
        if dictating || Self(text) == nil { return unchanged > 2 }
        // Voice activity can keep a command open while speech recognition catches up.
        return unchanged >= 0.95 && (quiet >= 0.65 || unchanged > 2)
    }
}

/// A model can suggest one action. Only the local reviewer can approve its delivery.
enum LiveSuggestion: Equatable {
    case point(Double, Double, String), click(Double, Double, String), command(InstantCommand)

    static func decode(_ text: String) -> Self? {
        guard text.utf8.count <= 1024,
              var fields = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let action = fields.removeValue(forKey: "action") as? String else { return nil }
        return parse(action: action, fields: fields)
    }

    /// Apply one strict allowlist to provider text and Realtime tool arguments.
    /// Unexpected fields can imply multiple requested effects. Reject the whole proposal.
    static func parse(action: String, fields: [String: Any]) -> Self? {
        func number(_ key: String) -> Double? {
            guard let n = fields[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                  n.doubleValue.isFinite else { return nil }
            return n.doubleValue
        }
        switch action {
        case "point", "click":
            guard fields.count == 3, let x = number("x"), let y = number("y"), valid(x, y),
                  let raw = fields["label"] as? String, let label = safeLabel(raw), label.count <= 80 else { return nil }
            return action == "point" ? .point(x, y, label) : .click(x, y, label)
        case "scroll":
            guard fields.count == 1, let n = number("amount"), [1.0, 2.0, 3.0].contains(abs(n)) else { return nil }
            return .command(.scroll(Int(n)))
        case "open":
            guard fields.count == 1, let name = fields["name"] as? String, InstantCommand.apps[name] != nil else { return nil }
            return .command(.openApp(name))
        case "press":
            guard fields.count == 1, let key = fields["name"] as? String, InstantCommand.shortcuts[key] != nil else { return nil }
            return .command(.press(key))
        default: return nil
        }
    }

    static func safeLabel(_ raw: String) -> String? {
        guard raw.utf8.count <= 512, raw.rangeOfCharacter(from: .controlCharacters) == nil,
              !raw.contains(where: { $0.isNewline }), Secrets.mask(raw) == raw else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return (1...100).contains(value.count) ? value : nil
    }

    static func valid(_ x: Double, _ y: Double) -> Bool { (0..<1).contains(x) && (0..<1).contains(y) }
}
