import Foundation

extension WorkspaceThread {
    /// Text recovery is a local edit. Never offer to replay a side effect, restore
    /// redacted text or send a previously attached file without a new selection.
    var recoverableTextRequest: WorkspaceMessage? {
        guard !busy, !archived, question == nil, draft.isEmpty, attachments.isEmpty,
              let failure = messages.last, !failure.isUser, failure.failed,
              let task = failure.taskID, let mode = failure.responseMode, mode != .act,
              let source = messages.dropLast().last(where: { $0.taskID == task && $0.isUser }),
              source.responseMode == mode, !source.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !source.text.contains("[redacted]"), source.text == Secrets.mask(source.text) else { return nil }
        return source
    }

    /// The first question may become a chat title, but it is not the speaker.
    var speakerLabel: String {
        if automaticTitle == true { return "Clinqy" }
        guard automaticTitle == false, let first = messages.first, first.isUser else { return name }
        let words = first.text.replacingOccurrences(of: ":", with: " ").split(whereSeparator: \.isWhitespace)
        let title = String(words.joined(separator: " ").prefix(42)).trimmingCharacters(in: .whitespacesAndNewlines)
        return !title.isEmpty && (name == title || name.hasPrefix(title + " (")) ? "Clinqy" : name
    }

    var composerModeName: String {
        mode == .act ? (background ? "Background" : "Foreground") : mode.rawValue
    }

    var composerExplanation: String {
        if archived { return "Unarchive this chat to send a message." }
        if question != nil { return "Answer the question above to continue." }
        if busy {
            return (messages.last?.responseMode ?? .act) == .act
                ? "Your message will update the running task."
                : "Write your next message while you wait."
        }
        switch mode {
        case .ask: return "Answers in chat using your conversation and attached text."
        case .draft: return "Writes a draft here for you to review."
        case .draw: return "Creates a chart, walkthrough or 3D model in chat."
        case .act: return background
            ? "Runs a task in the background. It can change apps and files."
            : "Controls the active app on your Mac, including clicks and typing."
        }
    }

    struct Suggestion: Identifiable {
        var title: String
        var prompt: String
        var id: String { title }
    }

    /// Local choices only. Choosing a suggestion fills an empty draft and never submits work.
    var suggestions: [Suggestion] {
        guard !archived, !busy, question == nil, draft.isEmpty, attachments.isEmpty,
              let reply = messages.last, !reply.isUser else { return [] }
        if reply.failed { return [.remainingWork, .recoveryPlan] }
        if let visual = reply.visual, visual.valid { return drawingSuggestions(for: visual.kind) }

        let replyMode = reply.responseMode ?? mode
        if !reply.files.isEmpty && replyMode == .act { return [.reviewFiles, .draftHandoff] }
        guard !reply.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let grounded = reply.sources?.isEmpty == false
        if replyMode == .draft { return grounded ? [.documentGaps, .shorten] : [.shorten, .alternateTone] }

        let history = messages.dropLast()
        let request = reply.taskID.flatMap { task in history.last { $0.isUser && $0.taskID == task } } ??
            history.last { $0.isUser }
        let clues = WorkspaceFollowUpClues(answer: reply.text, request: request?.text ?? "")
        let choices = textSuggestions(clues, replyMode: replyMode)
        if grounded {
            if clues.openQuestion { return [.documentGaps, .clarify] }
            if clues.code || clues.table || clues.quantities { return [.documentGaps] + choices.prefix(1) }
            return [.documentGaps, .documentChecklist]
        }
        if clues.openQuestion { return [.clarify] + choices.prefix(1) }
        return choices
    }

    private func drawingSuggestions(for kind: WorkspaceVisual.Kind) -> [Suggestion] {
        switch kind {
        case .chart:
            return [.compareValues, .chartScale]
        case .steps:
            return [.walkthroughChecks, .simplify]
        case .model:
            return [mode == .draw ? .goDeeper : .explainConnections, .simplify]
        }
    }

    private func textSuggestions(_ clues: WorkspaceFollowUpClues, replyMode: WorkspaceReplyMode) -> [Suggestion] {
        if clues.code { return [.explainCode, .edgeCases] }
        if clues.tableRows > 1 {
            return [clues.numericColumn ? .compareValues : .compareRows, .summarizeTable]
        }
        if clues.table { return [.summarizeTable, .tableGaps] }
        if clues.writing { return [.shorten, .alternateTone] }
        if clues.comparison { return [.compareOptions, clues.quantities ? .compareValues : .chooseCriteria] }
        if clues.quantities { return [.explainNumbers, .checkMath] }
        if clues.explanation { return [.showExample, .simplify] }
        if clues.research && replyMode == .act { return [.checkSources, .keyPoints] }
        return [.keyPoints, .nextSteps]
    }
}

