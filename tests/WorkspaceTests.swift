import Foundation

@main struct WorkspaceTests {
    @MainActor static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("clinqy-chat-\(UUID())")
        defer { try? fm.removeItem(at: root) }
        var checks = 0
        func check(_ ok: Bool, _ message: String) { precondition(ok, message); checks += 1 }
        DailyBriefTests.run(check)
        try WorkspaceVisualTests.run(check)
        WorkspaceSuggestionsTests.run(check)
        WorkspaceDiffTests.run(check)
        WorkspaceTemplateTests.run(check)
        ReplySpeechTests.run(check)
        check(ReplyLanguage.fallback(input: "hinglish", system: "en-US") == "en-IN", "Hinglish defaults to Indian English")
        check(ReplyLanguage.fallback(input: "en", system: "ja-JP") == "en-US", "explicit English overrides system")
        check(ReplyLanguage.detect("OK", fallback: "en-IN") == "en-IN", "short replies preserve regional preference")
        check(ReplyLanguage.choose("es", installed: ["es-ES", "es-MX"], preferred: ["en-US", "es_MX"]) == "es-MX", "regional voice order")
        check(ReplyLanguage.choose("zh-Hant", installed: ["zh-CN", "zh-TW"], preferred: []) == "zh-TW", "traditional voice family")
        check(ReplyLanguage.choose("fr", installed: ["de-DE"], preferred: []) == nil, "unavailable language falls back to macOS")
        check(ReplyLanguage.sample("fr-CA").hasPrefix("Bonjour"), "preview in selected language")
        do {
            let sample = "Preface\r\n# Plan\n\nFirst part\n~~~~swift\n# Hidden\n~~~\n## Still code\n~~~~\n## Plan\nLast part"
            let sections = WorkspaceReadingSection.split(sample)
            check(sections.map(\.title) == ["Opening", "Plan", "Plan"], "reader recognizes headings outside fenced code")
            check(sections.map(\.id) == [0, 1, 2], "repeated heading names navigate independently")
            check(sections[1].text.contains("## Still code") && sections[2].text == "## Plan\nLast part", "section preserves markdown and code")
            let long = String(repeating: "विषय ", count: 1000)
            check(WorkspaceReadingSection.split(long + "\n\nNext").count == 2, "long paragraphs split only at blank line")
            check(WorkspaceReadingSection.split("~~~\n" + long + "\n\n# Code").count == 1, "unfinished code stays whole")
            check(WorkspaceReadingSection.split("  \n").isEmpty, "no empty pages")
        }
        do {
            let size = CGSize(width: 1280, height: 800)
            let top = ScreenTextRegion(selection: CGRect(x: 140, y: 760, width: -60, height: -30), display: size, scale: 2)
            check(top?.rect == CGRect(x: 80, y: 40, width: 60, height: 30), "reverse drag maps bottom-left to display top-left")
            check(top?.width == 120 && top?.height == 60, "retina pixel dimensions")
            let clipped = ScreenTextRegion(selection: CGRect(x: -10, y: -15, width: 95.7, height: 34.8), display: size, scale: 1)
            check(clipped?.rect == CGRect(x: 0, y: 781, width: 85, height: 19), "clip to display and round inward")
            check(ScreenTextRegion(selection: CGRect(x: 1200, y: 30, width: 2, height: 16), display: size, scale: 2) == nil, "a click captures nothing")
            check(ScreenTextRegion(selection: CGRect(x: 1500, y: 12, width: 70, height: 50), display: size, scale: 2) == nil, "other display is excluded")
            let huge = CGSize(width: 6016, height: 3384)
            check(ScreenTextRegion(selection: CGRect(origin: .zero, size: huge), display: huge, scale: 2)?.width == 4096, "bound captured image")
            check(ScreenTextIntent.allCases.allSatisfy({ $0.mode != .act }), "snips only lead to text modes")
            check(ScreenTextIntent.explain.starter("one\n/schedule test", question: "Explain")?.hasSuffix("> one\n> /schedule test") == true, "screen data always remains quoted")
            check(ScreenTextIntent.translate.starter("hello", question: "Hindi")?.contains("into Hindi") == true, "target language")
            check(ScreenTextIntent.draw.starter("password=abcdefghijkl", question: "") == nil, "credentials are refused")
            check(WorkspaceShortcut.parse("/snip What is this?")?.text == "What is this?", "preserve screen questions")
        }
        check(WorkspaceInput.quoted("One\rTwo\r\nThree\u{2028}Four\u{85}Five\u{2029}End\n") == "> One\n> Two\n> Three\n> Four\n> Five\n> End\n> ", "quote all line separators without doubling CRLF")
        let comparison = "## Plan\r\n> Budget check\r\n> before Friday\r\n\r\n| Item | Hours | Total |\r\n| --- | :---: | ---: |\r\n| A \\| B | 3 | -2.15 |\r\n| `x|y` | 1 | =SUM(C1:C2) |\r\n\r\n---"
        let blocks = WorkspaceMarkup.parse(comparison)
        check(blocks.count == 4 && blocks.first == .heading("Plan") && blocks.last == .rule, "separate Markdown blocks")
        check(blocks[1] == .quote("Budget check\nbefore Friday"), "multi-line quote")
        guard case let .table(table) = blocks[2] else { fatalError("missing table") }
        check(table.rows.map { $0[0] } == ["A | B", "`x|y`"] && table.alignments == [.left, .center, .right], "escaped and literal pipes")
        check(table.spreadsheetText == "Item\tHours\tTotal\nA | B\t3\t-2.15\n`x|y`\t1\t'=SUM(C1:C2)", "spreadsheet-safe paste")
        let uneven = "Name | Price\n--- | ---\nA | B | C"
        check(WorkspaceMarkup.parse(uneven) == [.prose(uneven)], "preserve malformed table")
        check(WorkspaceMarkup.parse("````md\n## Title\n```\n````") == [.code(language: "md", body: "## Title\n```")], "fenced markdown remains verbatim")
        check(WorkspaceMarkup.parse("~~~swift\n> 4") == [.code(language: "swift", body: "> 4")], "unfinished fence stays code")
        check(WorkspaceMarkup.parse(">= 20\n>limit") == [.prose(">= 20\n>limit")], "greater than comparisons remain text")
        let previewText = WorkspaceMarkup.inertPreview("A **short** [answer](clinqy://example) [link](https://example.test)")
        check(String(previewText.characters) == "A short answer link" && previewText.runs.allSatisfy { $0.link == nil },
              "compact preview strips outbound links")
        check(!WorkspaceShortcut.allCases.contains { $0.command == "/notch" }, "retired shortcut stays out of the command picker")
        check(WorkspaceShortcut.parse("/notch")?.shortcut == .chats, "old shortcut opens chats locally")
        let oldDraft = WorkspaceShortcut.parse("/notch Hello")
        check(oldDraft?.shortcut == .ask && oldDraft?.text == "Hello", "old shortcut text stays an unsent draft")
        let clean = ReplySpeech.prepare("**Report** [here](https://example.test/private)\n\u{60}\u{60}\u{60}skip this\u{60}\u{60}\u{60}", automatic: false)
        check(!clean.contains("private") && !clean.contains("skip this") && clean.contains("here"), "remove links and code from speech")
        check(!ReplySpeech.prepare("Your OTP is 123456", automatic: true).contains("123456"), "suppress sensitive speech")
        do {
            let navigation = SpeechNavigation("This is a sample 👩🏽‍💻. Here is the second sentence! Now the last one.")
            check(navigation.count == 3, "recognize complete sentences with emoji")
            let second = navigation.remainder(from: 1)!
            check(second.text == "Here is the second sentence! Now the last one.", "resume at exact UTF-16 boundary")
            check(navigation.sentence(at: second.offset - 1) == 0 && navigation.sentence(at: second.offset) == 1, "sentence progress follows restart")
            check(navigation.remainder(from: -1) == nil && navigation.remainder(from: 3) == nil, "out-of-range skip cannot restart playback")
            check(SpeechNavigation("").count == 0 && SpeechNavigation("OK").count == 1, "empty and single reply")
        }
        let captionText = "Hey 👩🏽‍💻. आपकी फ़ाइल तैयार है।"
        let original = "Hello 🌻 studio"
        let field = DictationFieldState(text: original, selection: (original as NSString).range(of: "🌻"))
        check(field?.matchesSelection(in: original, selected: "🌻") == true, "exact selected grapheme is editable")
        check(field?.matchesSelection(in: original, selected: "🌻 ") == false, "whitespace cannot be added or lost")
        check(field?.matchesSelection(in: original + "!", selected: "🌻") == false, "nearby change invalidates selection")
        check(DictationFieldState(text: "x", selection: NSRange(location: 0, length: 0))?.matchesSelection(in: "x", selected: "") == false, "no replacement at insertion point")
        check(DictationFieldState(text: "é", selection: NSRange(location: 0, length: 1))?.matchesSelection(in: "é", selected: "e\u{301}") == false, "selection requires exact bytes")
        check(field?.replaced(in: original, by: "from the") == "Hello from the studio", "dictation uses original UTF16 range")
        check(field?.replaced(in: "Hello 🌻 Studio", by: "from") == nil, "manual edit invalidates dictation")
        check(DictationFieldState(text: original, selection: NSRange(location: 7, length: 0)) == nil, "reject split unicode selection")
        check(DictationFieldState(text: original, selection: NSRange(location: NSNotFound, length: 1)) == nil, "missing selection is safe")
        do {
            let cube = WorkspaceVisual.cube
            let cubeString = String(decoding: try JSONEncoder().encode(cube), as: UTF8.self)
            let reopened = try WorkspaceVisual.parse(cubeString)
            check(reopened == cube && cube.items.count == 8 && cube.edges?.count == 12, "3D example round-trips as data")
            let front = WorkspaceProjection(items: cube.items, yaw: 0, pitch: 0)
            let side = WorkspaceProjection(items: cube.items, yaw: .pi / 2, pitch: 0)
            check(front.nodes[0].depth > front.nodes[4].depth && side.nodes[0].x > side.nodes[4].x, "orbit changes the actual 3D projection")
            check(side.nodes.allSatisfy { abs($0.x) + $0.radius <= 1 && abs($0.y) + $0.radius <= 1 }, "projected spheres stay inside canvas")
            var broken = cube
            broken.edges = [[1,99]]
            check(!broken.valid, "reject missing model vertices")
            check((try? WorkspaceVisual.parse("{\"do\":\"click\"," + cubeString.dropFirst())) == nil, "reject action payload smuggled into drawing")
            let chart = try WorkspaceVisual.parse(#"{"kind":"chart","title":"Change","unit":"%","answer":"A drop followed by a rise.","items":[{"label":"Q1","value":-10,"detail":"Drop"},{"label":"Q2","value":30,"detail":"Rise"}]}"#)
            check(chart.bar(-10).zero == 0.25 && chart.bar(-10).end == 0 && chart.bar(30).end == 1, "negative and positive bars share a real zero baseline")
            let model = WorkspaceModel(root: root.appendingPathComponent("visuals"))
            model.create(name: "Draw", instructions: "", memory: "", mode: .draw)
            let chatID = model.selectedID!, task = UUID()
            check(model.begin(chatID, task: task, request: "Draw a cube", files: [], fromDraft: true, mode: .draw), "enter isolated drawing mode")
            model.finish(chatID, task: task, reply: cube.answer, files: [], failed: false, visual: cube)
            let loaded = WorkspaceModel(root: root.appendingPathComponent("visuals")).thread(chatID)!
            check(loaded.messages.last?.visual == cube && loaded.mode == .draw, "drawings reopen in chat without a model call")
            check(loaded.transcript().contains("Corner A") && loaded.latestMatch("Corner H") != nil, "chart and model labels remain searchable")
        }
        do {
            let base = root.appendingPathComponent("branch")
            let store = WorkspaceModel(root: base)
            store.create(name: "Studio", instructions: "Keep private", memory: "Do not copy")
            let source = store.selected!.id, task = UUID()
            let file = root.appendingPathComponent("private-attachment.txt")
            check(store.begin(source, task: task, request: "Prepare the brief", files: [file], fromDraft: true), "begin branch fixture")
            store.finish(source, task: task, reply: "Here is the outline", files: [file], failed: false)
            let original = store.selected!.messages.last!
            let edited = store.editVersion(in: source, message: original, keeping: "Private edit")!
            store.draft = "Keep my draft"
            store.attachments = [file]
            let through = WorkspaceModel.Branch(thread: store.selected!, through: original.id)!
            let initial = WorkspaceModel.Branch(thread: store.selected!, through: store.selected!.messages.first!.id)!
            check(through.mode == .ask && through.history(includePrevious: false).count == 1, "branch defaults to selected answer in Ask")
            check(initial.history(includePrevious: true).isEmpty, "editing first prompt starts with empty history")
            check(!store.branch(through, includePrevious: true, mode: .act, draft: ""), "branch cannot launch an action")
            check(store.branch(through, includePrevious: true, mode: .draft, draft: "Make it shorter"), "branch with previous exchange")
            let copy = store.selected!
            check(copy.id != source && copy.messages.count == 2 && copy.mode == .draft && copy.draft == "Make it shorter", "editable independent branch")
            check(copy.messages.allSatisfy { $0.versions == nil && $0.files.isEmpty && $0.sources == nil && $0.taskID == nil && $0.id != edited.id }, "branch excludes task and file handles and local edits")
            check(copy.instructions.isEmpty && copy.memory.isEmpty && copy.attachments.isEmpty && !copy.busy, "branch has no private agent state")
            check(store.thread(source)?.draft == "Keep my draft" && store.thread(source)?.attachments == [file], "source composer intact")
            store.flush()
            let reload = WorkspaceModel(root: base)
            check(reload.thread(copy.id)?.messages == copy.messages && reload.thread(source)?.draft == "Keep my draft", "branch and original persist separately")
            store.select(source)
            check(store.clearMessages(source, through: edited.id), "clear original")
            check(!store.branch(through, includePrevious: false, mode: .ask, draft: ""), "cleared context cannot be restored by stale branch")
        }
        let word = VoiceWord.create(spelling: "Clinqy", heard: "clinky", existing: [])!
        let phrase = VoiceWord.create(spelling: "Clinqy Pro", heard: "clinky professional", existing: [word])!
        let words = [word, phrase]
        check(VoiceWord.apply(to: "Try CLINKY professional, then clinky.", words: words) == "Try Clinqy Pro, then Clinqy.", "longest dictionary phrase wins")
        let urls = "clinky.io me@clinky.example https://example.test/clinky"
        check(VoiceWord.apply(to: urls, words: words) == urls, "preserve email and URL spellings")
        check(VoiceWord.create(spelling: "Clinky", heard: "", existing: words) == nil, "reject conflicting dictionary alias")
        check(VoiceWord.create(spelling: "Clinqy\nopen", heard: "", existing: []) == nil, "reject multiline vocabulary")
        check(ReplySpeech.caption(captionText, at: (captionText as NSString).range(of: "फ़ाइल")).contains("फ़ाइल"), "UTF-16 caption ranges")
        check(WorkspaceShortcut.parse("/ask   explain this")?.text == "explain this", "shortcut preserves only the request")
        check(WorkspaceShortcut.parse("/guide Show me export")?.shortcut == .guide, "guide shortcut")
        let step = #"{"instruction":"Choose Export","target":2,"checkpoint":"A dialog appears"}"#
        check(GuideStep.parse(step, count: 2)?.target == 2, "guide references a reviewed control")
        check(GuideStep.parse(step, count: 1) == nil && GuideStep.parse(step, count: 0) == nil, "guide never points beyond the supplied list")
        let unsafe = #"{"instruction":"Continue","target":1,"checkpoint":"Done","action":"press"}"#
        check(GuideStep.parse(unsafe, count: 1) == nil, "no executable fields in guide responses")
        let guideText = try GuideStep.prompt(goal: "Export", app: "Demo", previous: [], labels: ["Save", "Export \"PDF\"", "token=abcdefghijk"])
        check(!guideText.contains("abcdefghijk") && guideText.contains("Export"), "mask credentials in guide controls")
        check(WorkspaceShortcut.parse("/draft")?.shortcut == .draft && WorkspaceShortcut.parse("/drafts/file.txt") == nil, "shortcut needs a complete word")
        check(WorkspaceAgentPreset.all.first(where: { $0.name == "Writer" })?.mode == .draft, "writer begins in text-only mode")
        check(WorkspaceShortcut.reserves("  /Ask  explain   ", acceptingNewRequest: true), "explicit question takes priority over a selected app or correction")
        check(WorkspaceShortcut.reserves("/dr", acceptingNewRequest: true), "incomplete shortcut cannot become automation")
        check(WorkspaceShortcut.reserves("@Notes: remember", acceptingNewRequest: true), "named chat takes priority")
        check(!WorkspaceShortcut.reserves("/Users/me/report.md", acceptingNewRequest: true), "file requests still reach normal routing")
        check(!WorkspaceShortcut.reserves("/draft a note", acceptingNewRequest: false), "pending reviews retain their input")
        check(WorkspaceShortcut.parse("/live scroll up")?.shortcut == .live, "live companion shortcut")
        check(WorkspaceShortcut.parse("/talk")?.shortcut == .talk, "talk shortcut")
        let turn = UUID()
        let queuedVoice = TalkPolicy.Pending(id: turn, transcript: "Explain a tidal pool.", provider: "example", model: "speech")
        func maySpeak(_ text: String = "Explain a tidal pool.", active: Bool = true, id: UUID? = nil, model: String = "speech", remaining: Int = 1) -> Bool {
            queuedVoice.accepts(id: id ?? turn, text: text, provider: "example", model: model, active: active, remaining: remaining)
        }
        check(maySpeak() && !maySpeak(active: false), "only the visible Talk session can send a countdown question")
        check(!maySpeak("Changed") && !maySpeak(id: UUID()) && !maySpeak(model: "different"), "edits, newer session and changed model stop autosend")
        check(!maySpeak(remaining: 0), "bounded hands-free session")
        check(TalkPolicy.problem(" ") != nil && TalkPolicy.problem("My verification code is 100000.") != nil, "no blank or private voice questions")
        check(TalkPolicy.shouldStop("Stop listening!") && !TalkPolicy.shouldStop("How do I stop listening to a podcast?"), "isolated spoken stop word")
        let talkLog = (0..<6).map { TalkTurn(question: "Question number " + String($0), answer: "Answer " + String($0)) }
        let talkPrompt = TalkPolicy.prompt(question: "What about today?", turns: talkLog)
        check(!talkPrompt.contains("Question number 1") && talkPrompt.contains("Answer 2") && talkPrompt.contains("Answer 5") && talkPrompt.hasSuffix("What about today?"), "only last four Talk exchanges and current question")
        check(WorkspaceShortcut.parse("/today")?.shortcut == .today, "today shortcut")
        var hiddenChat = WorkspaceThread(name: "Old")
        hiddenChat.archived = true
        let choices = [WorkspaceThread(name: "Notebook"), hiddenChat, WorkspaceThread(name: "Note")]
        check(CommandChoice.matches("@", chats: choices).count == 2, "shortcut list omits archived assistants")
        check(CommandChoice.matches("@Note", chats: choices).first?.action == .fill("@Note: "), "exact match comes first")
        check(CommandChoice.matches("@Note: hello", chats: choices).isEmpty, "never intercept a finished mention")
        check(CommandChoice.matches("/dr", chats: []).first?.action == .fill("/draft "), "partial command completes into unsent text")
        check(CommandChoice.matches("/draft hello", chats: []).first?.action == .open("/draft hello"), "complete text shortcut preserves input")
        check(CommandChoice.index(0, moving: -1, count: 4) == 3 && CommandChoice.index(3, moving: 1, count: 4) == 0, "keyboard arrows wrap")
        check(CommandChoice.index(3, moving: -1, count: 0) == 0, "filtered empty list")
        let periodic = "Give me a fresh writing prompt"
        let now = Date()
        let earlier = now.addingTimeInterval(-86400 * 3)
        let old = UUID(), new = UUID()
        var journal = WorkspaceThread(name: "Journal")
        journal.messages = [
            WorkspaceMessage(text: periodic, isUser: true, date: earlier, taskID: old, responseMode: .ask),
            WorkspaceMessage(text: "Write about sound", isUser: false, date: earlier, taskID: old, responseMode: .ask),
            WorkspaceMessage(text: periodic, isUser: true, date: now, taskID: new, responseMode: .ask),
            WorkspaceMessage(text: "Describe a colour", isUser: false, date: now, taskID: new, responseMode: .ask)
        ]
        func ideas(_ excluded: Set<UUID> = []) -> [WorkspaceRoutine] {
            WorkspaceRoutine.suggestions(in: journal, excluding: excluded, now: now)
        }
        check(ideas().first?.dayCount == 2 && ideas().first?.owner == journal.id, "only this agent's repeated requests")
        check(ideas([old]).isEmpty, "automatic occurrences cannot generate suggestions")
        journal.messages[0].date = now
        check(ideas().isEmpty, "same-day retries are not routines")
        journal.messages[0].date = earlier
        journal.messages[0].files = [root]
        check(ideas().isEmpty, "attachments require explicit selection")
        journal.messages[0].files = []
        journal.messages[1].failed = true
        check(ideas().isEmpty, "exclude failed runs")
        journal.messages[1].failed = false
        journal.messages[0].responseMode = .act
        journal.messages[2].responseMode = .act
        check(ideas().isEmpty, "never suggest automating desktop actions")
        let chats = WorkspaceModel(root: root)
        try WorkspaceDocumentTests.run(root, check: check)
        let a = chats.selectedID!
        let first = UUID(), second = UUID()
        chats.update(a, name: "Scout", instructions: "Research only", memory: "Prefer open sources")
        chats.draft = "Find Acme"
        let file = root.appendingPathComponent("notes.txt")
        chats.attachments = [file, file, URL(string: "https://example.com")!]
        check(chats.attachments == [file], "only distinct local paths")
        chats.create(name: "Writer", instructions: "Draft a story", memory: "")
        let b = chats.selectedID!
        check(chats.attachments.isEmpty && chats.draft.isEmpty, "draft isolation")
        check(chats.addressed("@Scout: research Acme")?.id == a, "route named agent")
        check(chats.addressed("@writer: plan")?.request == "plan", "strip name from request")
        check(chats.addressed("@missing: help") == nil, "unknown agent")
        check(Secrets.mask("ntn_Testing12345678901234567890") == "ntn_[redacted]", "service credential redaction")
        check(chats.begin(b, task: second, request: "Write an intro", files: [], fromDraft: true), "second chat starts")
        chats.select(a)
        check(chats.draft == "Find Acme", "draft preserved on tab change")
        check(chats.begin(a, task: first, request: chats.draft, files: chats.attachments, fromDraft: true), "first chat starts")
        check(chats.draft.isEmpty && chats.attachments.isEmpty, "sent draft consumed")
        check(!chats.begin(a, task: UUID(), request: "Collision", files: [], fromDraft: true), "one active task per chat")
        chats.progress(a, task: first, status: "Waiting", question: "Private prompt", options: ["Secret choice"], sensitive: true)
        var recipient: UUID?
        chats.onAnswer = { id, _ in recipient = id }
        chats.select(b)
        chats.answer(a, text: "sensitive answer")
        check(recipient == first, "answer uses originating task")
        chats.finish(b, task: first, reply: "stale", files: [], failed: false)
        check(chats.thread(b)?.activeTask == second, "wrong task cannot finish chat")
        chats.finish(b, task: second, reply: "Writer-specific prose", files: [], failed: false)
        check(chats.selected?.suggestions.first?.title == "Shorten", "draft follow-up")
        let originalMessage = chats.selected!.messages.last!
        let localEdit = "Keep this alternate phrasing offline."
        let withVersion = chats.editVersion(in: b, message: originalMessage, keeping: localEdit)
        check(withVersion?.versions?.first?.text == localEdit && withVersion?.text == originalMessage.text, "save edit without replacing original")
        check(chats.editVersion(in: b, message: originalMessage, keeping: "stale") == nil, "reject stale editor")
        check(chats.editVersion(in: b, message: withVersion!, keeping: "password=abcdefghijk") == nil, "refuse secrets in version")
        check(chats.editVersion(in: b, message: withVersion!, keeping: localEdit) == nil, "no duplicate versions")
        do {
            let task = UUID(), event = UUID()
            var chat = chats.selected!
            chat.memory = "Unshared agent note"
            chat.draft = "Private composer text"
            let sample = WorkspaceSearch.Index(chats: [chat],
                saved: [.init(id: "note1", origin: .mac, text: "Studio plans for Tuesday")],
                schedules: [.init(id: event, title: "Write a studio brief", detail: "Tomorrow")],
                tasks: [.init(id: task, title: "Check studio lighting", detail: "#abdfcd83 · Ready")])
            check(sample.search("realtime", scope: .shortcuts).first?.target == .shortcut(.live), "find Live by its Realtime integration")
            check(sample.search("share window", scope: .shortcuts).first?.target == .shortcut(.live), "find window sharing")
            check(sample.search("watch task", scope: .shortcuts).first?.target == .shortcut(.telegram), "find Telegram progress notices")
            check(sample.search("studio", scope: .all).count == 3, "cross-workspace search finds notes, schedules and tasks")
            let short = "What should we bring to the studio review?"
            check(WorkspaceMessage(text: short, isUser: true).matchSnippet("studio") == short, "preserve whole short search matches")
            let long = String(repeating: "Long text ", count: 20) + "Before the studio review " + String(repeating: "after ", count: 20)
            let excerpt = WorkspaceMessage(text: long, isUser: true).matchSnippet("studio") ?? ""
            check(excerpt.hasPrefix("…") && excerpt.hasSuffix("…") && excerpt.contains("Before the studio review"), "long result indicates omitted text at both ends")
            check(sample.search("realtime", scope: .shortcuts).first?.target == .shortcut(.live), "find Live by its Realtime integration")
            check(sample.search("share window", scope: .shortcuts).first?.target == .shortcut(.live), "find window sharing")
            check(sample.search("watch task", scope: .shortcuts).first?.target == .shortcut(.telegram), "find Telegram progress notices")
            check(sample.search("studio", scope: .saved).first?.target == .saved("note1"), "narrow to saved")
            check(sample.search("realtime", scope: .shortcuts).first?.target == .shortcut(.live), "find Live by its Realtime integration")
            check(sample.search("share window", scope: .shortcuts).first?.target == .shortcut(.live), "find window sharing")
            check(sample.search("watch task", scope: .shortcuts).first?.target == .shortcut(.telegram), "find Telegram progress notices")
            check(sample.search("studio", scope: .schedules).first?.target == .schedule(event), "find schedule for review")
            check(sample.search("#abdfcd83", scope: .tasks).first?.target == .task(task), "find task by short id")
            check(sample.search("specific prose", scope: .chats).first?.target == .chat(chat.id, "specific prose"), "search opens matching message")
            check(sample.search("/draft", scope: .all).first?.target == .shortcut(.draft), "search shortcuts open review")
            check(sample.search("OCR", scope: .all).first?.target == .shortcut(.snip), "find screen text by OCR")
            check(sample.search("plan my day", scope: .shortcuts).first?.target == .shortcut(.today), "find planner by feature name")
            check(sample.search("slack", scope: .shortcuts).first?.target == .shortcut(.connections), "find account by service")
            check(sample.search("realtime", scope: .shortcuts).first?.target == .shortcut(.live), "find Live by its Realtime integration")
            check(sample.search("share window", scope: .shortcuts).first?.target == .shortcut(.live), "find window sharing")
            check(sample.search("watch task", scope: .shortcuts).first?.target == .shortcut(.telegram), "find Telegram progress notices")
            check(sample.search("studio", scope: .shortcuts).isEmpty, "shortcuts exclude local data")
            check(sample.search("", scope: .shortcuts).count == WorkspaceShortcut.allCases.count - 1, "shortcut index omits itself")
            check(WorkspaceShortcut.parse("/slack") == nil, "search hint cannot trigger a command")
            check([localEdit,chat.draft,chat.memory].allSatisfy { sample.search($0, scope: .all).isEmpty }, "never index private revisions, agent memory or unsent drafts")
        }
        let privateCopy = chats.selected!
        let providerInput = WorkspaceInput.make(privateCopy, request: "Next", documents: .init(), history: true, preferences: true)
        check(!privateCopy.context(for: UUID()).contains(localEdit) && !providerInput.text.contains(localEdit), "private edits excluded from both model paths")
        check(!privateCopy.transcript().contains(localEdit), "private edits excluded from transcript")
        chats.draft = "Continue later"
        check(chats.selected?.suggestions.isEmpty == true, "preserve draft instead of suggestions")
        chats.togglePin(b)
        chats.flush()
        let restored = WorkspaceModel(root: root)
        let loadedEdit = restored.thread(b)!.messages.last!
        check(loadedEdit.versions?.first?.text == localEdit, "local edit remains after restarting")
        let deletedVersion = restored.editVersion(in: b, message: loadedEdit, removing: loadedEdit.versions!.first!.id)
        check(deletedVersion?.versions == nil && deletedVersion?.text == originalMessage.text, "delete version without deleting original")
        do {
            var full = deletedVersion!
            for n in 1...WorkspaceMessage.versionLimit {
                full = restored.editVersion(in: b, message: full, keeping: "Draft \(n)")!
            }
            let oldest = full.versions!.first!.id
            check(restored.editVersion(in: b, message: full, keeping: "New edit") == nil, "full editor needs explicit replacement")
            check(restored.editVersion(in: b, message: full, keeping: "New edit", removing: UUID()) == nil, "reject stale replacement ID")
            check(restored.editVersion(in: b, message: full, keeping: "Draft 1", removing: oldest) == nil, "duplicate edit cannot remove original version")
            check(restored.editVersion(in: b, message: full, keeping: "password=abcdefghijk", removing: oldest) == nil, "invalid replacement never removes the oldest")
            let saved = restored.editVersion(in: b, message: full, keeping: "New edit", removing: oldest)
            check(saved?.text == originalMessage.text && saved?.versions?.map(\.text) == (2...8).map { "Draft \($0)" } + ["New edit"], "confirmed replacement keeps the other seven versions in order")
            check(restored.editVersion(in: b, message: full, keeping: "Another edit", removing: oldest) == nil, "cannot replay replacement")
        }
        check(restored.threads.first?.id == b && restored.draft == "Continue later", "pin and draft after restart")
        check(restored.thread(a)?.activeTask == first && restored.thread(a)?.question == nil, "no stale approvals after restart")
        let rows = try SQLiteDatabase(file: root.appendingPathComponent("chats.sqlite")).rows("SELECT data FROM chats")
        let disk = rows.flatMap { $0 }.joined()
        check(!["Private prompt", "Secret choice", "sensitive answer"].contains { disk.contains($0) }, "no persisted approval data")
        restored.finish(a, task: first, reply: "Acme reported revenue", files: [file], failed: false)
        check(restored.thread(a)?.unread == true, "completion while away")
        restored.select(a)
        check(restored.thread(a)?.unread == false, "mark read")
        check(restored.remember("Summarize in bullets", for: a), "explicit agent memory")
        let context = restored.thread(a)!.context(for: UUID())
        check(context.contains("Research only") && context.contains("Summarize in bullets") && context.contains("Acme reported revenue") && !context.contains("Writer-specific prose"), "thread context isolation")
        restored.chooseMode(.ask)
        restored.flush()
        check(WorkspaceModel(root: root).thread(a)?.mode == .ask && restored.thread(b)?.mode == .act, "text mode is persistent and thread-specific")
        let textTask = UUID()
        check(restored.begin(a, task: textTask, request: "What is needed?", files: [], fromDraft: true, mode: .ask), "text task owns the chat")
        restored.draft = "Keep for later"
        check(!restored.canSend, "text replies cannot receive steering or start automation")
        restored.stream(a, task: UUID(), text: "Stale tokens")
        check(restored.thread(a)?.partialReply == "", "discard stale stream")
        restored.stream(a, task: textTask, text: "Current tokens")
        check(restored.thread(a)?.partialReply == "Current tokens", "stream current response")
        restored.flush()
        check(WorkspaceModel(root: root).thread(a)?.partialReply == "", "partial response is never persisted")
        restored.finish(a, task: textTask, reply: "Read the notes", files: [], failed: false)
        check(restored.thread(a)?.messages.last?.responseMode == .ask && restored.draft == "Keep for later" && restored.canSend, "completion preserves newer draft and reply mode")
        restored.saveRequest("Separate request", for: a)
        check(!restored.takeRequest("Separate request", from: a) && restored.draft == "Keep for later", "saved request cannot displace a draft")
        check(WorkspaceModel(root: root).thread(a)?.savedRequests == ["Separate request"], "save without sending")
        let snapshot = restored.thread(a)!
        check(snapshot.matches(" acme ").count == 2 && snapshot.latestMatch("REVENUE")?.contains("reported") == true, "search messages in order")
        check(snapshot.matches("notes.txt").count == 2 && snapshot.matches("  ").isEmpty, "search filenames, ignore whitespace")
        let transcript = snapshot.transcript()
        check(transcript.contains("notes.txt") && !transcript.contains(root.path) && !transcript.contains("Separate request") &&
              !transcript.contains("Keep for later") && !transcript.contains("Prefer open sources") &&
              !transcript.contains("Research only"), "export user-visible messages only")
        restored.draft = ""
        check(restored.takeRequest("Separate request", from: a) && restored.draft == "Separate request", "restore on demand")
        let recovery = UUID()
        check(restored.begin(a, task: recovery, request: restored.draft, files: [file], fromDraft: true, mode: .ask), "start recoverable chat")
        restored.select(b)
        restored.finish(a, task: recovery, reply: "Couldn’t read file", files: [], failed: true, restoreRequest: true)
        check(restored.selectedID == b && restored.thread(a)?.draft == "Separate request" && restored.thread(a)?.attachments == [file], "failure restores original chat only")
        restored.select(a)
        restored.hasSchedules = { $0 == a }
        restored.toggleArchive(a)
        check(restored.thread(a)?.archived == false, "scheduled agent remains active")
        restored.hasSchedules = { _ in false }
        restored.draft = "password=abcdefghijk"
        check(!restored.remember(restored.draft, for: a), "credentials rejected")
        restored.flush()
        check(WorkspaceModel(root: root).thread(a)?.draft.contains("abcdefghijk") == false, "persisted draft redacted")
        restored.toggleArchive(a)
        check(restored.thread(a)?.archived == true && restored.selectedID != a, "archive")
        var endedChats = [UUID]()
        restored.onEndSession = { endedChats.append($0) }
        restored.hasSchedules = { $0 == a }
        restored.delete(a)
        check(restored.thread(a) != nil, "owned schedules protected")
        restored.hasSchedules = { _ in false }
        restored.delete(a)
        check(endedChats == [a], "only successful deletion ends the conversation session")
        check(WorkspaceModel(root: root).thread(a) == nil, "permanent chat deletion")
        check(fm.fileExists(atPath: root.appendingPathComponent(a.uuidString).path), "keep user documents")
        let reviews = WorkspaceModel(root: root.appendingPathComponent("reviews"))
        let reviewOwner = reviews.selectedID!
        reviews.update(reviewOwner, name: "Travel", instructions: "Explain options", memory: "Prefer trains")
        let historyID = UUID()
        _ = reviews.begin(reviewOwner, task: historyID, request: "Earlier query", files: [], fromDraft: false, mode: .ask)
        reviews.finish(reviewOwner, task: historyID, reply: "Earlier answer", files: [], failed: false)
        let excerpt = root.appendingPathComponent("source.md")
        try "Original document".write(to: excerpt, atomically: true, encoding: .utf8)
        reviews.chooseMode(.ask)
        reviews.draft = "What does the file say?"
        reviews.attachments = [excerpt]
        let originalReview = reviews.selected!
        let docs = try WorkspaceDocuments.collect([excerpt], question: reviews.draft)
        let isolated = WorkspaceInput.make(originalReview, request: reviews.draft, documents: docs, history: false, preferences: false)
        let full = try WorkspaceInput.collect(originalReview, request: reviews.draft)
        let continued = try WorkspaceInput.collect(originalReview, request: reviews.draft, history: false)
        check(!continued.text.contains("Earlier answer") && continued.text.contains("Prefer trains") &&
              continued.text.contains("Original document"), "continued session skips replay but keeps current preferences and files")
        check(full.text.contains("Earlier answer") && full.text.contains("Prefer trains") && full.text.contains("Original document"), "normal context includes recent chat, notes and file")
        check(!isolated.text.contains("Earlier") && !isolated.text.contains("Prefer trains") && !isolated.text.contains("Travel") && isolated.text.contains("Original document"), "preview context exclusions")
        let approved = WorkspaceInput.Review(original: originalReview, input: isolated, providerID: "sample", modelID: "one")
        check(!approved.isCurrent(originalReview, providerID: "other", modelID: "one") &&
              !approved.isCurrent(originalReview, providerID: "sample", modelID: "two"), "provider or model change invalidates preview")
        var received = ""
        reviews.onReviewedSend = { received = $0.input.text; return true }
        try "Replaced file".write(to: excerpt, atomically: true, encoding: .utf8)
        check(reviews.sendReviewed(approved) && received.contains("Original document") && !received.contains("Replaced file"), "reviewed send uses frozen text only")
        reviews.draft = "Different"
        check(!reviews.sendReviewed(approved), "changed composer rejects old review")
        reviews.draft = originalReview.draft
        reviews.chooseMode(.act)
        check(!reviews.sendReviewed(approved), "review cannot turn into desktop automation")
        do {
            let styleRoot = root.appendingPathComponent("reply-styles")
            let styles = WorkspaceModel(root: styleRoot)
            let first = styles.selected!
            check(first.replyStyle == nil && first.style.instruction == nil, "no additional prompt by default")
            styles.chooseMode(.ask)
            styles.draft = "Preserve this"
            let initial = styles.selected!
            let snapshot = WorkspaceInput.Review(original: initial, input: isolated, providerID: "sample", modelID: "one")
            let warm = WorkspaceReplyStyle(length: .short, tone: .warm, layout: .bullets, language: .hinglish)
            check(styles.saveStyle(for: first.id, original: .init(), updated: warm, replacingDefault: .init()), "save style and new chat default")
            check(styles.draft == "Preserve this" && styles.selected?.mode == .ask, "style edit keeps pending composer")
            check(!snapshot.isCurrent(styles.selected, providerID: "sample", modelID: "one"), "style invalidates context review")
            check(!styles.saveStyle(for: first.id, original: .init(), updated: .init()), "stale style refused")
            check(!styles.saveStyle(for: first.id, original: warm, updated: .init(), replacingDefault: .init()), "stale default refused")
            var sample = styles.selected!
            sample.messages = [.init(text: "old sensitive reference", isUser: false, files: [excerpt])]
            let styled = WorkspaceInput.make(sample, request: "Next", documents: .init(), history: false, preferences: true)
            let without = WorkspaceInput.make(sample, request: "Next", documents: .init(), history: false, preferences: false)
            check(styled.text.contains("Latin script") && !styled.text.contains("old sensitive reference"), "isolated reply can keep style")
            check(!without.text.contains("Reply style") && !without.text.contains("Latin script"), "excluding preferences also excludes style")
            let taskInput = sample.context(for: UUID(), includeHistory: false)
            check(taskInput.contains("Latin script") && !taskInput.contains("old sensitive reference") && !taskInput.contains(excerpt.path), "unattended context omits messages and file paths")
            let reopened = WorkspaceModel(root: styleRoot)
            check(reopened.defaultStyle == warm && reopened.selected?.style == warm && reopened.draft == "Preserve this", "atomic style reload")
            check(reopened.create(name: "Second", instructions: "", memory: "") && reopened.selected?.style == warm, "future chat adopts preference")
            let second = reopened.selectedID!
            check(reopened.saveStyle(for: second, original: warm, updated: .init()) && reopened.defaultStyle == warm, "reset one chat only")
            check(reopened.thread(first.id)?.style == warm && WorkspaceThread(name: "Phone").style.instruction == nil, "other chat and phone isolation")
            check(reopened.saveStyle(for: second, original: .init(), updated: .init(), replacingDefault: warm), "reset defaults")
            check(WorkspaceModel(root: styleRoot).defaultStyle == .init(), "cleared default persists")
        }
        let savedFile = root.appendingPathComponent("saved-fixtures.sqlite")
        do {
            let file = root.appendingPathComponent("follow-ups.sqlite")
            let store = WorkspaceSaved(file: file)
            let time = Date(timeIntervalSince1970: 1_900_000_000)
            var requests = [Bool]()
            store.remindersChanged = { requests.append($0) }
            check(!store.capture("From phone", origin: .telegram, remoteKey: "7", reminder: time), "remote capture cannot schedule a banner")
            check(store.capture("Review tomorrow", origin: .mac, reminder: time), "save reminder")
            let item = store.entries.first!
            let identifier = item.reminderID!
            check(identifier.hasPrefix("clinqy.saved.") && !identifier.contains(item.text), "no reminder text on notification")
            check(store.due(through: time.addingTimeInterval(-1)).isEmpty && store.due(through: time) == [item], "due boundary")
            check(store.change(item) { $0.pinned = true } && store.entries.first?.reminderID == identifier, "pin cannot duplicate banner")
            check(store.change(store.entries.first!) { $0.reminder = time.addingTimeInterval(900) }, "snooze reminder")
            let snoozed = store.entries.first!
            check(snoozed.reminderID != identifier && store.due(through: time).isEmpty, "invalidate earlier reminder")
            check(WorkspaceSaved(file: file).reminders == [snoozed], "restore reminder")
            check(store.change(snoozed) { $0.done = true } && store.entries.first?.reminder == nil, "completion clears banner")
            check(requests == [true, true, false], "reconcile only when times change")
            check(store.change(store.entries.first!) { $0.done = false } && store.reminders.isEmpty, "reopen does not reschedule")
        }
        let saved = WorkspaceSaved(file: savedFile)
        check(!saved.capture("password=abcdefghijk", origin: .mac), "protected text stays out of saved items")
        check(!saved.capture("test", origin: .telegram), "require a remote identity")
        check(saved.capture("Take the proofs to review", origin: .telegram, remoteKey: "recipient:1"), "capture a phone note")
        let phone = saved.entries.first!
        check(saved.change(phone) { $0.text = "Take three proofs"; $0.done = true }, "save changes to a local copy")
        check(saved.capture("Take the proofs to review", origin: .telegram, remoteKey: "recipient:1") &&
              saved.entries.count == 1 && saved.entries.first?.text == "Take three proofs", "duplicate delivery never rewrites an edit")
        check(!saved.remove(phone), "stale saved copy cannot be removed")
        check(saved.capture("Ideas", origin: .mac) && saved.capture("Notes", origin: .chat), "save Mac and chat copies")
        let savedAgain = WorkspaceSaved(file: savedFile)
        check(savedAgain.matches("PROOFS", done: true).count == 1 && savedAgain.openCount == 2, "search and status survive relaunch")
        let ideasEntry = savedAgain.matches("ideas", done: false).first!
        check(savedAgain.change(ideasEntry) { $0.pinned = true } && savedAgain.entries.first?.id == ideasEntry.id, "pin saved copy")
        check(savedAgain.remove(savedAgain.entries.first!) && WorkspaceSaved(file: savedFile).entries.count == 2, "remove saved copy")
        let notes = WorkspaceModel(root: root.appendingPathComponent("notes-fixture"))
        let owner = notes.selectedID!
        let suggestion = "End written answers with a source list"
        check(notes.proposeNote(suggestion, for: owner) && notes.proposeNote(suggestion, for: owner), "suggest a note")
        check(notes.selected?.proposedNotes?.count == 1 && notes.selected?.context(for: UUID()).contains(suggestion) == false, "deduplicate and isolate unapproved notes")
        check(!notes.proposeNote("password=abcdefghijk", for: owner), "refuse private note suggestions")
        check(notes.proposeNote("Avoid acronyms", for: owner), "new suggestion during review")
        check(notes.saveNotes(for: owner, original: "", revised: suggestion, reviewed: [suggestion]), "apply edited notes")
        check(notes.selected?.memory == suggestion && notes.selected?.proposedNotes == ["Avoid acronyms"], "preserve concurrent proposals")
        check(!notes.saveNotes(for: owner, original: "", revised: "Overwrite", reviewed: []), "stale notes rejected")
        check(!notes.saveNotes(for: owner, original: suggestion, revised: "password=abcdefghijk", reviewed: []), "block secrets in edited notes")
        let active = UUID()
        _ = notes.begin(owner, task: active, request: "Hi", files: [], fromDraft: true)
        let beforeReply = notes.selected!.messages.last!.id
        check(!notes.clearMessages(owner, through: beforeReply), "keep running conversation")
        notes.finish(owner, task: active, reply: "Hello", files: [], failed: false)
        check(!notes.clearMessages(owner, through: beforeReply), "stale confirmation cannot clear later messages")
        notes.draft = "Unsent"
        check(notes.clearMessages(owner, through: notes.selected!.messages.last!.id) &&
              notes.selected?.messages.isEmpty == true && notes.selected?.proposedNotes == nil &&
              notes.selected?.memory == suggestion && notes.draft == "Unsent", "clear transcript only")
        for _ in 0..<2 {
            notes.create(name: "New chat", instructions: "", memory: "")
            _ = notes.begin(notes.selectedID!, task: UUID(), request: "Plan: this trip", files: [], fromDraft: true)
        }
        check(notes.addressed("@Plan this trip: ask")?.id != nil &&
              notes.addressed("@Plan this trip (2): ask")?.id == notes.selectedID, "generated names stay addressable")
        let directory = root.appendingPathComponent("failure-fixture", isDirectory: true)
        let instance = WorkspaceModel(root: directory)
        let originalChat = instance.selectedID!
        let db = try SQLiteDatabase(file: directory.appendingPathComponent("chats.sqlite"))
        let initialRow = try db.rows("SELECT data FROM chats")
        instance.draft = "This is a small, persistent draft"
        instance.attachments = [file]
        instance.chooseMode(.draft)
        instance.flush()
        let afterDraft = try db.rows("SELECT data FROM chats")
        check(initialRow == afterDraft, "typing does not rewrite the full transcript")
        let reloaded = WorkspaceModel(root: directory)
        check(reloaded.draft == instance.draft && reloaded.attachments == [file] && reloaded.selected?.mode == .draft, "restore the entire composer together")
        let run = UUID()
        check(instance.begin(originalChat, task: run, request: instance.draft, files: [file], fromDraft: true, mode: .draft), "consume a stored draft")
        let consumed = try db.rows("SELECT id FROM composers")
        check(consumed.isEmpty && WorkspaceModel(root: directory).draft.isEmpty, "no stale draft after beginning a run")
        try db.execute("CREATE TRIGGER offline BEFORE INSERT ON chats BEGIN SELECT RAISE(FAIL, 'disk full'); END;")
        instance.finish(originalChat, task: run, reply: "Preserve output", files: [], failed: false)
        check(instance.selected?.busy == false && instance.selected?.messages.last?.text == "Preserve output" &&
              instance.unsaved.contains(originalChat), "interrupted save keeps completed work available")
        try db.execute("DROP TRIGGER offline")
        instance.flush()
        check(instance.unsaved.isEmpty && WorkspaceModel(root: directory).selected?.messages.last?.text == "Preserve output", "retry completed work")
        try db.execute("INSERT INTO chats VALUES ('broken','{')")
        try db.execute("INSERT INTO chats VALUES ('wrong-identity',?)", [initialRow[0][0]])
        let partial = WorkspaceModel(root: directory)
        check(partial.unreadableCount == 2 && partial.threads.count == 1 && partial.selectedID == originalChat, "isolate unreadable or misidentified rows")
        partial.draft = "Retain"
        partial.flush()
        let damaged = try db.rows("SELECT data FROM chats WHERE id='broken'")
        check(damaged == [["{"]], "unreadable data untouched")
        try db.execute("UPDATE composers SET data='broken'")
        let hidden = WorkspaceModel(root: directory)
        check(hidden.unreadableCount == 3 && hidden.threads.isEmpty, "no stale draft exposure and no silent reseeding")
        print("PASS: \(checks) workspace persistence and routing checks")
    }
}
