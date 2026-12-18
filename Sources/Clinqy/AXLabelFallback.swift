import Foundation

enum AXLabelFallback {
    static func name(isInput: Bool, value: String?, relatedTitle: () -> String?) -> String? {
        if isInput, let title = nonblank(relatedTitle()) { return title }
        if let value, !value.isEmpty { return String(value.prefix(80)) }
        return isInput ? nil : relatedTitle()
    }

    static func relatedTitle(role: String?, title: String?, value: String?) -> String? {
        guard role == "AXStaticText" || role == "AXHeading" else { return nil }
        return nonblank(title) ?? nonblank(value)
    }

    private static func nonblank(_ text: String?) -> String? {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }
}