/// Inspect a bounded excerpt and keep markup structure separate from the prose signals.
private struct WorkspaceFollowUpClues {
    let code: Bool
    let tableRows: Int
    let numericColumn: Bool
    var table: Bool { tableRows > 0 }
    let quantities: Bool
    let writing: Bool
    let comparison: Bool
    let explanation: Bool
    let openQuestion: Bool
    let research: Bool

    init(answer: String, request: String) {
        let excerpt = String(answer.prefix(12_000))
        let userText = String(request.prefix(2_000)).trimmingCharacters(in: .whitespacesAndNewlines)
        var prose = [String]()
        var hasCode = false
        var mostRows = 0
        var hasNumericColumn = false
        for block in WorkspaceMarkup.parse(excerpt) {
            switch block {
            case .code(_, let body):
                hasCode = hasCode || !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            case .table(let table):
                mostRows = max(mostRows, table.rows.count)
                if !hasNumericColumn && table.rows.count > 1 {
                    hasNumericColumn = table.header.indices.contains { column in
                        table.rows.lazy.filter { Self.numericCell($0[column]) }.prefix(2).count == 2
                    }
                }
            case .prose(let text), .heading(let text):
                prose.append(text)
            case .quote, .rule:
                continue
            }
        }
        let text = prose.joined(separator: "\n")
        let amountCount = Self.measuredQuantity?.numberOfMatches(
            in: text, range: NSRange(text.startIndex..., in: text)
        ) ?? 0

        code = hasCode
        tableRows = mostRows
        numericColumn = hasNumericColumn
        let hasChange = Self.contains(text, #"\b(?:from|between)\s+[+\-−]?\d+(?:[.,]\d+)*\s+(?:to|and)\s+[+\-−]?\d+(?:[.,]\d+)*\b"#)
        let hasArithmetic = Self.contains(text, #"\b\d+(?:[.,]\d+)*\s*[+×÷*=−]\s*[+\-−]?\d"#)
        quantities = amountCount >= 2 || hasChange || hasArithmetic ||
            (amountCount == 1 && Self.contains(userText, #"\b(calculate|estimate|percent|average|total|how (?:many|much))\b"#))
        let intent = userText.replacingOccurrences(of: #"^(?:(?:please|can you|could you|would you)\s+)+"#,
                                                   with: "", options: [.regularExpression, .caseInsensitive])
        writing = Self.contains(intent, #"^(?:write|rewrite|draft|compose|polish|proofread)\b"#)
        comparison = Self.contains(userText, #"\b(compare|contrast|differences? between|pros and cons|trade[- ]offs?|which (?:option|approach|one))\b"#) ||
            Self.contains(text, #"\b(?:pros and cons|trade[- ]offs?|versus)\b|\bvs\."#)
        explanation = Self.contains(intent, #"^(?:explain|teach|define|walk me through|help me understand|what (?:is|are)|how (?:does|do|can)|why)\b"#) ||
            Self.contains(text, #"(?m)^\s*how (?:this|it) works[.!:]?\s*$"#)
        research = Self.contains(text, #"https?://"#) ||
            Self.contains(userText, #"\b(research|investigate|search for|look up|primary sources)\b"#)

        let lastLine = answer.suffix(2_000).split(whereSeparator: \.isNewline)
            .last { !$0.allSatisfy(\.isWhitespace) }.map(String.init) ?? ""
        let asksForInput = Self.contains(lastLine, #"^\s*(?:[•*-]\s*)?(?:which|what|where|when|who|how (?:many|much)|are you using|do you have|(?:can|could) you (?:share|confirm|provide))\b[^?\n]*[?？]"#)
        let identifiesGaps = Self.contains(text, #"(?m)^\s*(?:[•*-]\s*)?(?:open questions?|unanswered questions?|missing inputs?|what i need from you|questions? to clarify)\s*(?::|$)"#)
        openQuestion = identifiesGaps || (asksForInput && !writing)
    }

    private static func contains(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func numericCell(_ cell: String) -> Bool {
        let value = cell.trimmingCharacters(in: CharacterSet(charactersIn: " \t*_\u{60}"))
        if let number = Double(value), number.isFinite { return true }
        return contains(value, #"^[+\-−]?(?:[$€£₹]\s*)?\d+(?:[.,]\d+)*(?:\s*%|\s+[a-z]{2,12})?$"#)
    }

    private static let measuredQuantity = try? NSRegularExpression(pattern:
        #"(?:[$€£₹]\s*\d|\b\d+(?:[.,]\d+)*\s*(?:%|(?:percent|ms|seconds?|minutes?|hours?|days?|weeks?|months?|years?|kg|cm|km|k?wh|kb|mb|gb|people|users?|items?|seats?|units?|dollars?|usd|eur|gbp|inr)\b))"#,
        options: .caseInsensitive
    )
}

private extension WorkspaceThread.Suggestion {
    static let remainingWork = Self(title: "What’s left?", prompt: "Explain which parts of my last request are complete, what remains and what blocked you. Don’t take any more actions yet.")
    static let recoveryPlan = Self(title: "Make a plan", prompt: "Write a recovery plan without repeating completed steps. Flag anything you can’t verify and leave the plan here for review.")
    static let reviewFiles = Self(title: "Review files", prompt: "Review the files from your last reply against my original request. List missing details and errors without changing the files.")
    static let draftHandoff = Self(title: "Draft a handoff", prompt: "Draft a short message explaining what’s in these files and what needs attention. Show me the draft here without sending anything.")
    static let documentGaps = Self(title: "What’s uncertain?", prompt: "Using only the last answer, list its assumptions, unclear claims and details I should verify in the original documents.")
    static let documentChecklist = Self(title: "Make a checklist", prompt: "Turn the last answer into a short checklist. Keep the document references with the relevant items.")
    static let clarify = Self(title: "Clarify the gaps", prompt: "List the questions that still need my input. Explain why each answer matters and mention any decisions we can make with the information already given.")
    static let shorten = Self(title: "Shorten", prompt: "Tighten the draft, keeping the important details and my tone. Show it here for review.")
    static let alternateTone = Self(title: "Try another tone", prompt: "Show me two versions of this draft, one warm and one direct. Keep both here for review.")
    static let explainCode = Self(title: "Explain the code", prompt: "Walk through the code from the last reply using the snippet alone. Explain what goes in, what comes out and what each major step does.")
    static let edgeCases = Self(title: "Find edge cases", prompt: "Review the code from the last reply for likely edge cases. Suggest concrete inputs and expected results without running it or changing files.")
    static let compareRows = Self(title: "Compare rows", prompt: "Compare the rows from the last table. Point out the meaningful differences and mention any missing fields that limit the comparison.")
    static let summarizeTable = Self(title: "Summarize the table", prompt: "Turn the last table into a few takeaways, keeping the row labels and any units needed to understand them.")
    static let tableGaps = Self(title: "Check missing fields", prompt: "Look for missing or ambiguous fields in the last table. Explain what additional information would make it more useful.")
    static let compareValues = Self(title: "Compare values", prompt: "Explain the most meaningful differences between the values shown in the last reply. Use the same units and the values already provided.")
    static let explainNumbers = Self(title: "Explain the numbers", prompt: "Explain what the quantities in the last reply measure, how they relate to each other and which assumptions matter.")
    static let checkMath = Self(title: "Check the math", prompt: "Show the arithmetic behind the last reply using the numbers already provided. Flag any calculation that needs a missing input.")
    static let compareOptions = Self(title: "Compare options", prompt: "Compare the options already discussed. Show the trade-offs and how they fit the priorities I’ve stated.")
    static let chooseCriteria = Self(title: "Choose criteria", prompt: "List the criteria that would help me choose among these options. Flag which ones depend on priorities I haven’t shared yet.")
    static let showExample = Self(title: "Show an example", prompt: "Give one worked example of the main idea in the last explanation. Label any illustrative inputs and show how to check the result.")
    static let simplify = Self(title: "Simplify", prompt: "Explain this again as a short sequence of steps for a beginner. Keep the key facts from your last answer.")
    static let chartScale = Self(title: "Explain the scale", prompt: "Explain how to read the last chart, including its units and what the baseline represents. Point out what the chart alone cannot establish.")
    static let walkthroughChecks = Self(title: "Check each step", prompt: "Show how to tell when each step in the last walkthrough is complete, with a checkpoint for each step.")
    static let goDeeper = Self(title: "Explore connections", prompt: "Make a follow-up schematic that explains the most important connections from the last model. Use only the prior explanation and point out any connections it didn’t specify.")
    static let explainConnections = Self(title: "Explore connections", prompt: "Explain the most important connections from the last schematic using the information already described. Tell me which links need more detail.")
    static let checkSources = Self(title: "Check sources", prompt: "Explain which sources already cited support the main claims. List any claim that still needs a source and what evidence would help verify it.")
    static let keyPoints = Self(title: "Key points", prompt: "Condense the last answer into three concrete takeaways.")
    static let nextSteps = Self(title: "Next steps", prompt: "Suggest the next steps in priority order. List what you need from me before taking any action.")
}
