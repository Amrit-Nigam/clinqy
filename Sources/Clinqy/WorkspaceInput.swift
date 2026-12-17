import Foundation

/// A provider-independent snapshot. The user can exclude context or inspect the exact
/// excerpts before a text request. Sending this snapshot never opens the attachments again.
struct WorkspaceInput {
    let text: String
    let sources: [WorkspaceSource]

    /// Keep every source line inside the quote, including pasted Unicode line
    /// separators and bare carriage returns. CRLF is one Character in Swift.
    static func quoted(_ text: String) -> String {
        text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map { "> " + $0 }.joined(separator: "\n")
    }

    struct Review {
        let original: WorkspaceThread
        let input: WorkspaceInput
        let providerID: String
        let modelID: String

        func isCurrent(_ thread: WorkspaceThread?, providerID: String, modelID: String) -> Bool {
            guard let thread, !thread.busy, !thread.archived, thread.mode != .act,
                  self.providerID == providerID, self.modelID == modelID else { return false }
            return thread == original
        }
    }

    static func collect(_ thread: WorkspaceThread, request: String, history: Bool = true) throws -> WorkspaceInput {
        let documents = try WorkspaceDocuments.collect(thread.attachments, question: request)
        return make(thread, request: request, documents: documents, history: history, preferences: true)
    }

    static func make(_ thread: WorkspaceThread, request: String, documents: WorkspaceDocuments.Input,
                     history: Bool, preferences: Bool) -> WorkspaceInput {
        var elements = [String]()
        if preferences {
            elements += ["Agent name: " + thread.name, "Preferences: " + thread.instructions.prefix(6000),
                         "User notes: " + thread.memory.prefix(6000)]
            if let style = thread.style.instruction { elements.append(style) }
        }
        if history {
            var remaining = 18_000
            var context = [String]()
            for message in thread.messages.reversed().prefix(18) where !message.failed {
                let content = message.visual?.summary ?? message.text
                let line = (message.isUser ? "User: " : "Clinqy: ") + String(content.prefix(min(4000, remaining)))
                context.append(line)
                remaining -= line.count
                if remaining <= 0 { break }
            }
            if !context.isEmpty { elements.append("Earlier conversation:\n" + context.reversed().joined(separator: "\n")) }
        }
        if !documents.references.isEmpty { elements.append(documents.references) }
        elements.append("Current request:\n" + request)
        return WorkspaceInput(text: Secrets.mask(elements.joined(separator: "\n\n")), sources: documents.sources)
    }
}
