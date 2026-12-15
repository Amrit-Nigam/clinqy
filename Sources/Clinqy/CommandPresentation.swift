import Foundation

/// Presentation-only rules shared by the command bar, island and result card.
enum CommandPresentation {
    static func summon(_ spec: String?) -> String {
        let symbols = (spec ?? "").lowercased().split(separator: "+").compactMap { raw -> String? in
            switch raw {
            case "ctrl", "control": return "⌃"
            case "alt", "option", "opt": return "⌥"
            case "shift": return "⇧"
            case "cmd", "command": return "⌘"
            case "fn", "globe": return "fn"
            default: return nil
            }
        }
        return symbols.isEmpty ? "⌃⌥" : symbols.joined()
    }

    /// A result is model output. A click may open a web page, never dispatch a local URL scheme.
    static func webLink(_ raw: String?) -> URL? {
        guard let raw, !raw.contains(where: \.isWhitespace),
              let url = URL(string: raw), ["https", "http"].contains(url.scheme?.lowercased()),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return nil }
        return url
    }
}
