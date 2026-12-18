import Foundation

enum WorkspaceSuggestionsTests {
    static func run(_ check: (Bool, String) -> Void) {
        func thread(_ request: String, _ answer: String, mode: WorkspaceReplyMode = .ask) -> WorkspaceThread {
            let task = UUID()
            return WorkspaceThread(name: "Study", responseMode: mode, messages: [
                .init(text: request, isUser: true, taskID: task, responseMode: mode),
                .init(text: answer, isUser: false, taskID: task, responseMode: mode)
            ])
        }
        func titles(_ thread: WorkspaceThread) -> [String] { thread.suggestions.map(\.title) }

        let fenced = "\u{60}\u{60}\u{60}"
        let code = thread("Help with this example", "\(fenced)swift\nprint(\"LOCAL-TEMPLATE-MARKER\")\n\(fenced)")
        check(titles(code) == ["Explain the code", "Find edge cases"], "A code reply offers explanation and a review of edge cases")
        check(code.suggestions.allSatisfy { !$0.prompt.contains("LOCAL-TEMPLATE-MARKER") },
              "Suggestions do not echo code or other reply text")

        let table = thread("Summarize the results", "| Group | Count |\n| --- | --- |\n| A | 21 |\n| B | 35 |")
        check(titles(table) == ["Compare values", "Summarize the table"], "A numeric table offers a comparison of its values")
        let checklist = thread("Summarize the roles", "| Role | Owner |\n| --- | --- |\n| Design | Jae |\n| Review | Sky |")
        check(titles(checklist) == ["Compare rows", "Summarize the table"], "A qualitative table offers a row comparison")
        let oneRow = thread("Report the results", "| Budget | Headcount |\n| --- | --- |\n| $2,000 | 4 |")
        check(titles(oneRow) == ["Summarize the table", "Check missing fields"], "A single row does not prompt comparison across unrelated columns")
        let unparsed = thread("Review the format", "| Role | Owner |\n| --- | --- |\n| Design | Jae | Sky |")
        check(titles(unparsed) == ["Key points", "Next steps"], "Malformed table text is not treated as a real table")

        let metrics = thread("What changed?", "The queue fell from 22 to 11. Turnaround went from 40 minutes to 25 minutes.")
        check(titles(metrics) == ["Explain the numbers", "Check the math"], "Quantitative prose offers interpretation and arithmetic")
        let amounts = thread("Compare the choices", "The first takes 10 minutes. The second takes 25 minutes.")
        check(titles(amounts) == ["Compare options", "Compare values"], "The user’s comparison request remains salient when quantities are present")
        let choices = thread("Help me choose", "The trade-offs are lower cost versus simpler maintenance.")
        check(titles(choices) == ["Compare options", "Choose criteria"], "A qualitative comparison offers decision criteria")
        let versions = thread("Review release status", "Versions 1.7 and 1.8 shipped on 2026-12-13 and 2026-12-14.\n1. Stable\n2. Ready")
        check(titles(versions) == ["Key points", "Next steps"], "Dates, version numbers and list markers alone are not measurements")
        let explanation = thread("Could you please explain how a pulley works?", "A pulley changes the direction of a force.")
        check(titles(explanation) == ["Show an example", "Simplify"], "An explanation offers a worked example and a simpler version")
        let question = thread("Help me choose a product", "One option is enough for now.\nWhich platform are you using?")
        check(titles(question).first == "Clarify the gaps", "Surface a question that still needs user input")
        let offeredHelp = thread("Give me an overview", "The shape has three sides.\nWould you like me to draw it?")
        check(titles(offeredHelp).first == "Key points", "An optional offer is not an unanswered requirement")
        let quoted = thread("Review this excerpt", "The original question was:\n> Which internal host should I use?")
        check(titles(quoted).first == "Key points", "A quoted question is not treated as a new request for information")
        let longAnswer = thread("Review the plan", String(repeating: "Summary text. ", count: 1_200) + "\nWhich month should the plan start?\n  ")
        check(titles(longAnswer).first == "Clarify the gaps", "Catch direct closing questions after a long answer")

        var writing = thread("Write an invitation", "Hello and welcome.\nWhich date would work for you?", mode: .draft)
        writing.responseMode = .ask
        check(titles(writing) == ["Shorten", "Try another tone"], "Use the prior reply’s mode when the composer mode changed")
        var legacy = thread("Write an introduction", "Hello and welcome.", mode: .act)
        legacy.messages[1].responseMode = nil
        check(titles(legacy).first == "Shorten", "Legacy replies still use the original writing request")
        var unpaired = explanation
        unpaired.messages.insert(.init(text: "Draft a note", isUser: true), at: 0)
        unpaired.messages[2].taskID = nil
        check(titles(unpaired).first == "Show an example", "A reply without a task uses the most recent user request")

        var drawing = thread("Show a chart", WorkspaceVisual.sampleChart.answer, mode: .draw)
        drawing.messages[1].visual = .sampleChart
        check(titles(drawing) == ["Compare values", "Explain the scale"], "A Draw chart offers comparisons and axis interpretation")
        drawing.messages[1].visual = .sampleSteps
        check(titles(drawing) == ["Check each step", "Simplify"], "Draw steps offer completion checkpoints")
        let model = WorkspaceVisual(kind: .model, title: "Two points", answer: "The two points share a link.", items: [
            .init(label: "INERT-MODEL-LABEL", detail: "The first point.", position: [0, 0, 0]),
            .init(label: "Second point", detail: "The second point.", position: [1, 0, 0])
        ], edges: [[1, 2]])
        drawing.messages[1].visual = model
        check(titles(drawing).first == "Explore connections" && drawing.suggestions.allSatisfy { !$0.prompt.contains("INERT-MODEL-LABEL") },
              "A schematic offers connection exploration without echoing point labels")

        var documented = table
        documented.messages[1].sources = [
            .init(id: 1, file: URL(fileURLWithPath: "/tmp/fixture.pdf"), fingerprint: "fixture", unitCount: 1,
                  included: [1], missing: [], recognized: [], abridged: false)
        ]
        check(titles(documented) == ["What’s uncertain?", "Compare values"], "A document-grounded reply keeps source review and a relevant follow-up")
        var failed = drawing
        failed.messages[1].failed = true
        check(titles(failed) == ["What’s left?", "Make a plan"], "Failed runs offer recovery ahead of content suggestions")
        var files = thread("Make an outline", "Done", mode: .act)
        files.messages[1].files = [URL(fileURLWithPath: "/tmp/outline.txt")]
        check(titles(files) == ["Review files", "Draft a handoff"], "Produced files retain their review and handoff options")

        check(failed.recoverableTextRequest?.text == "Show a chart", "An unfinished text reply offers editing the matching user request")
        var manual = failed
        manual.messages[0].files = [URL(fileURLWithPath: "/tmp/example.pdf")]
        check(manual.recoverableTextRequest?.files.count == 1, "Recovery can remind the user to reattach source documents")
        manual.responseMode = .act
        check(manual.recoverableTextRequest?.responseMode == .draw, "Recover the original text mode, never turn a previous question into an action")
        manual.messages[0].text = "token=abcdefghijk"
        check(manual.recoverableTextRequest == nil, "Do not restore private credentials")
        manual.messages[0].text = "[redacted]"
        check(manual.recoverableTextRequest == nil, "Do not restore redacted messages")
        manual = failed
        manual.messages[0].taskID = UUID()
        check(manual.recoverableTextRequest == nil, "Ignore mismatched task IDs")
        manual = failed
        manual.draft = "My newer message"
        check(manual.recoverableTextRequest == nil, "Protect unsent text when retrying")
        manual = failed
        manual.attachments = [URL(fileURLWithPath: "/tmp/new.pdf")]
        check(manual.recoverableTextRequest == nil, "Protect unsent files when retrying")
        manual = failed
        manual.activeTask = UUID()
        check(manual.recoverableTextRequest == nil, "Block recovery during another task")
        manual = failed
        manual.archived = true
        check(manual.recoverableTextRequest == nil && manual.composerExplanation.contains("Unarchive"), "Archived messages remain read-only")
        manual = thread("Save file", "Interrupted", mode: .act)
        manual.messages[1].failed = true
        check(manual.recoverableTextRequest == nil, "No shortcut to replay an interrupted action")
        check(manual.composerModeName == "Background" && manual.composerExplanation.contains("files"), "Background tasks disclose side effects")
        manual.background = false
        check(manual.composerModeName == "Foreground" && manual.composerExplanation.contains("clicks"), "Foreground tasks describe input control")
        manual.activeTask = UUID()
        check(manual.composerExplanation.contains("running task"), "Differentiate steering from a new message")
        manual.question = "Ready?"
        check(manual.composerExplanation.contains("Answer"), "Prioritize a pending question")

        var named = thread("Explain this chart", "It shows sales by month.")
        named.automaticTitle = false
        named.name = "Explain this chart"
        check(named.speakerLabel == "Clinqy", "A question-derived title stays out of the speaker label")
        named.name = "Researcher"
        check(named.speakerLabel == "Researcher", "Preserve manually assigned agent names")
        var unavailable = code
        unavailable.draft = "My unsent words"
        check(unavailable.suggestions.isEmpty, "Suggestions never replace a draft")
        unavailable = code
        unavailable.attachments = [URL(fileURLWithPath: "/tmp/unsent-document.pdf")]
        check(unavailable.suggestions.isEmpty, "Suggestions never reuse an attachment draft")
        unavailable = code
        unavailable.activeTask = UUID()
        check(unavailable.suggestions.isEmpty, "Suggestions stay hidden while another task is active")
        unavailable = code
        unavailable.question = "Pending input"
        check(unavailable.suggestions.isEmpty, "Suggestions stay hidden while input is pending")
        unavailable = code
        unavailable.archived = true
        check(unavailable.suggestions.isEmpty, "Suggestions stay hidden in an archived chat")
    }
}
