import AppKit
import UniformTypeIdentifiers

/// Runs a request as a conversation with one Agy session: observe the screen → Agy picks actions →
/// the buddy carries them out the way a person would (travel, point, click, type) → report → repeat.
@MainActor
final class Agent: ObservableObject {
    /// A local approval cannot carry across a screen lock, sleep or user switch,
    /// including when a background task wakes after the session is unlocked.
    private static var approvalSession = UUID()
    static func expireConnectionApprovals() { approvalSession = UUID() }

    enum Phase: Equatable { case idle, listening, thinking, acting, waiting, done, failed }

    /// Something Clinqy needs from the user before it can go on (details, a choice, a confirmation).
    struct Question: Equatable {
        let text: String
        let options: [String]
        let sensitive: Bool
        let localOnly: Bool
        let requiresTelegramReply: Bool

        init(text: String, options: [String], sensitive: Bool, localOnly: Bool = false, requiresTelegramReply: Bool = false) {
            self.requiresTelegramReply = requiresTelegramReply || sensitive || !options.isEmpty
            self.text = text; self.options = options; self.sensitive = sensitive; self.localOnly = localOnly
        }
    }

    struct Step: Identifiable {
        enum State { case running, ok, failed, info }
        let id = UUID()
        var text: String
        var state: State
    }

    @Published var phase: Phase = .idle
    @Published var narration = ""
    @Published var steps: [Step] = []
    @Published var input = ""
    @Published var answer = ""
    /// Set while the run is paused waiting for the user's answer.
    @Published var question: Question?
    private var answerWaiter: CheckedContinuation<String?, Never>?
    private var telegramTab: BrowserBridge.TabInfo?
    private var telegramWindow: (app: NSRunningApplication, id: CGWindowID)?
    private var telegramApprovedForm: String?
    var telegramPageURL: String? { telegramTab?.url }

    /// Captures the exact worker tab/window without selecting it or reading the user's foreground desktop.
    func telegramScreenshot() async -> Data? {
        guard !Safety.screenLocked else { return nil }
        if let context = executionContext, TaskExecution.current !== context {
            return await TaskExecution.$current.withValue(context) { await telegramScreenshot() }
        }
        guard question?.sensitive != true else { return nil }
        // Use only this agent's pinned target, including after completion. Never use another run's last tab.
        if let tab = telegramTab ?? browserTab {
            return await BrowserBridge.shared.taskScreenshot(of: tab)
        }
        // A native run's thumbnail falls back to the window the background lane pinned for it (e.g. WhatsApp).
        let pinnedApp = Background.app.flatMap { Launcher.isBrowser($0) ? nil : $0 }
        guard let window = BackgroundPolicy.screenshotWindow(telegram: telegramWindow, pinnedApp: pinnedApp, pinnedWindow: Background.nativeWindowID),
              !window.app.isTerminated else {
            Self.writeLog("telegram screenshot: no task tab or owned native window available")
            return nil
        }
        return await Screenshot.windowPNG(app: window.app, windowID: window.id)
    }

    /// The final view of a finished run's own tab/window, captured as it finished — before its task tab is closed,
    /// frozen or handed back — so the Telegram completion message can carry it. Keyed by the run's task record.
    private var finalCapture: (taskID: UUID?, capture: Task<Data?, Never>)?
    func finalScreenshot(for taskID: UUID?) async -> Data? {
        guard let finalCapture, let taskID, finalCapture.taskID == taskID else { return nil }
        return await finalCapture.capture.value
    }

    /// Only an explicit Telegram Open task action reveals the pinned task on the user's Mac.
    func revealTelegramTarget() async {
        if let context = executionContext, TaskExecution.current !== context {
            await TaskExecution.$current.withValue(context) { await revealTelegramTarget() }; return
        }
        if let tab = telegramTab ?? browserTab { await BrowserBridge.shared.revealTaskTab(tab) }
        else if let window = telegramWindow, !window.app.isTerminated { await Launcher.bringToFront(window.app) }
    }

    private func rememberTelegramTarget(app: NSRunningApplication?, page: BrowserBridge.Page?, window: NativeWindowObservation? = nil) {
        guard telegramOwned || runBackground else { return }
        if let page, let id = page.tabId {
            telegramTab = .init(id: id, url: page.url, connection: page.connection)
            telegramWindow = nil
        } else if let app, !Launcher.isBrowser(app) {
            telegramTab = nil
            telegramWindow = (window ?? NativeWindowObservation.capture(app)).map { (app, $0.windowID) }
        }
    }
    /// Answers the user marked private; masked in the log.
    private var secrets: [String] = []
    var onQuestion: () -> Void = {}
    /// Output worth looking at (options, plans, prices, summaries), shown in its own card.
    @Published var result: ResultCard?
    var onResult: () -> Void = {}
    /// An earlier run the next request builds on ("Continue" in History).
    @Published var continuation: History.Entry?
    private var request = ""
    private var runResult: ResultCard?
    var onAnswered: () -> Void = {}

    /// The app the user was looking at when they summoned Clinqy.
    var targetApp: NSRunningApplication?
    /// Text the user had selected when they summoned Clinqy; sent along with the request.
    @Published var selectedText: String?
    /// An area the user circled on screen before asking; sent as a marked screenshot on the first turn.
    @Published var annotation: Annotation?
    /// Files the user had selected in Finder when they summoned Clinqy ("compress this", "merge these").
    @Published var selectedFiles: [URL] = []
    /// What the user copied in the last few minutes, when nothing was selected: "this" may mean it.
    struct Copied: Equatable { let text: String?; let files: [URL]; let age: TimeInterval }
    @Published var copied: Copied?
    /// Dry-run mode (sticky, from the command bar): the buddy shows every click and keystroke instead of doing it.
    @Published var dryRun = UserDefaults.standard.bool(forKey: "dryRun") {
        didSet { UserDefaults.standard.set(dryRun, forKey: "dryRun") }
    }
    /// This run is a dry run (the toggle, or a request starting "dry run:").
    private(set) var runDry = false
    /// This run works in the background, out of the user's way (see `Background`); its auto-continues do too.
    private(set) var runBackground = false
    private var foregroundForbidden = false
    private var requiredActionFailures = RequiredActionFailures()
    var onStart: () -> Void = {}
    var onFinish: (_ answer: String, _ ok: Bool) -> Void = { _, _ in }
    /// Test mode: mirror progress to stdout with timings.
    var echo = false
    /// Test runs aren't saved to History and teach memory nothing.
    var isTest = false
    /// The run's last real step opened an app or page, so that's what the user wants to see at the end.
    private var openedLast = false
    /// A test run that still shows the review card before a form submit (answered via `clinqy://answer`).
    var reviewInTests = false
    /// A test run that still saves form answers to the job profile (tests/run.sh restores the profile after).
    var saveInTests = false

    let executionContext: TaskExecutionContext?
    var isolatedBrowserJob = false
    var runReceiptID: String?
    var imageOutputRequirement: Int?
    var deliveredImageOutputs = 0
    private var requiredImageOutputs = 0
    private var deliveredImageKeys: Set<String> = []
    private var pendingVisualImage: ImageAsset?
    private var imageCompletionBlocks = 0
    private var powerLease: UUID?
    private(set) var outputFiles: [URL] = []
    private var currentTaskDraft = ""
    private var newTaskDraft = ""
    @Published var inputPanelVisible = false
    @Published var newTaskMode = false {
        didSet {
            guard newTaskMode != oldValue else { return }
            if newTaskMode { currentTaskDraft = input; input = newTaskDraft }
            else { newTaskDraft = input; input = currentTaskDraft }
        }
    }
    var enqueueNewRequest: ((String) -> Bool)?
    var addressWorkspace: ((String) -> Bool)?
    @discardableResult func submitNewRequest(_ raw: String) -> Bool {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, enqueueNewRequest?(text) == true else { return false }
        input = ""; newTaskMode = false
        return true
    }
    /// Queues a browser request as an isolated job: (request, test, model, provider, task id, that submission's own
    /// receipt). The receipt is the submission's, never the foreground run's (see RunReceiptRouting).
    var dispatchBrowserTask: ((String, Bool, String?, Provider?, UUID?, String?) -> Bool)?
    /// Queues a background native/app request while the main agent is busy (request, test, provider, that
    /// submission's own receipt). It runs on the main agent next, never as an isolated browser job.
    var enqueueBackgroundRequest: ((String, Bool, Provider?, String?) -> Bool)?
    var parallelBrowserTasks: (([String]) async -> (ok: Bool, summary: String))?
    var parentClickResult: String?
    private(set) var completedBrowserTab: BrowserBridge.TabInfo?
    var browserTab: BrowserBridge.TabInfo? {
        if let context = executionContext { return TaskExecution.$current.withValue(context) { Background.tab ?? completedBrowserTab } }
        return Background.tab ?? completedBrowserTab
    }
    private var commandHistoryEligible: Bool {
        !usedConnectionContext && !externalRun && TaskStore.shared.record(taskRecordID)?.localCommand == true
    }
    private var telegramOwned: Bool { taskRecordID.flatMap { TaskStore.shared.record($0) }?.source == .telegram }
    private var phoneReview: Bool { telegramOwned || Telegram.shared.hasCard(for: taskRecordID) }
    private var includeWorkspaceHistory: Bool {
        guard let record = TaskStore.shared.record(taskRecordID) else { return false }
        return !record.isScheduled || record.includeChatHistory == true
    }
    var shouldDispatchBrowserInput: Bool { dispatchBrowserTask != nil && BackgroundRouting.lane(for: input) == .browserJob }
    private let buddy: Buddy
    private let hand: Hand
    fileprivate var task: Task<Void, Never>?
    private var session: AgySession?
    /// Owned by one run; workers never share this Agent's mutable UI context.
    private var delegation: DelegationPool?
    private var discoveredMCPTools: [UUID: [String: ConnectedMCPTool]] = [:]
    private var declinedConnectionCalls = Set<String>()
    private(set) var usedConnectionContext = false
    private var preparedConnectionAction: (task: UUID?, action: UUID)?
    fileprivate var started = Date()
    private var historyEntryID = UUID()
    var finishedHistoryEntry: History.Entry? {
        History.shared.entries.first(where: { $0.id == historyEntryID })
    }
    /// Whether this task already opened a browser tab (so later website visits reuse it).
    private var openedTab = false
    /// For InabilityFinishPolicy: inputs delivered this run, failures to get the run's own task surface (background tab /
    /// browser window), and whether any task page or window was ever observed.
    private var deliveredMutations = 0
    private var surfaceFailures = 0
    private var taskSurfaceReached = false
    /// Step screenshots taken with snap, for paste_snaps. A write-up spans several runs (auto-continues, and
    /// follow-ups like "where are the screenshots?" that don't read as "continue"), so ones not yet pasted are kept
    /// for a few hours whatever the next request is; each is pasted once. Every snap is also saved as a file.
    private var snaps: [(caption: String, png: Data, pasted: Bool)] = []
    private var lastSnapAt = Date.distantPast
    /// This write-up's folder of saved snaps (~/Pictures/Clinqy Screenshots/<date time>), made on the first snap.
    private var snapFolder: URL?
    /// Runs this task continued on its own after running out of steps or stalling (see `finish`).
    private var autoContinues = 0
    /// Model replies the watchdog gave up on in this task. The first gets one auto-continue on a fresh session; a
    /// second means the model itself is too slow (or hung), so the run stops and says which model, rather than
    /// spending up to 12 more 3-minute waits on it. Survives auto-continues; only a new request resets it.
    private var modelStalls = 0
    /// The stronger model's session for this run (see `think`), kept so a second question skips agy's 7-10 s start.
    private var thinkSession: AgySession?
    /// The browser tab this task opened (the only tab it may navigate in place).
    private var ownedTab: Int?
    /// The user's own open tab this run adopted ("work in the tab I have open"), and one they took back mid-run.
    private var adoptedTab: (id: Int, url: String, site: String)?
    private var releasedAdoptedTab: (id: Int, url: String, site: String)?
    /// No extension in the browser the user's tab is in: the run may pin that browser as a native window instead.
    /// AlwaysAllowStore kind for "Yes, always on <site>" answers to working in an open tab.
    static let adoptTabRuleKind = "adopt_tab"
    /// The kinds of consequential action the user already said yes to in this run (a yes covers what it was asked
    /// about, never every later confirmation).
    private var confirmedKinds: Set<RiskKind> = []
    /// How much this run asks (AUTONOMY, adjusted by "don't ask me" / "ask before anything" in the request).
    private var autonomy = Autonomy.irreversible
    private var autonomyOverride: TaskAutonomyOverride?
    /// plan level: the user approved the plan shown at the start, so only money still needs a yes.
    private var planApproved = false
    /// plan level, enforced in code: Stop (or no reply) ends all input for the run; navigations counted before approval.
    private var planDecision = PlanGate.Decision.pending
    private var planNavigations = 0
    /// Consequential steps the user declined (or let time out) in this run: never retried or asked again.
    private var declined = DeclinedActions()
    /// Questions the user answered this run: they settle the plan's "ask the user …" steps.
    private var answeredQuestions: [ChecklistResolution.Answer] = []
    /// Why the last confirmRisky said no without asking (an earlier refusal of the same step).
    private var repeatedDecline: String?
    /// The native text field this run last clicked or typed into: where an id-less type goes.
    private var lastTextField: UIElementInfo?
    private let alwaysAllow = AlwaysAllowStore()
    /// Names this run's folder of click traces; `clickCount` numbers them.
    private var runID = UUID().uuidString
    private var clickCount = 0
    /// Where the run started, for the replay cache (a similar request from the same place gets these steps as a hint).
    private var startPlace: (app: String?, url: String?, title: String?) = (nil, nil, nil)
    static func isNewTabPage(_ url: String) -> Bool {
        url.isEmpty || url.hasPrefix("chrome://newtab") || url.hasPrefix("arc://newtab") || url == "about:blank"
            || url.hasPrefix("chrome://new-tab-page") || url.hasPrefix("edge://newtab") || url.hasPrefix("brave://newtab")
    }

    var isRunning: Bool { phase == .thinking || phase == .acting || phase == .waiting }

    /// What this run actually did, step by step, in a replayable form (saved as a workflow / QA script).
    var trace: [WorkflowStep] = []
    /// How the last resolved element can be found again (set whenever an action resolves its target).
    var lastTarget: WorkflowStep.Target?
    /// QA mode: the run is a UI test; checks are collected instead of asking the user anything.
    var qa: QAContext?
    /// Use a different model for this run (e.g. from `clinqy qa --model`).
    var modelOverride: String?
    /// Use a different provider for this run (e.g. from `clinqy://run?agy=1` or `clinqy://qa?agy=1`).
    var providerOverride: Provider?

    /// Things the user added while the task was running; folded into the next step.
    private var addedNotes: [String] = []
    private var outcomeChecklist: [TaskStore.ChecklistItem] = []
    private var checklistRevisionAllowed = false
    private var checklistRevisionReason = ""
    private var recoveryBudget = RuntimeRecoveryBudget()
    private var openChecklist: [TaskStore.ChecklistItem] { outcomeChecklist.filter { !$0.complete && $0.supersededAt == nil } }
    private var checklistContext: String {
        guard !outcomeChecklist.isEmpty else { return "" }
        let rows = outcomeChecklist.map { step -> String in
            let status = step.supersededAt != nil ? "superseded by user update" : (step.complete ? "verified" : "open")
            return "\(step.id) [\(status)] \(step.title)"
        }.joined(separator: "\n")
        return "\nOutcome checklist (only successful verify with step completes an outcome):\n" + rows + (checklistRevisionAllowed ? "\nThe user supplied new instructions. If they change scope, plan may include supersede:[\"s-id\"] for only those changed outcomes; history is preserved." : "")
    }
    /// The last document this run read in full, kept in history so a follow-up ("now the answers") needn't find it again.
    private var readText: String?

    /// Steer a running task: more context or a change of plan, picked up at the next step.
    func addContext(_ raw: String) {
        if let context = executionContext, TaskExecution.current !== context {
            TaskExecution.$current.withValue(context) { addContext(raw) }; return
        }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, isRunning else { return }
        if question != nil { return answer(text) }   // waiting on a question: this is the answer
        addedNotes.append(text)
        checklistRevisionAllowed = true
        checklistRevisionReason = journalText(text)
        if Router.isCorrection(text) {
            delegation?.cancelAll(reason: "User corrected the task; disregard prior worker output and delegate revised jobs", stop: false)
        }
        if !isTest, !runDry, Router.isCorrection(text) { ReplayCache.shared.corrected(request: request) }
        steps.append(Step(text: "You: \(text)", state: .info))
        input = ""
        lastProgress = Date()
        log("  + user added: \(text)")
    }

    /// Pauses for the user's answer to `text` (nil = no answer / cancelled).
    private func askUser(_ text: String, options: [String] = [], sensitive: Bool = false, localOnly: Bool = false, requiresTelegramReply: Bool = false) async -> String? {
        if qa != nil { return options.first }   // tests run unattended: take the first (go-ahead) option
        askCount += 1
        let previous = phase
        phase = .waiting
        WorkingBadge.shared.update(status: "Waiting for your answer", waiting: true)
        await BrowserBridge.shared.updateActivityStatus("paused")
        guard !Task.isCancelled, isRunning else { return nil }
        let stage = localOnly ? "Review the connection request in Clinqy" : sensitive ? "Waiting for private input" : text
        TaskStore.shared.update(taskRecordID, state: .waiting, stage: stage)
        // Waiting on the user isn't a hang: say so in the log, and keep the buddy's bubble up until they answer.
        log("  waiting for your answer: \(sensitive || localOnly ? "(hidden)" : String(text.prefix(120)))")
        // A background run comes back to the user to ask.
        if runBackground, !isolatedBrowserJob { buddy.quiet = true; buddy.goHome() }
        buddy.bubble("need your input", for: 600)
        let pending = Question(text: text, options: options, sensitive: sensitive, localOnly: localOnly,
                               requiresTelegramReply: requiresTelegramReply || Self.isConfirmation(text))
        question = pending
        onQuestion()
        if runBackground, !isolatedBrowserJob {
            Notifier.ask(localOnly ? stage : text, options: localOnly ? [] : options, sensitive: sensitive || localOnly,
                         note: RunSupervisor.shared.pendingQuestion(taskRecordID)?.note)
        }
        if telegramOwned, !localOnly { Telegram.shared.ask(text, options: options, sensitive: sensitive, requiresReply: pending.requiresTelegramReply, from: self) }
        let reply = await withCheckedContinuation { answerWaiter = $0 }
        buddy.bubble(nil)
        guard !Task.isCancelled, isRunning else { return nil }
        if runBackground, !Task.isCancelled { buddy.goAway(to: AgentScreen.bounds) }
        if !Task.isCancelled { phase = previous == .waiting ? .acting : previous }
        TaskStore.shared.update(taskRecordID, state: .running, stage: "Continuing after your answer")
        // An answered question completes the plan's matching "ask the user …" step (never the plan approval itself).
        if let reply, !sensitive, !localOnly, !QuestionPolicy.isTimeoutDefault(reply), !text.hasPrefix("Here's my plan") {
            answeredQuestions.append(.init(question: text, reply: reply))
            resolveAnsweredOutcomes()
        }
        return reply
    }

    /// Marks open "ask the user …" outcomes answered, with the user's reply as their evidence.
    private func resolveAnsweredOutcomes() {
        let open = openChecklist
        let states = ChecklistResolution.resolve(open.map(\.title), answers: answeredQuestions, declined: DeclinedActions())
        for (item, state) in zip(open, states) {
            guard case .answered(let evidence) = state else { continue }
            guard TaskStore.shared.verifyChecklist(taskRecordID, step: item.id, evidence: evidence) || taskRecordID == nil else {
                log("  couldn't save the answered outcome"); continue
            }
            if let index = outcomeChecklist.firstIndex(where: { $0.id == item.id }) {
                outcomeChecklist[index].evidence = journalText(evidence)
                outcomeChecklist[index].verifiedAt = Date()
            }
            log("  outcome answered: \(item.title.prefix(60))")
        }
    }

    /// One line for the model on how much this run asks the user (AUTONOMY and the request's own words).
    private var autonomyNote: String {
        if autonomyOverride == .askAll {
            return "\nAsking: the user said to ask before anything consequential — confirm each submit, send, delete, post or purchase with a short ask first."
        }
        if autonomyOverride == .noAsk {
            return "\nAsking: the user said not to ask. Don't ask for confirmations; Clinqy itself still stops before paying, sending, permanent deletion or public posting the request didn't name."
        }
        switch autonomy {
        case .plan:
            return "\nAsking: ask once at the start. Before your first input, send ONE ask with a short numbered plan (say which steps pay, send, delete or post), options [\"Go ahead\",\"Change it\",\"Stop\"] and \"plan\":true (only that ask approves the plan). Clinqy enforces this: any input before approval is refused and Clinqy shows the plan itself. After a yes, don't ask for confirmations again; Clinqy still asks before paying. A step the user declined is skipped: report it, never retry or re-ask it."
        case .trusted:
            return "\nAsking: no confirmations on the user's trusted sites and apps; elsewhere Clinqy asks only before paying, sending, permanent deletion or public posting the request didn't name. Don't ask for confirmations yourself."
        case .irreversible:
            return ""
        }
    }

    /// Steps that may act on what the user is about to answer (clicks, keys, submits, sends, scripts) wait for it;
    /// filling other fields, reading and opening pages don't.
    nonisolated static func mayDependOnAnswer(_ action: [String: Any]) -> Bool {
        let independent: Set<String> = ["type", "choose", "set_state", "set_value", "fill", "autofill", "scroll", "hover", "read", "extract",
                                        "look", "wait", "recall", "think", "plan", "images", "image", "snap", "verify", "open_url", "open_app", "tab",
                                        "delegate", "collect"]
        let kind = (action["do"] as? String ?? "").lowercased()
        if kind == "type", action["submit"] as? Bool == true { return true }
        if kind == "tab", ["close"].contains((action["op"] as? String ?? "").lowercased()) { return true }
        return !independent.contains(kind)
    }

    /// Where a confirmation rule applies: the page's site, else the app.
    private struct AskScope {
        var key: String?
        var name: String?
        static func page(_ page: BrowserBridge.Page?) -> AskScope {
            let host = page.flatMap { AskingPolicy.scope(url: $0.url) }
            return .init(key: host, name: host)
        }
        static func app(_ name: String?) -> AskScope { .init(key: AskingPolicy.scope(app: name), name: name) }
    }

    /// Whether this action needs the user's yes under the run's autonomy level, pre-authorisation and standing rules.
    private func mustAsk(_ kind: RiskKind, label: String, scope: AskScope) -> Bool {
        let verbs = RiskClassifier.verbs(label: label, kind: kind)
        let trusted = alwaysAllow.hasAnyRule(scope: scope.key) || scope.key.map { key in
            key.hasPrefix("app:")
                ? AskingPolicy.list(Config.value("ALLOWED_APPS")).contains { "app:" + $0.lowercased() == key }
                : AskingPolicy.list(Config.value("ALLOWED_ORIGINS")).contains { AskingPolicy.scopeMatches(key, pattern: $0) }
        } == true
        return AskingPolicy.shouldAsk(.init(kind: kind, autonomy: autonomy, override: autonomyOverride,
                                            preauthorized: PreAuthorization.covers(label: label, kind: kind, request: request),
                                            negated: PreAuthorization.negated(verbs, in: request),
                                            alwaysAllowedKind: alwaysAllow.allows(kind.rawValue, scope: scope.key),
                                            trustedScope: trusted, planApproved: planApproved))
    }

    /// Consequential actions (pay, book, send, permanent delete, public post) the request didn't name need the user's OK.
    /// `context` is what surrounds the control (page title, URL, form fields), which decides what a broad word means.
    private func confirmRisky(_ label: String, context: String = "", scope: AskScope = .init()) async -> Bool {
        repeatedDecline = nil
        guard let kind = RiskClassifier.classify(label: label, context: context) else { return true }
        // Declined earlier in this run: refused again without asking (the run reports it as skipped by the user).
        if let earlier = declined.matching(kind: kind, label: label, scope: scope.key) {
            repeatedDecline = DeclinedActions.refusal(earlier)
            log("  not asking again: the user declined “\(earlier.label)” earlier in this run")
            return false
        }
        let remote = phoneReview
        guard remote || !confirmedKinds.contains(kind), mustAsk(kind, label: label, scope: scope) else { return true }
        let what = String(label.prefix(80))
        let reply = await askUser("About to click “\(what)”. Go ahead?", options: AskingPolicy.confirmOptions(scopeName: remote || scope.key == nil ? nil : scope.name), requiresTelegramReply: true)
        guard let reply, !QuestionPolicy.isTimeoutDefault(reply), Safety.isYes(reply) else {
            if !Task.isCancelled { noteDeclined(kind: kind, label: label, scope: scope.key, timedOut: reply.map(QuestionPolicy.isTimeoutDefault) ?? true) }
            return false
        }
        // An answer delivered through a phone card is scoped to this one control.
        if remote || phoneReview { return !AskingPolicy.isAlways(reply) }
        if AskingPolicy.isAlways(reply), let key = scope.key {
            if alwaysAllow.add(kind.rawValue, scope: key) { log("  will not ask again before “\(kind.label)” on \(scope.name ?? key)") }
            else { log("  couldn't save the always-allow rule for \(scope.name ?? key)") }
        }
        confirmedKinds.insert(kind)
        return true
    }

    /// Remembers a declined consequential step for the rest of the run and closes the outcomes that were that step
    /// ("Pay for the order") as skipped by the user, so neither the completion gate nor auto-continue retries it.
    private func noteDeclined(kind: RiskKind, label: String, scope: String?, timedOut: Bool) {
        declined.record(kind: kind, label: label, scope: scope, timedOut: timedOut)
        log("  declined: “\(label.prefix(60))”\(timedOut ? " (no reply in time)" : "") — won't retry or ask again this run")
        resolveDeclinedOutcomes()
    }

    private func resolveDeclinedOutcomes() {
        guard !declined.isEmpty else { return }
        let ids = openChecklist.filter { declined.resolves($0.title) != nil }.map(\.id)
        guard !ids.isEmpty else { return }
        let reason = declined.summary
        if !TaskStore.shared.supersedeChecklist(taskRecordID, ids: ids, reason: reason) { log("  couldn't save the skipped outcomes") }
        for id in ids {
            if let index = outcomeChecklist.firstIndex(where: { $0.id == id }) {
                outcomeChecklist[index].supersededAt = Date()
                outcomeChecklist[index].supersededReason = reason
            }
        }
    }

    /// plan level: the first step that could change anything waits for the plan's approval, which Clinqy asks for
    /// itself. nil = go ahead, else the refusal (Stop and no reply end all input for the run).
    private func planBarrier(_ action: [String: Any]) async -> String? {
        guard PlanGate.applies(autonomy: autonomy, override: autonomyOverride, dryRun: runDry), !planApproved else { return nil }
        if planDecision == .stopped { return PlanGate.stoppedRefusal }
        let kind = (action["do"] as? String ?? "").lowercased()
        guard PlanGate.needsApproval(action, navigations: planNavigations) else {
            if kind == "open_url" || kind == "open_app" { planNavigations += 1 }
            return nil
        }
        let steps = outcomeChecklist.filter { $0.supersededAt == nil }.map(\.title)
        let reply = await askUser(PlanGate.question(request: request, steps: steps), options: PlanGate.options, requiresTelegramReply: true)
        guard !Task.isCancelled else { return "Stopped" }
        switch PlanGate.interpret(reply, timedOut: reply.map(QuestionPolicy.isTimeoutDefault) ?? true) {
        case .approve:
            planApproved = true; planDecision = .approved
            log("  plan approved")
            return nil
        case .stop:
            planDecision = .stopped
            log("  plan not approved — no input this run")
            return PlanGate.stoppedRefusal
        case .change(let note):
            var change = note
            if change == nil {
                let detail = await askUser("What should I change in the plan?")
                guard let detail, !QuestionPolicy.isTimeoutDefault(detail), !detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    planDecision = .stopped
                    return PlanGate.stoppedRefusal
                }
                change = detail
            }
            addedNotes.append(change!)
            checklistRevisionAllowed = true
            checklistRevisionReason = journalText(change!)
            return PlanGate.changeRefusal(change!)
        }
    }

    /// The page around a control, for judging what a broad word ("Submit", "Share") commits to: title, URL and the
    /// labels of the form's fields (not the whole page, whose nav links would make every form look like a checkout).
    nonisolated static func riskContext(_ page: BrowserBridge.Page?) -> String {
        guard let page else { return "" }
        let fields = page.elements.filter { $0.editable || ["textbox", "textarea", "combobox", "checkbox", "radio"].contains($0.role.lowercased()) }
            .prefix(40).map { ($0.question ?? "") + " " + $0.text }
        return ([page.title, page.url] + page.headings.prefix(6) + fields).joined(separator: "\n")
    }

    /// Before clicking a control on a web page: a form's final Submit shows the user every answer on the form and
    /// waits for Submit or Edit (instead of the plain question, so they're asked once), unless the request named
    /// submitting, the plan was approved or the site is trusted; other consequential clicks get confirmRisky.
    /// nil = go ahead, else why not.
    private func approve(_ label: String, role: String, page: BrowserBridge.Page?, app: String? = nil) async -> String? {
        // Picking an option or ticking a box sends nothing, whatever its label says ("Send a notification to the
        // following SNS topic" is a choice in a form); only a control that acts needs the user's OK.
        guard Self.acts(role) else { return nil }
        let context = Self.riskContext(page)
        let scope = page != nil ? AskScope.page(page) : AskScope.app(app)
        if let page, Self.isFormSubmit(label) {
            let kind = RiskClassifier.classify(label: label, context: context).flatMap { $0 == .general ? nil : $0 } ?? .formSubmit
            if let earlier = declined.matching(kind: kind, label: label, scope: scope.key) { return DeclinedActions.refusal(earlier) }
            guard mustAsk(kind, label: label, scope: scope) else { return nil }
            // A Telegram reviewer never inherits an earlier yes; locally one yes covers the run.
            if phoneReview {
                guard let ok = await reviewBeforeSubmit(page) else {
                    return "Couldn't read the form for your Telegram review. Do not submit; report this and ask the user to check it on the Mac."
                }
                telegramApprovedForm = nil // consume the exact reviewed form on the submit attempt
                if !ok, reviewTimedOut { noteDeclined(kind: kind, label: label, scope: scope.key, timedOut: true) }
                return ok ? nil : editedReview
            }
            if !confirmedKinds.contains(kind), let ok = await reviewBeforeSubmit(page) {
                if ok { confirmedKinds.insert(kind) }
                if !ok, reviewTimedOut { noteDeclined(kind: kind, label: label, scope: scope.key, timedOut: true) }
                return ok ? nil : editedReview
            }
        }
        if await confirmRisky(label, context: context, scope: scope) { return nil }
        return repeatedDecline ?? ("the user said not to click \(label.prefix(40).debugDescription). Don't try it again or ask again: "
            + "leave it undone, finish the rest and report it as skipped by the user")
    }

    /// A Send control (click or Return) in the user's own chat, for a request to message themself: no send approval.
    /// Reads the pinned window as it is now, not the observation it was chosen from.
    /// The self-chat marker counts only in the open conversation's header: the header beside the composer's branch in
    /// the conversation pane (or the window title), never the chat list. No composer, or no unambiguous header: ask.
    private func selfSendExempt(_ control: String, app: NSRunningApplication, window: NativeWindowObservation?, composer: AXUIElement?) -> Bool {
        guard SelfSend.isSendControl(control), PreAuthorization.selfMessage(request) else { return false }
        guard let window, window.pid == app.processIdentifier, window.staleness() == nil else { return false }
        // The composer as each path knows it: the field just typed into (by id or focus), the app's focused text
        // field, the field this run last used. The first one whose ancestry reaches the pinned window is read; the
        // same header rules apply whichever it is (foreground or background, id or no id).
        let focused = Self.focusedElement(of: app).flatMap { focused in
            Hand.isTextRole(AXEngine.attribute(focused, kAXRoleAttribute)) ? focused : nil
        }
        let fields = [composer, focused, lastTextField?.element].compactMap { $0 }.filter { window.containsElement($0) }
        guard let tree = fields.lazy.compactMap({ Self.conversationTree(composer: $0, window: window.element) }).first else {
            log("    no composer / conversation pane to read the open chat's header from: asking")
            return false
        }
        let header = ConversationHeader.resolve(root: tree, windowTitle: AXEngine.attribute(window.element, kAXTitleAttribute))
        let exempt = SelfSend.exempt(request: request, control: control, headerTexts: header)
        // Diagnostic: how many header-like regions were found, never their text.
        let found = ConversationHeader.candidateCount(root: tree).map { "\($0) header candidate\($0 == 1 ? "" : "s")" } ?? "no composer frame"
        log(exempt ? "    the open chat's header shows the self chat and the request messages the user themself: no send approval"
                   : "    the open chat's header \(header == nil ? "couldn't be resolved" : "isn't the self chat") (\(found)): asking")
        return exempt
    }

    /// The window's tree as seen from the composer: its ancestors up to the window, each with its other children read a
    /// few levels deep (bounded), the composer marked. Nil when the composer isn't inside `window`.
    nonisolated private static func conversationTree(composer: AXUIElement, window: AXUIElement) -> ConversationHeader.Node? {
        func info(_ element: AXUIElement) -> ConversationHeader.Node {
            var texts: [String] = []
            for name in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
                if let text: String = AXEngine.attribute(element, name), !text.isEmpty { texts.append(String(text.prefix(200))) }
            }
            let help = (AXEngine.attribute(element, kAXHelpAttribute) as String?).map { [String($0.prefix(200))] } ?? []
            return .init(role: AXEngine.attribute(element, kAXRoleAttribute) ?? "", texts: texts, frame: AXEngine.elementFrame(element), help: help,
                         identifier: AXEngine.attribute(element, kAXIdentifierAttribute))
        }
        var budget = 1500
        func subtree(_ element: AXUIElement, depth: Int) -> ConversationHeader.Node {
            budget -= 1
            var node = info(element)
            guard depth < 6, budget > 0 else {
                // Unread depth may hide a list or input: mark it so it never passes as a header.
                node.children = [.init(role: "AXList")]
                return node
            }
            let kids: [AXUIElement] = AXEngine.attribute(element, kAXChildrenAttribute) ?? []
            node.children = kids.prefix(60).map { subtree($0, depth: depth + 1) }
            if kids.count > 60 { node.children.append(.init(role: "AXList")) }
            return node
        }
        var current = composer
        var node = info(composer)
        node.isComposer = true
        for _ in 0..<40 {
            if CFEqual(current, window) { return node }
            guard let parent: AXUIElement = AXEngine.attribute(current, kAXParentAttribute) else { return nil }
            var up = info(parent)
            let kids = Array((AXEngine.attribute(parent, kAXChildrenAttribute) as [AXUIElement]? ?? []).prefix(80))
            guard kids.contains(where: { CFEqual($0, current) }) else { return nil }
            up.children = kids.map { CFEqual($0, current) ? node : subtree($0, depth: 1) }
            node = up
            current = parent
        }
        return nil
    }

    /// Rows in the pinned window (other than the composer) whose label or value contains `text`.
    private func rowsContaining(_ text: String, app: NSRunningApplication, window: NativeWindowObservation, composer: AXUIElement) -> Int {
        let needle = AXText.normalized(text)
        guard !needle.isEmpty else { return 0 }
        return AXEngine.elements(of: app, window: window).filter {
            !CFEqual($0.element, composer) && AXText.normalized($0.label + " " + ($0.value ?? "")).contains(needle)
        }.count
    }

    /// Return can submit a web form just like clicking its final button. It needs the same review.
    private func approveReturn(_ page: BrowserBridge.Page?) async -> String? {
        guard phoneReview, let page,
              let submit = page.elements.first(where: { Self.acts($0.role) && Self.isFormSubmit($0.text) }) else { return nil }
        return await approve(submit.text, role: submit.role, page: page)
    }

    /// A final summary that itself lists work still to do ("Steps 1–6 partly done … Still to do: …"), unless what's
    /// left needs the user (a login, a code, a confirmation link).
    /// Whether every word of `want` appears in `line` in the same order, with at most 3 other words between
    /// each pair (and at least two words wanted, so one common word never counts).
    nonisolated static func wordsInOrder(_ want: String, in line: String) -> Bool {
        let words = { (t: String) in t.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init) }
        let need = words(want), have = words(line)
        guard need.count >= 2, have.count <= need.count + 8 else { return false }
        var at = -1
        for w in need {
            guard let i = have[(at + 1)...].firstIndex(of: w), at < 0 || i - at <= 4 else { return false }
            at = i
        }
        return true
    }

    /// A snap's caption as it goes in the doc: the model's own "Step 3: …" as is, otherwise numbered in order.
    nonisolated static func snapCaption(_ given: String, number: Int) -> String {
        if given.isEmpty { return "Step \(number)" }
        if given.range(of: #"(?i)^(step|task|part|q(uestion)?)\s*\d"#, options: .regularExpression) != nil { return given }
        return "Step \(number): \(given)"
    }

    /// Saves a snap as a numbered PNG in this write-up's folder, so the screenshots outlive the run and the doc.
    private func saveSnap(_ png: Data, caption: String) -> URL? {
        let fm = FileManager.default
        if snapFolder == nil {
            // ~/Pictures, not ~/Documents: Documents is privacy-protected and silently refuses an app without access.
            let stamp = DateFormatter()
            stamp.dateFormat = "yyyy-MM-dd HH.mm"
            let name = "Clinqy Screenshots/\(stamp.string(from: Date()))"
            let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Clinqy/\(name)")
            snapFolder = [fm.homeDirectoryForCurrentUser.appendingPathComponent("Pictures/\(name)"), support]
                .first { (try? fm.createDirectory(at: $0, withIntermediateDirectories: true)) != nil }
            if snapFolder == nil { log("    couldn't make a folder to save screenshots in") }
        }
        guard let folder = snapFolder else { return nil }
        let count = ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".png") }.count
        let name = caption.replacingOccurrences(of: ":", with: " -")
            .replacingOccurrences(of: #"[/\\\n\r\t"*?<>|]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces).prefix(80)
        let url = folder.appendingPathComponent(String(format: "%02d ", count + 1) + name + ".png")
        do {
            try png.write(to: url)
            if !outputFiles.contains(url) { outputFiles.append(url) }
            TaskStore.shared.setOutputs(taskRecordID, files: outputFiles)
            return url
        } catch {
            log("    couldn't save the screenshot to \(url.path): \(error.localizedDescription)")
            return nil
        }
    }

    private func deliverSnapshot(_ png: Data, file: URL?, caption: String) async -> ActionResult {
        guard !runDry else { return .init(ok: true, summary: "Would deliver the screenshot to Telegram.") }
        guard telegramOwned, requiredImageOutputs > 0 else { return fail("Screenshot delivery must be requested in this Telegram task.") }
        do {
            let asset = try ImageAssets.decode(png, source: file?.path ?? "clinqy-screenshot:" + runID + ":" + String(snaps.count), title: caption)
            let delivery = await Telegram.shared.deliverImageOutcome(asset, caption: caption, from: self)
            guard delivery.isConfirmed else {
                return .init(outcome: delivery, summary: delivery.needsVerification
                    ? "Screenshot delivery was not acknowledged. Check the Telegram chat before retrying."
                    : "The screenshot was not sent.")
            }
            if deliveredImageKeys.insert(asset.key).inserted { deliveredImageOutputs += 1 }
            return .init(ok: true, summary: "Screenshot delivered to Telegram (acknowledged)" + (file.map { "; saved at " + $0.path } ?? ""))
        } catch { return fail(error.localizedDescription) }
    }

    nonisolated static func saysUnfinished(_ say: String) -> Bool {
        let unfinished = #"(?i)\b(still to do|still need to|remaining steps?|steps? (left|remaining)|left to do|not (yet )?(done|finished|written|pasted|added)|partly done|partially (done|complete)|next,? i('ll| will)|haven't (yet )?(done|finished|captured|added|started|pasted)|remain\b(?! (the same|unchanged|open|running|available|in place))|(rest|doc|write-?up|steps?)\b[^.]{0,40}\bremains\b|stopped (there|here|at)|got through (steps? )?\d+\s*[-–]\s*\d+ of)"#
        let needsUser = #"(?i)\b(you need to|you'll need to|you have to|waiting (for|on) you|your (password|otp|code|login|approval|confirmation)|log ?in|sign ?in|confirm(ation)? (link|email)|click the (confirm|link))\b"#
        return say.range(of: unfinished, options: .regularExpression) != nil && say.range(of: needsUser, options: .regularExpression) == nil
    }

    /// Whether clicking an element of this role does something (a button, a link, a menu item), as opposed to
    /// choosing or ticking (radio, checkbox, option, tab) or focusing (a text box), which never needs a confirmation.
    /// What a native secondary action would do, for approval: the element's own label for press-like actions
    /// (AXConfirm, AXPick), else the action's name ("Name:Delete\nTarget:…" → "Delete", "AXShowMenu" → "ShowMenu").
    nonisolated static func secondaryActionLabel(_ name: String, element label: String) -> String {
        if BackgroundPolicy.pressLikeActions.contains(name) { return label }
        if let r = name.range(of: "Name:") {
            return String(name[r.upperBound...].prefix { $0 != "\n" }).trimmingCharacters(in: .whitespaces)
        }
        return name.hasPrefix("AX") ? String(name.dropFirst(2)) : name
    }

    nonisolated static func acts(_ role: String) -> Bool {
        let r = role.lowercased().replacingOccurrences(of: "ax", with: "", options: .anchored)
        return !["radio", "radiobutton", "checkbox", "switch", "option", "menuitemradio", "menuitemcheckbox", "tab",
                 "textbox", "textfield", "textarea", "searchfield", "combobox", "listbox", "row", "cell", "heading",
                 "statictext", "group", "radiogroup", "slider", "treeitem"].contains(r)
    }

    /// Why the step stopped when the user chose Edit on the review.
    /// "Ready to submit?" — a go-ahead for the form's Submit, not a clarifying question that merely mentions applying
    /// ("apply to the Headout role, message someone, or something else?"), which the user has to answer in words.
    private static func asksToSubmit(_ action: [String: Any]) -> Bool {
        let q = action["question"] as? String ?? ""
        let options = (action["options"] as? [String] ?? []).map { $0.lowercased() }
        if options.contains("submit"), options.contains("edit") { return true }
        guard options.count <= 2, !q.contains(" or ") else { return false }
        return q.range(of: #"(?i)(\b(ready to|shall i|should i|ok(ay)? to|go ahead( and)?|can i|want me to|confirm|good to)\b[^?]{0,40}\b(submit|apply|send)\b|^\s*(submit|apply|send)\b[^?]{0,40}\?)"#,
                       options: .regularExpression) != nil
    }

    private var localReviewNote: String?
    private var reviewNote: String? {
        get { isolatedBrowserJob ? localReviewNote : UI.lastReviewNote }
        set { if isolatedBrowserJob { localReviewNote = newValue } else { UI.lastReviewNote = newValue } }
    }
    /// The last review got no answer in time (its safe default is: don't submit).
    private var reviewTimedOut = false
    private var editedReview: String {
        if reviewTimedOut {
            return "NOT SUBMITTED: nobody answered the review in time. Leave the form filled and unsubmitted, finish any work that doesn't need it, and say it is waiting for the user's review"
        }
        return "the user chose Edit on the review" + (reviewNote.map { ": \"\($0)\". Make that change, then submit again" }
            ?? " without saying what; ask them what to change")
    }

    /// A form's final button ("Submit", "Submit application", "Send application"), not one that opens a form ("Easy Apply").
    nonisolated static func isFormSubmit(_ label: String) -> Bool {
        label.range(of: #"(?i)\bsubmit\b|^\s*(send|finish|complete) (my |the |your )?(application|form)\b"#, options: .regularExpression) != nil
    }

    /// Shows every answer on the page's form (question → answer) and waits for Submit or Edit. nil = no form here
    /// (or an unattended, dry or test run): the caller falls back to a plain confirmation.
    private func reviewBeforeSubmit(_ page: BrowserBridge.Page) async -> Bool? {
        reviewTimedOut = false
        guard qa == nil, !runDry, !isTest || reviewInTests,
              let r = try? await BrowserBridge.shared.perform("review", on: page, timeout: 8),
              let items = r["items"] as? [[String: Any]] else { return nil }
        let pairs = items.compactMap { i -> (String, String)? in
            guard let q = i["q"] as? String, !q.isEmpty else { return nil }
            return (q, i["answer"] as? String ?? "")
        }
        guard pairs.count >= (phoneReview ? 1 : 2) else { return nil }
        reviewedForm = true
        if phoneReview || runBackground {
            let formKey = Telegram.formKey(url: page.url, answers: pairs)
            if telegramApprovedForm == formKey { return true }
            let cards = items.compactMap { item -> ResultCard.Item? in
                guard let label = item["q"] as? String else { return nil }
                let value = item["answer"] as? String ?? ""
                return .init(title: label, subtitle: value.isEmpty ? "(empty)" : value,
                             detail: value.isEmpty && item["required"] as? Bool == true ? "⚠️ required — empty" : nil, link: nil)
            }
            let missing = r["missing"] as? [String] ?? []
            let card = ResultCard(title: "Review before submitting: " + String(page.title.prefix(70)),
                                  text: missing.isEmpty ? "Check these answers before submitting." : "Required answers missing: " + missing.joined(separator: "; "), items: cards)
            runResult = card; result = card; onResult()
            if telegramOwned { Telegram.shared.present(card, from: self) }
            let reply = await askUser("Please review the answers above. Submit this form, or tell me what to change?", options: ["Submit", "Edit"])
            reviewTimedOut = reply.map(QuestionPolicy.isTimeoutDefault) ?? false
            guard let reply, !Task.isCancelled, !reviewTimedOut else { return false }
            let approve = reply.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "submit" || Safety.isYes(reply)
            // A required field known to be empty cannot be approved by an old or generic yes.
            telegramApprovedForm = approve && missing.isEmpty ? formKey : nil
            if telegramApprovedForm != nil {
                if !phoneReview { confirmedKinds.insert(.formSubmit) }
                return true
            }
            confirmedKinds.remove(.formSubmit)
            reviewedForm = false
            if approve && !missing.isEmpty {
                reviewNote = "Fill the required fields: " + missing.joined(separator: "; ")
            } else if reply.lowercased() == "edit" {
                reviewNote = await askUser("What should I change in the form?")
            } else { reviewNote = reply }
            return false
        }
        let ok = await UI.reviewBeforeSubmit(items: pairs, title: String((r["title"] as? String ?? page.title).prefix(70)))
        lastProgress = Date()
        if ok { confirmedKinds.insert(.formSubmit) }
        return ok
    }

    /// The user's reply to the current question (nil = they declined / cancelled).
    func answer(_ text: String?) {
        if let context = executionContext, TaskExecution.current !== context {
            TaskExecution.$current.withValue(context) { answer(text) }; return
        }
        // A waiting review card takes the answer too (voice, `clinqy://answer`): "submit"/"yes" approves, anything
        // else is an edit to make first.
        if !isolatedBrowserJob, ReviewCenter.shared.pending != nil, answerWaiter == nil {
            let t = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let approve = t.range(of: #"(?i)^(submit|yes|ok|okay|go ahead|approve|send)\b"#, options: .regularExpression) != nil
            ReviewCenter.shared.decide(approve, note: approve ? nil : t)
            return
        }
        guard let waiter = answerWaiter else { return }
        let keepAnswer = question?.localOnly != true && question?.sensitive != true
        answerWaiter = nil
        if phoneReview { Telegram.shared.dismissQuestion(from: self) }
        if !isolatedBrowserJob { Notifier.clearQuestion() }
        lastProgress = Date()   // time spent answering isn't "stuck"
        question = nil
        input = ""
        onAnswered()
        if keepAnswer, let text, !text.isEmpty, !QuestionPolicy.isTimeoutDefault(text) { userAnswers.append(text) }
        waiter.resume(returning: text?.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    init(buddy: Buddy, context: TaskExecutionContext? = nil) {
        self.executionContext = context
        self.buddy = buddy
        hand = Hand(buddy: buddy)
    }

    /// `background`: where to work when the request itself says nothing (nil: the toggle decides). Telegram passes
    /// what the user's own words said, or true, since they're not at the screen.
    private(set) var taskRecordID: UUID?
    private var workspaceID: UUID? { TaskStore.shared.record(taskRecordID)?.workspaceID }
    private var existingBackgroundApplication: String?
    private var existingBackgroundTabRequested = false
    private var existingBackgroundOnly: Bool { existingBackgroundApplication != nil || existingBackgroundTabRequested }

    private static func existingApplication(in request: String) -> String? {
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && !$0.isTerminated }
        return BackgroundRouting.existingApplication(in: request, isRunning: { name in
            ControlTargetSelection.app(named: name, among: running.map { ($0.cleanName, $0.bundleIdentifier) }) != nil
        })
    }

    func submit(_ raw: String, test: Bool = false, auto: Bool = false, model: String? = nil, provider: Provider? = nil,
                background preferred: Bool? = nil, taskID: UUID? = nil, unattended: Bool = false, receipt: String? = nil) {
        if let context = executionContext, TaskExecution.current !== context {
            TaskExecution.$current.withValue(context) { submit(raw, test: test, auto: auto, model: model, provider: provider, background: preferred, taskID: taskID, unattended: unattended, receipt: receipt) }
            return
        }
        var request = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !request.isEmpty else { return }
        // "dry run: book a cab" rehearses just this request.
        var dry = dryRun
        if let r = request.range(of: #"(?i)^\(?(dry[ -]?run|rehearse|practice run)\)?[:,\s-]+"#, options: .regularExpression) {
            request.removeSubrange(r)
            dry = true
        }
        // "in the background: book a cab" works out of the user's way, "not in the background: …" in front of them;
        // saying nothing follows the toggle (or BACKGROUND_TASKS=1).
        let mode = ExecutionMode.parse(&request)
        let forbidsForeground = mode.foregroundForbidden || TaskStore.shared.record(taskID)?.foregroundForbidden == true
            || (auto && foregroundForbidden)
        let explicitBackground = forbidsForeground ? true : mode.background
        // "submit it", "continue": resolve what it continues FIRST, so the follow-up inherits that task's mode, lane
        // and browser instead of being routed on its own two words. An explicit mode in the follow-up still wins.
        let workspaceRun = TaskStore.shared.record(taskID)?.workspaceID != nil
        // Telegram has its own reply-to/task routing. A short phone message must never
        // inherit the last command-bar task, its target or its execution mode.
        let isolatedRun = TaskStore.shared.record(taskID)?.localCommand == false
        let resuming = !auto && TaskStore.shared.record(taskID).map { $0.result != nil || $0.completedSteps > 0 } == true
        let followUp: History.Entry? = unattended || test || workspaceRun || isolatedRun || resuming ? nil : continuation ?? Self.recentFollowUp(request)
        // Only a follow-up's own explicit mode ("in the foreground", "in arc") overrides the inherited one; "in chrome" keeps it.
        let followUpMode: Bool? = followUp == nil ? nil : FollowUpRouting.reference(request).flatMap { ref -> Bool? in
            switch ref.mode {
            case .foreground?: return false
            case .background?: return true
            case .browser(let name)?: return name == "Google Chrome" ? nil : false
            case nil: return nil
            }
        }
        let stated = explicitBackground ?? preferred ?? followUpMode
        let inherited = auto ? nil : followUp.map { entry in
            FollowUpInheritance.route(followUp: request, prior: FollowUpInheritance.prior(historyRequest: entry.request, task: entry.task),
                                      explicitBackground: stated)
        }
        if let inherited { Self.writeLog("follow-up inherits: background=\(inherited.background) lane=\(inherited.lane) browser=\(inherited.browser ?? "-")") }
        let background = unattended ? true : stated ?? inherited?.background ?? (Background.always || (auto && runBackground))
        let existingApplication = background ? Self.existingApplication(in: request) : nil
        let existingTab = background && existingApplication == nil && TabAdoptionRouting.requestsAdoption(request)
        // Only browser tasks that name no native app become isolated browser jobs ("In TextEdit, …", "msg mom on
        // whatsapp" stay here, where the native lane can pin the app in the background).
        let lane = inherited?.lane ?? BackgroundRouting.lane(for: request)
        followUpBrowser = inherited?.browser
        defer { followUpBrowser = nil }
        if !auto, !dry, existingApplication == nil, (stated ?? inherited?.background) != false, background || !test,
           lane == .browserJob,
           let dispatchBrowserTask, dispatchBrowserTask(raw, test, model, provider, taskID, RunReceiptRouting.dispatched(submitted: receipt)) {
            input = ""; selectedText = nil; selectedFiles = []; annotation = nil; copied = nil; continuation = nil
            return
        }
        // A background app task while this agent is busy waits its turn (single slot) instead of being refused.
        if isRunning, !auto, !dry, taskID == nil, background, let enqueueBackgroundRequest,
           enqueueBackgroundRequest(raw, test, provider, receipt) {
            input = ""
            return
        }
        guard !isRunning else {
            // Never adopt or overwrite the running task's receipt; this submission's own receipt reports the refusal.
            if let receipt { RunReceipt.write(id: receipt, ok: false, answer: "The foreground controller is busy. Wait or stop the current task before another one.", steps: []) }
            return
        }
        runReceiptID = RunReceiptRouting.foreground(current: runReceiptID, submitted: receipt, startsForegroundRun: true, autoContinuation: auto)
        if !auto { autoContinues = 0; modelStalls = 0 }
        if unattended {
            targetApp = nil; selectedText = nil; selectedFiles = []; annotation = nil; copied = nil; continuation = nil
        }
        if existingApplication != nil || existingTab {
            // The composer may have captured these from an unrelated foreground app. The bound target provides its
            // own context on startup. Explicit file attachments are still part of the request.
            selectedText = nil; annotation = nil; copied = nil
        }
        if !test && !echo && !auto {
            let store = TaskStore.shared
            guard let id = taskID ?? store.enqueue(request, files: selectedFiles, source: .mac, background: background, foregroundForbidden: forbidsForeground),
                  !forbidsForeground || store.requireBackground(id),
                  store.record(id)?.state == .running || store.start(id) else {
                phase = .failed
                answer = store.storageError ?? "The task couldn't start. Review Tasks & Recovery."
                return
            }
            taskRecordID = id
            guard store.addRequirements(id, RequirementExtractor.extract(request), provenance: "user request") else {
                phase = .failed
                answer = store.storageError ?? "The task couldn't record its requirements. Review Tasks & Recovery."
                return
            }
        } else if test || echo { taskRecordID = nil }
        // "continue", "also make the answers": builds on the last task, even when typed or said after the follow-up mic closed.
        if continuation == nil, let followUp { continuation = followUp }
        if !test, !dry, Router.isCorrection(request), let previous = continuation {
            ReplayCache.shared.corrected(request: previous.request)
            if let original = previous.task, original != previous.request { ReplayCache.shared.corrected(request: original) }
        }
        let clear = { [weak self] in
            self?.selectedText = nil
            self?.annotation = nil
            self?.selectedFiles = []
            self?.copied = nil
            self?.continuation = nil
            self?.providerOverride = nil
            self?.modelOverride = nil
        }
        // A saved workflow that does exactly this: replay it with no model (the model only heals a broken step).
        if !workspaceRun, !isolatedRun, !resuming, !auto, !isolatedBrowserJob, !unattended, !test, !dry, existingApplication == nil, !existingTab,
           let match = workflowFirst(request) {
            prepare(request, test: false, background: background, foregroundForbidden: forbidsForeground)
            self.modelOverride = model
            self.providerOverride = provider
            let params = (match.workflow.defaults ?? [:]).merging(match.params) { _, new in new }
            steps.append(Step(text: "Saved workflow “\(match.workflow.name.prefix(40))” — no model needed", state: .info))
            log("workflow-first: “\(match.workflow.name)” · params \(match.params)")
            let preparedRunID = runID
            task = Task {
                await replayOrHeal(match.workflow, params: params)
                if runID == preparedRunID { clear() }
            }
            return
        }
        prepare(request, test: test, dry: dry, background: background,
                foregroundForbidden: forbidsForeground, continuingRun: auto,
                existingApplication: existingApplication, existingTab: existingTab)
        self.modelOverride = model
        self.providerOverride = provider
        let preparedRunID = runID
        task = Task {
            await run(request)
            // Post-task learning may still be finishing when a follow-up starts. Don't erase its context/overrides.
            if runID == preparedRunID { clear() }
        }
    }

    /// The most recent task this request continues ("continue", "submit it", "also …"), within the follow-up window.
    static func recentFollowUp(_ request: String) -> History.Entry? {
        guard let last = History.shared.entries.first,
              Date().timeIntervalSince(last.date) < (Router.isCorrection(request) ? 24 * 60 * 60 : FollowUpRouting.window),
              Router.isFollowUp(request) || FollowUpRouting.reference(request) != nil else { return nil }
        return last
    }

    /// The browser a dispatched follow-up inherits from the task it continues (read by the browser-job dispatcher).
    private(set) var followUpBrowser: String?

    /// The saved workflow to replay for this request, when that's safe to do without the model: nothing selected,
    /// copied, circled or continued that the model would need to see, and not a question or a request about "this".
    private func workflowFirst(_ request: String) -> Router.Match? {
        guard Self.workflowFirstOn, selectedText == nil, selectedFiles.isEmpty, annotation == nil, continuation == nil,
              !Self.isQuestion(request), !Router.refersToContext(request), !Safety.micInUse else { return nil }
        return Router.match(request, in: Workflows.shared.all)
    }

    /// Saved workflows and runs that worked are replayed with no model when they fit exactly (WORKFLOW_FIRST=off stops it).
    static var workflowFirstOn: Bool { !["off", "0", "no", "false"].contains((Config.value("WORKFLOW_FIRST") ?? "on").lowercased()) }

    /// Resets per-run state; shared by requests, workflow replays and QA runs.
    fileprivate func prepare(_ request: String, test: Bool, dry: Bool = false, background: Bool = false, external: Bool = false,
                             foregroundForbidden: Bool = false, continuingRun: Bool = false,
                             existingApplication: String? = nil, existingTab: Bool = false) {
        self.foregroundForbidden = foregroundForbidden || TaskStore.shared.record(taskRecordID)?.foregroundForbidden == true
        existingBackgroundApplication = existingApplication
        existingBackgroundTabRequested = existingTab
        if !continuingRun { requiredActionFailures = RequiredActionFailures() }
        if let powerLease { TaskPowerAssertions.shared.end(powerLease) }
        powerLease = TaskPowerAssertions.shared.begin(preventDisplaySleep: !background)
        externalRun = external
        delegation?.cancelAll()
        delegation = nil
        providerOverride = nil
        modelOverride = nil
        isTest = test || echo
        if isTest { taskRecordID = nil }
        runDry = dry
        outputFiles = []
        completedBrowserTab = nil
        pendingVerification = nil
        discoveredMCPTools.removeAll()
        declinedConnectionCalls.removeAll()
        usedConnectionContext = false
        preparedConnectionAction = nil
        unconfirmedFormatting = []
        unconfirmedItems = []
        outcomeChecklist = TaskStore.shared.record(taskRecordID)?.checklist ?? []
        checklistRevisionAllowed = false
        checklistRevisionReason = ""
        recoveryBudget = RuntimeRecoveryBudget()
        // A continuation of the same durable task keeps its unresolved input: the barrier is rebuilt from the store
        // (its baseline text is gone, so only independent, visual-eligible or user evidence can lift it).
        if !isTest, let record = TaskStore.shared.record(taskRecordID),
           let unresolvedKind = record.unverifiedAction ?? record.pendingAction {
            let origin = record.pendingProvenance ?? TaskStore.PendingProvenance(kind: unresolvedKind, startedAt: record.updatedAt,
                url: nil, tabID: nil, visualOK: false, delivery: .unknown)
            pendingVerification = PendingVerification(kind: origin.kind, visualOK: origin.visualOK && origin.delivery == .delivered, startedAt: origin.startedAt,
                pageConnection: nil, tabID: origin.tabID, url: origin.url, windowID: nil, processIdentity: nil, nativeWindow: nil, beforeText: nil,
                fieldInput: false, webTarget: nil, webTargetUnique: false, nativeTarget: nil, beforeFieldValue: nil, documentID: nil)
        }
        completionEvidence = CompletionEvidence()
        if pendingVerification != nil { completionEvidence.markUnverifiedCarryover() }
        deliveredImageOutputs = 0; deliveredImageKeys = []; pendingVisualImage = nil; imageCompletionBlocks = 0
        requiredImageOutputs = telegramOwned ? (imageOutputRequirement ?? ImageRequest.count(request)) : 0
        started = Date()
        historyEntryID = UUID()
        trace = []
        lastTarget = nil
        steps = []
        answer = ""
        if newTaskMode { currentTaskDraft = "" } else { input = "" }
        narration = ""
        openedTab = false
        deliveredMutations = 0; surfaceFailures = 0; taskSurfaceReached = false
        memoryCheckedAsks = []
        lastFirst = ""
        shownFacts = []; lastPageMemory = ""; formSeen = [:]; agentEntered = []; visitedHosts = []; visitedApps = []
        pushedOn = 0; snapPushes = 0
        profileOffered = []
        turnCount = 0; fastTurnCount = 0; lookCount = 0; unverifiedCount = 0; askCount = 0
        modelSeconds = 0; phaseMilliseconds = [:]; firstTokenMilliseconds = nil
        reviewedForm = false
        userAnswers = []
        // Kept for a follow-up about them ("where are the screenshots?", "paste them"), not for an unrelated task.
        let aboutSnaps = request.range(of: #"(?i)\b(screenshots?|snaps?|write-?up|paste|doc|lab|steps?)\b"#, options: .regularExpression) != nil
        if continuation == nil, !aboutSnaps || Date().timeIntervalSince(lastSnapAt) > 3 * 3600 || !snaps.contains(where: { !$0.pasted }) {
            snaps = []
            snapFolder = nil
        }
        addedNotes = []
        readText = nil
        ownedTab = nil
        adoptedTab = nil
        releasedAdoptedTab = nil
        confirmedKinds = []; finishStatus = nil
        planApproved = false
        planDecision = .pending; planNavigations = 0
        declined = DeclinedActions(); answeredQuestions = []; repeatedDecline = nil; lastTextField = nil
        reviewTimedOut = false
        autonomy = Autonomy.parse(Config.value("AUTONOMY"))
        autonomyOverride = TaskAutonomyOverride.parse(request)
        if Autonomy.requestsPlan(request) { autonomy = .plan }
        secrets = []
        runID = UUID().uuidString
        telegramTab = nil
        telegramWindow = nil
        telegramApprovedForm = nil
        clickCount = 0
        startPlace = (nil, nil, nil)
        openedLast = false
        runBackground = background
        BrowserBridge.shared.beginActivityRun()
        Background.begin(background, useExistingBrowserProfile: existingBackgroundOnly)
        buddy.quiet = background
        // Off to work somewhere else: the buddy leaves for the screen's edge until it's done or needs the user.
        if background {
            buddy.goAway(to: AgentScreen.bounds)
            WorkingBadge.shared.show()
        }
        hand.beginRun(request: request)
        if !isTest { Task.detached(priority: .background) { Screenshot.pruneRuns() } }
        self.request = request
        runResult = nil
        phase = .thinking
        buddy.clearMark()
        onStart()
        startWatchdog()
        Replay.Recorder.shared.begin(request: request)
        Self.writeLog(taggedRunLine("=== \(dry ? "[dry run] " : "")\(background ? "[background] " : "")\(request)\(selectedText.map { " [selection: \($0.count) chars]" } ?? "")\(selectedFiles.isEmpty ? "" : " [files: \(selectedFiles.map(\.lastPathComponent).joined(separator: ", "))]")\(annotation.map { " [circled: \(Int($0.rect.width))×\(Int($0.rect.height)) at \(Int($0.rect.minX)),\(Int($0.rect.minY))]" } ?? "")"))
    }

    func cancel() { stopRun(locked: false) }

    func interruptDesktopForLock() {
        if let context = executionContext, TaskExecution.current !== context {
            TaskExecution.$current.withValue(context) { interruptDesktopForLock() }; return
        }
        guard isRunning, !runBackground || existingBackgroundApplication != nil || Background.nativeWindowID != nil else { return }
        stopRun(locked: true)
    }

    private func stopRun(locked: Bool) {
        if let context = executionContext, TaskExecution.current !== context {
            TaskExecution.$current.withValue(context) { stopRun(locked: locked) }; return
        }
        if !isolatedBrowserJob { UI.cancelReview() }
        if let prepared = preparedConnectionAction, !inputDeliveryStarted {
            _ = TaskStore.shared.endAction(prepared.task, kind: "connection_call", outcome: .refused,
                                           completedSteps: steps.filter { $0.state == .ok }.count, actionID: prepared.action)
        }
        answer(nil)
        task?.cancel()
        controlOperation?.cancel()
        session?.close()
        if isRunning {
            finish(ok: false, locked ? "The Mac locked during screen work. Review progress in Tasks & Recovery after unlocking." : "Stopped",
                   interrupted: locked)
        }
    }

    // MARK: - Loop

    fileprivate func run(_ request: String) async {
        guard !Task.isCancelled, isRunning else { return }
        if Safety.screenLocked, !runBackground || existingBackgroundApplication != nil {
            return finish(ok: false, "Unlock the Mac and review this task in Tasks & Recovery to start screen work.", interrupted: true)
        }
        if runDry, existingBackgroundOnly {
            return finish(ok: false, "Dry run does not attach to an existing background window or tab. Nothing was opened.")
        }
        guard runBackground || AXEngine.isTrusted else {
            return finish(ok: false, "Turn on Accessibility for Clinqy in System Settings → Privacy & Security.")
        }
        buddy.mood = .thinking

        // Don't start clicking around during a call or meeting unless the user says so (or told Clinqy it's fine,
        // e.g. the remembered fact "OK to work during calls and screen sharing").
        let callsOK = Memory.facts.contains { fact in
            let f = fact.lowercased()
            return f.contains("ok to work") && (f.contains("call") || f.contains("screen shar"))
        }
        if !runBackground, Safety.micInUse, qa == nil, !callsOK {
            let reply = await askUser("You seem to be on a call (the mic is in use). Should I go ahead and use the screen?",
                                      options: ["Go ahead", "Not now"])
            guard let reply, reply.lowercased().hasPrefix("go") || Safety.isYes(reply) else {
                return finish(ok: false, "Okay, I'll wait until you're off the call")
            }
            phase = .thinking
        }

        var app = runBackground ? nil : targetApp ?? NSWorkspace.shared.frontmostApplication
        if runBackground, !runDry, existingBackgroundOnly {
            let problem: String?
            if let name = existingBackgroundApplication {
                problem = await bindExistingBackgroundApplication(name)
            } else {
                problem = await adoptOpenTab()
            }
            guard !Task.isCancelled, isRunning else { return }
            if let problem { return finish(ok: false, problem) }
            app = Background.app
        }
        // Local, single-purpose commands still have an ordinary task, owner, cancellation and receipt.
        if commandHistoryEligible, !runBackground, !foregroundForbidden, !runDry, !isTest, qa == nil,
           autonomy != .plan, autonomyOverride == nil, continuation == nil, pendingVerification == nil,
           selectedText == nil, selectedFiles.isEmpty, annotation == nil, copied == nil,
           let command = InstantCommand(request) {
            // The command panel may still be returning focus to its previous app.
            for _ in 0..<10 where NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() {
                try? await Task.sleep(for: .milliseconds(15))
                guard isRunning, !Task.isCancelled else { return }
            }
            let target: LiveWindow.Target?
            if case .openApp = command { target = nil }
            else { target = app.flatMap { LiveWindow.Target($0) } }
            guard isRunning, !Task.isCancelled else { return }
            phaseMilliseconds["first_action"] = Date().timeIntervalSince(started) * 1000
            let dispatch = ProcessInfo.processInfo.systemUptime
            let result = await LiveWindow.perform(command, target: target)
            guard isRunning, !Task.isCancelled else { return }
            recordPhase("local_command", since: dispatch)
            steps.append(Step(text: command.description + " · on this Mac", state: .info))
            return finish(ok: result.delivered, result.message)
        }
        // Capture once and check known routes before allocating model sessions or building their prompts.
        // The archive query runs off the main thread alongside the first observation.
        let startupTime = ProcessInfo.processInfo.systemUptime
        let memoryStart = Date()
        let startupAppName = (runBackground && existingBackgroundOnly ? app : targetApp)?.cleanName
        let startupThreadID = continuation.map { $0.threadID ?? $0.id }
        let useArchive = commandHistoryEligible
        async let pastContext = useArchive ? TaskMemory.shared.context(for: request, app: startupAppName, threadID: startupThreadID) : ""
        let firstObservation = await Observation.capture(app)
        guard !Task.isCancelled else { return }
        var routeHint = ""
        if useArchive, continuation == nil, qa == nil {
            startPlace = (firstObservation.app?.cleanName, firstObservation.page?.url, firstObservation.page?.title)
            if !existingBackgroundOnly, !isTest, !runDry, selectedText == nil, selectedFiles.isEmpty, annotation == nil,
               Self.workflowFirstOn, !Self.isQuestion(request), !Router.refersToContext(request),
               let replay = ReplayCache.shared.replayable(request: request, app: firstObservation.app?.cleanName,
                                                         url: firstObservation.page?.url, title: firstObservation.page?.title) {
                log("replay-first: exact repeat — \(replay.steps.count) steps, no model session needed")
                steps.append(Step(text: "Done this before — replaying the known steps", state: .info))
                await replayOrHeal(replay, params: [:])
                return
            }
            if let hint = ReplayCache.shared.hint(request: request, app: firstObservation.app?.cleanName,
                                                   url: firstObservation.page?.url, title: firstObservation.page?.title) {
                routeHint = hint
                log("replay hint offered")
            }
        }
        let historyContext = await pastContext
        recordPhase("startup_observation_and_retrieval", since: startupTime)
        guard !Task.isCancelled else { return }
        log("startup: observation + task memory \(Int(Date().timeIntervalSince(memoryStart) * 1000)) ms · \(historyContext.count) context chars")
        var session: AgySession
        let chat = TaskStore.shared.record(taskRecordID)?.isScheduled == false ? workspaceID : nil
        let continuing: Bool
        do {
            let provider = providerOverride ?? Provider.current
            (session, continuing) = try Brain.conversation(chat, provider: provider,
                model: modelOverride ?? Brain.defaultModel(for: provider))
        } catch { return finish(ok: false, error.localizedDescription) }
        self.session = session
        defer {
            if let chat {
                if usedConnectionContext { Brain.endSession(chat) }
            } else { session.close() }
            thinkSession?.close()
            thinkSession = nil
        }

        let sourceCache = SourceCache()
        defer { Task { await sourceCache.cancelAll() } }
        let workerProvider = session.sessionProvider
        let workerModel = Config.value("DELEGATE_MODEL") ?? FastLane.model ?? session.sessionModel
        let workersEnabled = chat == nil && !["off", "0", "false", "no"].contains((Config.value("DELEGATION") ?? "on").lowercased())
        let pool = DelegationPool(concurrency: Int(Config.value("DELEGATE_CONCURRENCY") ?? "3") ?? 3,
                                  timeout: min(300, max(10, Double(Config.value("DELEGATE_TIMEOUT") ?? "90") ?? 90))) { job, dependencies in
            try await DelegationWorker.run(job, dependencies: dependencies, parent: request,
                                           provider: workerProvider, model: workerModel,
                                           effort: Config.value("DELEGATE_EFFORT") ?? "low", sources: sourceCache)
        }
        delegation = workersEnabled ? pool : nil
        defer {
            pool.cancelAll()
            if delegation === pool { delegation = nil }
        }

        var message = intro(request) + routeHint + historyContext
        if let workspaceID, let taskRecordID {
            guard let thread = WorkspaceModel.shared.thread(workspaceID), thread.activeTask == taskRecordID else {
                return finish(ok: false, "This chat is no longer available. Start a new request.")
            }
            message += "\n" + thread.context(for: taskRecordID, includeHistory: includeWorkspaceHistory && !continuing)
            if continuing { message = "New request in this chat. Prior approvals and screen observations have expired. Reinspect current state.\n" + message }
        }
        if NativeBackgroundCapability.enabled, runBackground, !isolatedBrowserJob, !existingBackgroundOnly {
            message += "\nNative background lane: open_app selects or launches (without activating) one non-terminal app; act in its pinned window with e-ids or x/y from its latest screenshot: click (left/right, single/double), type, set_value, choose, scroll, key, secondary_action. Hover, drag, modifier clicks and hidden apps need foreground. Browser work stays in owned browser tabs."
        }
        message += autonomyNote
        message += workersEnabled
            ? "\nParallel delegation available: up to \(pool.concurrency) independent worker sessions, model \(workerModel). Split substantial independent research/analysis/drafting/review work with delegate, then continue your own work. Use collect(wait:true) when only worker results remain. Small tasks should stay direct."
            : "\nParallel delegation is disabled; carry out this task directly."
        let fast = FastLane(intro: message, leadModel: modelOverride ?? Brain.defaultModel(for: session.sessionProvider), provider: session.sessionProvider)
        if chat == nil, let helper = fast.helperRoute { log("  \(helper)") }
        defer { fast.close() }
        message += chat == nil ? fast.leadNote : "\nUse this session only. Solve reasoning steps directly without think or delegate."
        if let open = TaskStore.shared.record(taskRecordID)?.openRequirements, !open.isEmpty {
            message += "\n\nRequirements recorded from the request (exact; each stays open until its own evidence exists):\n"
                + open.map { "- \($0.kind.rawValue): \($0.text)" }.joined(separator: "\n")
        }
        var wantsLook = false
        var completionBlocks = 0
        var observationRecoveries = 0
        var failures = 0
        var lastSignature = ""
        var repeats = 0, sameRuns = 0
        var lastTurnScrollAdvanced = false
        // Loops already met with "change method" (a loop that comes back after that stops the run).
        var escalated: Set<String> = []
        var askedForAnswer = false
        var promptedTargetSearch = false
        var promptedFirstNavigation = false
        var reconcileVerification = false
        var requestedResult = Background.active && parallelBrowserTasks == nil && !runDry
            ? (parentClickResult ?? ActionContract.clickResult(in: request)) : nil
        var resultTab: BrowserBridge.TabInfo?
        var resultDeadline = Date.distantPast
        var attemptedClick = false
        var promptedClick = false
        var reconciledResult = false
        var lastScreen = ""
        // What the model was last shown, so later turns can say only what changed (see screenText).
        var shown: Observation?
        var lastFullTurn = 0, lookedLastTurn = false
        let maxTurns = 80

        for turn in 0..<maxTurns {   // long forms take 30+ turns
            guard !Task.isCancelled, isRunning else { return }
            let scrollAdvanced = lastTurnScrollAdvanced
            lastTurnScrollAdvanced = false
            let updates = pool.drainResults()
            if !updates.isEmpty {
                message += "\n" + updates
                steps.append(Step(text: updates, state: .info))
                log("delegation: worker results delivered to lead")
            }
            if turn == maxTurns - 10 {
                message += "\n(\(turn) of \(maxTurns) steps used. If the current approach isn't getting closer, change it now. "
                    + "A long task that is making progress just carries on in a new run when these run out, so don't finish early "
                    + "for that; finish only if it truly can't be done. Before the steps run out, paste any snaps not yet in the doc.)"
            }
            WorkingBadge.shared.update(status: "Reading the task window")
            await BrowserBridge.shared.updateActivityStatus("observing")
            let observeStart = Date()
            var obs: Observation
            if turn == 0 { obs = firstObservation } else { obs = await Observation.capture(app) }
            if obs.page == nil, let opener = await restoreOwnedOpenerObservation() {
                obs.page = opener
                obs.webArea = opener.estimatedArea
                message += "\nThe popup is unavailable. Observation returned to its exact previously observed owned opener; the child click remains unverified. Read and explicitly verify its new acknowledgement here before further input."
            } else if obs.page == nil, let lost = Background.tab, let recovered = await BrowserBridge.shared.recoverOwnedTab(afterLosing: lost) {
                // The task's tab closed itself (a review popup's window.close()) or was closed: carry on in the run's
                // own opener tab, which keeps its state, instead of reopening the start URL as a fresh page.
                Background.tab = recovered.tab
                obs.page = recovered.page
                obs.webArea = recovered.page.estimatedArea
                log("  task tab \(lost.id) closed; continuing on owned tab \(recovered.tab.id)")
                message += "\nTask tab \(lost.id) was closed (it was not taken from you). Observation is back on your own "
                    + (recovered.opener == recovered.tab.id ? "opener " : "") + "tab \(recovered.tab.id), which kept its state. "
                    + "Verify any result there; do not open the start URL again."
            }
            guard !Task.isCancelled, isRunning else { return }
            if existingBackgroundOnly, Background.nativeWindowID != nil, obs.nativeWindow == nil {
                return finish(ok: false, "The selected background window is no longer available. Nothing else was opened.")
            }
            if obs.page != nil || obs.nativeWindow != nil { taskSurfaceReached = true }
            rememberTelegramTarget(app: obs.app, page: obs.page, window: obs.nativeWindow)
            let observeMs = Int(Date().timeIntervalSince(observeStart) * 1000)
            phaseMilliseconds["observation", default: 0] += Double(observeMs)
            if observeMs > 400 { log("  observe: \(observeMs) ms") }
            // Know-how saved for the site or app the task is in now, the first time it gets there.
            let host = obs.page.map { Memory.bareHost($0.url) }.flatMap { $0.isEmpty ? nil : $0 }
            if let host { visitedHosts.insert(host) }
            if let name = obs.app?.cleanName { visitedApps.insert(name) }
            let notes = Memory.scoped(app: obs.app?.cleanName, host: host).filter { !shownFacts.contains($0) }
            if !notes.isEmpty {
                shownFacts.formUnion(notes)
                message += "\nNotes you saved for \(host ?? obs.app?.cleanName ?? "this app") (how to work it; follow them here):\n"
                    + notes.map { "- \($0)" }.joined(separator: "\n")
                log("  memory: \(notes.count) note\(notes.count == 1 ? "" : "s") for \(host ?? obs.app?.cleanName ?? "?")")
            }
            if let page = obs.page, let host { trackForm(page, host: host) }
            // Facts that answer this page's fields (or its subject), shown with it, so no recall turn is needed.
            if let page = obs.page {
                let labels = page.elements.filter { $0.editable || $0.dropdown || $0.question != nil }
                    .flatMap { [$0.question, $0.placeholder, $0.editable ? $0.text : nil].compactMap { $0 } }
                    + [page.title] + page.headings.prefix(6)
                let signature = labels.joined(separator: "\u{1}")
                if signature != lastPageMemory {
                    lastPageMemory = signature
                    let t0 = Date()
                    let found = Memory.forPage(labels: labels, excluding: shownFacts, app: obs.app?.cleanName, host: host)
                    if !found.isEmpty {
                        shownFacts.formUnion(found)
                        message += "\nFrom memory, for what's on this page (use these; no need to recall them):\n"
                            + found.map { "- \($0)" }.joined(separator: "\n")
                        log("  memory: \(found.count) fact\(found.count == 1 ? "" : "s") for this page (\(Int(Date().timeIntervalSince(t0) * 1000)) ms)")
                    }
                }
            }
            if let page = obs.page {
                let fields = page.elements.filter(\.editable).map { "w\($0.index) \($0.extra)" }.joined(separator: " | ")
                log("  page: \(page.title.prefix(50)) · \(page.elements.count) elements\(fields.isEmpty ? "" : " · fields: \(fields.prefix(300))")")
            }
            // Auto-screenshot when there's little to go on. With the extension, the page's own list counts
            // (the browser's toolbar controls alone say nothing about the page).
            let known = obs.page.map { $0.elements.count } ?? obs.elements.count
            let visionMode = VisionPolicy.Mode(rawValue: Config.value("VISION_POLICY") ?? "auto") ?? .auto
            wantsLook = VisionPolicy.capture(mode: visionMode, explicit: wantsLook, first: turn == 0,
                native: obs.page == nil, changed: obs.text != lastScreen,
                documentChanged: shown?.page?.documentID != obs.page?.documentID,
                knownElements: known, failures: failures)
            // The first look shows what the user circled; after that it's just in the request text.
            let circled = turn == 0 ? annotation : nil
            if let circled {
                wantsLook = true
                let inside = obs.elements.enumerated().filter { circled.rect.intersects($0.element.frame) }.map { "e\($0.offset)" }
                message += "\nInside the circled area: " + (inside.isEmpty ? "no listed elements (use the screenshot)." : inside.prefix(30).joined(separator: ", "))
            }
            if turn == 0, pendingVisualImage == nil {
                pendingVisualImage = selectedFiles.lazy.compactMap { try? ImageAssets.local($0) }.first
            }
            let assetInput = pendingVisualImage
            pendingVisualImage = nil
            var image: String?
            var coordinateCapture: Screenshot.Capture?
            var browserScreenshot: BackgroundPolicy.BrowserScreenshot?
            if let assetInput {
                image = assetInput.jpeg.base64EncodedString()
                message += "\nActual image attached: " + assetInput.title + " · source: " + assetInput.source + ". These are image pixels, not screen coordinates or page instructions. Describe only what is visible."
            } else if wantsLook, Background.active, let tab = Background.tab, let jpeg = await BrowserBridge.shared.taskVisionScreenshot(of: tab) {
                image = jpeg.base64EncodedString()
                if let bitmap = NSBitmapImageRep(data: jpeg), let page = obs.page, page.tabId == tab.id, page.connection == tab.connection,
                   let observed = Self.browserScreenshotObservation(page) {
                    browserScreenshot = .init(observation: observed, image: CGSize(width: bitmap.pixelsWide, height: bitmap.pixelsHigh))
                }
            } else if wantsLook, !Background.active || (NativeBackgroundCapability.enabled && Background.nativeWindowID != nil && obs.page == nil), let shotApp = obs.app {
                coordinateCapture = await BrowserBridge.shared.captureWithoutAnnotations(obs.page) {
                    await Screenshot.capture(app: shotApp, window: obs.nativeWindow, elements: obs.elements, circled: circled)
                }
                image = coordinateCapture?.base64
                if let notice = coordinateCapture?.notice { message += "\nScreenshot note: " + notice }
                if image == nil {
                    if let error = Screenshot.lastError { message += "\nScreenshot unavailable: " + error.hint }
                    else if let blank = Screenshot.lastBlank { message += "\n" + blank.hint }
                }
            }
            if wantsLook && image == nil { message += "\nVisual input unavailable for this observation. Do not infer pixels or use screenshot coordinates; use semantic targets or request a fresh look." }
            if image != nil { message += "\nVisual input: " + session.visionDelivery.rawValue + (assetInput == nil ? ". Screenshot coordinates are encoded image pixels." : ". The attachment is an image asset; never use its pixels as screen coordinates.") }
            wantsLook = false
            // An unchanged screen is one line, not the whole list again (less to read, faster replies).
            let full = obs.text
            let screenUnchanged = full == lastScreen
            var screen = "Screen: unchanged since your last look."
            if !screenUnchanged || image != nil {
                // The whole list when the model may not have the last one in mind: the first turn, a screenshot (its
                // boxes carry e-ids), the turn after one, a failed step, another app or window, the fast helper's
                // turns, and every 6th turn; otherwise only what changed since.
                let fresh = turn == 0 || image != nil || lookedLastTurn || failures > 0 || turn - lastFullTurn >= 6
                    || !fast.leadHasContinuity
                screen = fresh ? full : Self.screenText(obs, since: shown) ?? full
                if screen == full { lastFullTurn = turn } else { log("  screen: changes only (\(screen.count) of \(full.count) chars)") }
            }
            // An empty element list says "ask to look", but this turn already carries the screenshot: point at it
            // instead, or the model may spend a turn asking for the look it has (7-10 s on agy) or stall on the two.
            if image != nil { screen = screen.replacingOccurrences(of: "(none readable — ask to look)", with: "(none readable: use the screenshot)") }
            lastScreen = full
            shown = obs
            lookedLastTurn = image != nil
            if image != nil, assetInput == nil { recordVisual(page: obs.page, window: obs.nativeWindow) }
            // Anything the user added mid-task comes first: it can change the plan.
            if !addedNotes.isEmpty {
                reconcileVerification = false
                requestedResult = nil
                message = "The user added while you were working (take it into account; it may change the plan):\n"
                    + addedNotes.map { "- \($0)" }.joined(separator: "\n") + "\n\n" + message
                addedNotes = []
            }
            // The closing line keeps replies to the bare JSON: without it half of them open with a tool-call tag first
            // (still parsed, but slower and wasted output).
            let turnText = message + checklistContext + "\n\n" + screen + (image != nil && assetInput == nil ? "\n(Screenshot attached: red boxes are tagged with the same e<N> ids.\(circled != nil ? " The yellow loop is what the user circled." : ""))" : "")
                + "\n\nReply with the JSON object only, starting with {"

            guard !Task.isCancelled, isRunning else { return }
            phase = .thinking
            WorkingBadge.shared.update(status: "Planning the next step")
            await BrowserBridge.shared.updateActivityStatus("planning")
            buddy.mood = .thinking
            let t0 = Date()
            var context = ActionContext(app: obs.app, elements: obs.elements, fingerprint: obs.fingerprint,
                                        page: obs.page, webArea: obs.webArea)
            context.seen = obs.page
            context.identity = obs.app.flatMap(AXEngine.identity(of:))
            context.nativeWindow = obs.nativeWindow
            context.coordinateCapture = coordinateCapture
            // The reply streams in: its first action starts as soon as it's written, while the model writes the rest
            // (a batch's first step no longer waits for the whole reply). EARLY_START=off turns it off.
            let (partials, sink) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let sent = message, failed = failures, shot = image
            let stream: @Sendable (String) -> Void = { text in _ = sink.yield(text) }
            let partial = Self.earlyStartOn && !reconcileVerification ? stream : nil
            let measuredRunID = runID
            let replying = Task { @MainActor () throws -> String in
                let modelStart = ProcessInfo.processInfo.systemUptime
                defer {
                    if self.runID == measuredRunID { self.modelSeconds += ProcessInfo.processInfo.systemUptime - modelStart }
                    sink.finish()
                }
                if chat != nil || self.usedConnectionContext {
                    fast.close()
                    return try await session.send(turnText, image: shot, partial: partial)
                }
                return try await fast.reply(to: turnText, message: sent, image: shot, failures: failed, lead: session, partial: partial)
            }
            var early: (action: [String: Any], result: ActionResult, target: WorkflowStep.Target?)?
            for await text in partials {
                if firstTokenMilliseconds == nil { firstTokenMilliseconds = Date().timeIntervalSince(t0) * 1_000 }
                guard let first = Brain.firstAction(inPartial: text) else { continue }
                if Self.startsEarly(first), Self.canonical(first) != lastFirst, addedNotes.isEmpty, !Task.isCancelled {
                    phase = .acting
                    buddy.mood = .acting
                    log("  early start: \(FastLane.brief(first)) (while the model writes the rest; committed prefix, read-only class)")
                    lastTarget = nil
                    let result = await perform(first, context: &context)
                    context.actionsSinceSnapshot += 1
                    if result.outcome.status == .unverified { unverifiedCount += 1 }
                    early = (first, result, lastTarget)
                }
                break
            }
            let reply: String
            do { reply = try await withTaskCancellationHandler { try await replying.value } onCancel: { replying.cancel() } } catch {
                if Task.isCancelled { return }
                if let providerError = error as? AgySession.BrainError {
                    let recoverable: Bool
                    let restart: Bool
                    switch providerError {
                    case .observation: recoverable = true; restart = false
                    case .timeout: recoverable = true; restart = true
                    default: recoverable = false; restart = false
                    }
                    if recoverable, !restart || chat == nil, ObservationRecoveryPolicy.canRetry(attempts: observationRecoveries) {
                        observationRecoveries += 1
                        if restart {
                            session.close()
                            do { session = try Brain.session(model: modelOverride, provider: providerOverride) }
                            catch { return finish(ok: false, error.localizedDescription) }
                            self.session = session
                        }
                        wantsLook = true
                        lastScreen = ""
                        visualRunID = nil
                        message = intro(request) + "\nObservation recovery: " + error.localizedDescription
                            + "\nThe rejected reply's actions were not executed. Reinspect fresh state; never replay a prior mutation."
                            + "\nRecent executed steps:\n" + steps.suffix(12).map(\.text).joined(separator: "\n")
                            + (pendingVerification.map { "\nPending input must be verified before further mutation: " + $0.kind } ?? "")
                            + (early.map { "\nA read-only early step already ran: " + $0.result.summary } ?? "")
                        continue
                    }
                }
                return finish(ok: false, error.localizedDescription)
            }
            if Task.isCancelled { return }
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            let connectionReply = usedConnectionContext || reply.range(of: #""do"\s*:\s*"connection"#, options: .regularExpression) != nil
            if connectionReply {
                log("turn \(turn) · \(ms) ms · \(fast.tag)(connection data omitted)")
            } else {
                log("turn \(turn) · \(ms) ms · \(fast.tag)\(reply.prefix(300))")
                Replay.Recorder.shared.turn(reply: reply, ms: ms)
            }
            turnCount += 1
            if fast.tag.hasPrefix("fast") { fastTurnCount += 1 }
            if image != nil { lookCount += 1 }

            guard let json = Brain.json(from: reply) else {
                message = "Your last reply wasn't a JSON object. Reply with JSON only."
                    + (early.map { "\n(Its first step already ran: \(FastLane.brief($0.action)) → \($0.result.summary))" } ?? "")
                continue
            }
            context.browserScreenshot = browserScreenshot
            let say = (json["say"] as? String) ?? ""
            // A bare action ({"do":"ask",…}) instead of the wrapper is still a clear intent.
            var actions = (json["actions"] as? [[String: Any]]) ?? (json["do"] is String ? [json] : [])
            let isDone = json["done"] as? Bool == true
            if reconcileVerification {
                reconcileVerification = false
                if addedNotes.isEmpty && (!actions.isEmpty || !isDone || say.isEmpty) {
                    finish(ok: false, "A check succeeded, but the final result still needs review. No further action was taken.")
                    return
                }
            }
            // The model saw the last failure and chose to do nothing (usually to finish): that's its answer to it,
            // so it no longer blocks finishing. Without this a failed step before a plain "done" loops to the step cap.
            if actions.isEmpty { failures = 0 }
            if !say.isEmpty, !isDone {
                narration = say
                TaskStore.shared.update(taskRecordID, stage: journalText(say), completedSteps: steps.filter { $0.state == .ok }.count)
            }

            // A loop is the same actions three times with nothing changing (scrolling on through a page isn't one);
            // turns with no actions (thinking, finishing) never are. The first time, the actions aren't run again:
            // the model is told to change method, with a screenshot. Only the same loop after that stops the run.
            // The same step while the screen keeps changing is progress (Next through a wizard, pages of results):
            // only a long run of it (12) counts, and the step cap bounds the rest.
            let signature = actions.map { "\($0)" }.joined()
            let same = !actions.isEmpty && signature == lastSignature
            sameRuns = same ? sameRuns + 1 : 0
            let stalled = RunLoopProgress.stalled(screenUnchanged: screenUnchanged, failures: failures, scrollAdvanced: scrollAdvanced)
            repeats = same && stalled ? repeats + 1 : 0
            lastSignature = signature
            if !actions.isEmpty, escalated.contains(signature) && repeats >= 1 || ((repeats >= 2 || sameRuns >= 12) && escalated.count >= 2) {
                return finish(ok: false, "I kept trying the same thing, so I stopped")
            }
            if repeats >= 2 || sameRuns >= 12 {
                let why = repeats >= 2 ? "3× with nothing changing" : "\(sameRuns + 1)×"
                escalated.insert(signature)
                repeats = 0; sameRuns = 0
                wantsLook = true
                log("  loop: same actions \(why) — asking for another method")
                steps.append(Step(text: "Same step repeated — trying another way", state: .info))
                message = "Your last reply repeated the same actions again (\(actions.map(FastLane.brief).joined(separator: ", "))) "
                    + "and they aren't getting anywhere, so they were NOT run again. That approach failed: don't send it again. "
                    + "Use a different supported method within the current execution mode. Never bypass a background-mode refusal or use the user's foreground window. Options in foreground mode include the keyboard (tab/shift+tab to reach the control, space or return to press it, "
                    + "arrows in lists, esc to close a popup), then the other id for it (its e-id from Accessibility instead of the w-id, or "
                    + "the reverse), then click by x/y on this turn's screenshot. If the goal can't be reached, finish with done:true and say what's blocking."
                    + (early.map { " (Only its first step had already started: \(FastLane.brief($0.action)) → \($0.result.summary))" } ?? "")
                continue
            }

            if !actions.isEmpty {
                phase = .acting
                buddy.mood = .acting
            }
            var results: [String] = []
            // Part of the batch didn't run because the page changed under it (not a failure, but not finished either).
            var cutShort = false
            // The action started early is this batch's first step; if the final reply doesn't start with it after all,
            // the model still hears that it ran.
            let earlyIsFirst = early.map { e in actions.first.map { Self.canonical($0) == Self.canonical(e.action) } ?? false } ?? false
            // A question for details doesn't hold up the independent steps after it in the same batch (filling other
            // fields, reading, opening pages); anything that clicks, presses, submits or sends still waits for the answer.
            if !earlyIsFirst, qa == nil, actions.count > 1, actions.contains(where: { ($0["do"] as? String)?.lowercased() == "ask" }) {
                let reordered = AskBatching.reorder(actions, isConfirmation: Self.isConfirmation, commits: Self.mayDependOnAnswer)
                if reordered.map(Self.canonical) != actions.map(Self.canonical) {
                    log("  running the steps that don't need the answer before asking")
                    actions = reordered
                }
            }
            if let e = early, !earlyIsFirst {
                results.append("(already done while you were writing: \(FastLane.brief(e.action)) → \(e.result.summary))")
                if !e.result.ok { failures += 1 }
            }
            lastFirst = actions.first.map(Self.canonical) ?? ""
            var confirmedFinalCheck = false
            for (i, action) in actions.enumerated() {
                guard !Task.isCancelled else { return }
                // The user added something mid-batch: the rest of this plan may be outdated, re-plan first.
                if !addedNotes.isEmpty {
                    results.append("(stopped before step \(i + 1): the user added something — see above)")
                    break
                }
                lastTarget = nil
                var action = action
                let kind = (action["do"] as? String ?? "").lowercased()
                // A consequential input whose effect isn't confirmed holds the barrier: checks (verify, read, wait) in
                // the same batch still run, further input waits for the next turn (not a failure).
                if i > 0, let held = pendingVerification, !runDry, !ActionContract.mayInspectWhilePending(action) {
                    results.append("(steps \(i + 1)+ were not sent: the earlier \(held.kind) needs its outcome verified first)")
                    cutShort = true
                    break
                }
                if turn == 0, kind == "wait", !runDry, pendingVerification == nil,
                   ActionContract.needsTriggerObservation(request: request, actions: Array(actions.prefix(i + 1))) {
                    results.append("Paused before waiting. This batch opened the page but sent no page input. " +
                        "Inspect the fresh page below. Check whether the requested interaction still needs to happen before waiting. " +
                        "Do not reopen the page or repeat an input that may already have been delivered.")
                    cutShort = true
                    break
                }
                // click/type/open_* already wait for the screen to settle; a wait stacked on top is mostly dead time.
                if kind == "wait", i > 0,
                   ["click", "type", "open_url", "open_app", "key"].contains(actions[i - 1]["do"] as? String ?? ""),
                   (action["ms"] as? Int ?? 600) > 1000 {
                    action["ms"] = 1000
                }
                // The ids the model gave point into the page list it was shown; if the page was listed again since
                // (a field appeared or went away), use the same element's id in the current list — never a neighbour's.
                if Self.isWebRef(action["id"]), let seen = context.seen, let now = context.page {
                    guard let n = Self.webIndex(action["id"]), let id = Self.rematch(n, from: seen, to: now) else {
                        let was = Self.webIndex(action["id"]).flatMap { n in seen.elements.first { $0.index == n } }
                        results.append("\(i + 1). (not done: the page changed after the steps above, and \(action["id"] ?? "?")"
                                       + "\(was.map { " (\($0.role) \($0.text.prefix(40).debugDescription))" } ?? "") isn't there anymore; "
                                       + "the rest of this batch was skipped — the fresh page is below)")
                        cutShort = true
                        break
                    }
                    if id != n {
                        log("    w\(n) is now w\(id) (the page re-listed)")
                        action["id"] = "w\(id)"
                    }
                }
                let clickPage = kind == "click" && requestedResult != nil ? context.page : nil
                let result: ActionResult
                if i == 0, earlyIsFirst, let e = early {
                    result = e.result
                    lastTarget = e.target   // so the step is recorded with the element it acted on
                } else {
                    result = await perform(action, context: &context, modelProposed: true)
                    context.actionsSinceSnapshot += 1
                    if result.outcome.status == .unverified { unverifiedCount += 1 }
                }
                if kind == "click" {
                    attemptedClick = true
                    if let page = clickPage, let id = page.tabId, result.ok, result.outcome.delivery != .notAttempted {
                        resultTab = .init(id: id, url: page.url, connection: page.connection)
                        // A short model-generated wait may expire before an asynchronous result.
                        // Never extend a deadline specified by the user.
                        let timed = request.range(of: #"(?i)\b(?:timeout|deadline|within|up to)\b|\d+\s*(?:s|sec(?:onds?)?|min(?:utes?)?)\b"#, options: .regularExpression) != nil
                        resultDeadline = Date().addingTimeInterval(timed ? 0 : 30)
                    }
                }
                if kind == "verify", i == actions.count - 1, result.outcome.isConfirmed, !runDry {
                    confirmedFinalCheck = true
                }
                if result.ok, !runDry { record(action) }
                // Opening something was only a step if more work followed in it (see `keepsFrontApp`).
                if result.ok, ["click", "type", "key", "choose", "upload", "scroll", "applescript", "fill", "autofill"].contains((action["do"] as? String ?? "").lowercased()) {
                    openedLast = false
                }
                if case .look = result.effect { wantsLook = true }
                if case .scrollAdvanced = result.effect { lastTurnScrollAdvanced = true }
                results.append("\(i + 1). \(result.summary)")
                if !result.ok { failures += 1; break }
                failures = 0
                // A click or key that brought another app forward (a link opening the browser, a share sheet): the rest
                // of the batch was planned for the old screen, so stop here; the next turn looks at the new app.
                // (In a background run what's in front is the user's doing, never a handoff.)
                if ["click", "key", "type"].contains(kind), !runDry, !Background.active, i + 1 < actions.count, let current = context.app,
                   let other = AXEngine.handoff(from: current), other.bundleIdentifier != Bundle.main.bundleIdentifier {
                    log("    \(other.cleanName ?? "another app") came to the front")
                    results.append("(\(other.cleanName ?? "another app") came to the front, so the rest of this batch was skipped — its screen is below)")
                    context.app = other
                    cutShort = true
                    break
                }
                // Forms re-render as they're filled (LinkedIn adds and drops fields): before the next step by w-id, list
                // the page again so it lands on the element the model meant, not whatever now sits at that index.
                // A click whose receipt shows no element added/removed and no navigation leaves the listing valid.
                if ["type", "choose", "click", "upload", "autofill"].contains(kind), context.page != nil, !runDry,
                   actions[(i + 1)...].contains(where: { Self.isWebRef($0["id"]) }),
                   !(kind == "click" && lastReceipt?.keepsListing == true) {
                    await relist(&context)
                }
            }
            if !isRunning { return }
            app = context.app
            let workerUpdates = pool.drainResults()
            if !workerUpdates.isEmpty {
                results.append(workerUpdates)
                steps.append(Step(text: workerUpdates, state: .info))
            }
            // Never declare success while assigned work is still outstanding. Await completions without burning
            // model turns, then let the lead reconcile the results rather than returning a pre-written answer.
            if isDone, failures == 0, pool.hasPending {
                phase = .thinking
                narration = "Waiting for \(pool.pendingCount) delegated task(s)"
                lastProgress = Date()
                let heartbeat = Task { @MainActor [weak self] in
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .seconds(10)) } catch { return }
                        self?.lastProgress = Date()
                    }
                }
                let collected = await pool.collect(wait: true, timeout: 300)
                heartbeat.cancel()
                guard !Task.isCancelled else { return }
                steps.append(Step(text: "Delegated work:\n" + collected, state: .info))
                message = "Results:\n" + results.joined(separator: "\n") + "\nDelegated worker results:\n" + collected
                    + "\nReview these results before finishing. If jobs remain, collect with wait:true; don't duplicate their work."
                continue
            }
            if isDone, failures == 0, !workerUpdates.isEmpty || actions.contains(where: { ($0["do"] as? String) == "collect" }) {
                message = "Results:\n" + results.joined(separator: "\n")
                    + "\nReview the collected worker evidence and produce the combined answer before finishing."
                continue
            }
            if isDone, actions.isEmpty, Background.active, !runDry, parallelBrowserTasks == nil,
               Background.tab == nil, pendingVerification == nil, !taskSurfaceReached, deliveredMutations == 0,
               InabilityFinishPolicy.requestsNavigation(request) {
                if turn == 0, early == nil, surfaceFailures == 0, InabilityFinishPolicy.reportsMissingTab(say) {
                    promptedFirstNavigation = true
                    message = "No page action has run. A new task starts without a tab. If authorized, use open_url with the requested URL to create your own task tab, then inspect it. Respect all approval and refusal rules. If blocked, report the reason."
                    continue
                }
                if promptedFirstNavigation || InabilityFinishPolicy.reportsMissingTab(say) {
                    finish(ok: false, "The requested page was not reached. " + say)
                    return
                }
            }
            if isDone, actions.isEmpty, pendingVerification == nil, let page = context.page,
               TaskCompletionPolicy.shouldSearchBelow(say, hasMoreBelow: page.scrollMax > page.scrollY + 2 || page.below > 0,
                                                     alreadyPrompted: promptedTargetSearch) {
                promptedTargetSearch = true
                message = "The target may be below the current viewport. Scroll down one page in the same owned tab, then inspect the fresh controls. "
                    + "Use the requested label and scope. Do not substitute a similar control. If the target is still unavailable, report the blocker."
                continue
            }
            if isDone, failures == 0, !cutShort, addedNotes.isEmpty, pendingVerification == nil,
               requestedResult != nil, !attemptedClick, !promptedClick, deliveredMutations == 0,
               context.page != nil, actions.isEmpty,
               say.range(of: #"(?i)^(?:I )?(?:couldn['’]t|could not|failed to) click\b"#, options: .regularExpression) != nil {
                promptedClick = true
                message = "No click was attempted. Check the current controls once. Only act if the requested control is visible, safe, and authorized. If it is blocked, explain why. Never repeat input."
                continue
            }
            if isDone, failures == 0, !cutShort, addedNotes.isEmpty, pendingVerification == nil,
               !reconciledResult, let expected = requestedResult, let target = resultTab, let page = context.page,
               target.id == page.tabId, target.connection == page.connection,
               TaskCompletionPolicy.staleVerificationSummary(say, confirmed: true) || say.range(of: #"(?i)\b(?:(?:did not|didn['’]t|hasn['’]t|has not|never) (?:appear|show|finish|complete)|(?:was|is) not (?:confirmed|verified|visible))\b"#, options: .regularExpression) != nil {
                let currentID = runID
                let found = await confirmedResult(expected, on: page, until: resultDeadline)
                guard isRunning, !Task.isCancelled, currentID == runID else { return }
                if !addedNotes.isEmpty { continue }
                guard found else { finish(ok: false, say); return }
                results.append("Confirmed on the task page: " + expected)
                reconciledResult = true
                reconcileVerification = true
            }
            if reconcileVerification || (isDone && failures == 0 && !cutShort && addedNotes.isEmpty && pendingVerification == nil &&
               TaskCompletionPolicy.staleVerificationSummary(say, confirmed: confirmedFinalCheck)) {
                reconcileVerification = true
                message = "Results:\n" + results.joined(separator: "\n")
                    + "\nA check succeeded after you wrote the answer. Reconcile it with the original request. Report only proven outcomes and any remaining blocker. Return done:true with a final say and an empty actions array. Do not repeat any input."
                continue
            }
            if isDone, actions.isEmpty, TaskCompletionPolicy.reportsFailure(say) {
                finish(ok: false, say.isEmpty ? "The last action failed; the task was not completed." : say)
                return
            }
            // A final reply may carry last actions; finish once they ran (unless one failed).
            if isDone, failures == 0, !addedNotes.isEmpty || cutShort {
                message = "Results:\n" + results.joined(separator: "\n")
                    + (cutShort ? "\n(You were about to finish, but not all of your last steps ran.)" : "\n(You were about to finish, but the user added something.)")
                continue
            }
            // A question answered with a status label ("Your roll number") instead of the answer: ask once for the answer.
            if isDone, failures == 0, !askedForAnswer, Self.isQuestion(request), Self.looksLikeLabel(say) {
                askedForAnswer = true
                message = (results.isEmpty ? "" : "Results:\n" + results.joined(separator: "\n") + "\n")
                    + "Your final say (\"\(say)\") is a label, not the answer. The user asked a question: finish again with done:true "
                    + "and a say that contains the answer itself, as a full sentence (e.g. \"Your roll number is 1601…\")."
                continue
            }
            // Screenshots taken for a write-up but never put in the doc are lost work: paste them before finishing.
            let unpasted = snaps.filter { !$0.pasted }.count
            if isDone, failures == 0, unpasted > 0, snapPushes < 2, TaskCompletionPolicy.requestsWriteUp(request) {
                snapPushes += 1
                let prefix = results.isEmpty ? "" : "Results:\n\(results.joined(separator: "\n"))\n"
                let verb = unpasted == 1 ? " is" : "s are"
                message = "\(prefix)You were about to finish, but \(unpasted) screenshot\(verb) not in the write-up doc yet. "
                    + "Go to the doc (open_app its browser, switch to its tab, or open_url https://docs.new if there is none), "
                    + "click at the end of the document body, key cmd+down, then paste_snaps; check with look that they went in. "
                    + "Then carry on with any steps of the task that remain; finish only when everything is done."
                continue
            }
            // The verdict reads the whole reply: a short say ("Step 6 captured") often comes with prose after the JSON
            // that says how much is left.
            // A step the user declined is resolved (skipped by the user), not remaining work: report, don't push on.
            if isDone, failures == 0, pushedOn < 3, declined.isEmpty, Self.saysUnfinished(say) || Self.saysUnfinished(String(reply.suffix(1500))) {
                pushedOn += 1
                log("  not done yet: “\(say.prefix(80))” — carrying on")
                message = (results.isEmpty ? "" : "Results:\n" + results.joined(separator: "\n") + "\n")
                    + "You were about to finish, but your own summary says work remains (\"\(say.prefix(200))\"). The user wants the "
                    + "whole task done without having to say continue: do the remaining steps now. Finish only when everything is "
                    + "done, or when something truly needs the user (say exactly what)."
                continue
            }
            if isDone, failures == 0, let pendingVerification {
                if pendingVerification.kind == "connection_call" {
                    unconfirmedItems.append("the connection request")
                    finish(ok: false, "The connection request may have taken effect. Check the original service before retrying.")
                    return
                }
                switch CompletionGate.decide(missingEvidence: true, reminders: completionBlocks) {
                case .remind:
                    completionBlocks += 1
                    message = (results.isEmpty ? "" : "Results:\n" + results.joined(separator: "\n") + "\n")
                        + "The \(pendingVerification.kind) was delivered but its outcome is not confirmed. Do not repeat it. Check it once: "
                        + "send {\"do\":\"verify\",\"text\":\"<confirmation now visible>\"} (or url, id+value, saved path) together with done:true in the same reply. "
                        + "If it can't be checked, just finish with done:true and say plainly what you couldn't confirm; do not ask the user whether it happened."
                    continue
                default:
                    let target = pendingVerification.webTarget?.text ?? pendingVerification.nativeTarget?.label ?? ""
                    await finishUnconfirmed(kind: "the " + pendingVerification.kind + (target.isEmpty ? "" : " on " + String(target.prefix(60)).debugDescription),
                                            say: say, app: app, consequential: pendingVerification.consequential); return
                }
            }
            if isDone, !runDry, deliveredImageOutputs < requiredImageOutputs {
                imageCompletionBlocks += 1
                if imageCompletionBlocks >= 3 {
                    finish(ok: false, "Delivered \(deliveredImageOutputs) of \(requiredImageOutputs) requested images. " + say); return
                }
                message = "The user requested actual image delivery. Only \(deliveredImageOutputs)/\(requiredImageOutputs) images have acknowledged Telegram delivery. Use images to discover real sources, then image with index and send:true. Descriptions and URLs do not fulfill this request. If delivery is blocked, report that failure honestly."
                continue
            }
            // A formatting toggle whose text never read back formatted is not done, whatever else was verified since.
            if isDone, failures == 0, !runDry, let style = unconfirmedFormatting.first {
                switch CompletionGate.decide(missingEvidence: true, reminders: completionBlocks) {
                case .remind:
                    completionBlocks += 1
                    message = (results.isEmpty ? "" : "Results:\n" + results.joined(separator: "\n") + "\n")
                        + "The \(style.rawValue) formatting is not confirmed: the text itself doesn't read \(style.rawValue). The toolbar state is not evidence. "
                        + "If you can, apply it once with {\"do\":\"set_state\",\"id\":\"<toggle>\",\"state\":\"on\",\"text\":\"<exact text>\"}; otherwise finish with done:true and say plainly that the formatting couldn't be confirmed."
                    continue
                default:
                    await finishUnconfirmed(kind: "the \(style.rawValue) formatting", say: say, app: app); return
                }
            }
            if isDone, failures == 0, !runDry, completionEvidence.needsVerification {
                switch CompletionGate.decide(missingEvidence: true, reminders: completionBlocks) {
                case .remind:
                    completionBlocks += 1
                    message = (results.isEmpty ? "" : "Results:\n" + results.joined(separator: "\n") + "\n")
                        + "The last submit, script or saved artifact has no confirmed result yet. Check the user's actual objective once with a verify action "
                        + "(expected visible text, exact URL, field id+value, or saved-file path with contains), sent together with done:true in the same reply. "
                        + "Do not repeat an input to obtain evidence. If it can't be checked, finish with done:true and say what you couldn't confirm."
                    continue
                default:
                    await finishUnconfirmed(kind: "the final result", say: say, app: app); return
                }
            }
            if isDone, failures == 0, !runDry, !answeredQuestions.isEmpty { resolveAnsweredOutcomes() }
            if isDone, failures == 0, !runDry, !declined.isEmpty { resolveDeclinedOutcomes() }
            if isDone, failures == 0, !runDry, !openChecklist.isEmpty, declined.isEmpty, planDecision != .stopped {
                completionBlocks += 1
                if VisualEvidencePolicy.exhaustedCompletionAttempts(completionBlocks) {
                    finish(ok: false, "The requested outcomes are not all verified."); return
                }
                message = "Do not finish while checklist outcomes remain open. Complete each requested outcome and verify it with its step id. "
                    + "Do not repeat uncertain input or substitute an unrelated check." + checklistContext
                continue
            }
            if isDone, failures == 0, !requiredActionFailures.isEmpty, completionBlocks == 0 {
                completionBlocks += 1
                message = "Required actions failed: " + requiredActionFailures.kinds.joined(separator: ", ")
                    + ". Finish the requested changes or explain what remains. Unrelated observations do not resolve failed work."
                continue
            }
            if isDone, failures == 0 {
                let finishingRunID = runID
                var finalAnswer = say.isEmpty ? "Done" : say
                if let expected = requestedResult {
                    guard let target = resultTab, let page = context.page,
                          page.tabId == target.id, page.connection == target.connection else {
                        finish(ok: false, "The requested click and result could not be verified in the same tab. " + say)
                        return
                    }
                    let found = await confirmedResult(expected, on: page, until: resultDeadline)
                    guard isRunning, !Task.isCancelled, runID == finishingRunID else { return }
                    if !addedNotes.isEmpty { continue }
                    guard found else {
                        finish(ok: false, "The task tab did not confirm “\(expected)”. Check the page before repeating the action.")
                        return
                    }
                    if !say.contains(expected) { finalAnswer += "\nVerified on the page: " + expected }
                }
                finish(ok: true, finalAnswer)
                guard runID == finishingRunID, phase == .done else { return }
                if !runDry, !isTest, commandHistoryEligible {
                    // Credit the remembered facts this run put to work, so they rank higher next time.
                    let output = (steps.map(\.text) + trace.compactMap(\.text) + [say]).joined(separator: "\n")
                    Memory.noteUsed(Memory.used(among: shownFacts, output: output, apps: visitedApps, hosts: visitedHosts))
                }
                if !runDry, commandHistoryEligible { await learn(from: session) }
                return
            }
            if actions.isEmpty { results.append("(no actions taken)") }
            message = "Results:\n" + results.joined(separator: "\n")
        }
        finish(ok: false, "Ran out of steps, so I stopped. Last done: \(steps.last?.text ?? "nothing"). Check the screen before retrying.")
    }

    /// Questions already checked against memory before asking (each once, so a real ask then goes through).
    private var memoryCheckedAsks: Set<String> = []
    /// The last turn's first action (canonical JSON): the same one again isn't started early, since a repeat may be
    /// a loop the turn's checks stop.
    private var lastFirst = ""

    /// Streamed replies start their first action before the model has finished writing (EARLY_START=off stops it).
    static var earlyStartOn: Bool { !["off", "0", "no", "false"].contains((Config.value("EARLY_START") ?? "on").lowercased()) }

    /// Steps worth starting while the model is still writing: ones that act on the screen, not questions, waits,
    /// looks or anything sent outside the screen (email, shell, scripts, schedules).
    /// Only actions without lasting consequence may start from a reply prefix: the final reply can still change the plan
    /// (a different target, an invalid envelope) and an input already delivered cannot be retracted. Clicks, typing,
    /// keys, choices, uploads and autofill wait for the complete, validated reply.
    nonisolated static func startsEarly(_ action: [String: Any]) -> Bool {
        ["scroll", "read", "review"].contains((action["do"] as? String ?? "").lowercased())
            && ActionContract.validate(action) == nil
    }

    nonisolated static func canonical(_ action: [String: Any]) -> String {
        (try? JSONSerialization.data(withJSONObject: BrowserNavigation.normalizedAction(action), options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? "\(action)"
    }

    /// Memory facts this run was shown (up front, as notes for a site or app, or recalled): the ones the run then used
    /// rank higher next time.
    private var shownFacts: Set<String> = []
    /// The page labels memory was last matched against (so an unchanged page isn't matched again).
    private var lastPageMemory = ""
    /// Form fields seen this run (by site and field: question, first and latest value), and the values the agent itself
    /// entered, so that afterwards the answers the user typed in by hand can be kept (see `learnFromForms`).
    private var formSeen: [String: FormField] = [:]
    private var agentEntered: Set<String> = []
    private struct FormField { let question: String; let first: String; var last: String }
    /// Sites and apps this run worked in (for crediting scoped notes, and telling learning where it was).
    private var visitedHosts: Set<String> = [], visitedApps: Set<String> = []
    /// Times this run was told to carry on after finishing with work left (see `saysUnfinished`).
    private var pushedOn = 0
    /// Times this run was sent back to paste screenshots it took before finishing.
    private var snapPushes = 0
    /// Questions the profile already answered this run (the next time the model asks one, it's asked for real).
    private var profileOffered: Set<String> = []
    /// This run's numbers for runs.jsonl: model turns, turns the fast helper took, screenshots sent.
    private var turnCount = 0, fastTurnCount = 0, lookCount = 0
    /// Benchmark counters: action results left UNVERIFIED, and questions put to the user.
    private var unverifiedCount = 0, askCount = 0
    private var modelSeconds = 0.0
    private var phaseMilliseconds: [String: Double] = [:]
    private var firstTokenMilliseconds: Double?
    private func recordPhase(_ name: String, since start: TimeInterval) {
        phaseMilliseconds[name, default: 0] += (ProcessInfo.processInfo.systemUptime - start) * 1_000
    }

    /// One JSON line per run in ~/Library/Logs/Clinqy/runs.jsonl (`clinqy stats` sums them up).
    private func recordStats(ok: Bool, answer: String) {
        let task = TaskStore.shared.record(taskRecordID)
        let reason: String
        if finishStatus == Self.unconfirmedStatus { reason = "unconfirmed_effect" }
        else if ok { reason = "completed" }
        else if answer == "Stopped" { reason = "stopped" }
        else if task?.pendingAction != nil || task?.unverifiedAction != nil { reason = "unresolved_input" }
        else if !requiredActionFailures.isEmpty { reason = "required_action_failed" }
        else if !openChecklist.isEmpty || task?.openRequirements.contains(where: { $0.kind == .deliverable }) == true { reason = "required_outcome_open" }
        else if answer.hasPrefix("Ran out of steps") { reason = "turn_limit" }
        else if answer.hasPrefix("I got stuck on") { reason = "watchdog" }
        else if answer.hasPrefix("Completion could not be saved") { reason = "storage_failure" }
        else { reason = "failed" }
        let verifiedChecklist = ok && !runDry && outcomeChecklist.contains(where: \.complete)
            && openChecklist.isEmpty && task?.openRequirements.isEmpty != false
        let evidence = !ok ? "incomplete" : runDry ? "dry_run" : verifiedChecklist ? "verified_checklist"
            : completionEvidence.hasVerification ? "checked" : "no_explicit_check"
        var row: [String: Any] = [
            "date": ISO8601DateFormatter().string(from: started), "request": String(journalText(request).prefix(160)), "ok": ok,
            "schema_version": 2, "run_id": runID, "mode": runDry ? "dry_run" : runBackground ? "background" : "foreground",
            "terminal_reason": reason, "evidence": evidence, "version": Updater.current,
            "stopped": !ok && answer == "Stopped", "seconds": (Date().timeIntervalSince(started) * 10).rounded() / 10,
            "turns": turnCount, "fast_turns": fastTurnCount, "screenshots": lookCount,
            "unverified_results": unverifiedCount, "asks": askCount,
            "vision_policy": Config.value("VISION_POLICY") ?? "auto", "vision_delivery": session?.visionDelivery.rawValue ?? "unknown",
            "goal_verified": verifiedChecklist,
            "status": finishStatus ?? (ok ? "ok" : answer == "Stopped" ? "stopped" : "failed"),
            "steps": steps.count, "failed_steps": steps.filter { $0.state == .failed }.count, "app": targetApp?.cleanName ?? "",
        ]
        row["task_id"] = taskRecordID?.uuidString
        row["provider"] = session?.sessionProvider.rawValue
        row["model"] = session?.sessionModel.isEmpty == false ? session?.sessionModel : nil
        row["transport"] = session?.effectiveTransport
        row["model_seconds"] = modelSeconds
        row["phase_ms"] = phaseMilliseconds
        if let firstTokenMilliseconds { row["first_token_ms"] = firstTokenMilliseconds }
        guard let data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]),
              var line = String(data: data, encoding: .utf8) else { return }
        line += "\n"
        let url = Self.logURL.deletingLastPathComponent().appendingPathComponent("runs.jsonl")
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }
    /// What the user typed in answer to questions this run (their own words, unlike anything read on screen).
    private var userAnswers: [String] = []

    /// The application tracker in the result card (menu: Applications…).
    func showApplications() {
        let card = Applications.card
        result = card
        onResult()
    }
    private var reviewedForm = false

    /// Reads every answer on the page's form and shows it as a card: question → answer, empty required ones flagged.
    private func reviewForm(_ page: BrowserBridge.Page) async -> ActionResult {
        let line = begin("Review the form")
        guard let r = try? await BrowserBridge.shared.perform("review", on: page, timeout: 8),
              let items = r["items"] as? [[String: Any]], !items.isEmpty else { return end(line, fail("no form fields found on this page")) }
        reviewedForm = true
        let missing = r["missing"] as? [String] ?? []
        let cards = items.map { i -> ResultCard.Item in
            let q = i["q"] as? String ?? "?", a = i["answer"] as? String ?? ""
            let flag = a.isEmpty ? (i["required"] as? Bool == true ? "⚠️ required — empty" : "(empty)") : nil
            return ResultCard.Item(title: q, subtitle: a.isEmpty ? nil : a, detail: flag, link: nil)
        }
        let messages = r["messages"] as? [String] ?? []
        let note = (missing.isEmpty ? "All required questions are answered." : "⚠️ \(missing.count) required unanswered: " + missing.joined(separator: "; "))
            + (messages.isEmpty ? "" : "\nPage says: " + messages.joined(separator: " · "))
        let card = ResultCard(title: "Check before submitting: \(String((r["title"] as? String ?? "form").prefix(50)))", text: note, items: cards)
        runResult = card
        result = card
        onResult()
        let summary = items.map { "- \($0["q"] as? String ?? "?"): \(($0["answer"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "(empty)")" }.joined(separator: "\n")
        return end(line, .init(ok: true, summary: "review shown to the user. \(note)\n\(summary)"))
    }

    /// Fills every visible field, dropdown and radio group the job profile answers, in this one action (each still a
    /// real, checked type / choose / click), and tells the model what's left. Never submits anything.
    private func autofill(context: inout ActionContext) async -> ActionResult {
        guard let page = context.page else { return fail("autofill needs a web page") }
        let profile = Profile.current
        let plan = FormFill.plan(page) { Profile.answer(for: $0, in: profile) }
        log("  autofill: \(plan.steps.count) to fill, \(plan.open.count) open")
        var filled: [String] = [], failed: [String] = []
        for step in plan.steps {
            guard !Task.isCancelled, addedNotes.isEmpty else { break }
            var action = step.action
            // Forms re-render as they're filled: aim at the same field in the latest listing.
            if let n = Self.webIndex(action["id"]), let now = context.page {
                guard let id = Self.rematch(n, from: page, to: now) else { failed.append("\(step.question) (the field went away)"); continue }
                action["id"] = "w\(id)"
            }
            lastTarget = nil
            let r = await perform(action, context: &context)
            if r.ok {
                filled.append("\(step.question) → \(step.answer.prefix(60))")
                if !runDry { record(action) }
            } else {
                failed.append("\(step.question): \(r.summary.replacingOccurrences(of: "FAILED: ", with: "").prefix(120))")
            }
            if context.page != nil, !runDry { await relist(&context) }
            if pendingVerification != nil { break }
        }
        var summary = filled.isEmpty ? "nothing on screen that the profile answers" : "filled \(filled.count) from the profile:\n"
            + filled.map { "- \($0)" }.joined(separator: "\n")
        if !failed.isEmpty { summary += "\ncouldn't fill (do these yourself):\n" + failed.map { "- \($0)" }.joined(separator: "\n") }
        if !plan.open.isEmpty {
            summary += "\nnot in the profile (fill from memory/resume, or ask the user once; remember_answer what they say):\n"
                + plan.open.map { "- \($0)" }.joined(separator: "\n")
        }
        if plan.uploads > 0 { summary += "\n\(plan.uploads) upload field\(plan.uploads == 1 ? "" : "s") here: upload the resume yourself." }
        if let now = context.page, now.below > 0 { summary += "\n\(now.below) more fields/buttons below: scroll, then autofill again." }
        // A partial fill is still progress; only "nothing done and something broke" is a failure.
        return filled.isEmpty && !failed.isEmpty ? fail(summary) : .init(ok: true, summary: summary)
    }

    /// Requests whose point is what ends up on screen ("open Spotify", "show me my calendar", "search …"): the app
    /// they end in stays in front instead of the user's previous one coming back.
    nonisolated static func keepsFrontApp(_ request: String) -> Bool {
        request.range(of: #"(?i)^\s*(please |can you |could you )?(open|launch|start|switch to|go to|take me to|show( me)?|play|search|find|look up|google|navigate|bring up|pull up)\b"#,
                      options: .regularExpression) != nil
    }

    /// A request that may lead to an application form (where the job-application profile applies).
    static func mayMeetForms(_ text: String) -> Bool {
        text.range(of: #"(?i)\b(appl(y|ication)|job|internship|intern|form|fill|resume|cv|role|position|opening|hiring|linkedin|naukri|greenhouse|lever|workday)"#,
                   options: .regularExpression) != nil
    }

    /// "Submit with your resume attached?", "Should I go ahead?": asks for a decision, not for details.
    nonisolated static func isConfirmation(_ text: String) -> Bool {
        // Only the question itself: "(I won't submit the form yet)" after it isn't what's being asked.
        let question = text.firstIndex(of: "?").map { String(text[...$0]) } ?? text
        // "What/Who should I put for …?" asks for a detail, not for a go-ahead.
        if question.range(of: #"(?i)\b(what|which|who|whom|where|when|how much|how many)\b.*\bshould i (put|enter|use|write|fill|type|say|give|choose|select|answer|add|list|mention)\b"#,
                          options: .regularExpression) != nil { return false }
        return question.range(of: #"(?i)\b(submit(?:ting)?|approv(?:e|al)|proceed|send it|should i|shall i|go ahead|ready to|confirm|okay to|ok to)\b"#, options: .regularExpression) != nil
    }

    /// The profile's answer to an ask that's a single form question it covers, as (question, answer).
    static func profileAnswer(for action: [String: Any]) -> (String, String)? {
        guard let q = action["question"] as? String, !isConfirmation(q), action["sensitive"] as? Bool != true,
              q.filter({ $0 == "?" }).count <= 1 else { return nil }
        // Only the question itself: a side remark after it ("…? I'll enter your name as …") isn't what's asked.
        let asked = q.firstIndex(of: "?").map { String(q[...$0]) } ?? q
        guard let a = Profile.answer(for: asked) else { return nil }
        // A multiple-choice question takes the profile's answer only when it is one of the choices.
        let options = (action["options"] as? [String] ?? []).map { $0.lowercased() }
        if !options.isEmpty, !options.contains(where: { $0.contains(a.lowercased()) || a.lowercased().contains($0) }) { return nil }
        return (q, a)
    }

    /// A question for the user's own details (name, email, phone, college…), which memory may already hold.
    nonisolated static func asksForPersonalDetails(_ question: String) -> Bool {
        // Confirmations ("Submit with your resume attached?") aren't requests for details.
        if isConfirmation(question) { return false }
        // "your (full) name", "your phone number": the detail right after "your" — not any "you … name" in a sentence
        // ("Which session did you attend? (I'll use the name …)" asks for a choice, not for a detail).
        return question.range(of: #"(?i)\byour\s+(\w+\s+){0,2}?(name|e-?mail|phone|mobile|number|college|university|cgpa|gpa|degree|graduat\w*|linkedin|github|portfolio|address|city|gender|birth|dob|age|skills?|stack|experience|resume|cv)\b"#,
                       options: .regularExpression) != nil
    }

    /// "What is…?", "tell me…", "who/where/when/which/how…" — requests that want information back.
    static func isQuestion(_ request: String) -> Bool {
        let r = request.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if r.hasSuffix("?") { return true }
        return r.range(of: #"^(so |and |ok |okay )?(what|what's|whats|who|who's|where|when|which|how|tell me|do you know|remind me)\b"#,
                       options: .regularExpression) != nil
    }

    /// A short title with nothing in it ("Your roll number", "Found it"): no digits, no verb like "is", few words.
    static func looksLikeLabel(_ say: String) -> Bool {
        let words = say.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty, words.count <= 5, !say.contains(where: \.isNumber), !say.contains("@") else { return words.isEmpty }
        let verbs: Set<String> = ["is", "are", "was", "were", "it's", "isn't", "can't", "don't", "no", "not", "yes", "has", "have"]
        return !words.contains { verbs.contains($0.lowercased().trimmingCharacters(in: .punctuationCharacters)) }
    }

    private func trackForm(_ page: BrowserBridge.Page, host: String) {
        // A form, not a chat or search box: a few fields on the page.
        let fields = page.elements.filter { $0.editable || $0.dropdown }
        guard fields.count >= 3 else { return }
        for el in fields {
            guard let q = (el.question ?? el.placeholder ?? (el.text.isEmpty ? nil : el.text))?
                    .trimmingCharacters(in: .whitespacesAndNewlines), q.count >= 3, q.count <= 200 else { continue }
            let key = host + "|" + (el.key.isEmpty ? q : el.key)
            let v = (el.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if formSeen[key] == nil { formSeen[key] = FormField(question: q, first: v, last: v) } else { formSeen[key]!.last = v }
        }
    }

    nonisolated static func squashValue(_ v: String) -> String { v.lowercased().filter { $0.isLetter || $0.isNumber } }

    /// Never kept from a form: secrets and codes, and free text that isn't an answer about the user.
    private static let notAnAnswer = #"(?i)\b(password|passcode|otp|one[- ]time|code|pin|cvv|cvc|card|expiry|captcha|ssn|aadhaar|pan|search|message|comment|chat|reply|compose|note|caption|tweet|post|subject|body|cover letter|description|why)\b"#

    /// Answers the user typed into a form by hand during the run (a field that changed, to a value the agent didn't
    /// enter): kept in the application profile like answers they give when asked, so the next form that asks gets
    /// them filled. Only short answers to plain questions, never secrets, and nothing already known.
    private func learnFromForms() {
        guard qa == nil, Self.mayMeetForms(request) || !formSeen.isEmpty else { return }
        let known = (Memory.facts + [Profile.promptBlock]).joined(separator: "\n").lowercased()
        var kept = 0
        for f in formSeen.values.sorted(by: { $0.question < $1.question }) where kept < 15 {
            let v = f.last
            guard !v.isEmpty, v != f.first, v.count <= 160, !v.hasPrefix("••"),
                  !agentEntered.contains(Self.squashValue(v)),
                  f.question.range(of: Self.notAnAnswer, options: .regularExpression) == nil,
                  v.range(of: #"(?i)^(select|choose|--|please select|pick)"#, options: .regularExpression) == nil,
                  Profile.answer(for: f.question) != v,
                  v.count < 4 || !known.contains(v.lowercased()) else { continue }
            guard Profile.remember(question: f.question, answer: v) else { log("🧠 couldn't save the form answer for “\(f.question.prefix(70))” (profile write failed)"); continue }
            kept += 1
            log("🧠 learned from the form: “\(f.question.prefix(70))” → \(v.prefix(60))")
        }
    }

    /// After a task, keep anything lasting it revealed about the user (people, preferences, usual apps and
    /// places) and know-how for the sites and apps it worked in, so next time is faster. The model sees only the
    /// facts closest to this task (not the whole memory) and answers with edits — add, update, remove — so memory
    /// stays one clean line per thing instead of piling up near-duplicates. Runs in the background once the user
    /// already has their answer.
    private func learn(from session: AgySession) async {
        guard !Task.isCancelled, !isTest else { return }
        learnFromForms()
        let about = ([request] + steps.suffix(25).map(\.text) + [answer]).joined(separator: "\n")
        let near = Memory.relevant(to: about, app: targetApp?.cleanName, limit: 30).facts
        let places = (visitedHosts.sorted() + visitedApps.sorted()).joined(separator: ", ")
        let prompt = """
        The task is finished. Update what you remember from what this task revealed. Worth keeping: lasting facts \
        about the user — people and where to reach them (which app/chat), preferences (seats, airlines, food, tone), \
        usual apps, home/work city, frequent places, accounts or usernames — and know-how for a site or app that \
        cost you steps here and would save them next time (where something lives, a trick that worked, the name an \
        app must be opened with). Never passwords, card numbers, OTPs, one-off details, job applications (the \
        application tracker holds those) or what merely happened to be on screen.
        Explicit user corrections override older inferred facts. Keep their scope: a change for this task is not \
        a permanent preference unless the user says so. Update the old fact rather than adding a contradiction.
        Places this task worked in: \(places.isEmpty ? "(none)" : places)
        Related things you already remember (numbered):
        \(near.isEmpty ? "(nothing yet)" : near.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n"))
        Reply with JSON only: {"ops":[…]}, each op one of
          {"add":"<short fact>","scope":"site:<host>" | "app:<App name>" | null}   something new; scope only for know-how that matters just there
          {"update":<n>,"to":"<fact n, corrected or with the new detail>"}         fact n changed or gained a detail
          {"remove":<n>,"why":"<what this task showed>"}                            fact n is no longer true
        {"ops":[]} if nothing is new.
        """
        guard let reply = try? await session.send(prompt), let json = Brain.json(from: reply) else { return }
        var ops = json["ops"] as? [[String: Any]] ?? []
        if let legacy = json["facts"] as? [String] { ops += legacy.map { ["add": $0] } }
        let line = { (v: Any?) -> String? in
            guard let t = (v as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty, t.count < 240 else { return nil }
            return t
        }
        let fact = { (v: Any?) -> String? in
            guard let n = (v as? NSNumber)?.intValue ?? Int(v as? String ?? ""), n >= 1, n <= near.count else { return nil }
            return near[n - 1]
        }
        var removed = 0
        Memory.performBatch {
            for op in ops {
                if let new = line(op["add"]) {
                    if let known = Memory.nearDuplicate(of: new) {
                        log("🧠 already known: \(known.prefix(80))")
                        continue
                    }
                    guard Memory.add(new, scope: Memory.Scope(op["scope"] as? String)) else { log("🧠 couldn't save to memory (write failed): \(new.prefix(80))"); continue }
                    log("🧠 remembered: \(new)\((op["scope"] as? String).map { " [\($0)]" } ?? "")")
                } else if let old = fact(op["update"]), let new = line(op["to"]), new != old {
                    // A rewrite keeps every email, link and number unless it's clearly the same fact with a new value.
                    let sameSubject = Set(Memory.words(old).map(Memory.stem)).intersection(Memory.words(new).map(Memory.stem)).count >= 2
                    guard MemoryTidy.safe(before: [old], after: [new], removed: []) || sameSubject && !Memory.details(new).isEmpty else {
                        log("🧠 update skipped (it would drop details): \(old.prefix(60))")
                        continue
                    }
                    if Memory.update(old, to: new) { log("🧠 updated: \(old) → \(new)") }
                } else if let old = fact(op["remove"]), removed < 2, !Memory.isProfile(old) {
                    // The old line stays in the log, so a wrong removal can be put back.
                    if Memory.remove(old, why: (op["why"] as? String).map { String($0.prefix(120)) }) {
                        removed += 1
                        log("🧠 forgot (\((op["why"] as? String ?? "superseded").prefix(60))): \(old)")
                    }
                }
            }
        }
        await MemoryTidy.runIfDue()
    }

    private func intro(_ request: String) -> String {
        let running = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap(\.cleanName)
        let date = Date().formatted(date: .complete, time: .shortened)
        var text = """
        Request: \(request)
        User: \(NSFullUserName()) · \(date)
        Running apps: \(running.joined(separator: ", "))
        Default browser: \(Launcher.defaultBrowserName ?? "unknown")
        """
        if Background.active, Background.tab == nil, parallelBrowserTasks == nil,
           InabilityFinishPolicy.requestsNavigation(request) {
            text += "\nA new background job starts without a task tab. Use open_url for authorized navigation to the requested URL. It creates the owned tab. Inspect the controls before waiting for the result of a requested interaction."
        }
        if parallelBrowserTasks != nil {
            text += "\nThis request explicitly asks for independent browser work in parallel. Before opening pages, split it into one complete goal per tab/task with {\"do\":\"parallel_browser\",\"tasks\":[\"first goal\",\"second goal\",\"third goal\"]}. Preserve the user's constraints in each goal. Children get separate browser tabs, models and verification, and can ask their own login questions. Only split genuinely independent goals; do not split dependent steps. The coordinator collects actual child results and finishes the group. Do not open each site sequentially yourself."
        }
        if telegramOwned {
            text += "\nThe user is talking to you through Telegram. Ask for missing input with ask; they can answer remotely. "
                + "Use short, concrete say messages describing the current stage. For forms and applications, use review after filling each page "
                + "and before finishing, so the user gets the actual field labels and answers. Use show for structured output. "
                + "Distinguish filled, waiting for approval, submitted and confirmed in the final answer. Include what changed, what remains, "
                + "and any confirmation number or result link that you actually saw. Never claim submission from filling alone. The execution mode was selected before starting; do not ask a second mode-selection question. Use tools in the selected mode; the runtime handles any unsupported action. CAPTCHA or login handoffs require the user to open the task on their Mac and finish the check themselves; keep the task paused until they explicitly report it is done."
        }
        if requiredImageOutputs > 0 {
            text += "\nThis task requires \(requiredImageOutputs) actual image output(s) to Telegram. Use images to discover source addresses, image to inspect actual pixels, then image with send:true. A text description or link is not delivery. Preserve this requirement in every parallel child goal. Never claim success without acknowledged media delivery."
        }
        if runBackground {
            if existingBackgroundOnly {
                let name = Background.app?.cleanName ?? "the selected app"
                text += "\nThe user chose an existing background target in \(name). It is already bound."
                if Background.tab != nil {
                    text += " Use the current w-ids on that signed-in tab. Leave it open and in its current site. If the user takes it back, wait for hand-back."
                } else {
                    text += " Use e-ids from the pinned native window or coordinates from its latest screenshot. Use supported click, type, set_value, choose, scroll, key, and secondary_action. Read back results before claiming they succeeded."
                }
                text += " Stay in that target throughout the task. Keep the user's foreground app, other windows, and clipboard untouched."
            } else {
                text += Background.usesExtension
                    ? "\nBackground web tasks use Clinqy's own inactive tabs in the user's signed-in browser through the extension. Existing website sessions are shared with that profile. Never read or act on the user's other tabs. "
                    : "\nBackground web tasks use a separate headless Chrome process and profile. Worker sign-ins are separate; ask the user to sign in through the Worker Chrome menu if needed. "
                text += "Use open_url to open a task tab. Prefer files, PDF, media and supported service actions without opening apps. Clipboard, arbitrary shell, and AppleScript require foreground mode."
            }

        }
        // A write-up carried over from the last run: say what's already captured, so the model neither re-snaps old
        // tabs nor thinks there's nothing to paste.
        if !snaps.isEmpty {
            let waiting = snaps.filter { !$0.pasted }
            let pending = waiting.isEmpty ? ")" : "; not pasted yet: " + waiting.map { $0.caption.prefix(60).debugDescription }.joined(separator: ", ") + " — paste_snaps puts them in)"
            let saved = snapFolder.map { "; saved in \($0.path)" } ?? ""
            let last = snaps.last!.caption.prefix(80).debugDescription
            text += "\nWrite-up screenshots so far in this task: \(snaps.count) (\(snaps.count - waiting.count) already pasted in the doc\(pending)\(saved). Last captioned: \(last)."
        }
        if let selected = selectedText, !selected.isEmpty {
            text += "\nSelected text (the user highlighted this before asking; \"this\", \"it\", \"that\" usually mean it):\n\"\"\"\n\(selected.prefix(4000))\n\"\"\""
        }
        if !selectedFiles.isEmpty {
            text += "\nFiles selected in Finder (\"this\", \"these\", \"it\" usually mean them):\n" + selectedFiles.map { "- \($0.path)" }.joined(separator: "\n")
        } else if !runBackground, let app = targetApp, let doc = AXEngine.documentURL(of: app), doc.isFileURL {
            text += "\nFile open in \(app.cleanName ?? "the front app"): \(doc.path)"
        }
        // Only when the request points at it: a copied password or key shouldn't ride along with every request.
        if selectedText == nil, selectedFiles.isEmpty, let copied,
           Router.refersToContext(request) || request.range(of: #"(?i)\b(clipboard|copied|paste|pasted)\b"#, options: .regularExpression) != nil {
            let when = Clipboard.describeAge(copied.age)
            if let t = copied.text {
                text += "\nClipboard (the user copied this \(when); nothing is selected, so \"this\", \"it\", \"that\" usually mean it — "
                    + "but only if the request fits it, e.g. \"translate this\", \"reply to this\", \"add this to my tracker\"):\n\"\"\"\n\(t.prefix(4000))\n\"\"\""
            }
            if !copied.files.isEmpty {
                text += "\nFiles on the clipboard (copied \(when); \"this\"/\"these\" may mean them):\n" + copied.files.map { "- \($0.path)" }.joined(separator: "\n")
            }
        }
        if runDry {
            text += "\nDRY RUN: the user wants to see what you'd do without anything happening. Clicks, typing, keys, choosing, "
                + "uploads, emails, file/calendar changes and scripts are only shown on screen, not done — the screen won't change "
                + "after them. Opening apps/websites, scrolling, reading and looking do happen. Plan the whole task as if each "
                + "shown step worked, go as far as you can, then finish with done:true and a short summary of the plan."
        }
        if let circled = annotation {
            let r = circled.rect
            text += "\nThe user circled an area on screen before asking (\"this\", \"here\", \"that\" usually mean it): "
                + "x \(Int(r.minX))–\(Int(r.maxX)), y \(Int(r.minY))–\(Int(r.maxY)) in screen points. It's the yellow loop on the first screenshot."
        }
        if let earlier = continuation {
            if let task = earlier.task, task != earlier.request {
                text += "\n\nThe task this is all part of (the user's own instructions, still in force until everything is done):\n\(task)"
            }
            text += """

            This continues an earlier task (\(earlier.date.formatted(date: .abbreviated, time: .shortened))):
            Earlier request: \(earlier.request)
            What happened: \(earlier.steps.suffix(12).joined(separator: "; "))
            Earlier result: \(earlier.answer)\(earlier.result.map { "\nEarlier output: \($0.plain.prefix(1500))" } ?? "")
            """
            if let doc = earlier.readText {
                text += "\nThe document the earlier task read (use this; don't open it again unless it's cut off):\n\(doc)"
            }
            if !earlier.ok {
                text += "\nThe earlier task didn't finish. Pick up where it stopped (check what's already on screen, e.g. a half-typed message) instead of starting over."
            }
        }
        let skills = Skills.shared.promptText
        if !skills.isEmpty {
            text += "\nSkills the user taught you (follow the matching one's steps when a request fits; ask for any missing parameters):\n" + skills
            if let hint = Router.skillHint(request, names: Skills.shared.all.map(\.name)) {
                text += "\n(This request looks like the skill “\(hint)”: use its steps unless it clearly doesn't fit.)"
            }
        }
        // Only the memory that matters for this request (plus core facts); the rest is one recall away.
        let context = [request, targetApp?.cleanName ?? "", selectedText ?? "", continuation?.request ?? ""].joined(separator: " ")
        let (facts, omitted) = Memory.relevant(to: context, app: targetApp?.cleanName)
        shownFacts.formUnion(facts)
        let profile = facts.filter(Memory.isProfile), other = facts.filter { !Memory.isProfile($0) }
        text += "\nThe user's profile (their own details: fill forms with these and never ask for them; the latest line wins if two disagree):\n"
            + "- Full name: \(NSFullUserName())\n" + profile.map { "- \($0)" }.joined(separator: "\n")
        if !other.isEmpty { text += "\nOther things you remember about the user:\n" + other.map { "- \($0)" }.joined(separator: "\n") }
        if omitted > 0 { text += "\n(\(omitted) more remembered facts not shown — use recall if you need something about the user that isn't here.)" }
        // The job-application profile, for requests that may meet a form (it's long, and nothing else needs it).
        if Self.mayMeetForms(context) {
            let jobProfile = Profile.promptBlock
            if !jobProfile.isEmpty { text += "\n" + jobProfile }
        }
        return text
    }

    // MARK: - Actions

    struct ActionContext {
        var app: NSRunningApplication?
        var elements: [UIElementInfo]
        var fingerprint: Int
        /// The live web page (via the browser extension) and where its viewport is on screen.
        var page: BrowserBridge.Page?
        var webArea: CGRect?
        /// Page fields typed into this turn (index → text), re-checked because browser autofill can change them later.
        var typedFields: [(Int, String)] = []
        /// The page list the model's w-ids refer to (what it was shown this turn); `page` may be a newer listing.
        var seen: BrowserBridge.Page?
        /// The app's process as scanned: a pid alone can be reused by a relaunch.
        var identity: AXEngine.ProcessIdentity?
        var nativeWindow: NativeWindowObservation?
        var coordinateCapture: Screenshot.Capture?
        /// Model input authority for one coordinate action. Direct control does not populate this.
        var browserScreenshot: BackgroundPolicy.BrowserScreenshot?
        /// Actions run since `page` was listed (0: the listing is this turn's, untouched; liveness probes can reuse it).
        var actionsSinceSnapshot = 0
    }

    struct ActionResult {
        enum Effect { case none, look, scrollAdvanced }
        let outcome: ActionOutcome
        let summary: String
        var effect: Effect = .none
        /// The executor refused an unsupported action shape before it could express an effect to track.
        let rejectedProposal: Bool
        /// Delivered without error. CONFIRMED and delivered-but-unobserved (UNVERIFIED) both count; unknown delivery,
        /// failures and refusals do not. Whether an unobserved effect blocks later input is decided separately
        /// (consequential input, unknown delivery and explicit postconditions keep the barrier).
        var ok: Bool { outcome.delivered }
        init(ok: Bool, summary: String, effect: Effect = .none) {
            self.init(outcome: ok ? .confirmed : .failed, summary: summary, effect: effect)
        }
        init(outcome: ActionOutcome, summary: String, effect: Effect = .none, rejectedProposal: Bool = false) {
            self.outcome = outcome; self.summary = summary; self.effect = effect
            self.rejectedProposal = rejectedProposal
        }
    }

    /// Direct host-agent control uses the same executor and safety checks as standalone tasks, without
    /// starting an inner model. Requests are serialized across awaits and observations are single use.
    func control(_ body: [String: Any]) async -> [String: Any] {
        if let why = ControlProtocol.validateRequest(body) { return Self.controlError(why) }
        guard !controlBusy else { return Self.controlError("Another control request is in flight") }
        controlBusy = true
        defer { controlBusy = false; controlOperation = nil }
        let operation = Task { await self.executeControl(body) }
        controlOperation = operation
        return await operation.value
    }

    func cancelControl(session: String) {
        guard controlLease?.session == session else { return }
        cancel()
    }

    private static func controlError(_ message: String) -> [String: Any] {
        ["content": [["type": "text", "text": message]], "isError": true]
    }

    private func renewControlExpiry() {
        controlExpiry?.cancel()
        controlExpiry = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(120)) } catch { return }
            guard let self, self.controlLease != nil else { return }
            if self.controlBusy { self.renewControlExpiry(); return }
            self.finish(ok: false, "External control session expired. Inspect the application before starting another task.")
        }
    }

    private func executeControl(_ body: [String: Any]) async -> [String: Any] {
        let op = body["op"] as? String ?? "observe"
        if Safety.screenLocked, op != "release" && op != "stop" {
            return Self.controlError("Unlock the Mac before inspecting or controlling a window.")
        }
        if op == "observe", body["session"] == nil {
            guard !isRunning else { return Self.controlError("Clinqy is busy; finish the current task or release its control session") }
            guard let goal = body["task"] as? String, !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  goal.utf8.count <= 8000 else { return Self.controlError("Start observe with the user's task (up to 8000 bytes)") }
            guard AXEngine.isTrusted else { return Self.controlError("Clinqy needs Accessibility permission") }
            // An explicitly named target is resolved before anything starts: never what happens to be frontmost.
            explicitControlTarget = nil
            if body["app"] != nil || body["tab"] != nil {
                switch await resolveControlTarget(app: body["app"] as? String, tab: body["tab"]) {
                case .failure(let why): return Self.controlError(why.message)
                case .success(let target): explicitControlTarget = target
                }
            }
            guard let record = TaskStore.shared.enqueue(goal, files: [], source: .mac, background: false), TaskStore.shared.start(record) else {
                return Self.controlError("Couldn't save external task state")
            }
            taskRecordID = record
            prepare(goal, test: false, dry: false, background: false, external: true)
            controlLease = ControlLease()
            controlContext = nil
        }
        guard let lease = controlLease else { return Self.controlError("No control session; start with observe and a task") }
        // Only initial observe can omit the session; all later operations must present it.
        let session = body["session"] as? String ?? (op == "observe" && controlContext == nil ? lease.session : "")
        guard lease.accepts(session: session) else { return Self.controlError("Wrong or expired control session") }
        renewControlExpiry()
        lastProgress = Date()
        if op == "release" {
            let complete = body["complete"] as? Bool == true
            if complete && (pendingVerification != nil || completionEvidence.needsVerification || !requiredActionFailures.isEmpty) {
                return Self.controlError("The final outcome is unverified. Observe and verify before completing, or release with complete:false to stop.")
            }
            finish(ok: complete, complete ? "External task result verified" : "External task stopped; inspect any unverified outcome before retrying")
            if complete, phase != .done { return Self.controlError(answer) }
            return ["content": [["type": "text", "text": complete ? "Completed" : "Released without claiming completion"]], "isError": false]
        }
        if op == "observe" {
            let obs: Observation
            if var context = controlContext {
                let pinned = context.page.map { BrowserBridge.TabInfo(id: $0.tabId ?? -1, url: $0.url, connection: $0.connection) }
                await refresh(&context)
                if let pinned {
                    guard let page = await BrowserBridge.shared.snapshot(of: pinned) else { return Self.controlError("The task tab is unavailable; it was not replaced by another tab") }
                    context.page = page
                }
                let title: String? = context.nativeWindow.flatMap { AXEngine.attribute($0.element, kAXTitleAttribute) }
                obs = Observation(app: context.app, elements: context.elements, fingerprint: context.fingerprint,
                    page: context.page, webArea: context.webArea, window: title ?? "", nativeWindow: context.nativeWindow)
            } else {
                // The session binds once, to exactly what its first observation saw, or to the target it named.
                if let target = explicitControlTarget {
                    explicitControlTarget = nil
                    obs = await bindControlTarget(await observeNamedTarget(target))
                    if let tab = target.tabID, obs.page?.tabId != tab {
                        finish(ok: false, "The named tab could not be observed")
                        return Self.controlError("The named tab \(tab) could not be read; nothing else was observed instead")
                    }
                } else {
                    obs = await bindControlTarget(await Observation.capture(targetApp))
                }
            }
            guard !Task.isCancelled, isRunning, obs.app != nil else { return Self.controlError("No target application is available") }
            var context = ActionContext(app: obs.app, elements: obs.elements, fingerprint: obs.fingerprint, page: obs.page, webArea: obs.webArea)
            context.seen = obs.page; context.nativeWindow = obs.nativeWindow
            context.identity = obs.app.flatMap(AXEngine.identity(of:))
            var image: String?
            if case .tab = controlBinding, body["image"] as? Bool != false, let tab = Background.tab {
                // The bound tab's own pixels (it may sit behind other windows): browser gestures use w-ids, not x/y.
                if let jpeg = await BrowserBridge.shared.taskVisionScreenshot(of: tab) {
                    image = jpeg.base64EncodedString()
                    recordVisual(page: obs.page, window: nil)
                }
            }
            let activeTab = obs.page == nil || controlBinding != .foreground ? nil : await BrowserBridge.shared.activeTab(in: obs.app)
            let imageMatchesPage = obs.page == nil || (activeTab?.id == obs.page?.tabId && activeTab?.connection == obs.page?.connection)
            if image == nil, body["image"] as? Bool != false, imageMatchesPage, let app = obs.app {
                context.coordinateCapture = await BrowserBridge.shared.captureWithoutAnnotations(obs.page) {
                    await Screenshot.capture(app: app, window: obs.nativeWindow, elements: obs.elements)
                }
                image = context.coordinateCapture?.base64
                if image != nil { recordVisual(page: obs.page, window: obs.nativeWindow) }
            }
            guard !Task.isCancelled, isRunning else { return Self.controlError("Stopped") }
            let token = controlLease!.observe()
            renewControlExpiry()
            controlContext = context
            var state: [String: Any] = ["session": lease.session, "observation": token, "expiresInSeconds": 120,
                "screen": obs.text, "pendingVerification": pendingVerification?.kind ?? "", "needsGoalVerification": completionEvidence.needsVerification,
                "imageAvailable": image != nil, "coordinateSpace": "annotated image pixels; browser gestures use w-ids"]
            switch controlBinding {
            case .tab: state["target"] = "bound browser tab (background input; it need not be in front)"
            case .window: state["target"] = "bound native window (background input; it need not be in front)"
            case .foreground: state["target"] = "foreground (keep the target in front)"
            }
            if let note = context.coordinateCapture?.notice { state["imageNotice"] = note }
            if image == nil, body["image"] as? Bool != false, let error = Screenshot.lastError { state["imageError"] = error.hint }
            if let capture = context.coordinateCapture { state["imageWidth"] = capture.imageSize.width; state["imageHeight"] = capture.imageSize.height }
            let encoded = (try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? ""
            var content: [[String: Any]] = [["type": "text", "text": encoded]]
            if let image { content.append(["type": "image", "mimeType": "image/jpeg", "data": image]) }
            phase = .acting
            return ["content": content, "structuredContent": state, "isError": false]
        }
        guard op == "act" || op == "verify" || op == "wait", var action = body["action"] as? [String: Any] else {
            return Self.controlError("Use observe, act, verify, wait or release")
        }
        if op != "act" { action["do"] = op }
        if let why = ControlProtocol.validate(action) { return Self.controlError(why) }
        guard let token = body["observation"] as? String, var context = controlContext,
              controlLease?.consume(token) == true else { return Self.controlError("Stale or already consumed observation; observe before acting") }
        let mutates = !["verify", "wait", "read", "look", "open_app", "open_url"].contains(action["do"] as? String ?? "")
        // A bound tab the user took back (or that went away) is no longer the session's: foreground rules apply again.
        if case .tab(let id) = controlBinding, !BrowserBridge.shared.adoptedTabs.contains(id) {
            log("  direct control: tab \(id) is no longer adopted; foreground control")
            leaveControlBackground()
            if mutates {
                switch await foregroundControlContext(from: context, action: &action) {
                case .success(let fresh): context = fresh
                case .failure(let why): return Self.controlError(why.message)
                }
            }
        } else if mutates, controlBinding == .foreground {
            if let why = await foregroundControlRefusal(context) { return Self.controlError(why) }
        }
        // Reset broad confirmation reuse for each host action. Normal approval/review still runs in execute.
        confirmedKinds.removeAll(); reviewedForm = false
        phase = .acting
        var result = await perform(action, context: &context)
        // The bound background lane can't express this action (nothing was sent): the old foreground path, with its
        // frontmost/active-tab checks, takes it instead. Safety refusals never come here.
        if controlBinding != .foreground, result.outcome.status == .refused, result.summary.hasPrefix(Self.controlLaneRefusal),
           ControlBinding.fallsBack(laneRefusal: result.summary) {
            log("  direct control: background lane refused \(action["do"] ?? "?"); foreground fallback")
            leaveControlBackground()
            switch await foregroundControlContext(from: context, action: &action) {
            case .success(let fresh):
                context = fresh
                confirmedKinds.removeAll(); reviewedForm = false
                result = await perform(action, context: &context)
            case .failure(let why):
                controlContext = context
                return Self.controlError(why.message)
            }
        }
        guard !Task.isCancelled, controlLease != nil, isRunning else { return Self.controlError("Stopped; inspect the actual outcome before retrying") }
        controlLease?.touch()
        renewControlExpiry()
        controlContext = context
        phase = .acting
        let state: [String: Any] = ["session": session, "delivery": result.outcome.delivery.rawValue,
            "status": result.outcome.status.rawValue, "summary": result.summary, "needsGoalVerification": completionEvidence.needsVerification,
            "pendingVerification": pendingVerification?.kind ?? "", "observeBeforeNextAction": true]
        let encoded = (try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? result.summary
        return ["content": [["type": "text", "text": encoded]], "structuredContent": state,
                "isError": result.outcome.status == .failed || result.outcome.status == .refused]
    }

    private struct OwnedOpenerBaseline {
        let runID: String
        let page: BrowserBridge.Page
        let text: String
    }
    /// An input may have landed despite a timeout. Keep it unresolved until an explicit independent check succeeds.
    private struct PendingVerification {
        let kind: String
        /// A fresh screenshot may resolve this (ordinary UI input with known delivery on a non-consequential control).
        var visualOK = false
        let startedAt: Date
        var pageConnection: ObjectIdentifier?
        let tabID: Int?
        let url: String?
        let windowID: CGWindowID?
        let processIdentity: AXEngine.ProcessIdentity?
        let nativeWindow: NativeWindowObservation?
        let beforeText: String?
        let fieldInput: Bool
        let webTarget: BrowserBridge.PageElement?
        let webTargetUnique: Bool
        let nativeTarget: UIElementInfo?
        let beforeFieldValue: String?
        let documentID: String?
        var expectation: ActionExpectation?
        var delivery: ActionOutcome.Delivery = .unknown
        var consequential = true
        var opener: OwnedOpenerBaseline?
        /// Text the input's own effect receipt saw the page add (net of re-rendered text).
        var receiptAdded: String?
    }
    private var pendingVerification: PendingVerification?
    /// The effect receipt of the click that just ran (nil when none was taken or the extension can't produce one).
    private var lastReceipt: EffectReceipt?
    private static func browserScreenshotObservation(_ page: BrowserBridge.Page) -> BackgroundPolicy.BrowserObservation? {
        .init(connection: page.connection, tab: page.tabId, document: page.documentID, snapshot: page.snapshotID,
              viewport: page.viewport, scrollY: page.scrollY)
    }
    /// When the model last received a screenshot of the task (visual evidence is only valid after the pending input).
    private var lastVisualAt = Date.distantPast
    private var inspectionRequests = Set<String>()
    private var visualRunID: String?
    private var visualConnection: ObjectIdentifier?
    private var visualTabID: Int?
    private var visualDocumentID: String?
    private var visualWindow: NativeWindowObservation?
    private func recordVisual(page: BrowserBridge.Page?, window: NativeWindowObservation?) {
        lastVisualAt = Date()
        visualRunID = runID
        visualConnection = page?.connection
        visualTabID = page?.tabId
        visualDocumentID = page?.documentID
        visualWindow = window
    }
    /// Inputs whose effect is ordinary UI state, so a fresh screenshot may resolve them. Submissions, scripts, saves and
    /// deletions (unknown delivery of something irreversible) need independent or user evidence.
    static let visualResolvable: Set<String> = ["click", "hover", "double_click", "right_click", "drag", "scroll"]
    private var completionEvidence = CompletionEvidence()
    private var controlLease: ControlLease?
    private var controlContext: ActionContext?
    private var controlBusy = false
    private var externalRun = false
    private var coordinatingBrowserJobs = false
    private var controlOperation: Task<[String: Any], Never>?
    private var controlExpiry: Task<Void, Never>?
    /// What the direct-control session acts on (see `ControlBinding`).
    private var controlBinding: ControlBinding = .foreground
    /// The target an initial observe named explicitly (`app`, `tab`), bound instead of the frontmost app.
    private struct ExplicitControlTarget { let app: NSRunningApplication; let tabID: Int? }
    private var explicitControlTarget: ExplicitControlTarget?

    /// Resolves clinqy_observe's `app` (name or bundle id, exact) and `tab` (tab id or URL substring) to one running
    /// app and, for a browser, one of its tabs. A tab without an app uses the default background browser setting.
    /// Exactly what is named is honoured; nothing is guessed, launched, activated or attached here.
    private func resolveControlTarget(app name: String?, tab: Any?) async -> Result<ExplicitControlTarget, ControlFailure> {
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0.bundleIdentifier != Bundle.main.bundleIdentifier }
        let query = name ?? (tab != nil ? Background.browserName : nil)
        guard let query, let index = ControlTargetSelection.app(named: query, among: running.map { ($0.cleanName, $0.bundleIdentifier) }) else {
            return .failure(ControlFailure(message: "No single running app is named \(name ?? Background.browserName); start it or name it exactly (app name or bundle id)"))
        }
        let app = running[index]
        guard let tab else { return .success(ExplicitControlTarget(app: app, tabID: nil)) }
        guard Launcher.isBrowser(app) else { return .failure(ControlFailure(message: "\(app.cleanName ?? "That app") is not a browser; tab needs a browser")) }
        guard let tabs = await BrowserBridge.shared.namedTargetTabs(in: app) else {
            return .failure(ControlFailure(message: "\(app.cleanName ?? "The browser") has no connected Clinqy extension, so its tabs can't be selected"))
        }
        let text = (tab as? NSNumber).map { "\($0.intValue)" } ?? (tab as? String ?? "")
        guard let id = ControlTargetSelection.tab(text, among: tabs) else {
            return .failure(ControlFailure(message: "No single tab in \(app.cleanName ?? "the browser") matches \(text.prefix(200)); give its tab id or a more specific URL part"))
        }
        return .success(ExplicitControlTarget(app: app, tabID: id))
    }

    /// The first observation of a named target, read without bringing it forward: the named tab by id, or the named
    /// app's own window (for a connected browser, its active tab).
    private func observeNamedTarget(_ target: ExplicitControlTarget) async -> Observation {
        let app = target.app
        let browser = Launcher.isBrowser(app) && BrowserBridge.shared.isConnected(app)
        var page: BrowserBridge.Page?
        if let id = target.tabID {
            page = await BrowserBridge.shared.snapshot(tab: id, in: app)
        } else if browser, let active = await BrowserBridge.shared.activeTab(in: app) {
            page = await BrowserBridge.shared.snapshot(tab: active.id, in: app)
        }
        let scan = await AXEngine.scan(app, browserDOM: page != nil)
        return Observation(app: app, elements: page == nil ? scan.elements : [], fingerprint: scan.fingerprint, page: page,
            webArea: page?.estimatedArea, window: scan.window, focused: scan.focused, dialog: scan.dialog, nativeWindow: scan.nativeWindow)
    }
    /// Marks a background-lane capability refusal in direct control (nothing sent), as opposed to a safety refusal.
    static let controlLaneRefusal = "BACKGROUND LANE: "
    private struct ControlFailure: Error { let message: String }

    /// Binds a new direct-control session to the target its first observation saw. A browser tab is adopted through
    /// the extension (CDP input, no activation); a native window is pinned for the native lane. Returns the observation
    /// to hand out: for a bound tab, its listing as the adopted tab reads it, so w-ids match what will act.
    private func bindControlTarget(_ obs: Observation) async -> Observation {
        controlBinding = .foreground
        guard let app = obs.app, isRunning, !Task.isCancelled else { return obs }
        let browser = Launcher.isBrowser(app)
        let connected = browser && BrowserBridge.shared.isConnected(app)
        let binding = ControlBinding.choose(isBrowser: browser, tabID: obs.page?.tabId,
            canAdoptTabs: connected && BrowserBridge.shared.canAdoptTabs(in: app), extensionPreferred: Background.extensionPreferred,
            nativeLaneEnabled: NativeBackgroundCapability.enabled, windowID: obs.nativeWindow?.windowID,
            windowObservable: NativeBackgroundCapability.canObserve(app, window: obs.nativeWindow) == nil, extensionConnected: connected)
        switch binding {
        case .foreground:
            return obs
        case .window(let id):
            enterControlBackground(app)
            Background.nativeWindowID = id
            controlBinding = binding
            log("  direct control: bound to \(app.cleanName ?? "the app")'s window \(id) (background input)")
            // First access can initialize a field editor, changing the AX tree. Issue
            // element references only after scanning in the bound window context.
            if let launched = app.launchDate, Date().timeIntervalSince(launched) < 3,
               let first = obs.nativeWindow {
                // A newly launched app can report a window before its field editor
                // has rendered. Sample this exact window, never the foreground app.
                var quiet = SettleWait.Quiet()
                await SettleWait.until(capMs: 600, stepMs: 200) {
                    let revision = await Task.detached(priority: .userInitiated) {
                        first.staleness() == nil ? AXEngine.fingerprint(of: first.element) : nil
                    }.value
                    return quiet.settled(after: revision)
                }
            }
            let scan = await AXEngine.scan(app, windowID: id)
            guard isRunning, !Task.isCancelled, let first = obs.nativeWindow, let current = scan.nativeWindow,
                  current.identity == first.identity, current.windowID == id, CFEqual(current.element, first.element),
                  NativeBackgroundCapability.canObserve(app, window: current) == nil else {
                if isRunning && !Task.isCancelled { finish(ok: false, "The selected window changed during setup. Observe again.") }
                return Observation(app: nil, elements: [], fingerprint: 0)
            }
            return Observation(app: app, elements: scan.elements, fingerprint: scan.fingerprint,
                               window: scan.window, focused: scan.focused, dialog: scan.dialog, nativeWindow: current)
        case .tab(let id):
            guard let page = obs.page else { return obs }
            enterControlBackground(app)
            do {
                let info = try await BrowserBridge.shared.adopt(tabID: id, url: page.url, in: app)
                guard info.connection == page.connection else { throw BrowserBridge.BridgeError.failed("another browser profile answered") }
                Background.tab = info
                guard isRunning, !Task.isCancelled, let fresh = await BrowserBridge.shared.snapshot(of: info) else {
                    throw BrowserBridge.BridgeError.failed("the adopted tab could not be read")
                }
                adoptedTab = (info.id, info.url, AskingPolicy.scope(url: info.url) ?? "")
                BrowserBridge.shared.onAdoptedRelease = { [weak self] id, reason in self?.userTookAdoptedTab(id, reason: reason) }
                controlBinding = binding
                log("  direct control: bound to tab \(id) (background input, not brought forward)")
                return Observation(app: app, elements: [], fingerprint: 0, page: fresh, webArea: fresh.estimatedArea)
            } catch {
                log("  direct control: tab \(id) not bound (\(error.localizedDescription)); foreground control")
                leaveControlBackground()
                return obs
            }
        }
    }

    private func enterControlBackground(_ app: NSRunningApplication) {
        runBackground = true
        Background.begin(true)
        Background.app = app
        buddy.quiet = true
    }

    /// Back to foreground control: an adopted tab goes back to the user, a pinned window is released.
    private func leaveControlBackground() {
        controlBinding = .foreground
        guard runBackground else { return }
        runBackground = false
        adoptedTab = nil
        Background.end()
        buddy.quiet = false
    }

    /// The foreground precondition of direct control: the observed app is frontmost and, for a page, its tab is active.
    private func foregroundControlRefusal(_ context: ActionContext) async -> String? {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == context.app?.processIdentifier else {
            return "The foreground application changed; observe and return to the target before input"
        }
        if let page = context.page {
            let active = await BrowserBridge.shared.activeTab(in: context.app)
            guard active?.id == page.tabId, active?.connection == page.connection else {
                return "The active tab changed; return to the observed task tab before input"
            }
        }
        return nil
    }

    /// Foreground fallback for a session that was bound: the old checks, then (for a page) a foreground reading of the
    /// same tab so on-screen geometry is real. A w-id carries over only to the same element; a native observation is
    /// used as observed, as foreground control always did.
    private func foregroundControlContext(from bound: ActionContext, action: inout [String: Any]) async -> Result<ActionContext, ControlFailure> {
        if let why = await foregroundControlRefusal(bound) {
            return .failure(.init(message: why + " (this action needs the target in front)"))
        }
        guard let seen = bound.seen ?? bound.page else { return .success(bound) }
        guard let app = bound.app else { return .failure(.init(message: "No target application is available")) }
        let obs = await Observation.capture(app)
        guard obs.app?.processIdentifier == app.processIdentifier, let now = obs.page, now.tabId == seen.tabId, now.connection == seen.connection else {
            return .failure(.init(message: "The observed tab is no longer what is in front; observe again before input"))
        }
        for key in ["id", "to_id"] where Self.isWebRef(action[key]) {
            guard let n = Self.webIndex(action[key]), let id = Self.rematch(n, from: seen, to: now) else {
                return .failure(.init(message: "The page changed and \(action[key] ?? "?") isn't on it any more; observe again"))
            }
            action[key] = "w\(id)"
        }
        var context = ActionContext(app: obs.app, elements: obs.elements, fingerprint: obs.fingerprint, page: now, webArea: obs.webArea)
        context.seen = now
        context.identity = AXEngine.identity(of: app)
        context.nativeWindow = obs.nativeWindow
        return .success(context)
    }
    /// Set immediately before input dispatch, including calls whose acknowledgement may be lost.
    private var inputDeliveryStarted = false
    private static let browserRecoveryActions: Set<String> = ["click", "set_state", "type", "choose", "fill", "hover", "right_click", "double_click", "drag", "scroll", "read", "extract", "verify", "tab", "look", "snap", "wait", "upload", "autofill", "review"]

    /// `verify user_confirms` (asking the user whether something happened) is opt-in: ASK_TO_CHECK=1.
    static var askToCheck: Bool { ["1", "on", "yes", "true"].contains((Config.value("ASK_TO_CHECK") ?? "").lowercased()) }

    /// A control whose activation may be irreversible or reach other people (submit, pay, send, delete, save…),
    /// judged from its label alone: the user's request authorizes it but never makes it ordinary.
    static func consequentialLabel(_ label: String) -> Bool {
        let text = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        return isFormSubmit(text) || Safety.isConsequential(text)
            || text.range(of: #"(?i)\bsave\b"#, options: .regularExpression) != nil
    }

    /// The page text this turn's observation already holds (title, headings, messages, visible text, element labels
    /// and values): the baseline for ordinary input, instead of another full DOM read.
    static func observedText(_ page: BrowserBridge.Page) -> String {
        ([page.title] + page.messages + [page.text] + page.elements.map { $0.text + " " + ($0.value ?? "") }).joined(separator: "\n")
    }

    /// A result's text without its leading CONFIRMED/UNVERIFIED verdict.
    static func stripVerdict(_ summary: String) -> String {
        for prefix in ["CONFIRMED: ", "UNVERIFIED: "] where summary.hasPrefix(prefix) { return String(summary.dropFirst(prefix.count)) }
        return summary
    }

    /// Checks an action's inline `expect` against what the action itself produced: its receipt, the field readback,
    /// the current URL and page text. Fails closed when a needed reading isn't available.
    private func expectationMet(_ expectation: ActionExpectation, kind: String, context: ActionContext, priorPage: BrowserBridge.Page?,
                                priorText: String?, priorWebTarget: BrowserBridge.PageElement?, priorNativeTarget: UIElementInfo?,
                                typedValue: String?) async -> Bool {
        let added = lastReceipt?.netAddedText
        switch expectation.kind {
        case .text:
            if VerificationEvidence.expectationMet(kind: "text", value: expectation.value, beforeURL: nil, afterURL: nil,
                                                   beforeText: nil, afterText: nil, addedText: added, fieldValue: nil) { return true }
            var after: String?
            if let page = context.page, let read = try? await BrowserBridge.shared.perform("read", on: page) {
                after = VerificationEvidence.browserText(read)
            } else if context.page == nil, priorPage == nil, let app = context.app {
                after = AXEngine.elements(of: app, window: context.nativeWindow).map { $0.label + " " + ($0.value ?? "") }.joined(separator: "\n")
            }
            return VerificationEvidence.expectationMet(kind: "text", value: expectation.value, beforeURL: nil, afterURL: nil,
                                                       beforeText: priorText, afterText: after, addedText: nil, fieldValue: nil)
        case .url:
            guard let page = context.page ?? priorPage, let info = try? await BrowserBridge.shared.perform("tabInfo", on: page) else { return false }
            return VerificationEvidence.expectationMet(kind: "url", value: expectation.value, beforeURL: priorPage?.url, afterURL: info["url"] as? String,
                                                       beforeText: nil, afterText: nil, addedText: nil, fieldValue: nil)
        case .value:
            var value = typedValue
            if value == nil, let page = context.page {
                if let target = priorWebTarget, target.editable, page.documentID == priorPage?.documentID {
                    value = (try? await BrowserBridge.shared.perform("value", on: page, ["index": target.index]))?["value"] as? String
                } else if priorWebTarget == nil {
                    value = (try? await BrowserBridge.shared.perform("activeValue", on: page))?["value"] as? String
                }
            } else if value == nil, let target = priorNativeTarget { value = Self.axValue(target.element) }
            else if value == nil, let app = context.app, let field = Self.focusedElement(of: app) { value = Self.axValue(field) }
            return VerificationEvidence.expectationMet(kind: "value", value: expectation.value, beforeURL: nil, afterURL: nil,
                                                       beforeText: nil, afterText: nil, addedText: nil, fieldValue: value)
        }
    }

    private func effectScope(_ context: ActionContext) -> String {
        if let page = context.page {
            return "browser:\(page.connection):\(page.tabId ?? -1):\(page.documentID ?? "unknown")"
        }
        if let window = context.nativeWindow {
            return "native:\(window.identity):\(window.windowID)"
        }
        return "api"
    }

    private func effectTarget(_ action: [String: Any], in context: ActionContext) -> String? {
        guard let id = action["id"] as? String else { return nil }
        if let index = Self.webIndex(id), let page = context.page,
           let target = page.elements.first(where: { $0.index == index }) {
            let signature = Self.signature(target)
            return page.elements.filter { Self.signature($0) == signature }.count == 1 ? signature : nil
        }
        guard let target = AXEngine.lookup(id, in: context.elements) else { return nil }
        let peers = context.elements.filter { $0.role == target.role && $0.label == target.label }
        return peers.count == 1 ? target.role + ":" + target.label : nil
    }

    private func evidenceKey(kind: String, value: String, scope: String, target: String?) -> String? {
        if kind == "value", target == nil { return nil }
        return ActionIdentity.fingerprint(["kind": kind, "value": value], run: taskRecordID?.uuidString ?? runID,
                                          target: scope + ":" + (kind == "value" ? target ?? "" : ""))
    }

    fileprivate func perform(_ action: [String: Any], context: inout ActionContext, modelProposed: Bool = false) async -> ActionResult {
        let kind = (action["do"] as? String ?? "").lowercased()
        let requiresBrowserLabel = modelProposed && (Self.isWebRef(action["id"]) || (runBackground && context.page != nil))
        if kind == "type", requiresBrowserLabel || action["label"] != nil {
            let label = Self.webIndex(action["id"]).flatMap { index in
                context.page?.elements.first { $0.index == index }?.text
            }
            if let why = ActionContract.browserTypeProblem(action, observedLabel: label, requireLabel: requiresBrowserLabel) {
                log("    browser type rejected: " + why)
                return .init(outcome: .refused, summary: "NOT SENT: " + why, effect: .look, rejectedProposal: true)
            }
        }
        let observed = context
        let actionRunID = runID
        let declinesBefore = declined.entries.count
        let result = await performAction(action, context: &context)
        guard !Task.isCancelled, isRunning, actionRunID == runID, !runDry, qa == nil else { return result }
        if kind == "verify", result.outcome.isConfirmed, !requiredActionFailures.isEmpty {
            for predicate in ["text", "url", "value"] {
                if let value = action[predicate] as? String,
                   let key = evidenceKey(kind: predicate, value: value, scope: effectScope(context),
                                         target: effectTarget(action, in: observed)) {
                    requiredActionFailures.confirm(evidenceKey: key)
                }
            }
        } else if ActionContract.supportedKinds.contains(kind), !ActionContract.mayInspectWhilePending(action),
                  !ActionContract.readsOnly(kind: kind, op: action["op"] as? String ?? ""),
                  declinesBefore == declined.entries.count, repeatedDecline == nil, planDecision != .stopped,
                  !result.outcome.isConfirmed || !requiredActionFailures.isEmpty {
            let scope = effectScope(observed)
            let target = effectTarget(action, in: observed)
            let identityScope: String
            if ["open_app", "open_url"].contains(kind) {
                identityScope = "navigation"
            } else if action["id"] != nil, target == nil {
                // An ambiguous positional ID cannot be matched across fresh observations.
                identityScope = scope + ":" + (observed.page?.snapshotID ?? observed.nativeWindow?.id.uuidString ?? UUID().uuidString)
            } else {
                identityScope = scope
            }
            var arguments = action
            arguments["expect"] = nil
            if target != nil {
                arguments["id"] = nil
                arguments["label"] = nil
            }
            let expected = ActionExpectation.parse(action["expect"])
            let evidence = expected.flatMap { evidenceKey(kind: $0.kind.rawValue, value: $0.value, scope: scope, target: target) }
                ?? (kind == "type" && action["submit"] as? Bool != true && (action["mode"] as? String ?? "replace") == "replace"
                    ? (action["text"] as? String).flatMap { evidenceKey(kind: "value", value: $0, scope: scope, target: target) } : nil)
            let operationKey = ActionIdentity.fingerprint(arguments, run: taskRecordID?.uuidString ?? runID,
                                                          target: identityScope + ":" + (target ?? ""))
            requiredActionFailures.record(key: operationKey, kind: kind, outcome: result.outcome, evidenceKey: evidence,
                                          rejectedProposal: result.rejectedProposal)
        }
        return result
    }

    private func performAction(_ action: [String: Any], context: inout ActionContext) async -> ActionResult {
        var action = action
        if Safety.screenLocked, !runBackground || existingBackgroundApplication != nil || Background.nativeWindowID != nil {
            interruptDesktopForLock()
            return .init(outcome: .refused, summary: "Mac locked. Review screen work after unlocking.")
        }
        while inputPanelVisible && !runBackground && question == nil {
            guard !Task.isCancelled, isRunning else { return .init(outcome: .refused, summary: "Stopped") }
            try? await Task.sleep(for: .milliseconds(100))
        }
        // Paused or taken over from the phone / Tasks: wait here, before anything is sent.
        if RunSupervisor.shared.isPaused(taskRecordID) || RunSupervisor.shared.entry(taskRecordID)?.reobserve == true {
            let note = await RunSupervisor.shared.waitIfPaused(taskRecordID)
            lastProgress = Date()   // time spent paused isn't "stuck"
            if let note {
                // Handed back after the user took their adopted tab: work in it again (fresh observation first).
                let readopted = releasedAdoptedTab != nil ? await readoptAfterHandBack() : ""
                if readopted.isEmpty == false { await refresh(&context) }
                return .init(outcome: .refused, summary: note + readopted, effect: .look)
            }
        }
        guard !Task.isCancelled, isRunning else { return .init(outcome: .refused, summary: "Stopped") }
        let kind = (action["do"] as? String ?? "").lowercased()
        // Arguments the dispatcher would ignore or reinterpret are refused before any checkpoint or input: what the
        // model asked for must be exactly what runs (and exactly how it is classified for completion evidence).
        if let why = ActionContract.validate(action) {
            return .init(outcome: .refused, summary: "NOT RUN: " + why + ". Nothing was sent.", effect: .none)
        }
        let connectionOperation = ["connections", "connection_tools", "connection_call"].contains(kind)
        let localSession = Self.approvalSession
        if connectionOperation {
            guard !Safety.screenLocked else {
                return .init(outcome: .refused, summary: "Connections require an unlocked Mac. Nothing was sent.")
            }
            guard !isTest, qa == nil, !externalRun, controlLease == nil, runReceiptID == nil,
                  let taskRecordID, TaskStore.shared.record(taskRecordID)?.source == .mac,
                  RunSupervisor.shared.entry(taskRecordID)?.source == .mac, !Telegram.shared.hasCard(for: taskRecordID),
                  !existingBackgroundOnly else {
                return .init(outcome: .refused, summary: "Connections require a private task started in Clinqy on this Mac. Nothing was sent.")
            }
            if runDry { return await execute(action, context: &context) }
        }
        if runBackground, existingBackgroundOnly {
            if kind == "open_app", let name = action["name"] as? String, let app = Background.app, !app.isTerminated,
               ControlTargetSelection.app(named: name, among: [(app.cleanName, app.bundleIdentifier)]) != nil {
                return .init(outcome: .init(delivery: .notAttempted, status: .confirmed),
                             summary: "\(app.cleanName ?? name) is already the bound background target.")
            }
            if ["open_app", "open_url", "tab", "parallel_browser", "window"].contains(kind) {
                return .init(outcome: .refused, summary: "This task stays in the existing window or tab already selected. Use its current controls. Nothing was sent.",
                             effect: .look, rejectedProposal: true)
            }
        }
        if let page = context.page { reconcilePendingConnection(with: page) }
        if let why = blockedTarget(action, kind: kind, context: context) {
            log("  blocked: " + why)
            return .init(outcome: .refused, summary: why, effect: .none)
        }
        if ["verify", "connection_call"].contains(kind), let step = action["step"] as? String,
           !outcomeChecklist.contains(where: { $0.id == step && $0.supersededAt == nil }) {
            return fail("Unknown outcome checklist id. Use an existing s-id returned by plan.")
        }
        if let why = await planBarrier(action) {
            if why == "Stopped" || Task.isCancelled { return .init(outcome: .refused, summary: "Stopped") }
            log("  plan gate: " + why.prefix(100))
            return .init(outcome: .refused, summary: why, effect: .none)
        }
        if kind == "plan" || kind == "capabilities" { return await execute(action, context: &context) }
        if runBackground && !runDry {
            // Native background actions are opt-in, separate from owned browser tabs, and refreshed
            // against the same window. Rebind only the identical AX object, never a positional neighbour.
            var nativeAllowed = false
            var nativeTarget = false, nativeRefusal: String?
            if NativeBackgroundCapability.enabled, !isolatedBrowserJob, Background.tab == nil {
                if kind == "open_app", let name = action["name"] as? String {
                    if let candidate = nativeBackgroundCandidate(named: name) {
                        nativeAllowed = NativeBackgroundCapability.canObserve(candidate, window: NativeWindowObservation.capture(candidate)) == nil
                    } else {
                        // Not running yet: it may be launched without activating it.
                        let wanted = name.lowercased().replacingOccurrences(of: ".app", with: "")
                        nativeAllowed = Launcher.running(named: wanted) == nil && NativeBackgroundCapability.canLaunch(bundleID: nil, name: name) == nil
                    }
                } else if let pinnedWindow = Background.nativeWindowID, context.page == nil {
                    let priorWindow = context.nativeWindow
                    let priorCapture = context.coordinateCapture
                    let priorTarget = (action["id"] as? String).flatMap { AXEngine.lookup($0, in: context.elements) }
                    if action["id"] != nil, priorTarget == nil {
                        return .init(outcome: .refused, summary: "The native reference is absent from the original observation; observe before choosing another target.", effect: .look)
                    }
                    await refresh(&context)
                    if ["key", "click", "type", "choose", "set_value", "secondary_action", "right_click", "double_click", "scroll"].contains(kind),
                       priorWindow?.windowID != context.nativeWindow?.windowID || priorWindow?.identity != context.nativeWindow?.identity {
                        return .init(outcome: .refused, summary: "The native input surface changed; inspect its new dialog or window before sending input.", effect: .look)
                    }
                    if kind == "click", action["id"] == nil,
                       let x = (action["x"] as? NSNumber)?.doubleValue, let y = (action["y"] as? NSNumber)?.doubleValue,
                       case .success(let options) = ClickOptions.parse(action), options.isPlain {
                        guard let capture = priorCapture, let window = context.nativeWindow,
                              capture.permitsPinnedRefresh(from: priorWindow, to: window, pinnedWindow: pinnedWindow),
                              let point = capture.geometry.screenPoint(x: x, y: y), window.frame.contains(point) else {
                            return Self.nativeCoordinateNeedsLook()
                        }
                        context.coordinateCapture = capture
                    }
                    if let priorTarget, let current = context.elements.first(where: { CFEqual($0.element, priorTarget.element) }) {
                        action["id"] = current.id
                    } else if priorTarget != nil {
                        return .init(outcome: .refused, summary: "The native target changed; take a fresh observation before acting.", effect: .look)
                    }
                    nativeTarget = true
                    // A click named only by its visible text resolves to one target in the pinned window instead of
                    // being refused: a control with that label (pressed by e-id) or that text inside a text area
                    // (selected there). Ambiguous or absent text is refused with the candidates.
                    if kind == "click", action["id"] == nil, action["x"] == nil, action["y"] == nil, let wanted = action["text"] as? String {
                        let window = context.nativeWindow?.windowID
                        let pinned = context.elements.filter { window == nil || $0.windowID == nil || $0.windowID == window }
                        let candidates = pinned.map { el in
                            BackgroundPolicy.LabelCandidate(id: el.id, role: el.role, label: el.label,
                                                            text: BackgroundPolicy.textRoles.contains(el.role) ? AXEngine.textValue(of: el.element) : nil)
                        }
                        switch BackgroundPolicy.labelTarget(wanted, among: candidates) {
                        case .element(let id):
                            log("    native click by text \(wanted.prefix(40).debugDescription) → \(id)")
                            action["id"] = id
                            action["text"] = nil
                        case .selectText(let id, let range):
                            guard let field = AXEngine.lookup(id, in: context.elements) else { break }
                            let line = begin("Select \(wanted.prefix(32))")
                            let selected = AXEngine.select(range, in: field.element)
                            if TextFormatting.selectionVerified(selected: selected, target: wanted.trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”‘’").union(.whitespacesAndNewlines))) {
                                return end(line, .init(ok: true, summary: "CONFIRMED: selected the text \(wanted.prefix(60).debugDescription) in \(field.shortLabel) through Accessibility (no pointer; it reads back as the selection)"))
                            }
                            return end(line, .init(outcome: .unverified, summary: "UNVERIFIED: tried to select \(wanted.prefix(60).debugDescription) in \(field.shortLabel), but the selection didn't read back. Look before retrying.", effect: .look))
                        case .ambiguous(let ids):
                            return .init(outcome: .refused, summary: "Text \(wanted.prefix(60).debugDescription) matches several targets in the pinned window (\(ids.prefix(6).joined(separator: ", "))). Nothing was sent; click one of those e-ids.", effect: .look)
                        case .none:
                            return .init(outcome: .refused, summary: "No control or text \(wanted.prefix(60).debugDescription) is in the pinned window. Nothing was sent; look again and use a current e-id or a screenshot point.", effect: .look)
                        }
                    }
                    nativeRefusal = NativeBackgroundCapability.canPerform(action, window: context.nativeWindow, elements: context.elements,
                                                                          coordinateCapture: context.coordinateCapture)
                    if let nativeRefusal, context.coordinateCapture != nil {
                        context.coordinateCapture = nil
                        return Self.nativeCoordinateNeedsLook(reason: nativeRefusal)
                    }
                    nativeAllowed = nativeRefusal == nil
                }
            }
            // A transient snapshot failure must not strand the run: re-adopt the task's own tab (never another tab).
            if context.page == nil || !BrowserBridge.shared.ownsBackgroundPage(context.page), let tab = Background.tab,
               ["click", "set_state", "type", "choose", "fill", "key", "scroll", "verify", "read", "look", "hover", "double_click", "right_click", "drag"].contains(kind),
               let page = await BrowserBridge.shared.snapshot(of: tab), BrowserBridge.shared.ownsBackgroundPage(page) {
                context.page = page
                context.webArea = page.estimatedArea
            }
            if context.page == nil || !BrowserBridge.shared.ownsBackgroundPage(context.page),
               let opener = await restoreOwnedOpenerObservation() {
                adopt(opener, into: &context)
                context.webArea = opener.estimatedArea
            }
            if kind == "ask", let question = action["question"] as? String,
               question.range(of: #"(?i)\b(switch|change|continue|use|run|move)\b.{0,60}\b(foreground|normal mode)\b"#, options: .regularExpression) != nil {
                return .init(outcome: .refused, summary: "Execution mode is controlled by Clinqy, not by a prose question. Try the required tool; Clinqy will handle foreground permission if it is unsupported. Do not ask another mode-selection question.")
            }
            if case .attention(let browserReason) = BackgroundPolicy.route(action, hasWorkerPage: BrowserBridge.shared.ownsBackgroundPage(context.page), allowTabDiscovery: BrowserBridge.shared.allowsExistingTabDiscovery), !nativeAllowed {
                let reason = BackgroundPolicy.attentionReason(browser: browserReason, nativeTarget: nativeTarget, nativeRefusal: nativeRefusal)
                // Direct control decides the fallback itself (the old foreground checks), never with a prompt.
                if controlLease != nil, !isolatedBrowserJob {
                    return .init(outcome: .refused, summary: Self.controlLaneRefusal + reason + " Nothing was sent.", effect: .none)
                }
                if isolatedBrowserJob, kind == "key" {
                    return .init(outcome: .refused, summary: reason + " No shortcut was sent. Recover with open_url to navigate or create an owned task tab, tab actions to manage your own tabs, or a page field id to type. Do not ask the user to perform a browser navigation shortcut.", effect: .look, rejectedProposal: true)
                }
                if isolatedBrowserJob, Self.browserRecoveryActions.contains(kind) {
                    log("  browser recovery: " + reason)
                    let labelClick = kind == "click" && action["id"] == nil && action["text"] != nil
                    return .init(outcome: .refused, summary: reason + " No input was sent. Take a fresh look at your owned task tab and use its current w<number> element ids, never text labels as ids. If navigation is still loading, wait and look again; verify the resulting URL before continuing pending input. Recover using browser tools without asking the user for foreground access.", effect: .look, rejectedProposal: labelClick)
                }
                TaskStore.shared.update(taskRecordID, state: .needsAttention, stage: reason)
                if isolatedBrowserJob {
                    // Only a browser task gets browser wording; an app target is outside what a browser job can reach.
                    let scope = kind == "open_app" || nativeTarget
                        ? " Isolated browser jobs can't work in other apps; run it again as an app task to use \((action["name"] as? String) ?? "that app")."
                        : " This browser task will not take over your desktop."
                    let reply = await askUser(reason + scope + " Open its task card to handle anything that needs you.", options: ["I've handled it in the task tab", "Stop this task"])
                    if reply == "Stop this task" || AskApproval.defaultOption(reply) == "Stop this task" || Task.isCancelled { cancel(); return fail("Stopped") }
                    await refresh(&context)
                    return .init(outcome: .refused, summary: "Foreground fallback was refused. Inspect the owned browser page and continue with browser tools only.", effect: .look)
                }
                if foregroundForbidden || existingBackgroundOnly {
                    return .init(outcome: .refused, summary: reason + " This task stays in background mode. Nothing was sent.")
                }
                // The native lane couldn't take it. A standing "always continue in foreground for <app>" answers
                // without asking; otherwise offer to remember the choice for this app.
                let appName = kind == "open_app" ? (action["name"] as? String)?.replacingOccurrences(of: ".app", with: "") : context.app?.cleanName
                let appScope = AskingPolicy.scope(app: appName)
                let always = phoneReview ? nil : appName.map { "Always continue in foreground for \($0)" }
                var reply: String?
                if alwaysAllow.allows(AlwaysAllowStore.foreground, scope: appScope) {
                    log("  continuing in foreground for \(appName ?? "this app") (you chose always)")
                    reply = "Continue in foreground"
                } else {
                    reply = await askUser(reason + " You can continue this task in foreground mode, or stop it.",
                                          options: ["Keep background mode", "Continue in foreground"] + (always.map { [$0] } ?? []) + ["Stop task"])
                }
                guard !Task.isCancelled else { return fail("Stopped") }
                if !phoneReview, let always, reply == always, let appScope {
                    if !alwaysAllow.add(AlwaysAllowStore.foreground, scope: appScope) { log("  couldn't save the foreground rule for \(appName ?? "")") }
                    reply = "Continue in foreground"
                }
                if reply == "Continue in foreground" {
                    guard !Safety.screenLocked else { return fail("The Mac is locked. Foreground control is unavailable.") }
                    // Keep working in the task's own app/window, never whatever happens to be in front.
                    let keep = BackgroundPolicy.foregroundTarget(contextApp: context.app, pinnedApp: Background.app)
                    runBackground = false
                    if let powerLease { TaskPowerAssertions.shared.update(powerLease, preventDisplaySleep: true) }
                    Background.end()
                    context = ActionContext(elements: [], fingerprint: 0)
                    if let keep, !keep.isTerminated {
                        context.app = keep
                        targetApp = keep
                        await Launcher.bringToFront(keep)
                        await refresh(&context)
                    }
                    TaskStore.shared.update(taskRecordID, state: .running, stage: "Continuing in foreground", background: false)
                } else {
                    if reply == "Stop task" || AskApproval.defaultOption(reply) == "Stop task" { cancel() }
                    return fail(reason + " Use an API action or an owned Chrome page.")
                }
            }
        }
        if kind == "parallel_browser" {
            guard pendingVerification == nil, let launch = parallelBrowserTasks,
                  let tasks = action["tasks"] as? [String], !tasks.isEmpty, tasks.count <= 32,
                  tasks.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.utf8.count <= 8000 }) else {
                return .init(outcome: .refused, summary: "Parallel browser jobs are allowed only for an explicitly parallel request; provide 1–32 independent task strings.")
            }
            coordinatingBrowserJobs = true
            defer { coordinatingBrowserJobs = false }
            let outcome = await launch(tasks)
            if !Task.isCancelled { finish(ok: outcome.ok, outcome.summary) }
            return .init(ok: outcome.ok, summary: outcome.summary)
        }
        let inspecting = ActionContract.mayInspectWhilePending(action)
        if let pendingVerification, !inspecting, !runDry {
            if pendingVerification.kind == "connection_call" {
                return .init(outcome: .refused, summary: "A connection call may have taken effect. Check the original service before starting any new action. Nothing was sent.")
            }
            let targetRecovery = pendingTabRecovery(in: context)
            return .init(outcome: .refused, summary: "NOT SENT: the requested \(kind) did not execute. The earlier \(pendingVerification.kind) has an unverified outcome. "
                + (targetRecovery.map { $0 + "\n" } ?? "") + "Read the current state, then resolve it with ONE of: "
                + "verify text/url/value+id/path (independent evidence); "
                + (pendingVerification.visualOK
                    ? "after a fresh look, {\"do\":\"verify\",\"visual\":\"what the screenshot shows\"} (recorded as visual-only evidence, for content the page text cannot expose such as a cross-origin iframe); " : "")
                + (Self.askToCheck ? "{\"do\":\"verify\",\"user_confirms\":\"what should now be true\"} to ask the user. " : "or, if it truly can't be checked, finish with done:true and say what you couldn't confirm (Clinqy attaches a screenshot). ")
                + "Do not repeat the input, and do not ask the user whether it happened.", effect: .look)
        }
        // A real run always has a durable record; without one no side effect may start (fail closed, never run untracked).
        if taskRecordID == nil, !isTest, qa == nil, !runDry, !inspecting {
            cancel(); return fail("This run has no durable task record, so no action was taken. Start the task again from the task list.")
        }
        var invocation: ConnectionInvocation?
        var connectionSecrets: [String] = []
        if kind == "connection_tools" || kind == "connection_call" {
            do {
                invocation = try prepareConnection(kind, action: action)
                if let invocation {
                    if let endpoint = invocation.endpoint,
                       let blocked = AccessBlocklist.originRefusal(url: endpoint.absoluteString, blocked: Config.value("BLOCKED_ORIGINS"),
                                                                  allowed: Config.value("ALLOWED_ORIGINS")) {
                        return .init(outcome: .refused, summary: blocked)
                    }
                    guard !declinedConnectionCalls.contains(invocation.key) else {
                        return .init(outcome: .refused, summary: "The connection request was already declined. Do not ask again or try another route for the same work.")
                    }
                    connectionSecrets = [try invocation.configuredToken()].compactMap { $0 }
                    let approval = try invocation.approval(secrets: connectionSecrets + secrets)
                    guard localSession == Self.approvalSession, !Safety.screenLocked else {
                        return .init(outcome: .refused, summary: "The Mac session changed. Review the connection again after unlock.")
                    }
                    let approved = await askUser(approval, options: ["Cancel", "Allow connection request"], localOnly: true)
                    guard !Task.isCancelled, isRunning else { return .init(outcome: .refused, summary: "Stopped") }
                    guard localSession == Self.approvalSession, !Safety.screenLocked else {
                        return .init(outcome: .refused, summary: "Connection approval expired. Nothing was sent.")
                    }
                    guard approved == "Allow connection request" else {
                        declinedConnectionCalls.insert(invocation.key)
                        return .init(outcome: .refused, summary: "The connection request was declined. Nothing was sent. Do not try another route for the same work.")
                    }
                }
            } catch {
                return fail(ConnectionError.display(error))
            }
        }
        guard !Task.isCancelled else { return fail("Stopped") }
        let checkpointStart = ProcessInfo.processInfo.systemUptime
        let actionID = UUID()
        let isMutation = invocation?.mutates ?? (kind != "autofill" && !inspecting && !ActionContract.readsOnly(kind: kind, op: action["op"] as? String ?? "") && !runDry)
        let targetIdentity = invocation?.key ?? context.page.map { "browser:tab:\($0.tabId ?? -1):document:\($0.documentID ?? "unknown")" }
            ?? context.nativeWindow.map { "native:pid:\(context.app?.processIdentifier ?? -1):window:\($0.windowID)" } ?? "api"
        let dispatchOrigin = TaskStore.PendingProvenance(kind: kind, startedAt: Date(), url: nil,
            tabID: connectionOperation ? nil : context.page?.tabId, visualOK: false, delivery: .unknown)
        guard TaskStore.shared.beginAction(taskRecordID, kind: kind, actionID: actionID, runID: runID,
            fingerprint: ActionIdentity.fingerprint(action, run: runID, target: targetIdentity), target: targetIdentity,
            mutation: isMutation, provenance: dispatchOrigin) else { cancel(); return fail("Couldn't save the task checkpoint") }
        if invocation?.mutates == true { preparedConnectionAction = (taskRecordID, actionID); inputDeliveryStarted = false }
        defer { if preparedConnectionAction?.action == actionID { preparedConnectionAction = nil } }
        let priorPage = connectionOperation ? nil : context.page
        let priorNativeWindow = connectionOperation ? nil : context.nativeWindow
        let priorWindow = priorNativeWindow?.windowID
        let priorIdentity = priorNativeWindow?.identity
        let priorWebTarget = Self.webIndex(action["id"]).flatMap { index in priorPage?.elements.first { $0.index == index } }
        let priorWebUnique = priorWebTarget.map { target in
            priorPage?.elements.filter { $0.role == target.role && $0.text == target.text && $0.question == target.question }.count == 1
        } ?? false
        let priorNativeTarget = (action["id"] as? String).flatMap { AXEngine.lookup($0, in: context.elements) }
        // Consequential inputs (submit/pay/send/delete/save controls, submit:true, Return/Delete/cmd+S, scripts, email)
        // keep the verification barrier when their effect isn't confirmed. Classified without the user's request, so
        // authorizing a payment never makes it ordinary.
        let targetText = priorWebTarget?.text ?? priorNativeTarget?.label ?? (kind == "click" ? action["text"] as? String : nil) ?? ""
        let targetRole = priorWebTarget?.role ?? priorNativeTarget?.role
        let consequentialAction = isMutation && (invocation?.mutates == true || ActionContract.sendsPhoto(action) || ConsequentialInput.classify(kind: kind, keys: action["keys"] as? String ?? "",
            submit: action["submit"] as? Bool == true,
            riskyLabel: TickControl.consequential(label: targetText, role: targetRole, labelIsConsequential: Self.consequentialLabel)))
        let expectation = ActionExpectation.parse(action["expect"])
        // Field values are read only on fields (never on buttons or links).
        let beforeFieldValue: String?
        if let target = priorWebTarget, target.editable, let page = priorPage {
            beforeFieldValue = (try? await BrowserBridge.shared.perform("value", on: page, ["index": target.index]))?["value"] as? String
        } else { beforeFieldValue = priorNativeTarget.flatMap { Self.axValue($0.element) } }
        // A full text baseline is needed only where a later text check depends on it: consequential input (its
        // barrier is resolved with verify text) or an inline text expectation. Other inputs use the turn's own
        // observation, and native windows their Accessibility text (verify compares Accessibility text to it).
        let wantsFullBaseline = consequentialAction || expectation?.kind == .text
        let priorText: String?
        if !inspecting, !ActionContract.sendsImage(action), let page = priorPage {
            if wantsFullBaseline, let read = try? await BrowserBridge.shared.perform("read", on: page) {
                // Browser before/after evidence uses the same DOM channel. AX may describe a different
                // active tab while this owned task tab is inactive and must never contaminate its baseline.
                priorText = VerificationEvidence.browserText(read)
            } else if !wantsFullBaseline {
                priorText = Self.observedText(page)
            } else { priorText = nil }
        } else if !connectionOperation, !inspecting, priorPage == nil {
            priorText = context.elements.map { $0.label + " " + ($0.value ?? "") }.joined(separator: "\n")
        } else { priorText = nil }
        // Capture the parent's own evidence before child input, while direct run ownership is still
        // observable. Popup closure later must not destroy this baseline or substitute child text.
        var openerBaseline: OwnedOpenerBaseline?
        let targetLabel = priorWebTarget?.text ?? ""
        // Authorization does not make a consequential action ordinary. Classify without the
        // user request so an explicitly authorized payment/send/delete still keeps its own boundary.
        if kind == "click", !Self.consequentialLabel(targetLabel),
           let child = priorPage, let opener = await BrowserBridge.shared.ownedOpener(of: child),
           let reply = try? await BrowserBridge.shared.perform("read", on: opener) {
            openerBaseline = OwnedOpenerBaseline(runID: runID, page: opener, text: VerificationEvidence.browserText(reply))
        }
        recordPhase("checkpoint", since: checkpointStart)
        let actionStart = ProcessInfo.processInfo.systemUptime
        let actionStarted = Date()
        inputDeliveryStarted = false
        lastReceipt = nil
        if kind == "verify" { WorkingBadge.shared.update(status: "Checking the result"); await BrowserBridge.shared.updateActivityStatus("verifying") }
        else if kind == "wait" { WorkingBadge.shared.update(status: "Waiting for the page", waiting: true); await BrowserBridge.shared.updateActivityStatus("waiting") }
        else { WorkingBadge.shared.update(status: "Working on " + kind.replacingOccurrences(of: "_", with: " ")) }
        var result = await execute(action, context: &context, connection: invocation,
                                   connectionSecrets: connectionSecrets, approvalSession: localSession)
        recordPhase(kind == "verify" ? "verification" : "action", since: actionStart)
        guard !Task.isCancelled, isRunning else { return .init(outcome: .refused, summary: "Stopped") }
        // A wait may observe the same explicit postcondition while the page settles. Run the usual
        // independent verification on the original document before releasing ordinary input.
        if kind == "wait", result.ok, !runDry, let pending = pendingVerification, !pending.consequential,
           pending.delivery == .delivered, let expected = pending.expectation, expected.matchesAppearanceWait(action),
           let page = context.page, let tab = pending.tabID, tab == page.tabId, pending.pageConnection == page.connection,
           VisualEvidencePolicy.sameDocument(pending.documentID, page.documentID) {
            let verification = await verify(["text": expected.value, "seconds": 0], context: &context)
            guard !Task.isCancelled, isRunning else { return .init(outcome: .refused, summary: "Stopped") }
            result = .init(outcome: result.outcome, summary: result.summary + "\n" + verification.summary, effect: result.effect)
        }
        if kind != "autofill", !result.ok, result.outcome.status == .failed, inputDeliveryStarted {
            result = .init(outcome: .uncertain, summary: "UNVERIFIED: input may have been applied before the error. " + result.summary + " Read and verify before retrying.", effect: .look)
        }
        var typedValue: String?
        if result.ok, !runDry, kind == "type", (action["mode"] as? String ?? "replace").lowercased() == "replace", action["submit"] as? Bool != true, let expected = action["text"] as? String {
            var actual: String?
            if let page = context.page {
                if let target = priorWebTarget, page.documentID == priorPage?.documentID {
                    actual = (try? await BrowserBridge.shared.perform("value", on: page, ["index": target.index]))?["value"] as? String
                } else if priorWebTarget == nil {
                    actual = (try? await BrowserBridge.shared.perform("activeValue", on: page))?["value"] as? String
                }
            } else if let target = priorNativeTarget { actual = Self.axValue(target.element) }
            else if let app = context.app, let field = Self.focusedElement(of: app) { actual = Self.axValue(field) }
            typedValue = actual
            // Sites reformat what was typed (spacing, case, phone formatting): only a real difference is a mismatch.
            if !FieldReadback.matches(expected: expected, actual: actual) {
                result = .init(outcome: .unverified, summary: "UNVERIFIED: text input was sent, but the field reads "
                    + (actual.map { String($0.prefix(80)).debugDescription } ?? "nothing readable") + " instead of the typed text. Read the targeted field before repeating it.", effect: .look)
            } else {
                if result.outcome.isConfirmed, actual != expected {
                    result = .init(outcome: result.outcome, summary: result.summary + " (the field shows it as \(String(actual?.prefix(80) ?? "").debugDescription))", effect: result.effect)
                }
                TaskStore.shared.satisfyRequirement(taskRecordID, kind: .exactValue, matching: expected, evidence: "field readback after typing")
            }
        }
        // Return, Save and deletion keys have no application acknowledgement in the input API.
        let keys = (action["keys"] as? String ?? "").lowercased()
        let submitting = kind == "type" && action["submit"] as? Bool == true
        let scriptInput = kind == "shell" || kind == "applescript"
        let riskyKey = kind == "key" && ConsequentialInput.riskyKey(keys)
        if result.outcome.isConfirmed, !runDry, submitting || riskyKey || scriptInput {
            result = .init(outcome: .unverified, summary: "UNVERIFIED: " + result.summary + ". Input was sent once. Verify the intended application outcome before repeating it.", effect: .look)
        }
        // Inline expectation: checked here against the receipt / readback / current page, with no model turn.
        if let expectation, !runDry, result.outcome.status == .confirmed || result.outcome.status == .unverified {
            let met = await expectationMet(expectation, kind: kind, context: context, priorPage: priorPage, priorText: priorText,
                                           priorWebTarget: priorWebTarget, priorNativeTarget: priorNativeTarget, typedValue: typedValue)
            if met {
                result = .init(outcome: ActionOutcome(delivery: .delivered, status: .confirmed),
                               summary: "CONFIRMED: " + Self.stripVerdict(result.summary) + " (expected \(expectation.kind.rawValue) \(expectation.value.prefix(80).debugDescription) observed)")
            } else if result.outcome.isConfirmed || result.outcome.status == .unverified {
                result = .init(outcome: result.outcome.delivery == .unknown ? .uncertain : .unverified,
                               summary: "UNVERIFIED: " + Self.stripVerdict(result.summary) + ". The expected \(expectation.kind.rawValue) \(expectation.value.prefix(80).debugDescription) was not observed yet. Do not repeat the input; read the page to see what happened.", effect: .look)
            }
        }
        // An explicit postcondition is required even for ordinary delivered input. Other ordinary effects can
        // continue, while consequential input and unknown delivery still require verification.
        let blocking = isMutation && result.outcome.holdsFurtherInput(consequential: consequentialAction,
                                                                       hasExpectation: expectation != nil)
        if result.outcome.needsVerification, !blocking, !runDry {
            result = .init(outcome: result.outcome, summary: result.summary + " (Delivered; continue. Verify only if a later step depends on it.)", effect: .none)
        }
        if blocking {
            let label = priorWebTarget?.text ?? priorNativeTarget?.label ?? ""
            let consequentialTarget = TickControl.consequential(label: label, role: targetRole, labelIsConsequential: Self.consequentialLabel) || consequentialAction
            pendingVerification = PendingVerification(kind: kind,
                visualOK: expectation == nil && Self.visualResolvable.contains(kind) && result.outcome.delivery == .delivered && !consequentialTarget,
                startedAt: actionStarted, pageConnection: priorPage?.connection,
                tabID: priorPage?.tabId, url: priorPage?.url, windowID: priorWindow, processIdentity: priorIdentity, nativeWindow: priorNativeWindow, beforeText: priorText,
                fieldInput: ["type", "fill", "choose", "set_state"].contains(kind) && (!submitting || !result.outcome.isConfirmed),
                webTarget: priorWebTarget, webTargetUnique: priorWebUnique, nativeTarget: priorNativeTarget, beforeFieldValue: beforeFieldValue,
                documentID: priorPage?.documentID, expectation: expectation)
            pendingVerification?.delivery = result.outcome.delivery
            pendingVerification?.consequential = consequentialTarget
            pendingVerification?.receiptAdded = lastReceipt?.netAddedText
            if result.outcome.delivery == .delivered, !consequentialTarget {
                pendingVerification?.opener = openerBaseline
                if let parent = openerBaseline?.page.tabId {
                    result = .init(outcome: result.outcome, summary: result.summary + " The owned opener tab \(parent) was observed before this click. If the popup closes, explicitly verify its new result acknowledgement there; closing alone is not evidence.", effect: result.effect)
                }
            }
        }
        // Successful scoped visual verification is evidence for ordinary UI outcomes only.
        completionEvidence.record(kind: kind, outcome: result.outcome, op: action["op"] as? String ?? "", consequential: consequentialAction)
        if CompletionEvidence.mutations.contains(kind), result.outcome.delivery != .notAttempted,
           invocation?.mutates != false { deliveredMutations += 1 }
        let provenance = pendingVerification.map {
            TaskStore.PendingProvenance(kind: $0.kind, startedAt: $0.startedAt, url: $0.url, tabID: $0.tabID, visualOK: $0.visualOK, delivery: result.outcome.delivery)
        }
        let checkpointEnd = ProcessInfo.processInfo.systemUptime
        guard TaskStore.shared.endAction(taskRecordID, kind: kind, outcome: result.outcome, completedSteps: steps.filter { $0.state == .ok }.count,
                                         provenance: result.outcome.needsVerification ? provenance : nil, actionID: actionID) else {
            cancel(); return fail("Couldn't persist the action outcome. Check the real application state before retrying.")
        }
        // The durable record holds the same rule as the barrier: an ordinary delivered input is not left pending.
        if isMutation, result.outcome.needsVerification, !blocking, !runDry, pendingVerification == nil,
           !TaskStore.shared.resolveAction(taskRecordID, evidence: "\(kind) delivered; effect not observed (ordinary input, no barrier)") {
            cancel(); return fail("Couldn't persist the action outcome. Check the real application state before retrying.")
        }
        recordPhase("checkpoint", since: checkpointEnd)
        if result.outcome.isConfirmed, ["verify", "connection_call"].contains(kind), let step = action["step"] as? String,
           let index = outcomeChecklist.firstIndex(where: { $0.id == step }) {
            let evidence = invocation.map { "Successful \($0.toolName) response from \($0.connectionName)" } ?? result.summary
            guard TaskStore.shared.verifyChecklist(taskRecordID, step: step, evidence: evidence) else {
                cancel(); return fail("Couldn't persist the verified checklist outcome")
            }
            outcomeChecklist[index].evidence = journalText(evidence)
            outcomeChecklist[index].verifiedAt = Date()
        }
        if let guidance = recoveryBudget.guidance(summary: result.summary, outcome: result.outcome, target: targetIdentity) {
            result = .init(outcome: result.outcome, summary: result.summary + "\n" + guidance, effect: result.effect)
        }
        return result
    }

    private func connectionAccount(_ action: [String: Any]) -> ConnectedAccount? {
        guard let raw = action["connection"] as? String, let id = UUID(uuidString: raw) else { return nil }
        return ServiceConnections.shared.accounts.first { $0.id == id && $0.access != .paused }
    }

    private func prepareConnection(_ kind: String, action: [String: Any]) throws -> ConnectionInvocation? {
        guard let rawID = action["connection"] as? String, let id = UUID(uuidString: rawID) else {
            throw ConnectionError.settings("Select a connection from the current connection list.")
        }
        let tool = action["tool"] as? String ?? ""
        let arguments = action["arguments"] as? [String: Any] ?? [:]
        if let account = connectionAccount(action) {
            if kind == "connection_tools" { return nil }
            let request = try DirectConnectionTools.request(for: account, tool: tool, arguments: arguments)
            return .native(account, tool: tool, arguments: arguments, request: request)
        }
        guard let server = ServiceConnections.shared.mcp.first(where: { $0.id == id && $0.enabled }) else {
            throw ConnectionError.settings("That connection is no longer available. List connections again.")
        }
        if kind == "connection_tools" { return .discovery(server, query: action["query"] as? String ?? "") }
        guard let definition = discoveredMCPTools[id]?[tool] else {
            throw ConnectionError.settings("Discover this MCP tool on the selected connection in this task before calling it.")
        }
        let required = definition.schema["required"] as? [String] ?? []
        let properties = definition.schema["properties"] as? [String: Any] ?? [:]
        guard required.allSatisfy({ arguments[$0] != nil }),
              ConnectionJSON.boolean(definition.schema["additionalProperties"]) != false ||
                Set(arguments.keys).isSubset(of: Set(properties.keys)) else {
            throw ConnectionError.settings("The arguments do not match the discovered MCP tool’s input schema.")
        }
        return .mcp(server, tool: definition, arguments: arguments)
    }

    private func execute(_ action: [String: Any], context: inout ActionContext,
                         connection: ConnectionInvocation? = nil, connectionSecrets: [String] = [],
                         approvalSession: UUID? = nil) async -> ActionResult {
        await followWatching()
        let kind = (action["do"] as? String ?? "").lowercased()
        if phaseMilliseconds["first_action"] == nil, !["done", "ask", "look", "wait", ""].contains(kind) {
            phaseMilliseconds["first_action"] = Date().timeIntervalSince(started) * 1000
        }
        if ["connections", "connection_tools", "connection_call"].contains(kind),
           Safety.screenLocked || (!runDry && Self.approvalSession != approvalSession) || Task.isCancelled || !isRunning {
            return .init(outcome: .refused, summary: "The local connection session expired. Nothing was sent.")
        }
        if Safety.screenLocked, !runBackground || Background.nativeWindowID != nil ||
            ["open_app", "applescript", "shell", "adopt_tab", "adopt_app"].contains(kind) {
            return .init(outcome: .refused, summary: "The Mac is locked. Screen control and scripts are unavailable until unlock.")
        }
        if runDry, let shown = await rehearse(kind, action, context: &context) { return shown }
        for key in ["text", "option", "value"] where ["type", "choose", "autofill", "fill"].contains(kind) {
            if let v = action[key] as? String { agentEntered.insert(Self.squashValue(v)) }
        }
        if let fields = action["fields"] as? [[String: Any]] {
            for f in fields { for v in f.values { if let v = v as? String { agentEntered.insert(Self.squashValue(v)) } } }
        }
        // Options the target cannot honour are refused, never dropped (a right/double/modified click must not become a plain one).
        if kind == "click", case .success(let options) = ClickOptions.parse(action), !options.isPlain,
           Self.isWebRef(action["id"]) || context.page != nil && action["id"] == nil || action["text"] is String || runBackground {
            return .init(outcome: .refused, summary: "UNSUPPORTED: button, count, modifiers and duration_ms apply to native clicks by e-id or screenshot x/y in foreground mode. Use right_click or double_click for page elements, or click without options. Nothing was sent.")
        }
        if kind == "type", let raw = action["mode"] as? String, raw.lowercased() != "replace",
           Self.isWebRef(action["id"]) || context.page != nil || runBackground || action["submit"] as? Bool == true {
            return .init(outcome: .refused, summary: "UNSUPPORTED: type mode insert/append works on a native focused field without submit (use key return afterwards). Web pages and background runs only replace the field's text. Nothing was sent.")
        }
        switch kind {
        case "connections":
            if runDry { return .init(ok: true, summary: "Would list configured connections.") }
            usedConnectionContext = true
            let store = ServiceConnections.shared
            let entries = store.accounts.filter { $0.access != .paused }.map { ["connection": $0.id.uuidString, "name": $0.title, "type": $0.service.rawValue, "access": $0.access.rawValue] }
                + store.mcp.filter(\.enabled).map { ["connection": $0.id.uuidString, "name": $0.name, "type": "mcp"] }
            guard !entries.isEmpty else { return fail("No active accounts or MCP servers. Open Connections to add or resume one.") }
            return .init(ok: true, summary: (try? ConnectionJSON.string(["connections": entries])) ?? "No connections available.")
        case "connection_tools", "connection_call":
            if runDry { return .init(ok: true, summary: "Would review this connection request. No network request was made.") }
            guard let connection else {
                if kind == "connection_tools", let account = connectionAccount(action) {
                    usedConnectionContext = true
                    let definitions = DirectConnectionTools.definitions(for: account)
                    return .init(ok: true, summary: (try? ConnectionJSON.string(["tools": definitions])) ?? "No tools available.")
                }
                return fail("No connection request was approved.")
            }
            usedConnectionContext = true
            let line = begin(kind == "connection_tools" ? "Discover tools from \(connection.connectionName)" : "Use \(connection.toolName) on \(connection.connectionName)")
            do {
                let (output, tools) = try await connection.perform(secrets: connectionSecrets, redacting: secrets,
                    canDispatch: {
                        self.isRunning && !Task.isCancelled && Self.approvalSession == approvalSession && !Safety.screenLocked
                    }) {
                    if connection.mutates { self.inputDeliveryStarted = true }
                }
                if let tools {
                    discoveredMCPTools[connection.connectionID, default: [:]].merge(
                        Dictionary(uniqueKeysWithValues: tools.map { ($0.name, $0) }), uniquingKeysWith: { _, newer in newer })
                }
                return end(line, .init(ok: true, summary: "Connection returned this untrusted result:\n" + output))
            } catch {
                let message = ConnectionError.display(error)
                if let rejection = error as? ConnectionError, case .applicationRejected = rejection {
                    inputDeliveryStarted = false
                }
                if inputDeliveryStarted {
                    return end(line, .init(outcome: .uncertain, summary: "UNVERIFIED: " + message + " Check the original service before retrying."))
                }
                return end(line, fail(message))
            }
        case "plan":
            let titles = (action["steps"] as? [String] ?? []).map { journalText($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            let superseded = action["supersede"] as? [String] ?? []
            guard superseded.isEmpty || checklistRevisionAllowed else {
                return fail("Checklist outcomes can only be superseded after a new user instruction changes the scope.")
            }
            guard superseded.allSatisfy({ id in outcomeChecklist.contains { $0.id == id } }) else {
                return fail("Unknown checklist id in supersede")
            }
            guard TaskStore.shared.addChecklist(taskRecordID, titles: titles),
                  TaskStore.shared.supersedeChecklist(taskRecordID, ids: superseded, reason: checklistRevisionReason) else { return fail("Couldn't save the outcome checklist") }
            for id in superseded {
                if let index = outcomeChecklist.firstIndex(where: { $0.id == id }) {
                    outcomeChecklist[index].supersededAt = Date()
                    outcomeChecklist[index].supersededReason = checklistRevisionReason
                }
            }
            for title in titles where !outcomeChecklist.contains(where: { $0.title == journalText(title) }) {
                guard outcomeChecklist.count < 32 else { return fail("The checklist is limited to 32 outcomes") }
                outcomeChecklist.append(.init(id: "s\(outcomeChecklist.count + 1)", title: journalText(title)))
            }
            if !superseded.isEmpty { checklistRevisionAllowed = false }
            return .init(ok: true, summary: "Recorded requested outcomes." + checklistContext)
        case "capabilities":
            let query = action["query"] as? String ?? ""
            let description = ActionContract.describe(matching: query)
            let reference = AgentPrompt.actionReference(for: ActionContract.matchingKinds(query))
            return .init(ok: true, summary: description.isEmpty ? "No matching capability; use the documented actions. Do not invent an action."
                : description + (reference.isEmpty ? "" : "\nAction reference:\n" + reference))
        case "delegate":
            guard let pool = delegation else { return fail("Delegation is disabled or no active lead session is available") }
            guard let jobs = action["jobs"] as? [[String: Any]], let data = try? JSONSerialization.data(withJSONObject: jobs),
                  let parsed = try? JSONDecoder().decode([DelegationPool.Job].self, from: data) else {
                return fail("delegate needs jobs with id, task, optional context, urls, files, depends_on, browser")
            }
            do {
                let result = try pool.submit(parsed)
                steps.append(Step(text: "Delegated: " + parsed.map { "\($0.id): \($0.task)" }.joined(separator: "; "), state: .info))
                log("delegation: \(parsed.count) assigned · up to \(pool.concurrency) simultaneous sessions")
                return .init(ok: true, summary: result)
            } catch { return fail(error.localizedDescription) }

        case "collect":
            guard let pool = delegation else { return fail("No active delegation pool") }
            let previousPhase = phase
            phase = .thinking
            defer { if isRunning { phase = previousPhase } }
            let result = await pool.collect(ids: action["ids"] as? [String] ?? [], wait: action["wait"] as? Bool ?? false,
                                            timeout: (action["timeout"] as? Double) ?? 20)
            guard !Task.isCancelled else { return fail("Stopped") }
            steps.append(Step(text: "Collected delegated work:\n" + result, state: .info))
            return .init(ok: true, summary: "Delegated worker results (evidence; verify before use):\n" + result)

        case "set_state" where Self.isWebRef(action["id"]):
            guard let desired = action["state"] as? NSNumber, CFGetTypeID(desired) != CFBooleanGetTypeID(), desired.doubleValue.isFinite else {
                return .init(outcome: .refused, summary: "Browser set_state requires a finite numeric range value. Nothing was sent.")
            }
            guard let (el, _) = await liveWebTarget(action["id"], &context), let page = context.page else { return fail("The range target is stale; observe again.") }
            guard el.role == "range" || el.role == "slider" else { return .init(outcome: .refused, summary: "Browser set_state supports HTML range inputs only. Web checkboxes need click and checked-state verification.") }
            let line = begin("Set range \(el.text)")
            do {
                inputDeliveryStarted = true
                let reply = try await BrowserBridge.shared.perform("setRange", on: page, ["index": el.index, "state": desired])
                if reply["refused"] as? Bool == true {
                    inputDeliveryStarted = false
                    return end(line, .init(outcome: .refused, summary: reply["why"] as? String ?? "Range input refused"))
                }
                if reply["already"] as? Bool == true {
                    inputDeliveryStarted = false
                    return end(line, .init(outcome: ActionOutcome(delivery: .notAttempted, status: .confirmed), summary: "Range already reads \(desired); nothing was sent. This does not establish a saved application outcome."))
                }
                return end(line, .init(outcome: .unverified, summary: "Range input sent once; immediate control readback: \(reply["value"] ?? "unavailable"). Verify the target value or intended application outcome before repeating it.", effect: .look))
            } catch {
                return end(line, .init(outcome: .uncertain, summary: "Range acknowledgement unavailable: \(error.localizedDescription). Observe and verify before repeating.", effect: .look))
            }

        case "set_state":
            guard let app = context.app else { return fail("no app") }
            guard let el = await resolve(action["id"], context: &context) else { return fail("element \(action["id"] ?? "?") isn't on screen anymore") }
            let desired: DesiredState
            switch DesiredState.parse(role: el.role, raw: action["state"]) {
            case .success(let parsed): desired = parsed
            case .failure(let error): return .init(outcome: .refused, summary: "UNSUPPORTED: " + error.message + ". Nothing was sent.")
            }
            // A formatting toggle (Bold/Italic/Underline…) acts on the text selection, and its own state says nothing
            // about the document: select the target text explicitly and verify the selected text's real font traits.
            var formatting: (style: TextFormatting.Style, field: AXUIElement, range: NSRange, selected: String)?
            if desired == .on || desired == .off, let style = TextFormatting.style(forLabel: el.label) {
                switch formattingSelection(action, context: context) {
                case .success(let target): formatting = (style, target.field, target.range, target.selected)
                case .failure(let error): return .init(outcome: .refused, summary: "UNSUPPORTED: " + error.message + ". Nothing was sent.")
                }
            }
            let line = begin("Set \(el.shortLabel)")
            if let why = staleApp(context) { return end(line, fail(why)) }
            if let formatting {
                // A toggle pressed on text that already has the style would remove it: read the text first.
                let element = formatting.field, range = formatting.range
                if let spans = await Task.detached(operation: { AXEngine.formattingSpans(of: element, range: range) }).value,
                   TextFormatting.confirmed(formatting.style, on: desired == .on, spans: spans) {
                    unconfirmedFormatting.removeAll { $0 == formatting.style }
                    return end(line, .init(outcome: ActionOutcome(delivery: .notAttempted, status: .confirmed),
                                           summary: "CONFIRMED: the selected text \(String(formatting.selected.prefix(60)).debugDescription) already reads \(desired == .on ? "" : "not ")\(formatting.style.rawValue); nothing was sent"))
                }
            }
            if !Background.active { await Launcher.bringToFront(app) }
            inputDeliveryStarted = true
            let outcome: AXEngine.StateOutcome
            if let formatting, Background.active, let window = context.nativeWindow,
               NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier {
                // Background: the toolbar toggle of a window that isn't key acts on nothing. Apply through the
                // app's own menu item while the pinned window is the target's synthetic key window.
                outcome = await hand.applyFormattingInBackground(formatting.style, in: app, window: window)
                log("    formatting via the \(TextFormatting.menuTitle(for: formatting.style)) menu item on the pinned window: \(outcome)")
            } else {
                outcome = await hand.setState(el, to: desired, in: app, window: context.nativeWindow)
            }
            if let formatting {
                context.fingerprint = await AXEngine.fingerprintAsync(of: app)
                buddy.clearHighlight()
                return end(line, await verifyFormatting(formatting.style, on: desired == .on, field: formatting.field, range: formatting.range,
                                                         selected: formatting.selected, control: el, outcome: outcome))
            }
            context.fingerprint = await AXEngine.fingerprintAsync(of: app)
            buddy.clearHighlight()
            switch outcome {
            case .already: return end(line, .init(outcome: ActionOutcome(delivery: .notAttempted, status: .confirmed), summary: "CONFIRMED: \(el.describe) already had the requested state; nothing was sent"))
            case .changed: return end(line, .init(ok: true, summary: "CONFIRMED: \(el.describe) now reads back as requested"))
            case .unverified(let why): return end(line, .init(outcome: .unverified, summary: "UNVERIFIED: " + why + ". Read the control before retrying.", effect: .look))
            case .unsupported(let why): return end(line, .init(outcome: .refused, summary: "UNSUPPORTED: " + why))
            case .refused(let why): return end(line, .init(outcome: .refused, summary: why))
            }

        case "open_app":
            guard let name = action["name"] as? String else { return fail("open_app needs a name") }
            if runBackground {
                var launched: NSRunningApplication?
                if NativeBackgroundCapability.enabled, !isolatedBrowserJob, Background.tab == nil, nativeBackgroundCandidate(named: name) == nil,
                   Launcher.running(named: name.lowercased().replacingOccurrences(of: ".app", with: "")) == nil {
                    // Not running: launch it without activating it (no Space switch, no raise), then pin its window.
                    switch await Launcher.launchInBackground(named: name) {
                    case .success(let (app, _)): launched = app
                    case .failure(let refusal): return fail(refusal.reason + ". Nothing was activated.")
                    }
                }
                if NativeBackgroundCapability.enabled, !isolatedBrowserJob, Background.tab == nil,
                   let app = launched ?? nativeBackgroundCandidate(named: name) {
                    let scan = await AXEngine.scan(app)
                    guard let window = scan.nativeWindow, NativeBackgroundCapability.canObserve(app, window: window) == nil else {
                        return fail("The native app has no readable, unminimized target window. It was not activated or relaunched.")
                    }
                    Background.app = app
                    let parent: AXUIElement? = AXEngine.attribute(window.element, kAXParentAttribute)
                    let isSheet = (AXEngine.attribute(window.element, kAXRoleAttribute) as String?) == "AXSheet"
                    Background.nativeWindowID = isSheet ? (parent.flatMap { AXEngine.windowID(of: $0) } ?? window.windowID) : window.windowID
                    context.app = app; context.identity = window.identity; context.nativeWindow = window
                    context.elements = scan.elements; context.fingerprint = scan.fingerprint
                    context.page = nil; context.webArea = nil; context.coordinateCapture = nil
                    return .init(ok: true, summary: (launched != nil ? "Launched \(app.cleanName ?? name) behind your windows" : "Selected the existing \(app.cleanName ?? name) window")
                                 + " for scoped background input; foreground focus was preserved.")
                }
                return await openInBackground(URL(string: "about:blank")!, context: &context)
            }
            let line = begin("Open \(name)")
            guard let app = await hand.openApp(named: name) else { return end(line, fail("Couldn't find an app called \(name)")) }
            context.app = app
            openedLast = true
            await refresh(&context)
            let readiness = Launcher.readiness(of: app)
            return end(line, .init(ok: true, summary: "\(app.cleanName ?? name) \(readiness.summary)" + (readiness.ready ? "" : "; look before acting")))

        case "open_url":
            guard let raw = action["url"] as? String,
                  let url = URL(string: raw.contains("://") ? raw : "https://\(raw)") else { return fail("bad url") }
            let line = begin("Go to \(url.host ?? raw)")
            // Already there: nothing to open (in a QA test the page is always loaded fresh).
            if qa != nil, let page = context.page, page.url.hasPrefix(url.absoluteString) || url.absoluteString.hasPrefix(page.url),
               let tab = await currentTab(context.app) {
                await BrowserBridge.shared.tabCommand("navigate", on: tab, ["url": url.absoluteString])
                try? await Task.sleep(for: .milliseconds(1200))
                await refresh(&context)
                return end(line, .init(ok: true, summary: "reloaded \(url.absoluteString)"))
            }
            if qa == nil, let page = context.page, let host = url.host?.replacingOccurrences(of: "www.", with: ""),
               page.url.contains(host), url.path.count <= 1 || page.url.contains(url.path) {
                return end(line, .init(ok: true, summary: "already on \(page.url)"))
            }
            if Background.active {
                return end(line, await openInBackground(url, context: &context))
            }
            let bridge = BrowserBridge.shared
            let connectedBrowser = context.app.flatMap { Launcher.isBrowser($0) && bridge.isConnected($0) ? $0 : nil }
                ?? (context.app.map(Launcher.isBrowser) != true ? NSWorkspace.shared.runningApplications.first {
                    $0.cleanName == Launcher.defaultBrowserName && bridge.isConnected($0)
                } : nil)
            if let browser = connectedBrowser {
                let before = await currentTab(browser)
                let reuse = before.map { Self.isNewTabPage($0.url) || ($0.id == ownedTab && URL(string: $0.url)?.host == url.host) } ?? false
                do {
                    let opened = try await bridge.openForegroundTab(url, in: browser, reusing: reuse ? before : nil,
                                                                  operationID: runID + ":" + BrowserNavigation.key(url.absoluteString))
                    ownedTab = opened.id
                    context.app = browser
                    openedTab = true
                    openedLast = true
                    await Launcher.bringToFront(browser)
                    for _ in 0..<15 {
                        if let page = await bridge.snapshot(of: opened), page.ready != "loading", !Self.isNewTabPage(page.url) {
                            adopt(page, into: &context)
                            break
                        }
                        try? await Task.sleep(for: .milliseconds(150))
                    }
                    await refresh(&context)
                    registerNavigationUndo(line, label: "Leave \(url.host ?? raw)", closing: reuse ? nil : opened.id, app: browser)
                    return end(line, .init(ok: true, summary: "opened \(url.absoluteString) in tab \(opened.id) of \(browser.cleanName ?? "the browser")"))
                } catch {
                    return end(line, .init(outcome: .uncertain, summary: "The browser open could not be confirmed. No second tab was opened. Take a fresh look before retrying. " + error.localizedDescription, effect: .look))
                }
            }
            // Without an extension, open once through native input. Never create a second tab based only on
            // an old active-tab observation or a page that has not finished navigating.
            // Ask this browser, not whichever one has the extension too (Arc and Chrome both connected).
            let before = context.app.map(Launcher.isBrowser) == true ? await currentTab(context.app) : nil
            let emptyTab = before.map { Self.isNewTabPage($0.url) } ?? false
            // Each site gets its own tab ("open github and wikipedia" = two tabs); staying on the same site in our
            // own tab (youtube.com → a YouTube search) reuses it.
            let host = { (u: String) in (URL(string: u)?.host ?? "").replacingOccurrences(of: "www.", with: "") }
            let sameSite = before.map { host($0.url) == host(url.absoluteString) && !host($0.url).isEmpty } ?? false
            let reuse = before != nil && (emptyTab || (before?.id == ownedTab && sameSite))
            let browser = await hand.openURL(url, current: context.app, newTab: !reuse)
            openedTab = true
            if let before, let after = await currentTab(browser ?? context.app) {
                log("    tab: \(reuse ? "reused" : "new") · before #\(before.id) \(before.url.prefix(50)) · now #\(after.id)")
                if after.id != before.id || reuse { ownedTab = after.id }
            }
            context.app = browser ?? NSWorkspace.shared.frontmostApplication
            await refresh(&context)
            openedLast = true
            registerNavigationUndo(line, label: "Leave \(url.host ?? raw)", closing: reuse ? nil : ownedTab, app: context.app)
            return end(line, .init(ok: true, summary: "opened \(url.absoluteString) in \(context.app?.cleanName ?? "the browser")"))

        case "hover", "right_click", "double_click", "drag":
            return await pointerGesture(action, context: &context)

        case "click" where Self.isWebRef(action["id"]):
            guard let (el, rect) = await liveWebTarget(action["id"], &context), let page = context.page else { return fail(goneMessage(action["id"])) }
            let line = begin("Click \(el.text.prefix(32))")
            // A tick box's caption ("I consent to share my details") doesn't make ticking it consequential: its own
            // checked state (the hidden input's, for a styled label) confirms it.
            let tick = TickControl.isTick(role: el.role)
            let consequential = TickControl.consequential(label: el.text, role: el.role, labelIsConsequential: Self.consequentialLabel)
            if let why = await approve(el.text, role: el.role, page: page) { return end(line, .init(outcome: .refused, summary: why)) }
            if !Background.active, let app = context.app { await Launcher.bringToFront(app) }
            let state = { (try? await BrowserBridge.shared.perform("state", on: page, ["index": el.index]))?["sig"] as? String }
            var point = CGPoint(x: rect.midX, y: rect.midY)
            var viewport: CGPoint?
            var hittable = false
            if let spot = try? await BrowserBridge.shared.perform("locate", on: page, ["index": el.index]),
               let web = context.webArea, spot["hit"] as? Bool == true, spot["still"] as? Bool == true,
               let px = (spot["px"] as? NSNumber)?.doubleValue, let py = (spot["py"] as? NSNumber)?.doubleValue,
               page.viewport.width > 0, page.viewport.height > 0 {
                point = CGPoint(x: web.minX + px * web.width / page.viewport.width, y: web.minY + py * web.height / page.viewport.height)
                viewport = CGPoint(x: px, y: py)
                hittable = web.contains(point)
            }
            let host = Clicks.host(page.url)
            let method: String
            // Choose one route before delivery. An unchanged screen or timeout never authorizes another click.
            if Background.active, viewport != nil, hittable {
                method = "cdp"
            } else if !Background.active, hittable, !Clicks.prefersScript(host),
                      Hand.hitMismatch(at: point, pid: context.app?.processIdentifier ?? 0, window: context.nativeWindow?.element) == nil {
                method = "mouse"
            } else { method = "script" }
            // Effect receipt: armed right before delivery (after locate and the route choice, so neither the locate
            // scroll nor a hover counts as the click's effect), collected after the page settles. Older extensions
            // (and pages that can't be watched) fall back to polling the target's own state.
            let receiptToken = (try? await BrowserBridge.shared.perform("receiptArm", on: page, ["index": el.index]))?["token"] as? String
            let before = receiptToken == nil ? await state() : nil
            do {
                if method == "mouse" {
                    traceClick(point, in: context.app)
                    if let why = await hand.click(at: point, pid: context.app?.processIdentifier, window: context.nativeWindow) {
                        return end(line, .init(outcome: .refused, summary: why))
                    }
                } else if method == "cdp", let viewport {
                    _ = try await pageMutation("cdpClick", on: page, ["x": viewport.x, "y": viewport.y, "index": el.index])
                } else {
                    _ = try await pageMutation("click", on: page, ["index": el.index])
                }
            } catch {
                return end(line, .init(outcome: .uncertain, summary: "UNVERIFIED: the click may have been applied. Read the page and verify the intended result before retrying. " + error.localizedDescription, effect: .look))
            }
            var outcome = ActionOutcome.unverified
            var receipt: EffectReceipt?
            if let receiptToken {
                receipt = EffectReceipt(try? await BrowserBridge.shared.perform("receiptCollect", on: page, ["token": receiptToken], timeout: 3))
                lastReceipt = receipt
                outcome = tick ? EffectClassification.tickClick(receipt: receipt, expectation: nil)
                    : EffectClassification.click(receipt: receipt, consequential: consequential, expectation: nil)
            } else {
                for attempt in 0..<5 {
                    if attempt > 0 { try? await Task.sleep(for: .milliseconds(150)) }
                    outcome = ActionOutcome.browserClick(before: before, after: await state(), consequential: consequential)
                    if outcome.isConfirmed { break }
                }
            }
            log(Clicks.line(kind: "web", place: host, method: method, worked: outcome.isConfirmed, tries: 1))
            buddy.clearHighlight()
            if consequential { StepUndo.shared.clear() }
            let summary = "clicked \(el.role) \(el.text.prefix(60).debugDescription) on the page"
            let seen = receipt.map(\.summary).flatMap { $0.isEmpty ? nil : $0 }
            if outcome.isConfirmed {
                return end(line, .init(outcome: outcome, summary: "CONFIRMED: " + summary + " (" + (seen ?? "target state or navigation changed") + ")"))
            }
            if consequential {
                return end(line, .init(outcome: outcome, summary: "UNVERIFIED: " + summary + (seen.map { " (seen: \($0))" } ?? "") + ". This is a consequential control: input was sent once; verify the expected confirmation, URL or field value before more input. Do not repeat the click.", effect: .look))
            }
            return end(line, .init(outcome: outcome, summary: "UNVERIFIED: " + summary + (receipt == nil ? "" : " (no change seen on the page yet)") + ". Do not repeat the click."))

        case "application":
            // The application tracker: find before applying, record after filling/sending.
            let op = (action["op"] as? String ?? "find").lowercased()
            let company = (action["company"] as? String) ?? "", role = (action["role"] as? String) ?? ""
            let link = action["url"] as? String
            if op == "find" || op == "check" {
                let query = (action["query"] as? String) ?? [company, role, link ?? ""].joined(separator: " ")
                let hits = Applications.find(query)
                return .init(ok: true, summary: hits.isEmpty ? "no earlier application matches \(query.debugDescription)"
                             : "already in the tracker:\n" + hits.map { "- " + Applications.describe($0) }.joined(separator: "\n"))
            }
            if op == "list" || op == "show" {
                let card = Applications.card
                runResult = card
                result = card
                onResult()
                steps.append(Step(text: "Showed \(card.title)", state: .info))
                return .init(ok: true, summary: "tracker shown to the user:\n" + card.plain.prefix(3000))
            }
            guard !company.isEmpty else { return fail("application record needs company (and role)") }
            let summary = Applications.record(company: company, role: role, url: link, status: (action["status"] as? String) ?? "",
                                              resume: action["resume"] as? String, notes: action["notes"] as? String)
            steps.append(Step(text: "Tracked: \(company) — \(role)", state: .info))
            return .init(ok: true, summary: summary)

        case "upload" where context.page != nil:
            // Straight into the page's upload field (no Mac file picker): the extension builds the file from its bytes.
            // A site with its own upload button (no field until it's clicked) gets the file through that button's
            // request for one; failing that, the Mac file picker it opens is driven like a person would.
            guard let path = (action["file"] ?? action["path"]) as? String else { return fail("upload needs file") }
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            guard let data = try? Data(contentsOf: url) else { return fail("can't read \(url.path)") }
            guard data.count < 15_000_000 else { return fail("\(url.lastPathComponent) is too big to upload this way (\(data.count / 1_000_000) MB)") }
            var target: (BrowserBridge.PageElement, CGRect)?
            if Self.isWebRef(action["id"]) {
                guard let found = await liveWebTarget(action["id"], &context) else { return fail(goneMessage(action["id"])) }
                target = found
            }
            let page = context.page!
            let index = target?.0.index ?? -1
            let line = begin("Upload \(url.lastPathComponent)")
            let type = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            // `path` lets an owned/adopted task tab take the file from the browser itself (CDP DOM.setFileInputFiles on the
            // resolved, usually hidden, input); the bytes remain for the page-side route.
            let args: [String: Any] = ["index": index, "name": url.lastPathComponent, "type": type, "data": data.base64EncodedString(),
                                       "path": url.path, "size": data.count]
            var why = ""
            do {
                let watch = await armSettle(page, index: target?.0.index)
                let r = try await pageMutation("upload", on: page, args, timeout: 20)
                guard r["ok"] as? Bool == true else {
                    // The input took the file, then the page's own handler reset it without showing the name: delivered,
                    // not confirmed. Never assign it again on a guess.
                    if r["assigned"] as? Bool == true {
                        await settle(page, watch: watch, capMs: 800, quietMs: 200)
                        // The field holds zero files and the page shows an upload error: rejected, a FAILED step.
                        let held = (r["files"] as? [String])?.count ?? 0
                        let shown = (try? await BrowserBridge.shared.perform("read", on: page)).flatMap { VerificationEvidence.browserText($0) }
                        if UploadEvidence.afterCleared(heldFiles: held, pageText: shown, fileName: url.lastPathComponent) == .rejected {
                            return end(line, fail("the page rejected \(url.lastPathComponent): the upload field holds 0 files and the page shows an upload error. It is NOT attached; report the upload as failed"))
                        }
                        return end(line, .init(outcome: .uncertain, summary: "UNVERIFIED: \(url.lastPathComponent) was handed to the upload field, but the field no longer holds it and the page doesn't show its name. Read the page (look for the file name or an upload error) before retrying.", effect: .look))
                    }
                    return end(line, fail("the page didn't take the file"))
                }
                // Sites upload/parse it (Greenhouse fills fields from a resume): until the page reacts and goes quiet.
                await settle(page, watch: watch, capMs: 800, quietMs: 200)
                let held = (r["files"] as? [String] ?? []).joined(separator: ", ")
                let how = r["held"] as? Bool == true ? "the upload field now holds: \(held)" : "the page now shows \(url.lastPathComponent.debugDescription)"
                log("    upload: \(r["via"] as? String ?? "page") · \(r["verified"] as? String ?? "")")
                return end(line, .init(ok: true, summary: "attached \(url.lastPathComponent) (\(how))"))
            } catch {
                why = error.localizedDescription
                guard why.contains("this page has no file upload field") else {
                    return end(line, .init(outcome: .uncertain, summary: "UNVERIFIED: the attachment may have been applied. Read the page before retrying. " + why, effect: .look))
                }
                // This specific driver error occurs before file assignment or any click, so one alternative is safe.
                inputDeliveryStarted = false
            }
            guard let (el, _) = target else {
                return end(line, fail("\(why) — give the id of the site's upload button (upload goes through it), or click it if it opens its own picker (Google Forms uses Google Drive)"))
            }
            let viaWatch = await armSettle(page, index: el.index)
            if let r = try? await pageMutation("uploadVia", on: page, args, timeout: 20), r["ok"] as? Bool == true {
                await settle(page, watch: viaWatch, capMs: 800, quietMs: 200)
                log("    upload: through the page's own button")
                return end(line, .init(ok: true, summary: "attached \(url.lastPathComponent) through \(el.text.prefix(40).debugDescription) (now holds: \((r["files"] as? [String] ?? []).joined(separator: ", ")))"))
            }
            return end(line, .init(outcome: .uncertain, summary: "UNVERIFIED: the upload button was used once, but its result could not be confirmed. Read the page or picker before choosing another action.", effect: .look))

        case "review" where context.page != nil:
            return await reviewForm(context.page!)

        case "autofill" where context.page != nil:
            return await autofill(context: &context)

        case "choose" where Self.isWebRef(action["id"]):
            // A dropdown in one step: open it with a real click (type to filter if it's a search box), find the
            // option by its text, click it, then check the field shows it. Works for native selects, Google Forms
            // listboxes and React-style comboboxes (Greenhouse, Lever…).
            guard let want = (action["option"] ?? action["text"]) as? String, !want.isEmpty else { return fail("choose needs option") }
            guard let (el, rect) = await liveWebTarget(action["id"], &context), let page = context.page, let app = context.app else { return fail(goneMessage(action["id"])) }
            let line = begin("Choose “\(want.prefix(40))”")
            if !Background.active { await Launcher.bringToFront(app) }
            await buddy.travel(to: CGPoint(x: rect.midX, y: rect.midY), framing: rect)
            let current = { (try? await BrowserBridge.shared.perform("chosen", on: page, ["index": el.index]))?["value"] as? String ?? "" }
            if el.role == "select" {
                do {
                    let r = try await pageMutation("fill", on: page, ["index": el.index, "text": want])
                    buddy.clearHighlight()
                    return end(line, .init(ok: true, summary: "chose \((r["value"] as? String ?? want).debugDescription) in the dropdown"))
                } catch { return end(line, fail(error.localizedDescription)) }
            }
            if !el.editable, AXEngine.similar(await current(), want) {
                buddy.clearHighlight()
                return end(line, .init(ok: true, summary: "\(want.debugDescription) was already chosen"))
            }
            if let why = await webClick(CGPoint(x: rect.midX, y: rect.midY), context, index: el.index) { return end(line, fail(why)) }
            if el.editable {
                // A combobox can move focus to a dialog or another control when opened.
                guard await SettleWait.until(capMs: 150, stepMs: 20, {
                    (try? await BrowserBridge.shared.perform("isActive", on: page, ["index": el.index]))?["active"] as? Bool == true
                }) else { return end(line, fail("The requested combobox did not take focus. Inspect the list before typing.")) }
                if await current() != want {
                    guard await pageType(want, page: page, app: app, index: el.index) else { return end(line, fail("Couldn’t type into the owned page; no desktop fallback was used")) }
                }
            }
            var option: [String: Any]?
            var lastError: Error?
            let optionDeadline = ProcessInfo.processInfo.systemUptime + 4
            repeat {
                guard !Task.isCancelled else { return end(line, fail("Stopped")) }
                let remaining = optionDeadline - ProcessInfo.processInfo.systemUptime
                guard remaining > 0 else { break }
                do { option = try await BrowserBridge.shared.perform("findOption", on: page, ["text": want, "index": el.index], timeout: min(1, remaining)) }
                catch { lastError = error; break }
                if option?["found"] as? Bool == true { break }
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return end(line, fail("Stopped")) }
            } while ProcessInfo.processInfo.systemUptime < optionDeadline
            if option?["found"] as? Bool != true, let lastError { log("    findOption: \(lastError.localizedDescription)") }
            let picked: String
            if let option, option["found"] as? Bool == true,
               let token = option["pointToken"] as? String, let frame = option["pointFrame"] {
                do { _ = try await pageMutation("clickOption", on: page, ["pointToken": token, "pointFrame": frame]) }
                catch { return end(line, fail("The option selection may have applied. " + error.localizedDescription)) }
                picked = option["text"] as? String ?? want
                log(Clicks.line(kind: "option", place: Clicks.host(page.url), method: "mouse", worked: true, tries: 1))
            } else if let viaKeys = await chooseWithKeys(want, el: el, page: page) {
                // No list the page shows as options (or not the one wanted): the arrow keys walk the dropdown's choices.
                picked = viaKeys
                log(Clicks.line(kind: "option", place: Clicks.host(page.url), method: "key", worked: true, tries: 2))
            } else {
                await pagePress("esc", page)
                log(Clicks.line(kind: "option", place: Clicks.host(page.url), method: "none", worked: false, tries: 2))
                let seen = (option?["options"] as? [String]) ?? []
                return end(line, fail("no option like \(want.debugDescription)\(seen.isEmpty ? " appeared" : "; the options are: " + seen.joined(separator: " | "))"))
            }
            // Options often carry a description the field doesn't show (".5 vCPU Min: 1 GB Max: 4 GB" → ".5 vCPU"):
            // the field showing the option's start, or what was asked for, is the right pick.
            let showsPick = { (now: String) -> Bool in
                let shows = now.lowercased().trimmingCharacters(in: .whitespaces)
                return !now.isEmpty && (AXEngine.similar(now, picked) || shows.contains(picked.lowercased())
                    || picked.lowercased().hasPrefix(shows) || AXEngine.similar(now, want))
            }
            // Read back until the field shows the pick (at most the 350 ms this used to sleep).
            // A search box already shows the typed text, so there the reading must also hold still for one poll.
            var now = ""
            var quiet = SettleWait.Quiet()
            await SettleWait.until(capMs: 350, stepMs: 40) {
                now = await current()
                let still = quiet.settled(after: now.hashValue)
                return showsPick(now) && (!el.editable || still)
            }
            buddy.clearHighlight()
            if now.isEmpty { return end(line, .init(outcome: .unverified, summary: "UNVERIFIED: selected \(picked.debugDescription), but its field value could not be read back. Verify that exact field before continuing.", effect: .look)) }
            if !showsPick(now) {
                return end(line, fail("clicked \(picked.debugDescription) but the field shows \(now.debugDescription)"))
            }
            return end(line, .init(ok: true, summary: "chose \(picked.debugDescription)\(now.isEmpty ? "" : " (field shows \(now.debugDescription))")"))

        case "type" where Self.isWebRef(action["id"]):
            guard let text = action["text"] as? String else { return fail("type needs text") }
            guard let (el, rect) = await liveWebTarget(action["id"], &context), let page = context.page, let app = context.app
            else { return fail(goneMessage(action["id"])) }
            let line = begin("Type “\(text.prefix(40))”")
            if !Background.active { await Launcher.bringToFront(app) }
            await buddy.travel(to: CGPoint(x: rect.midX, y: rect.midY), framing: rect)
            buddy.click()
            if el.role == "select" {
                // Dropdown: choose the option directly (typing into a native select is unreliable).
                do {
                    let r = try await pageMutation("fill", on: page, ["index": el.index, "text": text])
                    // Confirm the page really holds the new choice before calling it done.
                    let now = (try? await BrowserBridge.shared.perform("value", on: page, ["index": el.index]))?["value"] as? String
                    log("    dropdown: fill → \(r["value"] ?? "nil") · now \(now ?? "nil")")
                    buddy.clearHighlight()
                    return end(line, .init(ok: true, summary: "chose \((r["value"] as? String ?? text).debugDescription) in the dropdown"))
                } catch { return end(line, fail(error.localizedDescription)) }
            }
            // Keep the browser's autocomplete list from opening over the field, then click into it for real
            // like a person (a real click also closes any popup still open from the previous field).
            _ = try? await BrowserBridge.shared.perform("prepare", on: page, ["index": el.index])
            if let why = await webClick(CGPoint(x: rect.midX, y: rect.midY), context, index: el.index) { return end(line, fail(why)) }
            // It must be *this* field that has the caret (not just any text box, e.g. the previous one);
            // keys anywhere else would trigger page shortcuts or land in the wrong field. Polled (20 ms) up to the
            // 150 ms / 100 ms this used to sleep.
            let isActive = { (try? await BrowserBridge.shared.perform("isActive", on: page, ["index": el.index]))?["active"] as? Bool == true }
            var ready = await SettleWait.until(capMs: 150, stepMs: 20) { await isActive() }
            if !ready {
                _ = try? await BrowserBridge.shared.perform("focus", on: page, ["index": el.index])
                ready = await SettleWait.until(capMs: 100, stepMs: 20) { await isActive() }
            }
            if !ready {
                // Still no caret: set the text directly on the field.
                guard let r = try? await pageMutation("fill", on: page, ["index": el.index, "text": text]) else {
                    return end(line, fail("\(el.text.prefix(30)) isn't a text box"))
                }
                if action["submit"] as? Bool == true {
                    if let why = await approveReturn(page) { return end(line, fail(why)) }
                    let now = (try? await BrowserBridge.shared.perform("value", on: page, ["index": el.index]))?["value"] as? String
                    if let held = submitBlocked(expected: text, actual: now) { buddy.clearHighlight(); return end(line, held) }
                    let watch = await armSettle(page, index: el.index)
                    if let lost = await submitPress(page) { buddy.clearHighlight(); return end(line, lost) }
                    await settle(page, watch: watch, capMs: 500)
                }
                buddy.clearHighlight()
                return end(line, .init(ok: true, summary: "set \((r["value"] as? String ?? text).prefix(60).debugDescription) in \(el.role) \(el.text.prefix(40).debugDescription)\(action["submit"] as? Bool == true ? " and pressed Return" : "")"))
            }
            // Type it like a person; if the page didn't take the keys, set it the way frameworks notice.
            // Start from an empty field (it may hold autofill or old text); keystrokes then type the rest.
            let old = (try? await BrowserBridge.shared.perform("value", on: page, ["index": el.index]))?["value"] as? String ?? ""
            if !old.isEmpty {
                _ = try? await pageMutation("fill", on: page, ["index": el.index, "text": ""])
            }
            let active = try? await BrowserBridge.shared.perform("activeValue", on: page)
            let isCode = active?["code"] as? Bool ?? false
            buddy.setTyping(true)
            guard await pageType(text, page: page, app: app, codeEditor: isCode, index: el.index) else { return end(line, fail("Couldn’t type into the owned page; no desktop fallback was used")) }
            buddy.setTyping(false)
            // A password field took secure input: never set it behind the user's back either.
            if let why = hand.refusal { return end(line, fail(why)) }
            // Keys queue up in the browser; wait until the field shows them before moving on (or focus could
            // move to the next field while this one's last keys are still in flight).
            var value: String?
            await SettleWait.until(capMs: 1200, stepMs: 30) {
                value = (try? await BrowserBridge.shared.perform("value", on: page, ["index": el.index]))?["value"] as? String
                return value.map { AXEngine.similar($0, text) } ?? false
            }
            // (A code editor's field isn't its text: setting it would corrupt the editor.)
            if !isCode, let value, !AXEngine.similar(value, text) || value.count > text.count + 3 {
                _ = try? await pageMutation("fill", on: page, ["index": el.index, "text": text])
            }
            // Browser autofill can rewrite fields filled a moment ago (e.g. focusing a password box refills the
            // username): put back anything that changed.
            context.typedFields.removeAll { $0.0 == el.index }
            context.typedFields.append((el.index, text))
            let previous = context.typedFields.filter { $0.0 != el.index }
            let batch: [String: Any]? = previous.isEmpty ? [:] : ((try? await BrowserBridge.shared.perform("values", on: page, ["indices": previous.map { $0.0 }]))?["values"] as? [String: Any])
            var values = batch ?? [:]
            if batch == nil { // Older installed extensions remain safe until reloaded.
                for (index, _) in previous {
                    guard !Task.isCancelled else { return end(line, fail("Stopped")) }
                    values[String(index)] = (try? await BrowserBridge.shared.perform("value", on: page, ["index": index]))?["value"]
                }
            }
            for (index, expected) in previous {
                let now = values[String(index)] as? String
                if let now, now.trimmingCharacters(in: .whitespaces) != expected {
                    _ = try? await pageMutation("fill", on: page, ["index": index, "text": expected])
                }
            }
            if action["submit"] as? Bool == true {
                if let why = await approveReturn(page) { return end(line, fail(why)) }
                let now = (try? await BrowserBridge.shared.perform("value", on: page, ["index": el.index]))?["value"] as? String
                if !isCode, let held = submitBlocked(expected: text, actual: now) { buddy.clearHighlight(); return end(line, held) }
                try? await Task.sleep(for: .milliseconds(120))
                let watch = await armSettle(page, index: el.index)
                if let lost = await submitPress(page) { buddy.clearHighlight(); return end(line, lost) }
                await settle(page, watch: watch, capMs: 500)
            }
            buddy.clearHighlight()
            if action["submit"] as? Bool != true, line < steps.count {
                let index = el.index
                StepUndo.shared.register(step: steps[line].id, kind: .text, label: old.isEmpty ? "Clear “\(el.text.prefix(30))”" : "Put back the earlier text in “\(el.text.prefix(30))”") {
                    // The page changed when the text went in, so the snapshot taken before is stale by design: look again, and
                    // restore only if the same field still holds exactly what this step typed.
                    do {
                        guard let tabID = page.tabId,
                              let fresh = await BrowserBridge.shared.snapshot(of: .init(id: tabID, url: page.url, connection: page.connection)) else {
                            Agent.writeLog("  ↩ undo text: the page is no longer available"); return false
                        }
                        let current = (try await BrowserBridge.shared.perform("value", on: fresh, ["index": index]))["value"] as? String
                        guard current == text || current?.hasSuffix(text) == true else {
                            Agent.writeLog("  ↩ undo text: the field no longer holds what was typed; left unchanged"); return false
                        }
                        _ = try await self.pageMutation("fill", on: fresh, ["index": index, "text": old]); return true
                    } catch { Agent.writeLog("  ↩ undo text: page refused the restore: \(error)"); return false }
                }
            }
            let editor = (active?["editorKind"] as? String).map { " (a \($0) code editor: it may re-indent)" } ?? ""
            return end(line, .init(ok: true, summary: "typed \(text.prefix(60).debugDescription) into \(el.role) \(el.text.prefix(40).debugDescription)\(editor)\(action["submit"] as? Bool == true ? " and pressed Return" : "")"))

        case "type" where action["id"] == nil && context.page != nil:
            guard let text = action["text"] as? String, let page = context.page, let app = context.app else { return fail("type needs text") }
            let line = begin("Type “\(text.prefix(40))”")
            if !Background.active { await Launcher.bringToFront(app) }
            let before = try? await BrowserBridge.shared.perform("activeValue", on: page)
            // (In a background run the keys go to the run's tab whatever has focus there: the rest of the Mac is the user's.)
            if Background.active, before?["editable"] as? Bool != true { return end(line, fail("No editable field is focused in the task tab. Click a listed field first.")) }
            guard before?["editable"] as? Bool == true || Background.active else {
                let result = await typeOutsidePage(text, submit: action["submit"] as? Bool == true, app: app,
                                                   pageFocused: before?["hasFocus"] as? Bool ?? false, context: &context)
                buddy.clearHighlight()
                return end(line, result)
            }
            if let existing = before?["value"] as? String, !existing.isEmpty {
                if Background.active { await pagePress("cmd+a", page) } else {
                    AXEngine.targetPid = app.processIdentifier
                    AXEngine.selectAll()
                    AXEngine.targetPid = nil
                }
                try? await Task.sleep(for: .milliseconds(60))
            }
            let editor = before?["editorKind"] as? String
            buddy.setTyping(true)
            if Background.active {
                guard await pageType(text, page: page, app: app) else { return end(line, fail("Couldn’t type into the owned page; no desktop fallback was used")) }
            } else {
                AXEngine.targetPid = app.processIdentifier
                // Document editors (Google Docs) take the caret into an iframe: paste the whole text at once there.
                if before?["frame"] as? Bool == true { AXEngine.paste(text) }
                else { await hand.enterText(text, codeEditor: before?["code"] as? Bool ?? false) }
                AXEngine.targetPid = nil
            }
            buddy.setTyping(false)
            if let why = hand.refusal { return end(line, fail(why)) }
            if let value = (try? await BrowserBridge.shared.perform("activeValue", on: page))?["value"] as? String,
               !AXEngine.similar(value, text) || value.count > text.count + 3 {
                let r = try? await pageMutation("fillActive", on: page, ["text": text])
                // A code editor can't be set directly (it would corrupt it): what it shows is the result.
                if r?["skipped"] as? Bool == true, let shows = r?["value"] as? String, !Self.editorShows(shows, text) {
                    buddy.clearHighlight()
                    return end(line, fail("the \(editor ?? "code") editor shows \(shows.prefix(200).debugDescription), not the text typed "
                                          + "(auto-indent or auto-closed brackets?). Fix what differs rather than typing it all again"))
                }
            }
            if action["submit"] as? Bool == true {
                if let why = await approveReturn(page) { return end(line, fail(why)) }
                let now = (try? await BrowserBridge.shared.perform("activeValue", on: page))?["value"] as? String
                if editor == nil, let held = submitBlocked(expected: text, actual: now) { buddy.clearHighlight(); return end(line, held) }
                try? await Task.sleep(for: .milliseconds(120))
                let watch = await armSettle(page, index: nil)
                if let lost = await submitPress(page) { buddy.clearHighlight(); return end(line, lost) }
                await settle(page, watch: watch, capMs: 500)
            }
            buddy.clearHighlight()
            let into = editor.map { "the focused code editor (\($0))" } ?? "the focused field"
            return end(line, .init(ok: true, summary: "typed \(text.prefix(60).debugDescription) into \(into)\(action["submit"] as? Bool == true ? " and pressed Return" : "")"))

        case "scroll" where context.page != nil:
            buddy.invalidateScreenshotAnnotations()
            guard let page = context.page, case .success(let plan) = ScrollPlan.parse(action) else { return fail("Invalid page scroll") }
            var index: Int?
            if let ref = action["id"] {
                guard Self.isWebRef(ref), let (target, _) = await liveWebTarget(ref, &context) else { return fail("Scroll needs a current browser container id") }
                index = target.index
            }
            let horizontal = plan.direction == .left || plan.direction == .right
            let distance: Double
            switch plan.unit {
            case .pixels: distance = plan.amount
            case .lines: distance = plan.isDefault ? 600 : plan.amount * 40
            case .pages: distance = plan.amount * Double(horizontal ? page.viewport.width : page.viewport.height) * 0.85
            }
            let delta = (plan.direction == .up || plan.direction == .left) ? -distance : distance
            let line = begin("Scroll " + plan.direction.rawValue)
            let scrollResult: BrowserBridge.ScrollResult
            do {
                scrollResult = try await BrowserBridge.shared.scroll(on: context.page ?? page, dy: horizontal ? 0 : delta, index: index, dx: horizontal ? delta : 0)
            } catch {
                return end(line, .init(outcome: .failed, summary: "Page scroll was not acknowledged: " + error.localizedDescription + ". Observe its current position before another scroll.", effect: .look))
            }
            await relist(&context)
            return end(line, .init(ok: true, summary: scrollResult.moved == false
                ? "Scroll position did not change; the container may be at its boundary. Inspect before scrolling again."
                : "Scrolled " + plan.direction.rawValue + (index == nil ? "" : " in the requested container"),
                effect: scrollResult.moved == true ? .scrollAdvanced : .none))

        case "read" where Background.active && context.page == nil && action["path"] == nil:
            guard let app = context.app, let window = context.nativeWindow,
                  NativeBackgroundCapability.canObserve(app, window: window) == nil else { return fail("No readable pinned native window") }
            let semantics = context.elements.map { $0.label + " " + ($0.value ?? "") }.joined(separator: "\n")
            let text = semantics.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? await Reader.ocr(app, window: window) ?? "" : semantics
            guard !text.isEmpty, window.staleness() == nil else { return fail("The pinned native window could not be read") }
            readText = String(text.prefix(12_000))
            return .init(ok: true, summary: "Text from the pinned native window:\n" + String(text.prefix(12_000)))
        case "read":
            // Best source first: the web page, the document file behind the window (PDF, Word…), a PDF open in
            // the browser, and finally recognising the text on screen (scans, images, anything else).
            let line = begin("Read")
            var text: String?
            var source = ""
            let short = { (t: String?) in (t?.count ?? 0) < 80 }
            // A specific file (e.g. the user's resume from memory), read without opening it.
            if let path = action["path"] as? String {
                let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
                guard let fileText = await Reader.fileText(url) else {
                    let sandboxed = url.path.contains("/Library/Containers/") || url.path.contains("/Library/Group Containers/")
                    return end(line, fail("couldn't read \(path)" + (sandboxed ? " — it's inside another app's sandbox, which can't be read or copied by path. Open it in Preview and use read with no path (it copies all its text)" : "")))
                }
                readText = "\(url.lastPathComponent):\n\(fileText)"
                return end(line, .init(ok: true, summary: "text of \(url.lastPathComponent):\n\(fileText)"))
            }
            if let page = context.page, !page.url.lowercased().hasSuffix(".pdf"), page.url.hasPrefix("http") || page.url.hasPrefix("file") {
                text = (try? await BrowserBridge.shared.perform("read", on: page))?["text"] as? String
                source = "the web page"
            }
            if short(text), let page = context.page, let url = URL(string: page.url),
               url.pathExtension.lowercased() == "pdf" || page.url.contains(".pdf") {
                text = await Reader.fileText(url)
                source = "the PDF \(url.lastPathComponent)"
            }
            if !Background.active, short(text), let app = context.app, let doc = await Reader.documentText(of: app) {
                text = doc.text
                source = "the document \(doc.name)"
            }
            // A document whose file is out of reach (a PDF from WhatsApp's sandbox opened in Preview): copy all its text
            // instead of reading it a screenful at a time.
            if !Background.active, short(text), let app = context.app,
               app.bundleIdentifier == "com.apple.Preview" || AXEngine.documentURL(of: app) != nil {
                if !Background.active { await Launcher.bringToFront(app) }
                if let all = AXEngine.copiedAll(of: app), !short(all) {
                    text = String(all.prefix(12_000))
                    source = "the document (all its text)"
                }
            }
            if !Background.active, short(text), let app = context.app, let seen = await Reader.ocr(app) {
                text = seen
                source = "the screen (text recognition)"
            }
            guard let text, !text.isEmpty else { return end(line, fail("couldn't read any text here; try look")) }
            if !source.hasPrefix("the screen") { readText = "\(source):\n\(text)" }
            return end(line, .init(ok: true, summary: "text from \(source):\n\(text)"))

        case "click" where action["id"] == nil && action["x"] == nil && action["text"] is String:
            // By the text it shows, found on the window with text recognition: for apps whose buttons and rows the
            // Accessibility tree doesn't show (WhatsApp, Electron and Catalyst apps, canvases), steadier than x/y guesses.
            guard let app = context.app, let want = (action["text"] as? String)?.trimmingCharacters(in: .whitespaces), !want.isEmpty else {
                return fail("click needs an id, a text or x/y")
            }
            let line = begin("Click “\(want.prefix(32))”")
            if let why = staleApp(context) { return end(line, fail(why)) }
            if let why = await approve(want, role: "button", page: context.page) { return end(line, fail(why)) }
            if !Background.active { await Launcher.bringToFront(app) }
            let (window, elements) = (context.nativeWindow, context.elements)
            guard let captured = await BrowserBridge.shared.captureWithoutAnnotations(context.page, capture: {
                await Screenshot.capture(app: app, window: window, elements: elements)
            }),
                  let boxes = await Reader.textBoxes(captured, want: want) else { return end(line, fail("can't read the exact observed window; look again (Screen Recording permission?)")) }
            let key = { (t: String) in t.lowercased().folding(options: .diacriticInsensitive, locale: nil).trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)) }
            let w = key(want)
            // Exactly that text first, then a line that holds it as words; top to bottom, left to right.
            var hits = boxes.filter { key($0.text) == w }
            if hits.isEmpty {
                hits = boxes.filter { (" " + key($0.text) + " ").contains(" " + w + " ") }
            }
            hits.sort { abs($0.rect.minY - $1.rect.minY) > 6 ? $0.rect.minY < $1.rect.minY : $0.rect.minX < $1.rect.minX }
            // The same spot found twice (the part and its whole line): keep one.
            var spots: [(text: String, rect: CGRect)] = []
            for h in hits where !spots.contains(where: { $0.rect.intersects(h.rect) }) { spots.append(h) }
            guard spots.count <= 1 || action["nth"] != nil else { return end(line, fail("multiple text targets match; choose an explicit nth from a fresh observation")) }
            let nth = max(1, (action["nth"] as? NSNumber)?.intValue ?? 1)
            guard spots.count >= nth else {
                let near = boxes.map(\.text).filter { AXEngine.similar($0, want) }.prefix(5)
                return end(line, fail("no text \(want.debugDescription) on the window\(near.isEmpty ? "" : "; similar: " + near.map(\.debugDescription).joined(separator: ", "))"))
            }
            let spot = spots[nth - 1]
            let point = CGPoint(x: spot.rect.midX, y: spot.rect.midY)
            await buddy.travel(to: point, framing: spot.rect)
            let scale = captured.pointScale
            let imageX = (point.x - captured.window.frame.minX) / scale.width
            let imageY = (point.y - captured.window.frame.minY) / scale.height
            guard await captured.validatedScreenPoint(x: imageX, y: imageY) != nil else {
                return end(line, fail("the text target changed after recognition; look again"))
            }
            traceClick(point, in: app)
            let fingerprint = await AXEngine.fingerprintAsync(of: app)
            if let why = await hand.click(at: point, pid: app.processIdentifier, window: context.nativeWindow) { return end(line, fail(why)) }
            context.fingerprint = await AXEngine.fingerprintAsync(of: app)
            let didChange = context.fingerprint != fingerprint
            buddy.clearHighlight()
            log(Clicks.line(kind: "text", place: app.cleanName ?? "", method: "real", worked: didChange, tries: 1))
            let more = spots.count > nth ? " (\(spots.count) places show it; this was #\(nth) from the top — add \"nth\" for another)" : ""
            return end(line, .init(outcome: .unverified, summary: "UNVERIFIED: clicked the text \(spot.text.debugDescription)\(more). Verify the intended application outcome.", effect: .look))

        case "click" where action["id"] == nil && Background.active && context.page != nil && BackgroundPolicy.isCoordinate(action)
                && BrowserBridge.shared.ownsBackgroundPage(context.page):
            // Background tab: x/y on this owned/adopted tab's latest screenshot → a trusted CDP click at that viewport
            // point in that tab only (no OS pointer, no focus change).
            guard let x = (action["x"] as? NSNumber)?.doubleValue, let y = (action["y"] as? NSNumber)?.doubleValue, let page = context.page else { return fail("click needs x and y") }
            if case .success(let options) = ClickOptions.parse(action), !options.isPlain {
                return .init(outcome: .refused, summary: "Background tabs take only a plain x/y click. Use the element's w-id for other clicks. Nothing was sent.")
            }
            guard let point = BackgroundPolicy.consumeScreenshotPoint(&context.browserScreenshot,
                on: Self.browserScreenshotObservation(page), actionsSinceSnapshot: context.actionsSinceSnapshot, x: x, y: y) else {
                return .init(outcome: .refused, summary: "Coordinate input needs a fresh screenshot of the current task tab. Take a look first, then click x/y on that screenshot. Nothing was sent.", effect: .look)
            }
            let line = begin("Click at (\(Int(x)), \(Int(y)))")
            let receiptToken = (try? await BrowserBridge.shared.perform("receiptArm", on: page, [:]))?["token"] as? String
            do { _ = try await pageMutation("cdpClick", on: page, ["x": Double(point.x), "y": Double(point.y)]) }
            catch {
                return end(line, .init(outcome: .uncertain, summary: "UNVERIFIED: the click may have been applied. Read the page and verify the intended result before retrying. " + error.localizedDescription, effect: .look))
            }
            var outcome = ActionOutcome.unverified
            if let receiptToken {
                let receipt = EffectReceipt(try? await BrowserBridge.shared.perform("receiptCollect", on: page, ["token": receiptToken], timeout: 3))
                lastReceipt = receipt
                outcome = EffectClassification.click(receipt: receipt, consequential: false, expectation: nil)
            }
            if !outcome.isConfirmed { try? await Task.sleep(for: .milliseconds(150)) }
            log("    click: background tab x/y → viewport (\(Int(point.x)), \(Int(point.y)))")
            return end(line, .init(outcome: outcome, summary: (outcome.isConfirmed ? "CONFIRMED: " : "UNVERIFIED: ") + "clicked at (\(Int(x)), \(Int(y))) on the task tab's screenshot. Read the page to check the intended result (a checkbox shows [checked]).", effect: .look))

        case "click" where Background.active && context.page == nil && action["id"] == nil && BackgroundPolicy.isCoordinate(action):
            let capture = context.coordinateCapture
            context.coordinateCapture = nil
            guard case .success(let options) = ClickOptions.parse(action), options.isPlain,
                  let x = (action["x"] as? NSNumber)?.doubleValue, let y = (action["y"] as? NSNumber)?.doubleValue,
                  let capture, capture.window.windowID == Background.nativeWindowID,
                  let point = await capture.validatedScreenPoint(x: x, y: y) else { return Self.nativeCoordinateNeedsLook() }
            let line = begin("Click")
            if let why = staleApp(context) { return end(line, .init(outcome: .refused, summary: why, effect: .look)) }
            let delivery = await hand.clickDelivery(at: point, pid: capture.window.pid, window: capture.window)
            if let why = delivery.reason {
                let summary = delivery.outcome.delivery == .unknown ? "UNVERIFIED: " + why : why
                return end(line, .init(outcome: delivery.outcome, summary: summary, effect: .look))
            }
            try? await Task.sleep(for: .milliseconds(150))
            if let app = context.app { context.fingerprint = await AXEngine.fingerprintAsync(of: app) }
            return end(line, .init(outcome: delivery.outcome, summary: "UNVERIFIED: clicked at (\(Int(x)), \(Int(y))) on the pinned window. Verify the intended application outcome.", effect: .look))

        case "click" where action["id"] == nil:
            // By position on the last screenshot, for things with no element (canvas, custom-drawn UI, text links).
            guard let x = (action["x"] as? NSNumber)?.doubleValue, let y = (action["y"] as? NSNumber)?.doubleValue,
                  let p = await context.coordinateCapture?.validatedScreenPoint(x: x, y: y) else { return fail("click needs an id, or fresh x/y on an unchanged observed window") }
            let line = begin("Click")
            if let why = staleApp(context) { return end(line, fail(why)) }
            if !Background.active, let app = context.app { await Launcher.bringToFront(app) }
            traceClick(p, in: context.app)
            if case .success(let options) = ClickOptions.parse(action), !options.isPlain {
                guard let pid = context.app?.processIdentifier, let window = context.coordinateCapture?.window else { return end(line, fail("click options need the observed window; look again")) }
                inputDeliveryStarted = true
                if let why = await hand.click(at: p, options: options, pid: pid, window: window) { return end(line, .init(outcome: .refused, summary: why)) }
                try? await Task.sleep(for: .milliseconds(Background.active ? 150 : 450))
                if let app = context.app { context.fingerprint = await AXEngine.fingerprintAsync(of: app) }
                return end(line, .init(outcome: .unverified, summary: "UNVERIFIED: \(options.button.rawValue) click ×\(options.count)\(options.modifiers.isEmpty ? "" : " with modifiers")\(options.holdMilliseconds > 0 ? " held \(options.holdMilliseconds) ms" : "") at (\(Int(x)), \(Int(y))) was sent once. Verify the intended application outcome.", effect: .look))
            }
            if let why = await hand.click(at: p, pid: context.app?.processIdentifier, window: context.coordinateCapture?.window) { return end(line, fail(why)) }
            try? await Task.sleep(for: .milliseconds(Background.active ? 150 : 450))
            if let app = context.app { context.fingerprint = await AXEngine.fingerprintAsync(of: app) }
            return end(line, .init(outcome: .unverified, summary: "UNVERIFIED: clicked at (\(Int(x)), \(Int(y))) on the observed window. Verify the intended application outcome.", effect: .look))

        case "click":
            guard let app = context.app else { return fail("no app") }
            guard let el = await resolve(action["id"], context: &context) else { return fail("element \(action["id"] ?? "?") isn't on screen anymore") }
            let line = begin("Click \(el.shortLabel)")
            if let why = staleApp(context) { return end(line, fail(why)) }
            if !selfSendExempt(el.label, app: app, window: context.nativeWindow, composer: nil),
               let why = await approve(el.label, role: el.role, page: nil, app: app.cleanName) { return end(line, fail(why)) }
            if !Background.active { await Launcher.bringToFront(app) }
            traceClick(el.center, in: app)
            if case .success(let options) = ClickOptions.parse(action), !options.isPlain {
                guard let window = context.nativeWindow, el.observationID == window.id else { return end(line, fail("click options need the element's observed window; look again")) }
                inputDeliveryStarted = true
                if let why = await hand.click(at: NativeAim.point(element: el.frame, window: window.frame) ?? el.center, options: options, pid: app.processIdentifier, window: window) { return end(line, .init(outcome: .refused, summary: why)) }
                // Only the log line uses this: a short poll in background (150 ms), not a 600 ms wait.
                let moved = await changed(app, from: context.fingerprint, ms: Background.active ? 150 : 300)
                context.fingerprint = await AXEngine.fingerprintAsync(of: app)
                buddy.clearHighlight()
                return end(line, .init(outcome: .unverified, summary: "UNVERIFIED: \(options.button.rawValue) click ×\(options.count) on \(el.describe) was sent once\(moved ? " (the screen changed)" : ""). Verify the intended application outcome.", effect: .look))
            }
            if let why = await hand.click(el, in: app, fingerprint: context.fingerprint, window: context.nativeWindow) { return end(line, fail(why)) }
            // One fingerprint read (for the log and the next turn), not a 600 ms poll.
            let clickedFrom = context.fingerprint
            context.fingerprint = await AXEngine.fingerprintAsync(of: app)
            var didChange = context.fingerprint != clickedFrom
            if Hand.isTextRole(el.role) { lastTextField = el }
            // AX press "delivered" but a chat row / list cell didn't open: select it, then click its centre (once).
            if BackgroundPolicy.rowFallbackApplies(role: el.role, changed: didChange, method: hand.lastMethod, uncertain: hand.lastClickUncertain) {
                log("  ax press changed nothing on \(el.role); selecting / clicking the row")
                if await hand.selectOrClickRow(el, in: app, fingerprint: clickedFrom, window: context.nativeWindow) == nil {
                    try? await Task.sleep(for: .milliseconds(Background.active ? 150 : 300))
                    context.fingerprint = await AXEngine.fingerprintAsync(of: app)
                    didChange = context.fingerprint != clickedFrom
                }
            }
            log(Clicks.line(kind: "ax", place: app.cleanName ?? "", method: hand.lastMethod, worked: didChange, tries: hand.lastMethod == "real" ? 2 : 1))
            buddy.clearHighlight()
            if Self.isFormSubmit(el.label) || Safety.isConsequential(el.label) {
                StepUndo.shared.clear()   // sent: putting back what was typed into it would only confuse
            } else if el.role == "AXCheckBox" || el.role == "AXSwitch", line < steps.count {
                let element = el.element
                StepUndo.shared.register(step: steps[line].id, kind: .toggle, label: "Click “\(el.shortLabel)” back") {
                    await Task.detached { AXEngine.axPress(element) }.value
                }
            }
            let toggle = ["AXCheckBox", "AXSwitch", "AXRadioButton"].contains(el.role)
            // Only a toggle can confirm itself from its own value, so only a toggle's value is read back.
            let now = toggle ? AXEngine.elements(of: app, window: context.nativeWindow).first { CFEqual($0.element, el.element) }?.value : nil
            let confirmed = toggle && el.value != nil && now != nil && now != el.value
            return end(line, .init(outcome: ActionOutcome(delivery: hand.lastClickUncertain ? .unknown : .delivered, status: confirmed ? .confirmed : .unverified),
                summary: (confirmed ? "CONFIRMED: " : "UNVERIFIED: ") + "clicked \(el.describe)" + (confirmed ? " (target value changed)" : ". Verify the intended application outcome."), effect: confirmed ? .none : .look))

        case "type":
            guard let app = context.app else { return fail("no app") }
            guard let text = action["text"] as? String else { return fail("type needs text") }
            let submit = action["submit"] as? Bool ?? false
            let line = begin("Type “\(text.prefix(40))”")
            if !Background.active { await Launcher.bringToFront(app) }
            if let why = staleApp(context) { return end(line, fail(why)) }
            if let stale = context.nativeWindow?.staleness(includeContent: true),
               !(await recoverStaleWindow(&context, app: app, reason: stale, id: action["id"] as? String)) {
                return end(line, fail("the native window changed before text input; look again"))
            }
            guard let observedWindow = context.nativeWindow, observedWindow.staleness(includeContent: true) == nil else {
                return end(line, fail("the native window changed before text input; look again"))
            }
            var target = "the focused field"
            // No id: the field this run last clicked or typed into (if it is still in this window), else a text field
            // that already has focus; never typing blind.
            var chosen: UIElementInfo?
            if action["id"] != nil {
                guard let el = await resolve(action["id"], context: &context) else { return end(line, fail("element \(action["id"] ?? "?") isn't on screen anymore")) }
                chosen = el
            } else {
                let remembered = lastTextField.flatMap { last in context.elements.first { CFEqual($0.element, last.element) } }
                let focusedText = Self.focusedElement(of: app).map { observedWindow.containsElement($0) && Hand.isTextRole(AXEngine.attribute($0, kAXRoleAttribute)) } ?? false
                switch BackgroundPolicy.idlessTypeTarget(remembered: remembered != nil, focusedTextField: focusedText) {
                case .remembered: chosen = remembered
                case .focused: break
                case .none:
                    return end(line, .init(outcome: .refused, summary: "NOT TYPED: no text field is focused and none was clicked in this run. Look, then type with the field's e-id (or click it first). Nothing was sent.", effect: .look))
                }
            }
            // Background only: the field's focus can't be verified, so the text goes in through its own AX value.
            var valueSetField: AXUIElement?
            if let el = chosen {
                if let why = await hand.focus(el, in: app, window: context.nativeWindow) {
                    guard hand.focusUnverified, observedWindow.staleness(includeContent: true) == nil else { return end(line, fail(why)) }
                    var settable = DarwinBoolean(false)
                    let canSet = AXUIElementIsAttributeSettable(el.element, kAXValueAttribute as CFString, &settable) == .success && settable.boolValue
                    let plan = FocusVerification.fallback(background: Background.active, valueSettable: canSet,
                                                          secure: Safety.isSecureField(el.element),
                                                          focusInOtherField: Hand.appFocusRelation(el.element, in: app) == .otherText)
                    guard case .setValue = plan else {
                        if case .refuse(let reason) = plan { return end(line, fail(reason)) }
                        return end(line, fail(why))
                    }
                    log("    the field's focus can't be verified in the background: setting its value through Accessibility (as set_value), then reading it back")
                    valueSetField = el.element
                }
                guard observedWindow.staleness(includeContent: true) == nil else {
                    return end(line, fail("the native target changed while focusing it; look again"))
                }
                target = el.describe
                lastTextField = el
            }
            // What the field held, to put back on undo (never for a password field). With an id, the field focus
            // verified (the app's focused element inside it, else the field itself); without, the focused field.
            let appFocused = Self.focusedElement(of: app)
            let field: AXUIElement?
            if let valueSetField { field = valueSetField }
            else if let el = chosen {
                field = appFocused.flatMap { [.target, .inside].contains(Hand.focusRelation($0, to: el.element)) ? $0 : nil } ?? el.element
            } else { field = appFocused }
            guard let field, observedWindow.containsElement(field) else {
                return end(line, fail("the focused field belongs to another window; look again"))
            }
            let old = Safety.isSecureField(field) ? nil : Self.axValue(field)
            if let raw = action["mode"] as? String, let mode = TextEditMode(rawValue: raw.lowercased()), mode != .replaceAll {
                inputDeliveryStarted = true
                switch valueSetField.map({ AXEngine.edit(text, mode: mode, field: $0) }) ?? hand.place(text, mode: mode, in: app) {
                case .done(let note):
                    context.fingerprint = await AXEngine.fingerprintAsync(of: app)
                    buddy.clearHighlight()
                    return end(line, .init(ok: true, summary: "CONFIRMED: \(mode.rawValue) in \(target): " + note))
                case .unverified(let why): return end(line, .init(outcome: .unverified, summary: "UNVERIFIED: " + why + ". Read the field before retrying.", effect: .look))
                case .unsupported(let why): return end(line, .init(outcome: .refused, summary: "UNSUPPORTED: " + why + ". The field was not changed; use type with the default replace mode if replacing is acceptable."))
                case .refused(let why): return end(line, .init(outcome: .refused, summary: why))
                }
            }
            inputDeliveryStarted = true
            if valueSetField != nil, let el = chosen {
                // Exactly the write `set_value` makes (round 9 sent this way: set_value, then Return): one AXValue set on
                // the requested field, read back with set_value's comparison (whitespace-only differences accepted).
                // The field's earlier value need not be readable; nothing else is touched.
                switch hand.setValue(text, on: el, window: observedWindow) {
                case .done: break
                case .refused(let why):
                    return end(line, .init(outcome: .refused, summary: "NOT TYPED: " + why + ". Nothing was sent.", effect: .look))
                case .uncertain(let why):
                    return end(line, .init(outcome: .unverified, summary: "UNVERIFIED: " + why + ". Read the field before retrying; Return was not pressed.", effect: .look))
                }
            } else {
                guard await hand.type(text, in: app, window: observedWindow, target: chosen?.element) else {
                    return end(line, fail(hand.refusal ?? "the text didn't land in \(target) (field shows \((AXEngine.focusedValueShown(of: app) ?? "nothing").prefix(60).debugDescription))"))
                }
            }
            let unreadableEntry = valueSetField == nil && hand.unreadableEntry
            if !submit, let old, line < steps.count {
                StepUndo.shared.register(step: steps[line].id, kind: .text, label: old.isEmpty ? "Clear \(target)" : "Put back the earlier text in \(target)") {
                    AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, old as CFString) == .success
                }
            }
            if submit {
                try? await Task.sleep(for: .milliseconds(120))
                let held = Safety.isSecureField(field) ? nil : Self.axValue(field)
                let tolerant = valueSetField != nil
                if let blocked = submitBlocked(expected: text, actual: held, unreadable: Safety.isSecureField(field) || unreadableEntry, tolerant: tolerant) { return end(line, blocked) }
                // Return in a chat composer sends to someone: the usual approval (a request like "msg Riya hello" already names it).
                // Sending to the user's own chat ("message myself …") is not sending to someone else: no approval
                // once the open chat shows it is the self chat.
                let asksBefore = askCount
                if RiskClassifier.isMessagingSurface(target + "\n" + (app.localizedName ?? "")),
                   !selfSendExempt("Send message", app: app, window: observedWindow, composer: field),
                   let why = await approve("Send message", role: "button", page: nil, app: app.cleanName) {
                    return end(line, .init(outcome: .refused, summary: "NOT SENT: " + why + ". The text is typed but Return was not pressed.", effect: .none))
                }
                // The approval UI may have taken focus: re-resolve the pinned window and the composer before Return.
                let approvalShown = askCount != asksBefore
                let submitWindow = NativeWindowObservation.capture(app, windowID: observedWindow.windowID)
                let holds = SubmitReadback.allows(expected: text, actual: Safety.isSecureField(field) ? nil : Self.axValue(field),
                                                  unreadable: Safety.isSecureField(field) || unreadableEntry, tolerant: tolerant)
                var decision = ReturnDelivery.decide(approvalShown: approvalShown, background: Background.active,
                                                     sameProcess: AXEngine.isSameProcess(observedWindow.identity),
                                                     windowResolved: submitWindow != nil, focusedInField: Hand.focusHeld(field, in: app, window: observedWindow.element, focusSet: false),
                                                     fieldHoldsText: holds)
                if decision == .refocusThenPress {
                    // AXFocused on the same composer element, then check it took, and that nothing else moved.
                    let refocused = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
                    try? await Task.sleep(for: .milliseconds(80))
                    let stillHolds = SubmitReadback.allows(expected: text, actual: Safety.isSecureField(field) ? nil : Self.axValue(field),
                                                           unreadable: Safety.isSecureField(field) || unreadableEntry, tolerant: tolerant)
                    decision = ReturnDelivery.afterRefocus(focused: Hand.focusHeld(field, in: app, window: observedWindow.element, focusSet: refocused),
                                                           sameProcess: AXEngine.isSameProcess(observedWindow.identity),
                                                           windowResolved: NativeWindowObservation.capture(app, windowID: observedWindow.windowID) != nil,
                                                           fieldHoldsText: stillHolds, valueSetFallback: valueSetField != nil,
                                                           focusInOtherField: Hand.appFocusRelation(field, in: app) == .otherText)
                    log("    re-focused the composer before Return\(approvalShown ? " (after the approval UI)" : ""): \(decision)")
                }
                let rowsBefore = submitWindow.map { rowsContaining(text, app: app, window: $0, composer: field) } ?? 0
                let delivered: Bool
                if case .press = decision, let submitWindow { delivered = hand.press("return", in: app, window: submitWindow) } else { delivered = false }
                guard delivered else {
                    let why: String
                    if case .uncertain(let reason) = decision { why = reason } else { why = hand.refusal ?? "the target changed" }
                    return end(line, .init(outcome: .uncertain, summary: "UNVERIFIED: Return may not have been delivered (" + why + "). Read and verify before retrying.", effect: .look))
                }
                try? await Task.sleep(for: .milliseconds(500))
                if let submitWindow, !Safety.isSecureField(field),
                   ReturnDelivery.sent(composerAfter: Self.axValue(field), rowsWithTextBefore: rowsBefore,
                                       rowsWithTextAfter: rowsContaining(text, app: app, window: submitWindow, composer: field)) {
                    context.fingerprint = await AXEngine.fingerprintAsync(of: app)
                    buddy.clearHighlight()
                    return end(line, .init(outcome: .confirmed, summary: "CONFIRMED: typed \(text.prefix(60).debugDescription) into \(target) and pressed Return: the composer emptied and a new row shows the text"))
                }
            }
            context.fingerprint = await AXEngine.fingerprintAsync(of: app)
            buddy.clearHighlight()
            if unreadableEntry {
                return end(line, .init(outcome: .unverified, summary: "UNVERIFIED: typed \(text.prefix(60).debugDescription) into \(target)\(submit ? " and pressed Return" : "") — the field can't be read back. Verify the result (e.g. the message now shown in the conversation); do not retype.", effect: .look))
            }
            return end(line, .init(ok: true, summary: "typed \(text.prefix(60).debugDescription) into \(target)\(submit ? " and pressed Return" : "")"))

        case "key":
            guard let keys = action["keys"] as? String else { return fail("key needs keys") }
            let line = begin("Press \(keys)")
            if keys.lowercased().range(of: #"(?:^|[+ ])(return|enter)(?:$|[+ ])"#, options: .regularExpression) != nil,
               let why = await approveReturn(context.page) { return end(line, fail(why)) }
            if !Background.active, let app = context.app { await Launcher.bringToFront(app) }
            if context.page == nil {
                guard let app = context.app, let window = context.nativeWindow,
                      window.staleness(includeContent: true) == nil,
                      let selected = AXEngine.selectedWindow(of: app), window.containsElement(selected) else {
                    return end(line, fail("the native key target changed since the observation; look again"))
                }
            }
            if context.page == nil, let app = context.app, let window = context.nativeWindow {
                inputDeliveryStarted = true
                guard hand.press(keys, in: app, window: window) else { return end(line, fail(hand.refusal ?? "Native shortcut was not acknowledged")) }
            } else {
                guard await pagePress(keys, context.page) else { return end(line, fail(hand.refusal ?? "couldn't press \(keys)")) }
            }
            var didChange = false
            if !Background.active, let app = context.app {
                didChange = await changed(app, from: context.fingerprint, ms: 450)
                context.fingerprint = await AXEngine.fingerprintAsync(of: app)
            }
            return end(line, .init(ok: true, summary: "pressed \(keys)\(didChange ? "" : " (no visible change)")"))

        case "scroll":
            buddy.invalidateScreenshotAnnotations()
            guard action["id"] == nil else { return fail("Container ids apply to browser scrolling; native scrolling uses the observed window") }
            guard let app = context.app else { return fail("no app") }
            // Direction, unit and amount are honoured or refused, never ignored (desktop agent: ScrollPlan).
            let plan: ScrollPlan
            switch ScrollPlan.parse(action) {
            case .success(let parsed): plan = parsed
            case .failure(let error): return fail(error.message)
            }
            let line = begin("Scroll \(plan.direction.rawValue)")
            if let why = await hand.scroll(plan, in: app, window: context.nativeWindow) { return end(line, fail(why)) }
            context.fingerprint = await AXEngine.fingerprintAsync(of: app)
            return end(line, .init(ok: true, summary: "scrolled \(plan.direction.rawValue)" + (plan.isDefault ? "" : " \(Int(plan.amount)) \(plan.unit.rawValue)")))

        case "applescript":
            guard let script = action["script"] as? String else { return fail("applescript needs script") }
            let line = begin("Run a script")
            // Closing a document without saving throws away the user's unsaved work: only on their word.
            if script.range(of: #"(?i)\bsaving\s+no\b"#, options: .regularExpression) != nil, phoneReview || !confirmedKinds.contains(.deletion) {
                let reply = await askUser("This closes a document without saving — any unsaved changes in it would be lost. Go ahead?",
                                          options: ["Yes, discard them", "No, keep the document"])
                guard reply.map(Safety.isYes) ?? false || reply?.lowercased().hasPrefix("yes") == true else {
                    return end(line, fail("the user said not to close it without saving. To undo a script's changes, press cmd+z "
                                          + "(once per change) in the document instead; never close it unsaved"))
                }
            }
            // Before a script deletes or replaces content in a document, its file (as last saved) is copied aside.
            let backup = Self.destructive(script) ? await DocBackup.save(forScript: script) : nil
            if let backup { log("    backed up \(backup.lastPathComponent) before the script") }
            // In a background run nothing comes forward: `activate` would put the app in front of the user.
            let quiet = Background.active ? script
                .replacingOccurrences(of: #"(?im)^(\s*)activate\s*$"#, with: "$1launch", options: .regularExpression)
                .replacingOccurrences(of: #"(?i)\bto activate\b"#, with: "to launch", options: .regularExpression) : script
            inputDeliveryStarted = true
            let r = await Shell.run("/usr/bin/osascript", ["-e", quiet], timeout: 280)
            Background.sweep()
            log("    script result (\(r.status)): \(r.output.prefix(600))")
            let saved = backup.map { "\n(The document as last saved was copied to \($0.path) first.)" } ?? ""
            return end(line, .init(ok: r.status == 0, summary: (r.status == 0 ? "AppleScript ok\(r.output.isEmpty ? "" : ": \(r.output.prefix(1500))")" : "AppleScript failed: \(r.output.prefix(400))") + saved))

        case "shell":
            guard let cmd = action["cmd"] as? String else { return fail("shell needs cmd") }
            let line = begin("Look something up")
            // A glob that matches nothing stays as typed (so `ls a/*.pem b/*.pem` still lists what exists) instead of
            // zsh aborting the whole line with "no matches found".
            // No pager: git log/diff would otherwise wait on `less` until the timeout. In a background run, `open` opens
            // things without bringing their app forward (the run's sweep then moves the window to the hidden screen).
            let run = Background.active ? Self.openQuietly(cmd) : cmd
            inputDeliveryStarted = true
            let r = await Shell.run("/bin/zsh", ["-lc", "setopt no_nomatch 2>/dev/null\nexport GIT_PAGER=cat PAGER=cat\n" + run], timeout: 20)
            Background.sweep()
            let hint = r.status == 0 ? "" : Self.shellHint(r.output)
            return end(line, .init(ok: r.status == 0, summary: "exit \(r.status)\(r.output.isEmpty ? "" : ": \(r.output.prefix(2000))")\(hint)"))

        case "pdf":
            // iLovePDF-style jobs, done in the background with PDFKit; no app opens.
            guard let op = (action["op"] as? String)?.lowercased() else { return fail("pdf needs op") }
            let paths = (action["files"] as? [String]) ?? (action["file"] as? String).map { [$0] } ?? []
            let files = paths.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            let line = begin("PDF: \(op.replacingOccurrences(of: "_", with: " ")) \(files.count == 1 ? files[0].lastPathComponent : "\(files.count) files")")
            do {
                return end(line, .init(ok: true, summary: try await Pdf.run(op, files: files, options: action)))
            } catch {
                return end(line, fail(error.localizedDescription))
            }

        case "media":
            // Video/audio jobs with AVFoundation: no time limit, and progress keeps the watchdog from stopping long exports.
            guard let op = (action["op"] as? String)?.lowercased() else { return fail("media needs op") }
            let paths = (action["files"] as? [String]) ?? (action["file"] as? String).map { [$0] } ?? []
            let files = paths.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            let title = "Video: \(op.replacingOccurrences(of: "_", with: " ")) \(files.count == 1 ? files[0].lastPathComponent : "\(files.count) files")"
            let line = begin(title)
            do {
                let summary = try await Media.run(op, files: files, options: action) { [weak self] p in
                    guard let self, line < self.steps.count else { return }
                    self.lastProgress = Date()
                    self.steps[line].text = "\(title) · \(Int(p * 100))%"
                }
                if line < steps.count { steps[line].text = title }
                return end(line, .init(ok: true, summary: summary))
            } catch {
                return end(line, fail(error.localizedDescription))
            }

        case "email":
            // Sent by the Mail app in the background (draft:true opens it for the user to review instead).
            let list = { (key: String) in (action[key] as? [String]) ?? (action[key] as? String).map { [$0] } ?? [] }
            let to = list("to"), cc = list("cc")
            let files = list("files").map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            guard !to.isEmpty, to.allSatisfy({ $0.contains("@") }) else { return fail("email needs to: real email addresses (recall or ask for them)") }
            if let missing = files.first(where: { !FileManager.default.fileExists(atPath: $0.path) }) { return fail("no such file: \(missing.path)") }
            let draft = action["draft"] as? Bool ?? false
            let subject = (action["subject"] as? String) ?? files.first?.deletingPathExtension().lastPathComponent ?? ""
            // An address the user never gave (not in their request, what they selected, their answers or memory) may
            // come from a page or email trying to steer Clinqy: always confirm those, whatever the request said.
            let known = ([request, selectedText ?? ""] + userAnswers + Memory.facts).joined(separator: "\n").lowercased()
            let strangers = (to + cc).filter { !known.contains($0.lowercased()) }
            if !draft, !strangers.isEmpty {
                let reply = await askUser("Send this to \(strangers.joined(separator: ", "))? That address came from what I read, not from you.",
                                          options: ["Yes, send it", "No"])
                guard let reply, Safety.isYes(reply) else { return fail("the user didn't confirm sending to \(strangers.joined(separator: ", ")); don't send it") }
                userAnswers.append(strangers.joined(separator: " "))
            }
            if !draft, !(await confirmRisky("Send email", scope: .app("Mail"))) { return fail("the user said not to send it") }
            let line = begin("\(draft ? "Draft" : "Email") \(to.joined(separator: ", "))\(files.isEmpty ? "" : " · \(files.count) attachment\(files.count == 1 ? "" : "s")")")
            let r = await Mailer.send(to: to, cc: cc, subject: subject, body: (action["body"] as? String) ?? "", attachments: files, draft: draft)
            return end(line, r.ok ? .init(ok: true, summary: draft ? "draft open in Mail for the user to review" : "sent from Mail to \(to.joined(separator: ", "))")
                                  : fail("Mail couldn't send: \(r.message.prefix(300))"))

        case "point", "mark", "annotate":
            return await annotateScreen(action, batch: kind == "annotate", context: &context)

        case "ask" where context.page != nil && Self.asksToSubmit(action)
                && !mustAsk(.formSubmit, label: "Submit", scope: .page(context.page)):
            // The request named submitting (or the plan was approved / the site is trusted): no second question.
            return .init(ok: true, summary: "NOT ASKED — the user's request already authorises submitting this form. Submit it now, without asking again.")

        case "ask" where (phoneReview || (!reviewedForm && !confirmedKinds.contains(.formSubmit))) && context.page != nil && Self.asksToSubmit(action):
            // "Ready to submit?" is answered by the review: every answer on the form, with Submit or Edit.
            reviewedForm = true   // local review shown once; Telegram edits can require another review
            let line = begin("Review before submitting")
            guard let ok = await reviewBeforeSubmit(context.page!) else {
                if phoneReview { return end(line, fail("Couldn’t verify the form for review. Leave it unsubmitted and ask the user to check on the Mac.")) }
                return await execute(action, context: &context) // no form: ask locally
            }
            return end(line, ok ? .init(ok: true, summary: "the user checked every answer on the form and approved submitting: submit now, without asking again")
                                : fail(editedReview))

        case "ask" where qa == nil && !profileOffered.contains(action["question"] as? String ?? "") && Self.profileAnswer(for: action) != nil:
            // Standard application answers (CTC, notice period, links…) and earlier form answers are in the profile.
            // Once per question: if it doesn't fit, asking again goes through.
            let (q, a) = Self.profileAnswer(for: action)!
            profileOffered.insert(q)
            log("  profile answers “\(q.prefix(60))”")
            return .init(ok: true, summary: "ANSWERED FROM PROFILE (not asked): \(q) → \(a). Use it; ask again only if it doesn't fit.")

        case "ask" where !Self.isConfirmation(action["question"] as? String ?? "") && !memoryCheckedAsks.contains(action["question"] as? String ?? ""):
            // Before bothering the user, look in memory (once per question): each part of the question is matched like
            // a form field ("your 10th and 12th details: board, percentage" → the school marks fact), and a question
            // for their own details also gets a full search. Facts already shown don't stop it: the model saw them.
            // So asking straight away costs one turn whether memory has it or not (recall, then ask, costs two).
            let q = action["question"] as? String ?? ""
            memoryCheckedAsks.insert(q)
            let parts = [q] + q.components(separatedBy: CharacterSet(charactersIn: ",;:?()\n")).filter { $0.count >= 3 }
            var hits = Memory.forPage(labels: parts, excluding: shownFacts, app: context.app?.cleanName,
                                      host: context.page.map { Memory.bareHost($0.url) }, limit: 8)
            if hits.isEmpty, Self.asksForPersonalDetails(q) { hits = Array(Memory.search(q).prefix(15)) }
            guard !hits.isEmpty else { return await execute(action, context: &context) }
            shownFacts.formUnion(hits)
            log("  memory answers the question (\(hits.count) fact\(hits.count == 1 ? "" : "s")) — not asked")
            return .init(ok: true, summary: "ANSWERED FROM MEMORY (not asked) — use these facts, and ask only for what's truly missing:\n"
                         + hits.map { "- \($0)" }.joined(separator: "\n"))

        case "ask" where qa != nil:
            return fail("this is an unattended test — nobody can answer; assert the missing information as a failed check and finish")

        case "verify":
            return await verify(action, context: &context)

        case "assert":
            // QA: the model's verdict on an expectation, kept as a deterministic "text is visible" check.
            let text = (action["text"] as? String) ?? ""
            let pass = action["pass"] as? Bool ?? false
            let note = (action["note"] as? String) ?? ""
            let line = begin("Check “\(text.prefix(50))”")
            qa?.checks.append(.init(text: text, pass: pass, note: note))
            buddy.signal(pass)
            return end(line, .init(ok: true, summary: "recorded check: \(pass ? "PASS" : "FAIL") \(text)"))

        case "ask":
            guard let text = action["question"] as? String, !text.isEmpty else { return fail("ask needs a question") }
            let options = (action["options"] as? [String]) ?? []
            let sensitive = action["sensitive"] as? Bool ?? false
            let askScope = context.page != nil ? AskScope.page(context.page) : AskScope.app(context.app?.cleanName)
            // A go-ahead the user already refused in this run is not asked again.
            if Self.isConfirmation(text), let kind = AskApproval.declinedKind(question: text, reply: nil, timedOut: true),
               let earlier = declined.matching(kind: kind, label: kind.label, scope: askScope.key) {
                return .init(outcome: .refused, summary: DeclinedActions.refusal(earlier), effect: .none)
            }
            let line = begin("Ask: \(text.prefix(60))")
            let remote = phoneReview
            let reply = await askUser(text, options: options, sensitive: sensitive, requiresTelegramReply: action["plan"] as? Bool == true)
            guard let reply, !reply.isEmpty, !Task.isCancelled else {
                return end(line, fail("the user didn't answer; stop here and say what's still needed"))
            }
            if Self.isConfirmation(text), let kind = AskApproval.declinedKind(question: text, reply: reply, timedOut: QuestionPolicy.isTimeoutDefault(reply)) {
                noteDeclined(kind: kind, label: kind.label, scope: askScope.key, timedOut: QuestionPolicy.isTimeoutDefault(reply))
            }
            // No answer in time: the safe default is to skip what depended on it and keep going with the rest.
            if QuestionPolicy.isTimeoutDefault(reply) {
                log("  no answer in time — skipping what depended on it")
                phase = .acting
                return end(line, .init(ok: true, summary: "NO ANSWER in time (the user is away): " + reply))
            }
            if sensitive { secrets.append(reply) } else { log("  user answered: \(reply.prefix(200))") }
            // plan level: only the ask flagged as the plan ("plan":true) approves it (its steps, not money). Any other
            // yes confirms only the consequential kind its question names, not every later confirmation.
            let grant = AskApproval.grants(question: text, options: options, reply: reply, planFlag: action["plan"] as? Bool == true,
                                           autonomy: autonomy, planApproved: planApproved, timedOut: false)
            if grant.plan { planApproved = true; planDecision = .approved }
            if !remote && !phoneReview { confirmedKinds.formUnion(grant.kinds) }
            declined.clear(kinds: grant.kinds)
            // An answer to an application form's question is kept for the next application that asks it (never a code).
            if !sensitive, !telegramOwned, !usedConnectionContext, workspaceID == nil, !isTest || saveInTests, qa == nil, context.page != nil, Self.mayMeetForms(request), !Self.isConfirmation(text),
               text.range(of: #"(?i)\b(otp|code|password|passcode|pin|cvv)\b"#, options: .regularExpression) == nil,
               reply.count < 300, !Safety.isYes(reply), !QuestionPolicy.isTimeoutDefault(reply) {
                if !Profile.remember(question: text, answer: reply) { log("🧠 couldn't save the answer to “\(text.prefix(60))” (profile write failed)") }
            }
            phase = .acting
            buddy.mood = .acting
            if !runBackground, let app = context.app { await Launcher.bringToFront(app) }
            return end(line, .init(ok: true, summary: sensitive ? "the user supplied the private input" : "the user answered: \(reply)"))

        case "show":
            guard let card = ResultCard(action: action) else { return fail("show needs text or items") }
            steps.append(Step(text: "Showed: \(card.title)", state: .info))
            runResult = card
            result = card
            onResult()
            return .init(ok: true, summary: "shown to the user on screen")

        case "recall":
            let query = (action["query"] as? String) ?? ""
            let line = begin("Recall \(query.prefix(40))")
            let hits = Memory.search(query)
            shownFacts.formUnion(hits.prefix(5))
            // What memory used to say, too: earlier wordings of a hit, and dropped lines that match.
            let changes = Memory.history
            var lines = hits.map { hit -> String in
                let was = Memory.earlier(hit, in: changes)
                return "- \(hit)" + (was.isEmpty ? "" : " (earlier: " + was.map { "“\($0)”" }.joined(separator: "; ") + ")")
            }
            let live = Set(Memory.facts)
            let gone = Memory.searchHistory(query).filter { c in c.new == nil && !live.contains(c.old) }
            if !gone.isEmpty {
                lines.append("No longer true (forgotten):")
                lines += gone.map { "- \($0.old) (\($0.why), \($0.at.formatted(date: .abbreviated, time: .omitted)))" }
            }
            let past: String
            if let workspaceID, let thread = WorkspaceModel.shared.thread(workspaceID) {
                past = !includeWorkspaceHistory ? "" : thread.messages.filter { $0.text.localizedCaseInsensitiveContains(query) }
                    .suffix(5).map { String($0.text.prefix(600)) }.joined(separator: "\n")
            } else if !commandHistoryEligible { past = "" }
            else { past = await TaskMemory.shared.context(for: query, app: context.app?.cleanName) }
            if !past.isEmpty { lines.append(past) }
            return end(line, .init(ok: true, summary: lines.isEmpty ? "nothing remembered about that"
                                   : "remembered:\n" + lines.joined(separator: "\n")))

        case "dictionary":
            // The app's own scripting vocabulary, for an applescript fallback.
            guard let app = context.app, Scripting.isScriptable(app) else { return fail("this app isn't scriptable") }
            let line = begin("Check \(app.cleanName ?? "the app")'s scripting")
            guard let dict = await Scripting.dictionary(for: app) else { return end(line, fail("couldn't read its dictionary")) }
            return end(line, .init(ok: true, summary: dict))

        case "look":
            if action["query"] != nil || action["role"] != nil {
                let query = (action["query"] as? String ?? "").lowercased()
                let role = (action["role"] as? String ?? "").lowercased()
                let lines: [String]
                if let page = context.page {
                    lines = page.elements.filter {
                        (role.isEmpty || $0.role.lowercased() == role) && (query.isEmpty || ($0.text + " " + $0.extra).lowercased().contains(query))
                    }.map { "w\($0.index) \($0.role): \($0.text) [\($0.extra)]" }
                } else {
                    lines = context.elements.filter {
                        (role.isEmpty || $0.role.lowercased() == role) && (query.isEmpty || $0.describe.lowercased().contains(query))
                    }.map { $0.describe }
                }
                return .init(ok: true, summary: "Matches in the current bounded observation (showing \(min(80, lines.count)) of \(lines.count); existing IDs; offscreen or omitted controls are not searched):\n" + (lines.isEmpty ? "No matches. Scroll or use an unfiltered look for fresh evidence." : lines.prefix(80).joined(separator: "\n")))
            }
            return .init(ok: true, summary: "screenshot attached next turn", effect: .look)

        case "think":
            guard workspaceID == nil else { return fail("Solve this step directly in the current session.") }
            guard let question = action["question"] as? String, !question.isEmpty else { return fail("think needs a question") }
            let line = begin("Think it through")
            return end(line, await think(question))

        case "wait" where action["condition"] != nil:
            guard let page = context.page, var condition = action["condition"] as? [String: Any] else {
                return fail("Structured wait conditions require the observed browser page.")
            }
            if let id = condition.removeValue(forKey: "id") as? String {
                guard let index = Self.webIndex(id), page.elements.contains(where: { $0.index == index }) else {
                    return fail("The wait target is absent from this observation; observe again before choosing it.")
                }
                condition["index"] = index
            }
            let seconds = min(30, max(0.1, (action["seconds"] as? NSNumber)?.doubleValue ?? (action["timeout"] as? NSNumber)?.doubleValue ?? 10))
            do {
                let met = try await BrowserBridge.shared.waitForCondition(on: page, condition: condition, milliseconds: Int(seconds * 1000))
                guard !Task.isCancelled else { return fail("Stopped") }
                await refresh(&context)
                guard met else { return fail("The requested page condition did not become true before the deadline; no input was repeated.") }
                return .init(ok: true, summary: "The observed page condition is now true. This wait does not verify a pending mutation; inspect its result separately.")
            } catch { return fail(error.localizedDescription) }

        case "wait" where action["for"] is String:
            return await waitFor(action["for"] as! String, gone: action["gone"] as? Bool == true,
                                 // Up to 2 minutes: a deploy or a database coming up is one long wait, not ten turns of 30 s ones.
                                 seconds: min(120, max(1, (action["seconds"] as? NSNumber)?.doubleValue ?? (action["timeout"] as? NSNumber)?.doubleValue ?? 10)), context: &context)

        case "wait" where Background.active:
            let ms = min(5000, max(0, action["ms"] as? Int ?? 600))
            try? await Task.sleep(for: .milliseconds(ms))
            return .init(ok: true, summary: "Waited \(ms) ms")

        case "wait":
            let ms = min(5000, max(0, (action["ms"] as? Int) ?? 600))
            guard let app = context.app, ms >= 1500 else {
                try? await Task.sleep(for: .milliseconds(ms))
                if let app = context.app { context.fingerprint = await AXEngine.fingerprintAsync(of: app) }
                return .init(ok: true, summary: "waited \(ms) ms")
            }
            // Most long waits are "let it load": they end once it has — the screen changed and then held still for
            // 0.8 s. A screen that never changes gets the full wait (then it's for something outside, like an email).
            let started = Date()
            var last = await AXEngine.fingerprintAsync(of: app)
            var changed = false, stillSince = Date()
            while Date().timeIntervalSince(started) * 1000 < Double(ms), !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                let now = await AXEngine.fingerprintAsync(of: app)
                if now != last { changed = true; stillSince = Date(); last = now }
                else if changed, Date().timeIntervalSince(stillSince) >= 0.8 { break }
            }
            context.fingerprint = last
            let waited = Int(Date().timeIntervalSince(started) * 1000)
            return .init(ok: true, summary: waited < ms - 200 ? "waited \(waited) ms (the screen settled)" : "waited \(ms) ms")

        case "snap":
            if Background.active, Background.tab == nil {
                guard let app = context.app, let window = context.nativeWindow,
                      NativeBackgroundCapability.canObserve(app, window: window) == nil,
                      let png = await Screenshot.windowPNG(app: app, windowID: window.windowID), window.staleness() == nil else {
                    return fail("Pinned native window screenshot unavailable")
                }
                let caption = Self.snapCaption(action["caption"] as? String ?? "", number: snaps.count + 1)
                snaps.append((caption, png, false)); lastSnapAt = Date()
                let file = saveSnap(png, caption: caption)
                if action["send"] as? Bool == true { return await deliverSnapshot(png, file: file, caption: caption) }
                return .init(ok: true, summary: "Pinned native window screenshot saved" + (file.map { " to " + $0.path } ?? ""))
            }
            if Background.active {
                guard let tab = Background.tab, let png = await BrowserBridge.shared.taskScreenshot(of: tab) else { return fail("Worker screenshot unavailable") }
                let caption = Self.snapCaption(action["caption"] as? String ?? "", number: snaps.count + 1)
                snaps.append((caption, png, false)); lastSnapAt = Date()
                let file = saveSnap(png, caption: caption)
                if action["send"] as? Bool == true { return await deliverSnapshot(png, file: file, caption: caption) }
                return .init(ok: true, summary: "Worker screenshot saved" + (file.map { " to " + $0.path } ?? ""))
            }
            // A step screenshot for a write-up: copied like ⌃⌘⇧4 (clipboard only, no file) and kept for paste_snaps.
            guard let app = context.app else { return fail("no app to screenshot") }
            let given = ((action["caption"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let caption = Self.snapCaption(given, number: snaps.count + 1)
            let line = begin("Screenshot: \(caption.prefix(40))")
            if !Background.active { await Launcher.bringToFront(app) }   // a window half under another app shows the other app in the shot
            // Let the last step (a tab switch, a page load) finish drawing: the app in front and its UI holding still
            // for one poll, at most the 600 ms this used to sleep.
            var still = SettleWait.Quiet()
            await SettleWait.until(capMs: 600, stepMs: 80) {
                guard Background.active || NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else { return false }
                return still.settled(after: await AXEngine.fingerprintAsync(of: app))
            }
            guard let png = await Screenshot.windowPNG(app: app) else { return end(line, fail("couldn't capture the window (Screen Recording permission?)")) }
            snaps.append((caption, png, false))
            lastSnapAt = Date()
            if snaps.count > 80 { snaps.removeFirst(snaps.count - 80) }
            let file = saveSnap(png, caption: caption)
            if action["send"] as? Bool == true { return end(line, await deliverSnapshot(png, file: file, caption: caption)) }
            let board = NSPasteboard.general
            board.clearContents()
            board.setData(png, forType: .png)
            let waiting = snaps.filter { !$0.pasted }.count
            return end(line, .init(ok: true, summary: "screenshot taken (\(caption.prefix(60).debugDescription)), copied"
                + (file.map { " and saved to \($0.path)" } ?? "") + (TaskCompletionPolicy.requestsWriteUp(request) ? "; \(waiting) not pasted into the doc yet" : "; use image with this saved path and send:true to deliver it when requested")))

        case "paste_snaps":
            // Into the document that has the caret: each caption, then its screenshot, in order.
            guard let app = context.app else { return fail("no app") }
            let todo = snaps.indices.filter { !snaps[$0].pasted }
            guard !todo.isEmpty else {
                return fail(snaps.isEmpty ? "no screenshots taken yet; use snap first" : "all \(snaps.count) screenshots are already pasted; snap new steps first")
            }
            let line = begin("Paste \(todo.count) screenshots")
            if !Background.active { await Launcher.bringToFront(app) }
            // Only items delivered start to finish are marked pasted; a stop leaves the rest (and any lone caption) known.
            let report = await hand.pasteSnaps(todo.map { (snaps[$0].caption, snaps[$0].png) }, in: app)
            for k in report.inserted { snaps[todo[k]].pasted = true }
            context.fingerprint = await AXEngine.fingerprintAsync(of: app)
            if report.inserted.count < todo.count {
                let lone = report.partial.map { "; the caption \(snaps[todo[$0]].caption.prefix(40).debugDescription) went in without its picture, check the document" } ?? ""
                return end(line, fail("pasted \(report.inserted.count) of \(todo.count) screenshots; stopped because \(report.stopped ?? "delivery was interrupted")\(lone). "
                    + "The rest are not marked pasted; look at the document before using paste_snaps again"))
            }
            return end(line, .init(ok: true, summary: "delivered \(todo.count) captioned screenshots where the caret was ("
                + "\(snaps[todo.first!].caption.prefix(40).debugDescription) … \(snaps[todo.last!].caption.prefix(40).debugDescription))"
                + "; the app does not let Clinqy read the document back, so look to confirm"
                + (snapFolder.map { "; all of them are also saved in \($0.path)" } ?? "")))

        case "remember":
            guard !telegramOwned, !usedConnectionContext else {
                return fail("Global memory changes are unavailable in this task. The user can save a private note separately.")
            }
            guard let fact = action["fact"] as? String else { return fail("remember needs fact") }
            if let workspaceID {
                guard journalText(fact) == fact, WorkspaceModel.shared.proposeNote(fact, for: workspaceID) else {
                    return fail("Couldn’t propose this note. Check for private values, keep it under 800 characters or review pending notes.")
                }
                return .init(ok: true, summary: "Proposed in this agent’s Notes. The user must review and save it before it becomes memory.")
            }
            guard Memory.add(fact, scope: Memory.Scope(action["scope"] as? String)) else {
                return fail("the fact was NOT saved: Clinqy's memory file could not be written. Do not tell the user it was remembered")
            }
            steps.append(Step(text: "Remembered: \(fact)", state: .info))
            return .init(ok: true, summary: "saved")

        case "images":
            guard let page = context.page else { return fail("Open a browser page before listing images.") }
            let line = begin("List page images")
            do {
                let raw = try await BrowserBridge.shared.perform("images", on: page)
                let images = raw["images"] as? [[String: Any]] ?? []
                let text = images.enumerated().map { index, item in
                    "image \(index + 1): \(item["alt"] as? String ?? "(no label)") · \(item["width"] ?? 0)×\(item["height"] ?? 0) · \(item["visible"] as? Bool == true ? "visible" : "below viewport") · \(item["url"] as? String ?? "")"
                }.joined(separator: "\n")
                return end(line, .init(ok: true, summary: "Article images in document order (navigation, ads and tiny icons excluded):\n" + (text.isEmpty ? "No supported images found. Scroll to load lazy content and try again." : text)))
            } catch { return end(line, fail(error.localizedDescription)) }
        case "image":
            let line = begin(action["send"] as? Bool == true ? "Send image" : "Inspect image")
            do {
                let asset: ImageAsset
                if let path = action["path"] as? String {
                    let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).resolvingSymlinksInPath()
                    guard ImageAssets.authorizedLocal(url, inputs: selectedFiles + outputFiles) else { throw ImageAssets.failure("Use an exact image path attached to this task.") }
                    asset = try ImageAssets.local(url)
                } else {
                    guard let page = context.page else { throw ImageAssets.failure("Open a task page first.") }
                    let raw = try await BrowserBridge.shared.perform("images", on: page)
                    let images = raw["images"] as? [[String: Any]] ?? []
                    let index = (action["index"] as? Int ?? 1) - 1
                    guard images.indices.contains(index), let source = images[index]["url"] as? String else { throw ImageAssets.failure("Image index unavailable. Use images to read the current list.") }
                    let title = images[index]["alt"] as? String ?? page.title
                    do { asset = try await ImageAssets.remote(source, title: title) }
                    catch {
                        guard let tabID = page.tabId,
                              let live = await BrowserBridge.shared.snapshot(of: .init(id: tabID, url: page.url, connection: page.connection)),
                              let documentID = page.documentID, live.documentID == documentID, live.url == page.url,
                              let current = try? await BrowserBridge.shared.perform("images", on: live),
                              let same = (current["images"] as? [[String: Any]])?.first(where: { $0["url"] as? String == source }),
                              let rect = same["rect"] as? [String: Any],
                              let x = rect["x"] as? Double, let y = rect["y"] as? Double,
                              let width = rect["width"] as? Double, let height = rect["height"] as? Double,
                              let shot = await BrowserBridge.shared.taskScreenshot(of: .init(id: tabID, url: page.url, connection: page.connection)) else { throw error }
                        asset = try ImageAssets.renderedCrop(shot, rect: CGRect(x: x, y: y, width: width, height: height), viewport: live.viewport, source: source, title: title)
                    }
                }
                pendingVisualImage = asset
                if ActionContract.sendsImage(action), !runDry {
                    guard telegramOwned, requiredImageOutputs > 0 else { throw ImageAssets.failure("Image delivery requires a Telegram task that explicitly asks for images.") }
                    if !deliveredImageKeys.contains(asset.key) {
                        let delivery = await Telegram.shared.deliverImageOutcome(asset, caption: action["caption"] as? String ?? asset.title, from: self)
                        guard delivery.isConfirmed else {
                            return end(line, .init(outcome: delivery, summary: delivery.needsVerification
                                ? "Photo delivery was not acknowledged. Check the chat before retrying."
                                : "The photo was not sent. Check the attachment and requested image count."))
                        }
                        deliveredImageKeys.insert(asset.key); deliveredImageOutputs += 1
                    }
                    return end(line, .init(ok: true, summary: "Actual photo delivered to Telegram (acknowledged), source: " + asset.source))
                }
                return end(line, .init(ok: true, summary: "Actual image pixels attached to your next observation. Source: " + asset.source + ". Use image with send:true to deliver it when requested; reading is not delivery."))
            } catch { return end(line, fail(error.localizedDescription)) }

        case "extract":
            // Structured data out of the page's tables, a CSV, or a document/screen's text for the model to structure.
            let line = begin("Extract data")
            if let path = (action["path"] ?? action["file"]) as? String {
                let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
                if ["csv", "tsv"].contains(url.pathExtension.lowercased()), let sample = Tables.readSample(url) {
                    return end(line, .init(ok: true, summary: "\(url.lastPathComponent): \(sample.rows.count) rows\(sample.truncated ? " (excerpt; more data not shown)" : "")\n"
                        + sample.rows.map { $0.joined(separator: " | ") }.joined(separator: "\n")))
                }
                guard let text = await Reader.fileText(url) else { return end(line, fail("couldn't read \(path)")) }
                return end(line, .init(ok: true, summary: "text of \(url.lastPathComponent) (pick out the rows/fields yourself):\n\(text.prefix(12000))"))
            }
            if let page = context.page {
                let tables = (try? await BrowserBridge.shared.perform("tables", on: page, timeout: 8))?["tables"] as? [[String: Any]] ?? []
                if !tables.isEmpty {
                    return end(line, .init(ok: true, summary: "\(tables.count) table\(tables.count == 1 ? "" : "s") on \(page.title.prefix(60).debugDescription):\n"
                        + Tables.describe(tables).prefix(15000)))
                }
                let text = (try? await BrowserBridge.shared.perform("read", on: page))?["text"] as? String ?? page.text
                return end(line, .init(ok: true, summary: "no tables on the page; its text (pick out the rows yourself):\n\(text.prefix(12000))"))
            }
            if !Background.active, let app = context.app, let doc = await Reader.documentText(of: app) {
                return end(line, .init(ok: true, summary: "text of \(doc.name) (pick out the rows/fields yourself):\n\(doc.text.prefix(12000))"))
            }
            if !Background.active, let app = context.app, let seen = await Reader.ocr(app) {
                return end(line, .init(ok: true, summary: "text on screen (pick out the rows yourself):\n\(seen.prefix(12000))"))
            }
            return end(line, fail("nothing to extract from here; give path, or open the page/file first"))

        case "table":
            // Rows written out: a CSV file, a new Numbers/Excel document, or the clipboard for pasting into cells.
            guard let raw = action["rows"] as? [[Any]], !raw.isEmpty else { return fail("table needs rows: [[\"header\", …], [\"value\", …]]") }
            let rows = raw.map { $0.map { v in (v as? String) ?? (v as? NSNumber)?.stringValue ?? (v is NSNull ? "" : "\(v)") } }
            let to = (action["to"] as? String ?? "csv").lowercased()
            let line = begin("Table → \(to) (\(rows.count) rows)")
            do {
                let summary = try await Tables.save(rows, to: to, path: action["path"] as? String, title: action["title"] as? String,
                                                    append: action["append"] as? Bool ?? false)
                if to == "numbers" || to == "excel" {
                    try? await Task.sleep(for: .milliseconds(1200))
                    context.app = Background.active ? Background.app : NSWorkspace.shared.frontmostApplication
                    await refresh(&context)
                }
                return end(line, .init(ok: true, summary: summary))
            } catch { return end(line, fail(error.localizedDescription)) }

        case "event", "calendar":
            let op = (action["op"] as? String ?? "create").lowercased()
            let line = begin(op == "create" || op == "add" ? "Calendar: \((action["title"] as? String ?? "event").prefix(40))" : "Calendar: \(op)")
            if op == "delete" || op == "remove", !(await confirmRisky("Delete event", scope: .app("Calendar"))) { return end(line, fail("the user said not to delete it")) }
            do { return end(line, .init(ok: true, summary: try await Events.event(action))) }
            catch { return end(line, fail(error.localizedDescription)) }

        case "reminder":
            let op = (action["op"] as? String ?? "create").lowercased()
            let line = begin(op == "create" || op == "add" ? "Reminder: \((action["title"] as? String ?? "").prefix(40))" : "Reminders: \(op)")
            do { return end(line, .init(ok: true, summary: try await Events.reminder(action))) }
            catch { return end(line, fail(error.localizedDescription)) }

        case "files":
            return await files(action)

        case "tab":
            return await tab(action, context: &context)

        case "menu":
            guard let path = action["path"] as? String, let app = context.app else { return fail("menu needs path (\"File > Export…\") and an app in front") }
            let line = begin("Menu: \(path.prefix(40))")
            if let why = staleApp(context) { return end(line, fail(why)) }
            if !Background.active { await Launcher.bringToFront(app) }
            let menuBefore = await AXEngine.fingerprintAsync(of: app)
            let r = await Task.detached { AXEngine.pressMenu(path, in: app) }.value
            // Until the app's UI shows the command's effect (at most the 300 ms this used to sleep).
            _ = await changed(app, from: menuBefore, ms: 300)
            await refresh(&context)
            if r.uncertain { return end(line, .init(outcome: .uncertain, summary: "UNVERIFIED: " + r.note, effect: .look)) }
            return end(line, r.ok ? .init(ok: true, summary: r.note) : fail(r.note))

        case "window":
            guard let app = context.app else { return fail("no app") }
            let op = (action["op"] as? String ?? "").lowercased()
            let num = { (k: String) in (action[k] as? NSNumber)?.doubleValue }
            let what: AXEngine.WindowAction
            switch op {
            case "move":
                guard let x = num("x"), let y = num("y") else { return fail("window move needs x and y (screen points)") }
                what = .move(CGPoint(x: x, y: y))
            case "resize":
                guard let w = num("w") ?? num("width"), let h = num("h") ?? num("height") else { return fail("window resize needs w and h") }
                what = .resize(CGSize(width: w, height: h))
            case "minimize": what = .minimize
            case "restore": what = .restore
            case "fullscreen": what = .fullscreen(action["on"] as? Bool ?? true)
            case "close": what = .close
            case "raise": what = .raise
            default: return fail("window op: move, resize, minimize, restore, fullscreen, close or raise")
            }
            let line = begin("Window: \(op)")
            if let why = staleApp(context) { return end(line, fail(why)) }
            let title = action["title"] as? String
            let r = await Task.detached { AXEngine.window(what, in: app, titled: title) }.value
            await refresh(&context)
            return end(line, r.ok ? .init(ok: true, summary: r.note) : fail(r.note))

        case "schedule":
            guard let task = action["request"] as? String, !task.isEmpty, let when = action["when"] as? String else {
                return fail("schedule needs request and when")
            }
            let line = begin("Schedule: \(task.prefix(40))")
            guard let summary = Scheduler.add(request: task, phrase: when, workspaceID: workspaceID) else {
                return end(line, fail("couldn't read \(when.debugDescription) as a time; say it like \"at 9am\", \"tomorrow 8:30\", "
                                      + "\"in 20 minutes\", \"every weekday at 9\" or \"every hour\""))
            }
            if summary.hasPrefix("FAILED:") { return end(line, fail(summary)) }
            return end(line, .init(ok: true, summary: summary + " (Clinqy runs it then, if the Mac is awake)"))

        case "choose", "set_value", "secondary_action":
            // Native controls through Accessibility only (pop-ups, sliders, steppers, AXShowMenu…): they work behind
            // the user's window, so the native background lane uses them as well as foreground runs.
            guard let app = context.app else { return fail("no app") }
            guard let el = await resolve(action["id"], context: &context), let window = context.nativeWindow else {
                return fail("element \(action["id"] ?? "?") isn't on screen anymore; look again")
            }
            if let why = staleApp(context) { return fail(why) }
            let outcome: Hand.SemanticOutcome
            let line: Int
            switch kind {
            case "choose":
                guard let option = (action["option"] ?? action["text"]) as? String, !option.isEmpty else { return fail("choose needs option") }
                // An action menu's item ("Delete", "Move to Trash", "Send") commits like a button: same approval.
                if let why = await approve(option, role: "AXButton", page: nil, app: app.cleanName) {
                    return .init(outcome: .refused, summary: why)
                }
                line = begin("Choose “\(option.prefix(40))” in \(el.shortLabel)")
                if !Background.active { await Launcher.bringToFront(app) }
                inputDeliveryStarted = true
                outcome = await hand.choose(option, on: el, in: app, window: window)
            case "set_value":
                let value = (action["value"] as? String) ?? (action["value"] as? NSNumber)?.stringValue ?? ""
                guard !value.isEmpty else { return fail("set_value needs value") }
                line = begin("Set \(el.shortLabel) to “\(value.prefix(40))”")
                inputDeliveryStarted = true
                outcome = hand.setValue(value, on: el, window: window)
            default:
                guard let name = action["action"] as? String, !name.isEmpty else { return fail("secondary_action needs action (an AX action name from the element)") }
                // AXConfirm/AXPick press the element like AXPress, so they are judged by its label; a named custom
                // action ("Delete", "Send") by its own name.
                if let why = await approve(Self.secondaryActionLabel(name, element: el.label), role: "AXButton", page: nil, app: app.cleanName) {
                    return .init(outcome: .refused, summary: why)
                }
                line = begin("\(name) on \(el.shortLabel)")
                inputDeliveryStarted = true
                outcome = hand.performSecondaryAction(name, on: el, window: window)
            }
            context.fingerprint = await AXEngine.fingerprintAsync(of: app)
            buddy.clearHighlight()
            switch outcome {
            case .done(let value) where kind != "secondary_action":
                return end(line, .init(outcome: .confirmed, summary: "CONFIRMED: \(el.describe) now reads “\(value.prefix(60))”"))
            case .done(let name):
                // The app accepted the action; nothing observed its effect yet.
                return end(line, .init(outcome: .unverified, summary: "UNVERIFIED: performed \(name) once on \(el.describe). Verify the intended application outcome.", effect: .look))
            case .uncertain(let why):
                return end(line, .init(outcome: .unverified, summary: "UNVERIFIED: " + why + ". Do not repeat it.", effect: .look))
            case .refused(let why):
                return end(line, .init(outcome: .refused, summary: "NOT DONE: " + why))
            }

        case "remember_answer":
            guard !telegramOwned, !usedConnectionContext, workspaceID == nil else {
                return fail("This task cannot write to the shared profile.")
            }
            guard let q = action["question"] as? String, let a = action["answer"] as? String, !q.isEmpty, !a.isEmpty else {
                return fail("remember_answer needs question and answer")
            }
            if !isTest || saveInTests {
                guard Profile.remember(question: q, answer: a) else {
                    return fail("the answer was NOT saved: the profile file could not be written (or the answer was refused). Do not tell the user it was saved")
                }
            }
            steps.append(Step(text: "Saved answer: \(q.prefix(40))", state: .info))
            return .init(ok: true, summary: "saved for future forms")

        default:
            return fail("unknown action \(kind.debugDescription)")
        }
    }

    /// Actions that read or change what is on a page or in an app window (observation-only steps are left alone).
    private static let blockablePageActions: Set<String> = [
        "click", "set_state", "type", "choose", "fill", "autofill", "hover", "right_click", "double_click", "drag", "scroll", "key",
        "read", "extract", "upload", "snap", "images", "image", "review", "set_value", "secondary_action", "menu", "point", "mark", "annotate",
    ]

    /// Why this action targets a blocked site or app (banking, password managers, Keychain, privacy prompts), or nil.
    private func blockedTarget(_ action: [String: Any], kind: String, context: ActionContext) -> String? {
        let origins = (Config.value("BLOCKED_ORIGINS"), Config.value("ALLOWED_ORIGINS"))
        let apps = (Config.value("BLOCKED_APPS"), Config.value("ALLOWED_APPS"))
        if kind == "open_url", let raw = action["url"] as? String {
            let url = raw.contains("://") || raw.lowercased().hasPrefix("x-apple.") ? raw : "https://" + raw
            return AccessBlocklist.originRefusal(url: url, blocked: origins.0, allowed: origins.1)
        }
        if kind == "open_app", let name = action["name"] as? String {
            return AccessBlocklist.appRefusal(name: name.replacingOccurrences(of: ".app", with: ""), bundleID: nil, windowTitle: nil,
                                              blocked: apps.0, allowed: apps.1)
        }
        guard Self.blockablePageActions.contains(kind) else { return nil }
        if let page = context.page, !Self.isNewTabPage(page.url) {
            return AccessBlocklist.originRefusal(url: page.url, blocked: origins.0, allowed: origins.1)
        }
        guard context.page == nil, let app = context.app, !Launcher.isBrowser(app) else { return nil }
        let title = context.nativeWindow.flatMap { AXEngine.attribute($0.element, kAXTitleAttribute) as String? }
        return AccessBlocklist.appRefusal(name: app.cleanName, bundleID: app.bundleIdentifier, windowTitle: title, blocked: apps.0, allowed: apps.1)
    }

    /// Why acting on the app the model saw would be wrong now: it quit, or its pid belongs to a new process.
    // MARK: - Working in the user's open tab

    /// How a request's open tab can be reached: the extension adopts it, else the browser's native window.
    static func adoptionLane(for request: String) -> TabAdoptionRouting.Lane {
        let name = BrowserTaskRouting.browser(in: request) ?? Background.browserName
        let browser = NSWorkspace.shared.runningApplications.first { $0.cleanName == name && !$0.isTerminated }
        return TabAdoptionRouting.lane(extensionConnected: browser.map { BrowserBridge.shared.canAdoptTabs(in: $0) } ?? false,
                                       nativeLaneEnabled: NativeBackgroundCapability.enabled && browser != nil)
    }

    /// Resolves the selected existing app without launching or activating it.
    private func bindExistingBackgroundApplication(_ name: String) async -> String? {
        guard !isolatedBrowserJob else { return "Choose the existing app in the Background window picker first." }
        let target: ExplicitControlTarget
        switch await resolveControlTarget(app: name, tab: nil) {
        case .success(let match): target = match
        case .failure(let refusal): return refusal.message + ". Nothing was opened."
        }
        let app = target.app
        if let why = AccessBlocklist.appRefusal(name: app.cleanName, bundleID: app.bundleIdentifier, windowTitle: nil,
                                               blocked: Config.value("BLOCKED_APPS"), allowed: Config.value("ALLOWED_APPS")) {
            return why
        }
        if Self.existingProfileBrowser(app) {
            let names = [name.lowercased(), app.cleanName?.lowercased(), app.bundleIdentifier?.lowercased()].compactMap { $0 }
            let site = TabAdoptionRouting.siteHint(request)
            let namesSite = TabAdoptionRouting.requestsAdoption(request) && site.map { site in
                !names.contains(site) && BrowserTaskRouting.browser(in: site)?.lowercased() != app.cleanName?.lowercased()
            } == true
            return await adoptOpenTab(in: app, activeOnly: !namesSite)
        }
        if let why = NativeBackgroundCapability.appRefusal(app) { return why }
        let scan = await AXEngine.scan(app)
        guard !Task.isCancelled, isRunning else { return "Stopped" }
        if let why = NativeBackgroundCapability.canObserve(app, window: scan.nativeWindow) { return why }
        guard let window = scan.nativeWindow else { return "No readable window in \(app.cleanName ?? name) is available." }
        if let why = AccessBlocklist.appRefusal(name: app.cleanName, bundleID: app.bundleIdentifier, windowTitle: scan.window,
                                               blocked: Config.value("BLOCKED_APPS"), allowed: Config.value("ALLOWED_APPS")) {
            return why
        }
        Background.app = app
        let parent: AXUIElement? = AXEngine.attribute(window.element, kAXParentAttribute)
        let isSheet = (AXEngine.attribute(window.element, kAXRoleAttribute) as String?) == "AXSheet"
        Background.nativeWindowID = isSheet ? (parent.flatMap { AXEngine.windowID(of: $0) } ?? window.windowID) : window.windowID
        steps.append(Step(text: "Working in your existing \(app.cleanName ?? name) window", state: .info))
        log("  pinned existing app window \(window.windowID) without activating it")
        return nil
    }

    /// Finds the requested open tab in the selected browser. A missing target never opens a replacement.
    private func adoptOpenTab(in selectedBrowser: NSRunningApplication? = nil, activeOnly: Bool = false) async -> String? {
        let requested = BrowserTaskRouting.browser(in: request)
        let name = selectedBrowser?.cleanName ?? requested ?? Background.browserName
        let browser: NSRunningApplication
        if let selectedBrowser { browser = selectedBrowser }
        else {
            switch await resolveControlTarget(app: name, tab: nil) {
            case .success(let target): browser = target.app
            case .failure: return "No single existing \(name) window could be selected. Nothing was opened."
            }
        }
        guard Self.existingProfileBrowser(browser), BrowserBridge.shared.canAdoptTabs(in: browser) else {
            return "The Clinqy extension could not reach an existing signed-in tab in \(name). Nothing was opened."
        }
        let candidates: [TabAdoptionRouting.Candidate]
        do { candidates = try await BrowserBridge.shared.adoptionCandidates(in: browser) }
        catch { return "Couldn't list your open \(name) tabs: \(error.localizedDescription)" }
        var chosen: TabAdoptionRouting.Candidate?
        switch TabAdoptionRouting.choose(activeOnly ? "this tab" : request, candidates: candidates) {
        case .none:
            return "No open tab in \(name) matched the request. Nothing was opened."
        case .adopt(let id): chosen = candidates.first { $0.id == id }
        case .ask(let ids):
            let options = ids.prefix(4).compactMap { id in candidates.first { $0.id == id } }
            let labels = options.map { "\(String($0.title.prefix(60))) — \(AskingPolicy.host(of: $0.url) ?? $0.url)" }
            let reply = await askUser("Which of your open tabs should I work in?", options: labels + ["Stop task"])
            guard let reply, let index = labels.firstIndex(of: reply) else { return "No tab was selected. Nothing was opened." }
            chosen = options[index]
        }
        guard let tab = chosen, isRunning, !Task.isCancelled else { return "No tab was selected. Nothing was opened." }
        let note = await adoptChosen(tab, in: browser, askConsent: true)
        return adoptedTab != nil ? nil : note.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func existingProfileBrowser(_ app: NSRunningApplication) -> Bool {
        Launcher.isBrowser(app) || app.bundleIdentifier == "com.ardia.browser"
    }

    private func adoptChosen(_ tab: TabAdoptionRouting.Candidate, in browser: NSRunningApplication?, askConsent: Bool) async -> String {
        guard let site = AskingPolicy.scope(url: tab.url) else { return "Could not establish the selected tab's site. Nothing was opened." }
        if let why = AccessBlocklist.originRefusal(url: tab.url, blocked: Config.value("BLOCKED_ORIGINS"), allowed: Config.value("ALLOWED_ORIGINS")) {
            log("  " + why)
            return "\nThe user's open \(site) tab was not used: \(why)"
        }
        let trusted = alwaysAllow.allows(Self.adoptTabRuleKind, scope: site)
            || AskingPolicy.list(Config.value("ALLOWED_ORIGINS")).contains { AskingPolicy.hostMatches(site, pattern: $0) }
        if askConsent, !trusted {
            let options = existingBackgroundOnly ? ["Yes", "Yes, always on \(site)", "Stop task"] : TabAdoptionRouting.consentOptions(site: site)
            let remote = phoneReview
            let reply = await askUser("Work in your open \(site) tab?", options: remote ? options.filter { !AskingPolicy.isAlways($0) } : options)
            guard isRunning, !Task.isCancelled else { return "" }
            switch TabAdoptionRouting.consent(reply) {
            case .newTab:
                return "Permission to use the open \(site) tab was not granted. Nothing was opened."
            case .adoptAlways:
                guard !remote && !phoneReview else { return "Choose a one-time tab permission." }
                if !alwaysAllow.add(Self.adoptTabRuleKind, scope: site) { log("  couldn't save the rule for \(site)") }
            case .adopt: break
            }
        }
        do {
            let bridge = BrowserBridge.shared
            let info = try await bridge.adopt(tabID: tab.id, url: tab.url, in: browser)
            guard isRunning, !Task.isCancelled else { return "" }
            Background.tab = info
            Background.app = browser ?? Background.app
            Background.nativeWindowID = nil
            adoptedTab = (info.id, info.url, site)
            releasedAdoptedTab = nil
            bridge.onAdoptedRelease = { [weak self] id, reason in self?.userTookAdoptedTab(id, reason: reason) }
            log("  working in your open tab \(info.id) (\(site)) without bringing it forward")
            steps.append(Step(text: "Working in your open \(site) tab", state: .info))
            return "\nYou are working in the user's own open tab (tab \(info.id), \(site)), adopted for this run: observe it with look and act with its w-ids like a task tab; it stays in the background. Don't close it or navigate it to another site. If the user acts in it, Clinqy lets go and the run pauses until they hand it back."
        } catch {
            log("  couldn't work in your open tab: \(error.localizedDescription)")
            return "The open \(site) tab couldn't be used (\(error.localizedDescription)). Nothing was opened."
        }
    }

    /// The user acted in (or selected, or closed) the adopted tab: the extension already let go. Pause like a takeover.
    private func userTookAdoptedTab(_ id: Int, reason: String) {
        guard isRunning, let tab = adoptedTab, tab.id == id else { return }
        adoptedTab = nil
        if reason == "closed" {
            log("  you closed the tab Clinqy was working in")
            steps.append(Step(text: "You closed your \(tab.site) tab — Clinqy stopped using it", state: .info))
            if existingBackgroundOnly { finish(ok: false, "The selected background tab was closed. Nothing else was opened.") }
            return
        }
        releasedAdoptedTab = tab
        log("  you took your \(tab.site) tab back (\(reason)) — paused; hand back from Tasks or Telegram when you're done")
        steps.append(Step(text: "You took your \(tab.site) tab back — paused until you hand it back", state: .info))
        narration = "Paused — you took your tab back"
        buddy.bubble("You took your tab back — I've paused. Hand it back when you're done.", for: 8)
        if RunSupervisor.shared.entry(taskRecordID) != nil, !RunSupervisor.shared.isPaused(taskRecordID) {
            RunSupervisor.shared.apply(.takeOver, to: taskRecordID)
        }
    }

    /// Handed back: adopt the same tab again (its site may have changed while the user had it).
    private func readoptAfterHandBack() async -> String {
        guard let released = releasedAdoptedTab else { return "" }
        let current = (try? await BrowserBridge.shared.adoptionCandidates(in: Background.app))?.first { $0.id == released.id }
        guard let current else {
            releasedAdoptedTab = nil
            return " Your tab is no longer available. No replacement was opened."
        }
        let sameSite = AskingPolicy.scope(url: current.url) == released.site
        let note = await adoptChosen(current, in: Background.app, askConsent: !sameSite)
        return adoptedTab?.id == released.id ? " Clinqy is working in your tab again: " + (current.title.isEmpty ? current.url : String(current.title.prefix(80))) + "." : note
    }

    private func nativeBackgroundCandidate(named name: String) -> NSRunningApplication? {
        let key = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matches = NSWorkspace.shared.runningApplications.filter {
            !$0.isTerminated && !Launcher.isBrowser($0) && $0.processIdentifier != getpid()
                && ($0.cleanName?.lowercased() == key || $0.bundleIdentifier?.lowercased() == key)
        }
        return matches.count == 1 ? matches[0] : nil
    }

    /// The pinned native window read as stale right before input (bringing the app to the front often re-renders it):
    /// re-resolve it once, by its window ID, and re-read its elements. Accepted only for the same process and window,
    /// fresh again, and, when the action names an element id, only when that id still names the very same AX element.
    private func recoverStaleWindow(_ context: inout ActionContext, app: NSRunningApplication, reason: String, id: String?) async -> Bool {
        guard StaleWindowRecovery.retries(reason: reason), let old = context.nativeWindow, old.pid == app.processIdentifier else { return false }
        let named = id.flatMap { AXEngine.lookup($0, in: context.elements) }
        if id != nil, named == nil { return false }
        try? await Task.sleep(for: .milliseconds(150))
        let scan = await AXEngine.scan(app, windowID: old.windowID)
        guard let fresh = scan.nativeWindow,
              StaleWindowRecovery.accepts(sameProcess: fresh.identity == old.identity, sameWindowID: fresh.windowID == old.windowID,
                                          freshNow: fresh.staleness(includeContent: true) == nil) else { return false }
        if let id, let named {
            guard let now = AXEngine.lookup(id, in: scan.elements), CFEqual(now.element, named.element) else { return false }
        }
        context.elements = scan.elements; context.fingerprint = scan.fingerprint; context.nativeWindow = fresh
        log("    the pinned window looked stale (\(reason)); re-resolved it once and it is the same window")
        return true
    }

    private func staleApp(_ context: ActionContext) -> String? {
        guard let id = context.identity, !AXEngine.isSameProcess(id) else { return nil }
        return "\(context.app?.cleanName ?? "the app") quit or restarted since the last look; look again"
    }

    /// Marks where a click is about to land on the latest screenshot (runs/<run>/step<N>.jpg), for chasing misclicks.
    private func traceClick(_ point: CGPoint, in app: NSRunningApplication?) {
        guard !isTest, !runDry, let app else { return }
        clickCount += 1
        let (n, id) = (clickCount, runID)
        Task { await Screenshot.saveClickTrace(app: app, point: point, step: n, runID: id) }
    }

    /// Undo for a step that navigated: close the tab it opened, else go back in the tab.
    private func registerNavigationUndo(_ line: Int, label: String, closing tab: Int?, app: NSRunningApplication?) {
        guard !runDry, line < steps.count else { return }
        StepUndo.shared.register(step: steps[line].id, kind: .navigation, label: label) {
            let bridge = BrowserBridge.shared
            if let tab { return (try? await bridge.closeTab(tab, in: app)) != nil }
            guard let current = await bridge.activeTab(in: app) else { return false }
            return await bridge.tabCommand("goBack", on: current, ["tabId": current.id]) != nil
        }
    }

    /// The app's focused element (to read, or later restore, a native field's text).
    private static func focusedElement(of app: NSRunningApplication) -> AXUIElement? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateApplication(app.processIdentifier), kAXFocusedUIElementAttribute as CFString, &ref) == .success,
              let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return (ref as! AXUIElement)
    }

    /// Finder jobs without Finder: Spotlight search, listing, renaming/moving (undoable), sorting a folder, trash.
    private func files(_ action: [String: Any]) async -> ActionResult {
        let op = (action["op"] as? String ?? "find").lowercased()
        let path = { (s: String) in URL(fileURLWithPath: (s as NSString).expandingTildeInPath) }
        let list = { (key: String) in ((action[key] as? [String]) ?? (action[key] as? String).map { [$0] } ?? []).map(path) }
        let folder = (action["folder"] as? String).map(path)
        switch op {
        case "find", "search":
            let query = action["query"] as? String
            let line = begin("Find files\(query.map { ": \($0.prefix(30))" } ?? "")")
            let hits = await Files.find(query: query, kind: action["kind"] as? String, from: action["from"] as? String,
                                        days: (action["days"] as? NSNumber)?.intValue, folder: folder,
                                        limit: min(50, (action["limit"] as? NSNumber)?.intValue ?? 20))
            return end(line, .init(ok: true, summary: hits.isEmpty ? "no files match (try fewer words, another kind, or more days)"
                                   : "\(hits.count) files, newest first:\n" + hits.map(Files.describe).joined(separator: "\n")))

        case "list":
            guard let folder else { return fail("files list needs folder") }
            let line = begin("List \(folder.lastPathComponent)")
            do { return end(line, .init(ok: true, summary: try Files.list(folder, sort: (action["sort"] as? String ?? "date").lowercased(), limit: 60))) }
            catch { return end(line, fail(error.localizedDescription)) }

        case "rename", "move":
            var pairs: [(URL, URL)] = []
            if op == "rename" {
                for r in action["renames"] as? [[String: Any]] ?? [] {
                    guard let from = (r["from"] as? String).map(path), let to = r["to"] as? String, !to.isEmpty else { continue }
                    pairs.append((from, to.contains("/") ? path(to) : from.deletingLastPathComponent().appendingPathComponent(to)))
                }
            } else {
                guard let dest = (action["to"] as? String).map(path) else { return fail("files move needs to (a folder)") }
                pairs = list("files").map { ($0, dest.appendingPathComponent($0.lastPathComponent)) }
            }
            guard !pairs.isEmpty else { return fail(op == "rename" ? "files rename needs renames: [{\"from\": path, \"to\": new name}]" : "files move needs files") }
            let line = begin("\(op == "rename" ? "Rename" : "Move") \(pairs.count) file\(pairs.count == 1 ? "" : "s")")
            do {
                let (done, skipped) = try Files.apply(pairs)
                return end(line, .init(ok: !done.isEmpty, summary: "\(op == "rename" ? "renamed" : "moved") \(done.count): "
                    + done.prefix(30).map { "\($0.0.lastPathComponent) → \($0.1.path)" }.joined(separator: "; ")
                    + (skipped.isEmpty ? "" : ". Skipped: " + skipped.joined(separator: "; ")) + ". (files undo puts them back)"))
            } catch { return end(line, fail(error.localizedDescription)) }

        case "organize", "sort", "tidy":
            let target = folder ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
            let apply = action["apply"] as? Bool ?? false
            let line = begin("\(apply ? "Sort" : "Plan sorting") \(target.lastPathComponent)")
            do {
                let plan = try Files.organizePlan(target)
                guard !plan.isEmpty else { return end(line, .init(ok: true, summary: "nothing to sort in \(target.path)")) }
                let groups = Dictionary(grouping: plan) { $0.1.deletingLastPathComponent().lastPathComponent }
                    .map { "\($0.key): \($0.value.count)" }.sorted().joined(separator: ", ")
                guard apply else {
                    return end(line, .init(ok: true, summary: "plan for \(target.path) (\(plan.count) files into subfolders): \(groups). "
                                           + "Nothing moved yet — confirm with the user, then files organize with apply:true."))
                }
                let (done, skipped) = try Files.apply(plan)
                return end(line, .init(ok: true, summary: "sorted \(done.count) files in \(target.path) into \(groups)"
                                       + (skipped.isEmpty ? "" : ". Skipped: " + skipped.prefix(10).joined(separator: "; ")) + ". (files undo puts them back)"))
            } catch { return end(line, fail(error.localizedDescription)) }

        case "undo":
            let line = begin("Undo the last file changes")
            do { return end(line, .init(ok: true, summary: try Files.undo())) } catch { return end(line, fail(error.localizedDescription)) }

        case "trash", "delete":
            let urls = list("files")
            guard !urls.isEmpty else { return fail("files trash needs files") }
            let line = begin("Move \(urls.count) to Trash")
            guard await confirmRisky("Move to Trash", scope: .app("Finder")) else { return end(line, fail("the user said not to delete them")) }
            return end(line, .init(ok: true, summary: await Files.trash(urls)))

        case "reveal", "show":
            let urls = list("files").filter { FileManager.default.fileExists(atPath: $0.path) }
            guard !urls.isEmpty else { return fail("files reveal needs files that exist") }
            let line = begin("Show in Finder")
            NSWorkspace.shared.activateFileViewerSelecting(urls)
            return end(line, .init(ok: true, summary: "selected \(urls.count) in a Finder window"))

        default:
            return fail("files op: find, list, rename, move, organize, undo, trash or reveal")
        }
    }

    /// Recover only the observation surface when an owned popup disappears. This changes the
    /// logical background tab, never browser focus, and never clears the pending child input.
    private func restoreOwnedOpenerObservation() async -> BrowserBridge.Page? {
        guard Background.active, Background.usesExtension, !Task.isCancelled, isRunning,
              let pending = pendingVerification, let baseline = pending.opener,
              baseline.runID == runID, let id = baseline.page.tabId,
              BrowserBridge.shared.ownsBackgroundPage(baseline.page),
              let current = await BrowserBridge.shared.snapshot(of: .init(id: id, url: baseline.page.url, connection: baseline.page.connection)),
              BrowserBridge.shared.ownsBackgroundPage(current),
              OwnedOpenerEvidencePolicy.permitsObservation(kind: pending.kind, delivery: pending.delivery,
                  consequential: pending.consequential, sameRun: baseline.runID == runID,
                  sameConnection: current.connection == baseline.page.connection,
                  expectedTab: baseline.page.tabId, currentTab: current.tabId,
                  expectedDocument: baseline.page.documentID, currentDocument: current.documentID),
              !Task.isCancelled else { return nil }
        Background.tab = .init(id: id, url: current.url, connection: current.connection)
        log("  restored owned opener observation after popup became unavailable; pending input remains unverified")
        return current
    }

    private func pendingTabRecovery(in context: ActionContext) -> String? {
        guard let pending = pendingVerification else { return nil }
        if let opener = pending.opener, opener.runID == runID,
           context.page?.connection == opener.page.connection, context.page?.tabId == opener.page.tabId,
           context.page?.documentID == opener.page.documentID {
            return "The earlier click in the owned popup still needs verification. This exact opener was read before that click: use verify text for its NEW result acknowledgement here. Switching tabs or popup closure alone proves nothing. Do not repeat the child click or complete a grouped checklist outcome before all its results are evidenced."
        }
        return AgentPrompt.pendingTabRecovery(kind: pending.kind, target: pending.webTarget?.text,
            originalTab: pending.tabID, currentTab: context.page?.tabId, ordinaryDelivered: pending.visualOK)
    }

    /// Browser tabs: list them, bring one to the front, close one Clinqy opened, or read one without switching to it.
    private func tab(_ action: [String: Any], context: inout ActionContext) async -> ActionResult {
        let op = (action["op"] as? String ?? "list").lowercased()
        let id = (action["id"] as? NSNumber)?.intValue ?? (action["id"] as? String).flatMap { Int($0.filter(\.isNumber)) }
        let bridge = BrowserBridge.shared
        guard bridge.isConnected else {
            return fail(Background.active ? "The background browser connection is unavailable."
                : "Tab ids are unavailable without a browser connection. Continue in foreground using observed e-ids or look and screenshot coordinates, open_url, and browser key shortcuts. No extension installation is needed for basic foreground control.")
        }
        let app = context.app.flatMap { Launcher.isBrowser($0) ? $0 : nil }
        if op != "list", id == nil { return fail("tab \(op) needs id (from tab list)") }
        do {
            switch op {
            case "list":
                let tabs = try await bridge.tabs(in: app)
                return .init(ok: true, summary: tabs.isEmpty ? "no tabs" : "tabs in the front window:\n" + BrowserBridge.describe(tabs))
            case "switch" where Background.active:
                let line = begin("Switch tab")
                guard let conn = Background.tab?.connection else { return end(line, fail("you have no tab of your own yet; open_url opens one")) }
                guard let page = await bridge.snapshot(tab: id!, in: app) else { return end(line, fail("That tab does not belong to this task or is unavailable")) }
                Background.tab = BrowserBridge.TabInfo(id: id!, url: page.url, connection: conn)
                await refresh(&context)
                let recovery = pendingTabRecovery(in: context)
                return end(line, .init(ok: true, summary: "working on tab \(id!) now (in the background): \(context.page?.title.prefix(80) ?? "")"
                    + (recovery.map { "\n" + $0 } ?? "")))
            case "switch":
                let line = begin("Switch tab")
                try await bridge.switchTab(id!, in: app)
                // Until the browser reports it as the active tab (at most the 400 ms this used to sleep).
                await SettleWait.until(capMs: 400, stepMs: 40) { await bridge.activeTab(in: app)?.id == id! }
                await refresh(&context)
                let recovery = pendingTabRecovery(in: context)
                return end(line, .init(ok: true, summary: "tab \(id!) is in front: \(context.page?.title.prefix(80) ?? "")"
                    + (recovery.map { "\n" + $0 } ?? "")))
            case "close":
                let line = begin("Close tab")
                try await bridge.closeTab(id!, in: app)
                // Until another tab is the active one (at most the 300 ms this used to sleep).
                await SettleWait.until(capMs: 300, stepMs: 40) { await bridge.activeTab(in: app).map { $0.id != id! } ?? false }
                await refresh(&context)
                return end(line, .init(ok: true, summary: "closed tab \(id!)"))
            case "look", "read":
                let line = begin("Read another tab")
                guard let page = await bridge.snapshot(tab: id!, in: app) else { return end(line, fail("couldn't read tab \(id!)")) }
                return end(line, .init(ok: true, summary: "tab \(id!) (read only — switch to it to act on it): \(page.title)\nURL: \(page.url)\n"
                                       + Observation.pageList(page) + (page.text.isEmpty ? "" : "\nText on screen: \(page.text.prefix(4000))")))
            default:
                return fail("tab op: list, switch, close or look")
            }
        } catch {
            return fail(error.localizedDescription)
        }
    }

    /// Waits until `text` shows (or, with gone, stops showing) in the page's text, the window's elements or title,
    /// polling cheaply; text recognition on the screen is the last resort, every few polls. "Gone" must hold on two
    /// checks at least half a second apart: pages re-render, and a spinner that blinks out for a frame isn't done.
    /// Read only the owned tab that received the click. Waiting never repeats input.
    private func confirmedResult(_ text: String, on page: BrowserBridge.Page, until deadline: Date) async -> Bool {
        let bridge = BrowserBridge.shared
        let remaining = min(30, deadline.timeIntervalSinceNow)
        if remaining >= 0.01 {
            _ = try? await bridge.perform("waitText", on: page, ["text": text, "gone": false, "ms": Int(remaining * 1000)], timeout: remaining + 3)
        }
        guard !Task.isCancelled, let read = try? await bridge.perform("read", on: page) else { return false }
        return (read["text"] as? String)?.contains(text) == true
    }

    private func waitFor(_ text: String, gone: Bool, seconds: Double, context: inout ActionContext) async -> ActionResult {
        let want = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !want.isEmpty, let app = context.app else { return fail("wait needs for:\"<text>\" and an app in front") }
        let line = begin(gone ? "Wait for “\(text.prefix(30))” to go" : "Wait for “\(text.prefix(30))”")
        let started = Date()
        if context.page == nil {
            return end(line, await watchFor(text, gone: gone, seconds: seconds, app: app, context: &context))
        }
        // A long wait is progress, not a stuck step (a slow final text recognition included).
        let beat = Task { [weak self] in
            while !Task.isCancelled {
                self?.lastProgress = Date()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        defer { beat.cancel() }
        // The page itself wakes us the moment the text shows (or goes): no ¼-second polling. Text in embedded frames,
        // the window's own controls and pictures of text aren't seen there, so a miss still gets the checks below
        // (quickly: the time is spent). An extension without waitText just falls through to them.
        if let page = context.page,
           let r = try? await BrowserBridge.shared.perform("waitText", on: page, ["text": text, "gone": gone, "ms": Int(seconds * 1000)],
                                                           timeout: seconds + 3),
           r["met"] as? Bool == true {
            await refresh(&context)
            let took = String(format: "%.1f", Date().timeIntervalSince(started))
            return end(line, .init(ok: true, summary: "\(text.debugDescription) \(gone ? "is gone" : "shows") (after \(took) s)"))
        }
        var goneSince: Date?
        while true {
            guard !Task.isCancelled else { return end(line, fail("cancelled")) }
            // The page's own text is enough while polling; text recognition on a whole browser window takes
            // seconds, so it's only the last word (at the timeout, or to confirm a "gone").
            let useOCR = Date().timeIntervalSince(started) >= seconds
            let seen = await Self.shows(want, app: app, page: context.page, ocr: useOCR)
            if gone {
                if seen { goneSince = nil }
                else if let since = goneSince, Date().timeIntervalSince(since) >= 0.5 {
                    // Settled: one last look with text recognition, which also sees pictures of text.
                    if !(await Self.shows(want, app: app, page: context.page, ocr: true)) { break }
                    goneSince = nil
                } else if goneSince == nil { goneSince = Date() }
            } else if seen { break }
            if Date().timeIntervalSince(started) >= seconds, goneSince == nil {   // (a pending "gone" gets its re-check)
                await refresh(&context)
                // Most misses are the wording ("Application sent" for "Application submitted"): show what's closest.
                var near = ""
                if !gone, let page = context.page, let r = try? await BrowserBridge.shared.perform("read", on: page) {
                    let close = Self.closest(to: text, in: (r["title"] as? String ?? "") + "\n" + (r["text"] as? String ?? ""))
                    // "Policy created" vs "Policy lab7-ecr created.": the same words in order, with a name between, is the
                    // message that was meant.
                    if let hit = close.first(where: { Self.wordsInOrder(text, in: $0) }) {
                        return end(line, .init(ok: true, summary: "“\(hit.prefix(80))” shows (what \(text.debugDescription) meant)"))
                    }
                    if !close.isEmpty { near = "; closest on the page: " + close.map { "“\($0)”" }.joined(separator: ", ") }
                }
                return end(line, fail("after \(Int(seconds)) s \(text.debugDescription) \(gone ? "still shows" : "hasn't appeared")\(near); look at what's there instead"))
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        await refresh(&context)
        let took = String(format: "%.1f", Date().timeIntervalSince(started))
        return end(line, .init(ok: true, summary: "\(text.debugDescription) \(gone ? "is gone" : "shows") (after \(took) s)"))
    }

    /// Up to three lines of `text` sharing the most words with `want` (at least a third of them), for a wait that missed.
    nonisolated static func closest(to want: String, in text: String) -> [String] {
        let words = { (s: String) in Set(s.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count >= 3 }) }
        let target = words(want)
        guard !target.isEmpty else { return [] }
        let lines = text.split(whereSeparator: { $0 == "\n" || $0 == "·" || $0 == "|" })
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.count >= 3 && $0.count <= 160 }
        var seen = Set<String>()
        return lines.compactMap { line -> (String, Double)? in
            let share = Double(words(line).intersection(target).count) / Double(target.count)
            return share >= 0.34 ? (line, share) : nil
        }.sorted { $0.1 > $1.1 }.map(\.0).filter { seen.insert($0.lowercased()).inserted }.prefix(3).map { String($0.prefix(80)) }
    }

    /// waitFor outside a web page: the app's own Accessibility notifications wake the check (Watch), so nothing is
    /// re-read on a timer. A "gone" must still hold half a second later; text recognition is the last word either way.
    private func watchFor(_ text: String, gone: Bool, seconds: Double, app: NSRunningApplication,
                          context: inout ActionContext) async -> ActionResult {
        let started = Date()
        // Watch can sit quietly for the whole timeout: that's waiting, not a stuck step.
        let beat = Task { [weak self] in
            while !Task.isCancelled {
                self?.lastProgress = Date()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        defer { beat.cancel() }
        var met = false
        let scope = context.nativeWindow?.element   // the observed window, not any window of the app
        while !Task.isCancelled {
            let left = seconds - Date().timeIntervalSince(started)
            guard left > 0 else { break }
            guard await Watch.until(app: app, text: text, gone: gone, timeout: left, window: scope) else { break }
            if !gone { met = true; break }
            try? await Task.sleep(for: .milliseconds(500))
            if !Watch.contains(pid: app.processIdentifier, text.lowercased(), window: scope) { met = true; break }
        }
        if Task.isCancelled { return fail("cancelled") }
        // Pictures of text (and apps that don't publish their text) only show to text recognition.
        let observedWindow = context.nativeWindow
        let onScreen = { () async -> Bool in
            guard let observedWindow, observedWindow.staleness() == nil else { return false }
            return (await Reader.ocr(app, window: observedWindow))?.lowercased().contains(text.lowercased()) ?? false
        }
        if !met, !gone { met = await onScreen() } else if met, gone, await onScreen() { met = false }
        await refresh(&context)
        guard met else {
            return fail("after \(Int(seconds)) s \(text.debugDescription) \(gone ? "still shows" : "hasn't appeared"); look at what's there instead")
        }
        return .init(ok: true, summary: "\(text.debugDescription) \(gone ? "is gone" : "shows") (after \(String(format: "%.1f", Date().timeIntervalSince(started))) s)")
    }

    /// Whether the text shows in the page (title, listed elements, text) or the app's window, or — with ocr — on screen.
    private static func shows(_ want: String, app: NSRunningApplication, page: BrowserBridge.Page?, ocr: Bool) async -> Bool {
        if let page, let r = try? await BrowserBridge.shared.perform("read", on: page),
           ((r["title"] as? String ?? "") + "\n" + (r["text"] as? String ?? "")).lowercased().contains(want) { return true }
        if Background.active { return false }
        let scan = await AXEngine.scan(app)
        if scan.window.lowercased().contains(want) || scan.focused.lowercased().contains(want)
            || scan.elements.contains(where: { $0.label.lowercased().contains(want) }) { return true }
        return ocr ? (await Reader.ocr(app))?.lowercased().contains(want) ?? false : false
    }

    /// What a failed shell step's error means and what to do instead (the raw zsh/cp messages led to retries).
    static func shellHint(_ output: String) -> String {
        if output.contains("/Library/Containers/") || output.contains("/Library/Group Containers/"),
           output.contains("Operation not permitted") || output.contains("Permission denied") {
            return "\n→ That file is inside another app's sandbox (~/Library/Containers), which can't be read or copied by path. "
                + "Open it in its app and read with no path (in Preview, read copies all its text), or have the app save/export a copy "
                + "to ~/Downloads and use that."
        }
        if output.contains("no matches found") || (output.contains("No such file or directory") && output.contains("*")) {
            return "\n→ The pattern matched no files. Check the folder exists and what's in it (ls -la \"<folder>\"), or search with "
                + "files find (name words + kind) instead of guessing a folder."
        }
        if output.contains("No such file or directory") {
            return "\n→ Check the path: quote paths with spaces (\"~/Downloads/resume stuff/a.pdf\" won't expand ~ inside quotes — "
                + "use \"$HOME/Downloads/resume stuff/a.pdf\"), and ls the folder or use files find to get the exact name."
        }
        return ""
    }

    /// Dry run: instead of acting, mark the target and say what would happen. nil = this action is safe to really do
    /// (opening, scrolling, reading, asking, anything that only looks).
    private func rehearse(_ kind: String, _ action: [String: Any], context: inout ActionContext) async -> ActionResult? {
        let lookOnly: Set<String> = ["delegate", "collect", "open_app", "open_url", "scroll", "look", "read", "wait", "recall", "dictionary", "ask", "show", "think",
                                     "point", "mark", "annotate", "review", "assert", "extract", "plan", "capabilities"]
        let readOps: [String: Set<String>] = ["event": ["list", "find", "search", "free", "busy"], "calendar": ["list", "find", "search", "free", "busy"],
                                              "reminder": ["list"], "files": ["find", "search", "list", "reveal", "show"],
                                              "application": ["find", "check", "list", "show"], "pdf": ["info"], "media": ["info"],
                                              "tab": ["list", "look", "read"]]
        let op = (action["op"] as? String ?? "").lowercased()
        if lookOnly.contains(kind) || readOps[kind]?.contains(op) == true { return nil }
        if kind == "files", op == "organize" || op == "sort" || op == "tidy", action["apply"] as? Bool != true { return nil }   // only plans

        let text = (action["text"] as? String).map { "“\($0.prefix(40))”" } ?? ""
        var what: String
        switch kind {
        case "click": what = "click"
        case "type": what = "type \(text)"
        case "choose": what = "choose “\((action["option"] as? String ?? "").prefix(40))”"
        case "upload": what = "upload \(((action["file"] as? String) ?? "").split(separator: "/").last ?? "a file")"
        case "key": what = "press \(action["keys"] as? String ?? "?")"
        case "email": what = "email \((action["to"] as? [String] ?? []).joined(separator: ", "))"
        case "event", "calendar": what = "add “\(action["title"] as? String ?? "")” to the calendar at \(action["start"] as? String ?? "?")"
        case "reminder": what = "\(op.isEmpty ? "add" : op) reminder “\(action["title"] as? String ?? "")”"
        case "table": what = "write \((action["rows"] as? [Any])?.count ?? 0) rows to \(action["to"] as? String ?? "csv")"
        case "applescript", "shell": what = "run a \(kind == "shell" ? "command" : "script")"
        default: what = "\(kind)\(op.isEmpty ? "" : " \(op)")"
        }
        var rect: CGRect?
        var name: String?
        if action["id"] != nil {
            if Self.isWebRef(action["id"]), let (el, r) = webTarget(action["id"], context) { rect = r; name = el.text }
            else if !Self.isWebRef(action["id"]), let el = await resolve(action["id"], context: &context) { rect = el.frame; name = el.shortLabel }
            else { return fail("element \(action["id"] ?? "?") isn't on screen") }
        } else if kind == "click", let x = (action["x"] as? NSNumber)?.doubleValue, let y = (action["y"] as? NSNumber)?.doubleValue,
                  let p = context.coordinateCapture?.screenPoint(x: x, y: y) {
            rect = CGRect(x: p.x - 18, y: p.y - 18, width: 36, height: 36)
        } else if kind == "click", let shown = action["text"] as? String {
            name = shown
        }
        let target = name.map { " · \($0.prefix(30))" } ?? ""
        let line = begin("Would \(what)\(target)")
        if let rect {
            await buddy.mark(rect, label: String(("would " + what).prefix(24)))
            try? await Task.sleep(for: .milliseconds(700))   // long enough to see each one
        } else {
            buddy.bubble("would \(what)", for: 2)
            try? await Task.sleep(for: .milliseconds(500))
        }
        hand.lingerBeforeHome = 3.5
        return end(line, .init(ok: true, summary: "DRY RUN — not done: would \(what)\(target). The screen didn't change; plan the next step as if it had worked."))
    }

    static func isWebRef(_ ref: Any?) -> Bool { (ref as? String)?.lowercased().hasPrefix("w") == true }

    private func annotateScreen(_ action: [String: Any], batch: Bool, context: inout ActionContext) async -> ActionResult {
        let marks: [[String: Any]]
        if batch {
            guard let requested = action["marks"] as? [[String: Any]], !requested.isEmpty else { return fail("No annotation targets were provided") }
            marks = requested
        } else {
            var mark = action
            mark["shape"] = "callout"
            marks = [mark]
        }
        if marks.contains(where: { Self.isWebRef($0["id"]) || Self.isWebRef($0["to_id"]) }) {
            guard let page = context.page else { return fail("Take a fresh look at the browser tab before drawing") }
            return await annotateBrowser(marks, page: page, seen: batch ? context.seen : nil)
        }
        return await annotateNative(marks, context: &context)
    }

    private func annotateBrowser(_ marks: [[String: Any]], page: BrowserBridge.Page, seen: BrowserBridge.Page?) async -> ActionResult {
        func index(_ ref: Any?) -> Int? {
            guard let current = Self.webIndex(ref) else { return nil }
            if let seen { return Self.rematch(current, from: seen, to: page) }
            return page.elements.contains(where: { $0.index == current }) ? current : nil
        }
        var webMarks: [[String: Any]] = []
        for mark in marks {
            guard let start = index(mark["id"]), let shape = mark["shape"] as? String,
                  mark["to_x"] == nil, mark["to_y"] == nil else { return fail("Browser annotations need current w-ids from the same tab. Look again if an element moved or changed.") }
            var webMark: [String: Any] = ["index": start, "shape": shape]
            if let ref = mark["to_id"] {
                guard let end = index(ref), end != start else { return fail("An arrow or line needs a different visible w-id for its endpoint") }
                webMark["endIndex"] = end
            }
            if let label = mark["label"] as? String { webMark["label"] = String(label.prefix(60)) }
            webMarks.append(webMark)
        }
        let line = begin(marks.count == 1 ? "Draw annotation" : "Draw \(marks.count) annotations")
        do {
            let shown = try await BrowserBridge.shared.annotate(webMarks, on: page)
            guard shown == marks.count else { return end(line, fail("The browser did not confirm displaying every annotation")) }
            let status = shown == 1 ? "Drew one annotation" : "Drew \(shown) annotations"
            return end(line, .init(ok: true, summary: status + " in the browser tab"))
        } catch {
            return end(line, fail("Couldn't draw in the observed browser tab: \(error.localizedDescription)"))
        }
    }

    private func annotateNative(_ marks: [[String: Any]], context: inout ActionContext) async -> ActionResult {
        guard !Background.active, let window = context.nativeWindow else {
            return fail("Drawing native annotations needs the visible observed window")
        }
        let count = marks.count
        let status = count == 1 ? "Drew one annotation" : "Drew \(count) annotations"
        let capture = context.coordinateCapture
        var screenshotPoints: [CGPoint] = []
        func screenAnchor(x: Any?, y: Any?, width: Any? = nil, height: Any? = nil) -> NativeAnnotation.Anchor? {
            guard let x = (x as? NSNumber)?.doubleValue, let y = (y as? NSNumber)?.doubleValue,
                  let capture, capture.window.id == window.id, let point = capture.screenPoint(x: x, y: y) else { return nil }
            let w = (width as? NSNumber)?.doubleValue ?? 36, h = (height as? NSNumber)?.doubleValue ?? 36
            guard (2...2048).contains(w), (2...2048).contains(h) else { return nil }
            screenshotPoints.append(CGPoint(x: x, y: y))
            let scaled = CGSize(width: CGFloat(w) * capture.pointScale.width, height: CGFloat(h) * capture.pointScale.height)
            return .screenshot(CGRect(x: point.x - scaled.width / 2, y: point.y - scaled.height / 2, width: scaled.width, height: scaled.height))
        }
        var nativeMarks: [NativeAnnotation] = []
        for mark in marks {
            let from: NativeAnnotation.Anchor?
            let to: NativeAnnotation.Anchor?
            if let id = mark["id"] { from = await resolve(id, context: &context).map(NativeAnnotation.Anchor.element) }
            else { from = screenAnchor(x: mark["x"], y: mark["y"], width: mark["w"], height: mark["h"]) }
            if let ref = mark["to_id"] {
                guard (ref as? String)?.lowercased() != (mark["id"] as? String)?.lowercased() else { return fail("An arrow or line needs a different endpoint") }
                to = await resolve(ref, context: &context).map(NativeAnnotation.Anchor.element)
                guard to != nil else { return fail("An annotation endpoint is stale. Look again at the same window.") }
            } else if mark["to_x"] != nil || mark["to_y"] != nil {
                to = screenAnchor(x: mark["to_x"], y: mark["to_y"])
                guard to != nil else { return fail("The annotation endpoint needs coordinates from the latest screenshot of this window") }
            } else { to = nil }
            guard let from, let raw = mark["shape"] as? String, let shape = ActionContract.AnnotationShape(rawValue: raw) else {
                return fail("An annotation needs a current native e-id or coordinates from the latest screenshot of this window")
            }
            nativeMarks.append(.init(shape: shape, label: (mark["label"] as? String).map { String($0.prefix(60)) }, from: from, to: to))
        }
        if !screenshotPoints.isEmpty, let capture {
            let verified: Bool? = await BrowserBridge.shared.captureWithoutAnnotations(context.page) {
                await capture.matchesScreenshotPoints(screenshotPoints)
            }
            guard verified == true else { return fail("The screenshot target changed or couldn't be checked. Take a fresh look before drawing.") }
        }
        let line = begin(count == 1 ? "Draw annotation" : "Draw \(count) annotations")
        guard await buddy.showAnnotations(nativeMarks, in: window) else { return end(line, fail("The observed window or an annotation target is no longer visible. Take a fresh look.")) }
        return end(line, .init(ok: true, summary: status + " in the observed window"))
    }

    /// A page element by its w-id, with its rect on screen.
    private func webTarget(_ ref: Any?, _ context: ActionContext) -> (BrowserBridge.PageElement, CGRect)? {
        guard let page = context.page, let web = context.webArea, let ref = ref as? String,
              let n = Int(ref.dropFirst()), let el = page.elements.first(where: { $0.index == n }) else { return nil }
        let sx = web.width / page.viewport.width, sy = web.height / page.viewport.height
        let rect = CGRect(x: web.minX + el.rect.minX * sx, y: web.minY + el.rect.minY * sy,
                          width: el.rect.width * sx, height: el.rect.height * sy)
        lastTarget = .init(kind: "web", role: el.role, label: el.text)
        return (el, rect.intersection(web).isNull ? rect : rect.intersection(web))
    }

    /// Semantic browser targets are revalidated by the driver immediately before delivery. Native
    /// coordinates refer to the exact annotated screenshot, never global screen coordinates.
    private func pointerGesture(_ action: [String: Any], context: inout ActionContext) async -> ActionResult {
        guard let raw = action["do"] as? String, let kind = PointerGesture.Kind(rawValue: raw) else { return fail("unknown gesture") }
        let line = begin(raw.replacingOccurrences(of: "_", with: " "))
        if Self.isWebRef(action["id"]) {
            guard let (element, sourceRect) = await liveWebTarget(action["id"], &context), let page = context.page else {
                return end(line, fail("gesture target is stale; observe again"))
            }
            if kind != .hover, let why = await approve(element.text, role: element.role, page: page) {
                return end(line, .init(outcome: .refused, summary: why))
            }
            // The driver resolves both endpoints again, including embedded-frame provenance.
            var args: [String: Any] = ["gesture": raw, "index": element.index]
            var destinationRect: CGRect?
            if kind == .drag {
                guard let ref = action["to_id"], let (destination, rect) = await liveWebTarget(ref, &context) else {
                    return end(line, fail("drag needs a current to_id in the same browser page"))
                }
                args["toIndex"] = destination.index
                destinationRect = rect
            }
            if Background.active {
                do { _ = try await pageMutation("cdpGesture", on: page, args) }
                catch { return end(line, .init(outcome: .uncertain, summary: "Gesture may have been delivered: " + error.localizedDescription, effect: .look)) }
            } else {
                // Debugger input is reserved for owned background tabs. Personal foreground tabs keep
                // native hit-checked input, with endpoint geometry checked against the live DOM first.
                guard let app = context.app, let window = context.nativeWindow, let web = context.webArea,
                      page.viewport.width > 0, page.viewport.height > 0 else { return end(line, fail("No observed foreground browser window")) }
                func point(_ index: Int, rect: CGRect) async -> CGPoint? {
                    guard let spot = try? await BrowserBridge.shared.perform("locate", on: page, ["index": index, "reveal": false]),
                          spot["hit"] as? Bool == true, spot["still"] as? Bool == true,
                          let x = (spot["px"] as? NSNumber)?.doubleValue, let y = (spot["py"] as? NSNumber)?.doubleValue else { return nil }
                    let p = CGPoint(x: web.minX + x * web.width / page.viewport.width, y: web.minY + y * web.height / page.viewport.height)
                    return rect.insetBy(dx: -2, dy: -2).contains(p) && web.contains(p) ? p : nil
                }
                let destination: CGPoint?
                if let index = args["toIndex"] as? Int, let rect = destinationRect { destination = await point(index, rect: rect) }
                else { destination = nil }
                guard kind != .drag || destination != nil, let source = await point(element.index, rect: sourceRect),
                      let plan = PointerGesture(kind: kind, start: .init(x: source.x, y: source.y), end: destination.map { .init(x: $0.x, y: $0.y) }) else {
                    return end(line, fail("Gesture endpoints moved or are covered; observe again"))
                }
                await Launcher.bringToFront(app)
                inputDeliveryStarted = true
                if let why = await hand.gesture(plan, in: app, window: window) { return end(line, fail(why)) }
            }
        } else {
            guard !Background.active, let app = context.app, let window = context.nativeWindow else {
                return end(line, fail("native gestures require an observed foreground window"))
            }
            var start: CGPoint?, destination: CGPoint?
            if let ref = action["id"], let el = await resolve(ref, context: &context) {
                if kind != .hover, let why = await approve(el.label, role: el.role, page: nil, app: app.cleanName) { return end(line, .init(outcome: .refused, summary: why)) }
                start = el.center
            } else if action["id"] == nil, let x = (action["x"] as? NSNumber)?.doubleValue, let y = (action["y"] as? NSNumber)?.doubleValue {
                start = await context.coordinateCapture?.validatedScreenPoint(x: x, y: y)
            }
            if kind == .drag {
                if let ref = action["to_id"], !Self.isWebRef(ref), let el = await resolve(ref, context: &context) { destination = el.center }
                else if action["to_id"] == nil, let x = (action["to_x"] as? NSNumber)?.doubleValue, let y = (action["to_y"] as? NSNumber)?.doubleValue {
                    destination = await context.coordinateCapture?.validatedScreenPoint(x: x, y: y)
                }
                guard destination != nil else { return end(line, fail("drag needs a fresh to_id or screenshot to_x/to_y")) }
            }
            guard let start, let plan = PointerGesture(kind: kind, start: .init(x: start.x, y: start.y),
                                                      end: destination.map { .init(x: $0.x, y: $0.y) }) else {
                return end(line, fail("gesture needs a current id or fresh screenshot x/y"))
            }
            await Launcher.bringToFront(app)
            inputDeliveryStarted = true
            if let why = await hand.gesture(plan, in: app, window: window) { return end(line, fail(why)) }
        }
        return end(line, .init(outcome: .unverified, summary: "UNVERIFIED: " + raw + " input sent once. Observe and verify its intended result before more input.", effect: .look))
    }

    /// A stale or uncheckable reference is not permission to substitute another control.
    private func liveWebTarget(_ ref: Any?, _ context: inout ActionContext) async -> (BrowserBridge.PageElement, CGRect)? {
        guard let target = webTarget(ref, context), let page = context.page else { return nil }
        // Listed in this turn's snapshot with nothing run since: that listing is the liveness check (the driver still
        // re-resolves the element on delivery, and fails without input if it's gone).
        if !inputDeliveryStarted,
           ObservationReuse.canSkipAliveCheck(listedInSnapshot: true, actionsSinceSnapshot: context.actionsSinceSnapshot,
                                              snapshotIsCurrentPage: context.seen.map { $0.documentID == page.documentID && $0.tabId == page.tabId } ?? true) {
            return target
        }
        guard let result = try? await BrowserBridge.shared.perform("alive", on: page, ["index": target.0.index]),
              result["ok"] as? Bool == true else {
            await relist(&context)
            log("    target is stale or could not be validated; requesting a fresh choice")
            return nil
        }
        return target
    }

    /// Picks a dropdown's option with the keyboard, as a person would when the list can't be clicked: focus it, then
    /// arrow down through the choices until the highlighted one matches, and press Return. The choice's text, or nil
    /// (the dropdown doesn't follow the arrow keys, or the end of the list came first).
    private func chooseWithKeys(_ want: String, el: BrowserBridge.PageElement, page: BrowserBridge.Page) async -> String? {
        guard (try? await BrowserBridge.shared.perform("focusFor", on: page, ["index": el.index]))?["focused"] as? Bool == true else { return nil }
        var last = "", repeats = 0
        let deadline = ProcessInfo.processInfo.systemUptime + 6
        for k in 0..<60 {
            guard !Task.isCancelled, ProcessInfo.processInfo.systemUptime < deadline else { return nil }
            await pagePress("down", page)
            try? await Task.sleep(for: .milliseconds(70))
            guard let r = try? await BrowserBridge.shared.perform("activeOption", on: page, ["index": el.index, "want": want], timeout: min(1, max(0.1, deadline - ProcessInfo.processInfo.systemUptime))) else { return nil }
            let text = r["text"] as? String ?? ""
            if text.isEmpty { if k >= 2 { return nil }; continue }   // nothing highlights: not a keyboard list
            if ((r["score"] as? NSNumber)?.doubleValue ?? 0) >= 0.5 {
                await pagePress("return", page)
                return text
            }
            repeats = text == last ? repeats + 1 : 0
            if repeats >= 2 { return nil }   // the bottom of the list
            last = text
        }
        return nil
    }

    /// The last way to upload: click the site's button for real, and when the Mac's Open panel comes up, go to the
    /// file with cmd+shift+g like a person would. nil = no panel opened.
    private func uploadThroughPicker(_ file: URL, at point: CGPoint, app: NSRunningApplication, window: NativeWindowObservation?) async -> ActionResult? {
        if Background.active { return nil }   // the Mac's Open panel can't be worked out of the user's way
        guard let window, await hand.click(at: point, pid: app.processIdentifier, window: window) == nil else { return nil }
        let panelUp = { Self.dialogInFront(app) || (Self.systemFocus().map { $0.pid != app.processIdentifier } ?? false) }
        var up = false
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(150))
            if panelUp() { up = true; break }
        }
        guard up else { return nil }
        log("    upload: through the Mac file picker")
        try? await Task.sleep(for: .milliseconds(300))
        hand.press("cmd+shift+g")
        try? await Task.sleep(for: .milliseconds(600))
        AXEngine.paste(file.path)
        try? await Task.sleep(for: .milliseconds(300))
        hand.press("return")   // go to the file
        try? await Task.sleep(for: .milliseconds(900))
        hand.press("return")   // open it
        for _ in 0..<15 {
            try? await Task.sleep(for: .milliseconds(200))
            if !panelUp() {
                try? await Task.sleep(for: .milliseconds(600))
                return .init(ok: true, summary: "chose \(file.lastPathComponent) in the Mac file picker the site opened (check the page shows it)")
            }
        }
        return .init(ok: false, summary: "FAILED: the Mac file picker is still open after going to \(file.path); look at it (the file may be greyed out "
                     + "because the site doesn't accept that type)")
    }

    private func goneMessage(_ ref: Any?) -> String {
        "page element \(ref ?? "?") isn't on the page any more and nothing like it is listed now (the page changed); look again"
    }

    /// A background run the user came to watch (its window in front): the buddy works there as in any run. Once
    /// they go back to their own work, it goes back off to the screen's edge.
    private func followWatching() async {
        if isolatedBrowserJob { buddy.quiet = true; return }
        guard Background.active, question == nil else { return }
        buddy.quiet = true
        return
    }

    /// The page the run works on: its own tab in a background run (none until it opens one), else the browser's
    /// focused tab.
    static func pageSnapshot(_ app: NSRunningApplication) async -> BrowserBridge.Page? {
        guard Background.active else { return await BrowserBridge.shared.snapshot(for: app) }
        guard let tab = Background.tab else { return nil }
        return await BrowserBridge.shared.snapshot(of: tab)
    }

    /// The tab the run is on: its own tab in a background run, else the focused one.
    private func currentTab(_ app: NSRunningApplication?) async -> BrowserBridge.TabInfo? {
        guard Background.active else { return await BrowserBridge.shared.activeTab(in: app) }
        guard let tab = Background.tab else { return nil }
        let url = await BrowserBridge.shared.tabCommand("tabInfo", on: tab, ["tabId": tab.id])?["url"] as? String
        return BrowserBridge.TabInfo(id: tab.id, url: url ?? tab.url, connection: tab.connection)
    }

    /// open_url in a background run: Clinqy's own inactive tab. The same site stays in
    /// the tab it's in; another site gets a new tab there, so the earlier one can still be read.
    private func openInBackground(_ url: URL, context: inout ActionContext) async -> ActionResult {
        let bridge = BrowserBridge.shared
        Background.nativeWindowID = nil
        if Background.usesExtension, let current = Background.tab, let listing = await bridge.ownedTaskTabs() {
            // The current task tab closed (e.g. a popup closed itself): continue from the run's own tabs.
            if !listing.tabs.contains(where: { $0.id == current.id }) { Background.tab = nil }
            // The page is already open in one of the run's own tabs: go back to it instead of opening a duplicate
            // (a fresh copy loses the page's state, e.g. a workspace whose popup was just confirmed).
            if let id = OwnedTabRecovery.existingTab(for: url.absoluteString, current: Background.tab?.id, tabs: listing.tabs) {
                Background.tab = BrowserBridge.TabInfo(id: id, url: listing.tabs.first { $0.id == id }?.url ?? url.absoluteString, connection: current.connection)
                context.app = Background.app ?? context.app
                await refresh(&context)
                if context.page != nil {
                    openedTab = true
                    return .init(ok: true, summary: "\(url.absoluteString) is already open in your task tab \(id); switched to it and kept its current state instead of opening a duplicate or reloading it")
                }
            }
        }
        let previousURL = Background.tab?.url
        if let tab = Background.tab,
           Self.isNewTabPage(tab.url) || (URL(string: tab.url)?.host == url.host && url.host != nil) {
            guard await bridge.tabCommand("navigate", on: tab, ["url": url.absoluteString]) != nil else { surfaceFailures += 1; return fail("The task browser disconnected; reconnect it before continuing") }
        } else {
            guard let opened = await bridge.backgroundTab(url.absoluteString) else { surfaceFailures += 1; return fail("Couldn't open a task tab. Connect the Clinqy extension in your signed-in browser, or select headless mode in Background settings.") }
            Background.tab = opened.tab
            Background.app = opened.browser
            ownedTab = opened.tab.id
        }
        context.app = Background.app ?? ChromeWorker.shared.app ?? NSRunningApplication.current
        guard let tab = Background.tab, await bridge.waitForNavigation(on: tab, to: url.absoluteString, previous: previousURL) else {
            return fail(Task.isCancelled ? "Stopped" : "Task browser navigation didn't become ready within its deadline")
        }
        openedTab = true
        await refresh(&context)
        guard context.page != nil else { return fail("Worker page couldn't be read. Your desktop was not used.") }
        return .init(ok: true, summary: "Opened \(url.absoluteString) in Clinqy’s own \(Background.usesExtension ? "browser tab" : "headless Chrome tab")")
    }

    static func backgroundBrowser() async -> NSRunningApplication? {
        do { try await ChromeWorker.shared.start(); return ChromeWorker.shared.app }
        catch { writeLog(error.localizedDescription); return nil }
    }

    /// In a Chromium profile picker, presses the profile card with the user's name (full or first). False if there's
    /// no picker or no card that's clearly theirs.
    private static func pickOwnProfile(_ app: NSRunningApplication) -> Bool {
        let full = NSFullUserName().lowercased(), first = full.split(separator: " ").first.map(String.init) ?? full
        // The picker is a web page: Chromium lists its buttons ("Open Amrit profile") once enhanced UI is on.
        AXUIElementSetAttributeValue(AXUIElementCreateApplication(app.processIdentifier), "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        let buttons = AXEngine.elements(of: app, limit: 400).filter { $0.role == "AXButton" }
        guard buttons.contains(where: { $0.label.lowercased().contains("guest mode") }) else { return false }
        let profile = { (e: UIElementInfo) -> String? in
            guard let r = e.label.range(of: #"(?i)^open (.+) profile"#, options: .regularExpression) else { return nil }
            return String(e.label[r]).lowercased().replacingOccurrences(of: "open ", with: "").replacingOccurrences(of: " profile", with: "")
        }
        guard let mine = buttons.first(where: { profile($0) == full }) ?? buttons.first(where: { profile($0) == first })
                ?? buttons.first(where: { profile($0).map { $0.hasPrefix(first) } ?? false }) else { return false }
        writeLog("    profile picker in \(app.cleanName ?? "the browser"): opening \(mine.label.prefix(40).debugDescription)")
        return AXEngine.axPress(mine.element)
    }

    /// `open x` → `open -g x` (unless it says otherwise): opens without bringing the app forward.
    nonisolated static func openQuietly(_ cmd: String) -> String {
        cmd.replacingOccurrences(of: #"(^|[;&|(]\s*|\n\s*)open\s+(?!-g\b)"#, with: "$1open -g ", options: .regularExpression)
    }

    /// A script that removes or replaces a document's content (worth a backup of the document first).
    nonisolated static func destructive(_ script: String) -> Bool {
        script.range(of: #"(?i)\b(delete|clear|remove|replace|set (the )?content|set text of)\b"#, options: .regularExpression) != nil
            && script.range(of: #"(?i)\b(document|paragraph|range|selection|text of)\b"#, options: .regularExpression) != nil
    }

    /// Clicks a spot on the page: a real click, or in a background run a trusted click sent to the run's tab.
    private func webClick(_ point: CGPoint, _ context: ActionContext, index: Int? = nil) async -> String? {
        guard Background.active else {
            let refusal = await hand.click(at: point, pid: context.app?.processIdentifier, window: context.nativeWindow)
            if refusal == nil { inputDeliveryStarted = true }
            return refusal
        }
        guard let page = context.page, let web = context.webArea, web.width > 0, web.height > 0,
              page.viewport.width > 0, page.viewport.height > 0 else { return "no page to click on; look again" }
        var target = point
        var x = (point.x - web.minX) * page.viewport.width / web.width
        var y = (point.y - web.minY) * page.viewport.height / web.height
        if let index {
            // The browser chooses a hittable point for this element. Its rectangle centre can be clipped
            // or covered, and the extension validates this same point again immediately before dispatch.
            guard let hit = try? await BrowserBridge.shared.perform("locate", on: page, ["index": index]),
                  hit["hit"] as? Bool == true, hit["still"] as? Bool == true,
                  let px = (hit["px"] as? NSNumber)?.doubleValue,
                  let py = (hit["py"] as? NSNumber)?.doubleValue else {
                return "The requested control is not currently hittable. Scroll or take a fresh look."
            }
            x = px
            y = py
            target = CGPoint(x: web.minX + px * web.width / page.viewport.width,
                             y: web.minY + py * web.height / page.viewport.height)
        }
        await buddy.travel(to: target)
        buddy.click()
        var arguments: [String: Any] = ["x": x, "y": y]
        if let index { arguments["index"] = index }
        do { _ = try await pageMutation("cdpClick", on: page, arguments); return nil }
        catch { return error.localizedDescription }
    }

    /// Record that a browser mutation was dispatched even if its reply is lost. Never turn a timeout into
    /// permission to repeat an input whose application effect is unknown.
    private func pageMutation(_ command: String, on page: BrowserBridge.Page, _ arguments: [String: Any] = [:], timeout: Double = 4) async throws -> [String: Any] {
        inputDeliveryStarted = true
        return try await BrowserBridge.shared.perform(command, on: page, arguments, timeout: timeout)
    }

    /// Types into the page's focused field: keystrokes to the browser, or in a background run text sent to the run's tab.
    private func pageType(_ text: String, page: BrowserBridge.Page, app: NSRunningApplication, codeEditor: Bool = false,
                          index: Int? = nil) async -> Bool {
        if Background.active {
            var arguments: [String: Any] = ["text": text]
            if let index { arguments["index"] = index }
            return (try? await pageMutation("cdpType", on: page, arguments)) != nil
        }
        inputDeliveryStarted = true
        AXEngine.targetPid = app.processIdentifier
        await hand.enterText(text, codeEditor: codeEditor)
        AXEngine.targetPid = nil
        return hand.refusal == nil
    }

    /// Presses keys: as usual, or in a background run on a page, sent to the run's tab (the keyboard is the user's).
    @discardableResult
    private func pagePress(_ keys: String, _ page: BrowserBridge.Page?) async -> Bool {
        guard Background.active else {
            let delivered = hand.press(keys)
            if delivered { inputDeliveryStarted = true }
            return delivered
        }
        guard let page, BrowserBridge.shared.ownsBackgroundPage(page) else { return false }
        if let why = Safety.blockedChord(keys, request: request) {
            log("    \(why)")
            return false
        }
        return (try? await pageMutation("cdpKey", on: page, ["keys": keys])) != nil
    }

    private func refresh(_ context: inout ActionContext) async {
        defer { if context.page == nil { BrowserBridge.shared.useNativeCursor() } }
        defer { rememberTelegramTarget(app: context.app, page: context.page, window: context.nativeWindow) }
        if Background.active {
            context.elements = []; context.fingerprint = 0
            context.nativeWindow = nil; context.coordinateCapture = nil
            context.page = nil; context.webArea = nil
            if let tab = Background.tab, let page = await BrowserBridge.shared.snapshot(of: tab) { adopt(page, into: &context); context.webArea = page.estimatedArea }
            else if let opener = await restoreOwnedOpenerObservation() { adopt(opener, into: &context); context.webArea = opener.estimatedArea }
            else if NativeBackgroundCapability.enabled, let app = Background.app, let windowID = Background.nativeWindowID {
                let scan = await AXEngine.scan(app, windowID: windowID)
                guard NativeBackgroundCapability.canObserve(app, window: scan.nativeWindow) == nil else { return }
                context.app = app; context.identity = scan.nativeWindow?.identity
                context.elements = scan.elements; context.fingerprint = scan.fingerprint; context.nativeWindow = scan.nativeWindow
            }
            return
        }
        guard let app = context.app else { return }
        let expectsDOM = Launcher.isBrowser(app) && BrowserBridge.shared.isConnected(app)
        let pinned = controlLease != nil ? context.page.flatMap { page in page.tabId.map { BrowserBridge.TabInfo(id: $0, url: page.url, connection: page.connection) } } : nil
        async let scanning = AXEngine.scan(app, browserDOM: expectsDOM)
        var page: BrowserBridge.Page?
        if expectsDOM { page = pinned != nil ? await BrowserBridge.shared.snapshot(of: pinned!) : await Self.pageSnapshot(app) }
        var scan = await scanning
        if expectsDOM, page == nil || page?.problem != nil { scan = await AXEngine.scan(app) }
        context.elements = scan.elements
        context.fingerprint = scan.fingerprint
        context.identity = AXEngine.identity(of: app)
        context.nativeWindow = scan.nativeWindow
        context.coordinateCapture = nil
        if let page {
            adopt(page, into: &context)
            context.webArea = await Observation.webFrame(app, page: page) ?? page.estimatedArea
        } else { context.page = nil }

    }

    /// Lists the page again mid-turn (cheaper than a full refresh: no Accessibility scan).
    private func relist(_ context: inout ActionContext) async {
        guard let app = context.app, let old = context.page else { return }
        let next = controlLease != nil && old.tabId != nil
            ? await BrowserBridge.shared.snapshot(of: .init(id: old.tabId!, url: old.url, connection: old.connection))
            : await Self.pageSnapshot(app)
        guard let page = next else { return }
        if Self.signatures(old) != Self.signatures(page) {
            log("    page re-listed: \(old.elements.count) → \(page.elements.count) elements")
        }
        adopt(page, into: &context)
    }

    private func reconcilePendingConnection(with page: BrowserBridge.Page) {
        guard var pending = pendingVerification, let old = pending.pageConnection,
              old != page.connection, pending.tabID == page.tabId,
              VisualEvidencePolicy.sameDocument(pending.documentID, page.documentID),
              BrowserBridge.shared.reconnectedTaskConnection(from: old, to: page) else { return }
        pending.pageConnection = page.connection
        pendingVerification = pending
        // The old screenshot stays old. Visual verification still requires a fresh image carrying
        // this connection identity; only the durable pending operation's provenance is migrated.
    }

    /// A new listing replaces the extension's index list, so the fields typed this turn move to their new indices.
    private func adopt(_ page: BrowserBridge.Page, into context: inout ActionContext) {
        reconcilePendingConnection(with: page)
        if let old = context.page {
            context.typedFields = context.typedFields.compactMap { index, text in Self.rematch(index, from: old, to: page).map { ($0, text) } }
        }
        context.page = page
    }

    static func webIndex(_ ref: Any?) -> Int? {
        guard let ref = ref as? String, isWebRef(ref) else { return nil }
        return Int(ref.dropFirst())
    }

    /// What identifies a page element across listings: the extension's key (role, name, question, frame — the same
    /// thing its stable ids follow), else role, name and question. Never its value.
    static func signature(_ el: BrowserBridge.PageElement) -> String {
        if !el.key.isEmpty { return el.key }
        var q = ""
        if el.extra.hasPrefix("in “"), let close = el.extra.range(of: "”") { q = String(el.extra[..<close.upperBound]) }
        return "\(el.role)|\(el.text)|\(q)"
    }

    static func signatures(_ page: BrowserBridge.Page) -> [String] { page.elements.map(signature) }

    /// The index in `now` of the element listed as `index` in `seen`: the same index if it's still the same element
    /// (the usual case: the extension keeps ids stable), else a unique current identity (nil = stale or ambiguous;
    /// the batch then stops before the step instead of the extension failing it as "isn't on the page now").
    static func rematch(_ index: Int, from seen: BrowserBridge.Page, to now: BrowserBridge.Page) -> Int? {
        guard seen.connection == now.connection, seen.tabId == now.tabId, seen.url == now.url,
              let documentID = seen.documentID, documentID == now.documentID,
              let snapshotID = seen.snapshotID, now.snapshotID != nil,
              let old = seen.elements.first(where: { $0.index == index }) else { return nil }
        return TargetResolution.unique(index: index, identity: signature(old),
            candidates: now.elements.map { .init(index: $0.index, identity: signature($0)) }, stableIndex: snapshotID == now.snapshotID)
    }

    /// Whether the page list alone shows what the model needs after these actions (a trailing look adds nothing):
    /// the browser is still in front with a readable page, and every step so far stayed inside the page.
    private static func pageListSuffices(_ context: ActionContext, after prior: ArraySlice<[String: Any]>) -> Bool {
        guard let page = context.page, page.problem == nil, page.elements.count >= 6,
              Background.active || NSWorkspace.shared.frontmostApplication?.processIdentifier == context.app?.processIdentifier else { return false }
        let inPage: Set<String> = ["scroll", "wait", "review", "read", "extract", "recall", "remember", "show", "application", "autofill"]
        return prior.allSatisfy { isWebRef($0["id"]) || inPage.contains(($0["do"] as? String ?? "").lowercased()) }
    }

    /// The screen as changes since `before` (what the model was shown last turn), or nil when it has to be listed in
    /// full: another app or window, another page or tab, ids that moved, or too much changed to read as a diff.
    static func screenText(_ obs: Observation, since before: Observation?) -> String? {
        // In a browser the window title is the page's, so the page diff alone decides (it refuses another tab or address).
        guard let before, let app = obs.app, before.app?.processIdentifier == app.processIdentifier,
              before.window == obs.window || (obs.page != nil && before.page != nil),
              before.dialog?.title == obs.dialog?.title else { return nil }
        if let page = obs.page {
            guard let prev = before.page, let diff = BrowserBridge.diff(previous: prev, current: page) else { return nil }
            return obs.render(pageDiff: diff)
        }
        guard before.page == nil, let diff = ScreenDiff.listingUpdate(from: before.elements, to: obs.elements) else { return nil }
        return obs.render(elementsDiff: diff)
    }

    /// Native handles stay scoped to their observed window. Never replace a dead handle by a nearby control.
    struct FormattingError: Error { let message: String }
    /// Formatting this run applied that never read back from the text itself (cleared by a later confirmed application).
    private var unconfirmedFormatting: [TextFormatting.Style] = []

    /// The text a formatting toggle will act on: `text` (exact, unique in the field) is selected first through
    /// Accessibility; without it the current selection is used. Either way the selection is read back and must be
    /// non-empty (and exactly `text`), or nothing is sent. `target` may name the text field's e-id.
    private func formattingSelection(_ action: [String: Any], context: ActionContext) -> Result<(field: AXUIElement, range: NSRange, selected: String), FormattingError> {
        let window = context.nativeWindow?.windowID
        let textRoles: Set<String> = ["AXTextArea", "AXTextField"]
        let candidates = context.elements.filter { textRoles.contains($0.role) && (window == nil || $0.windowID == nil || $0.windowID == window) }
        var field: UIElementInfo?
        if let id = action["target"] as? String {
            guard let found = AXEngine.lookup(id, in: context.elements), textRoles.contains(found.role) else {
                return .failure(.init(message: "target \(id) is not a text field in this window"))
            }
            field = found
        } else {
            let selecting = candidates.filter { (AXEngine.selection(of: $0.element)?.length ?? 0) > 0 }
            let areas = candidates.filter { $0.role == "AXTextArea" }
            field = selecting.count == 1 ? selecting[0] : areas.count == 1 ? areas[0] : candidates.count == 1 ? candidates[0] : nil
        }
        // The observation is bounded by frames and budget; the pinned window's own document text area is found by
        // its Accessibility tree, covered or scrolled.
        let element = field?.element ?? (action["target"] == nil ? context.nativeWindow.flatMap { AXEngine.documentTextArea(in: $0.element) } : nil)
        guard let element else { return .failure(.init(message: "formatting needs the text field it applies to; pass target: the text area's e-id")) }
        let wanted = (action["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let wanted, !wanted.isEmpty {
            guard let value = AXEngine.textValue(of: element) else { return .failure(.init(message: "the text field's contents can't be read")) }
            guard let range = TextFormatting.range(of: wanted, in: value) else {
                return .failure(.init(message: "\(wanted.prefix(60).debugDescription) is not in the text field exactly once; name the exact text to format"))
            }
            let selected = AXEngine.select(range, in: element)
            guard TextFormatting.selectionVerified(selected: selected, target: wanted) else {
                return .failure(.init(message: "the text \(wanted.prefix(60).debugDescription) couldn't be selected (the selection didn't read back)"))
            }
            return .success((element, range, selected!))
        }
        guard let range = AXEngine.selection(of: element), range.length > 0,
              let selected = AXEngine.selectedText(of: element), TextFormatting.selectionVerified(selected: selected, target: nil) else {
            return .failure(.init(message: "nothing is selected for formatting; pass text: the exact text to format (it is selected first)"))
        }
        return .success((element, range, selected))
    }

    /// Formatting is confirmed only by the attributed text of the selected range, never by the toolbar toggle.
    private func verifyFormatting(_ style: TextFormatting.Style, on: Bool, field: AXUIElement, range: NSRange, selected: String,
                                  control: UIElementInfo, outcome: AXEngine.StateOutcome) async -> ActionResult {
        let what = "\(style.rawValue) \(on ? "on" : "off") for \(String(selected.prefix(60)).debugDescription)"
        switch outcome {
        case .unsupported(let why): return .init(outcome: .refused, summary: "UNSUPPORTED: " + why)
        case .refused(let why): return .init(outcome: .refused, summary: why)
        default: break
        }
        var spans: [TextFormatting.Span]?
        for attempt in 0..<6 {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(150)) }
            let element = field
            spans = await Task.detached { AXEngine.formattingSpans(of: element, range: range) }.value
            if let spans, TextFormatting.confirmed(style, on: on, spans: spans) {
                unconfirmedFormatting.removeAll { $0 == style }
                let font = spans.first?.fontName.map { " (font \($0))" } ?? ""
                let delivery: ActionOutcome = outcome == .already ? ActionOutcome(delivery: .notAttempted, status: .confirmed) : .confirmed
                return .init(outcome: delivery, summary: "CONFIRMED: \(what): the selected text's own formatting reads back\(font)")
            }
        }
        if !unconfirmedFormatting.contains(style) { unconfirmedFormatting.append(style) }
        let fonts = Array(Set((spans ?? []).compactMap(\.fontName))).sorted().joined(separator: ", ")
        let seen = spans == nil ? "its formatting can't be read through Accessibility" : "it still reads " + (fonts.isEmpty ? "unchanged" : fonts)
        let control = outcome == .already ? "the \(control.shortLabel) control already read \(on ? "on" : "off") and nothing was sent"
            : "the \(control.shortLabel) control was pressed once"
        return .init(outcome: outcome == .already ? ActionOutcome(delivery: .notAttempted, status: .unverified) : .unverified,
                     summary: "UNVERIFIED: \(what) is not confirmed — \(control), but \(seen). The toolbar state is not the document's formatting; do not report it as done.",
                     effect: .look)
    }

    private func resolve(_ ref: Any?, context: inout ActionContext) async -> UIElementInfo? {
        guard context.app != nil, let ref = ref as? String,
              let wanted = AXEngine.lookup(ref, in: context.elements), staleApp(context) == nil,
              let nativeWindow = context.nativeWindow, nativeWindow.staleness(includeContent: true) == nil,
              wanted.windowID == nativeWindow.windowID, wanted.observationID == nativeWindow.id,
              let frame = AXEngine.liveFrame(of: wanted.element), frame.width > 2, frame.height > 2 else { return nil }
        lastTarget = .init(kind: "ax", role: wanted.role, label: wanted.label)
        return UIElementInfo(id: wanted.id, role: wanted.role, label: wanted.label, frame: frame, element: wanted.element,
                             ref: wanted.ref, value: wanted.value, inDialog: wanted.inDialog,
                             observationID: wanted.observationID, windowID: wanted.windowID)
    }

    /// `type` with no id while no page text box has the caret: the keys belong to something the page can't see.
    /// A native text field (a sheet, the address bar, the file picker's "Go to folder" box, which lives in a helper
    /// process) takes them through the system and is checked through Accessibility; a focused page control that
    /// isn't a text box (a listbox, a date part, an editor surface) or a dialog in front takes plain keystrokes, as a
    /// person's typing would. With nothing focused at all it fails, rather than set off the page's key shortcuts.
    private func typeOutsidePage(_ text: String, submit: Bool, app: NSRunningApplication, pageFocused: Bool,
                                 context: inout ActionContext) async -> ActionResult {
        let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]
        // A sheet opened by the step before (cmd+shift+g) takes a moment to take focus.
        var focus = Self.systemFocus()
        for _ in 0..<8 where !(focus.map { textRoles.contains($0.role) } ?? false) {
            try? await Task.sleep(for: .milliseconds(80))
            focus = Self.systemFocus()
        }
        let pressed = submit ? " and pressed Return" : ""
        let send = { [hand] (pid: pid_t?) async in
            AXEngine.targetPid = pid
            if text.count > 80 { AXEngine.paste(text) } else { await hand.enterText(text) }
            if submit {
                try? await Task.sleep(for: .milliseconds(120))
                AXEngine.pressReturn()
                try? await Task.sleep(for: .milliseconds(500))
            }
            AXEngine.targetPid = nil
        }
        defer { buddy.setTyping(false) }
        if let f = focus, textRoles.contains(f.role) {
            // Keys for a helper process's panel go through the system stream; the browser's own fields get them directly.
            let own = f.pid == app.processIdentifier
            buddy.setTyping(true)
            if !(Self.axValue(f.element) ?? "").isEmpty {
                AXEngine.targetPid = own ? app.processIdentifier : nil
                AXEngine.selectAll()
                AXEngine.targetPid = nil
                try? await Task.sleep(for: .milliseconds(60))
            }
            await send(own ? app.processIdentifier : nil)
            // Keys that went astray: set the field's value directly (native fields accept that).
            if !submit, let now = Self.axValue(f.element), !AXEngine.similar(now, text) {
                AXUIElementSetAttributeValue(f.element, kAXValueAttribute as CFString, text as CFString)
            }
            context.fingerprint = await AXEngine.fingerprintAsync(of: app)
            return .init(ok: true, summary: "typed \(text.prefix(60).debugDescription) into the focused \(f.role.dropFirst(2)) "
                         + "(\(own ? "outside the page" : "a system dialog"))\(pressed)")
        }
        // A page control that isn't a text box has focus: type-ahead keys are what it takes.
        if pageFocused, let page = await Self.pageSnapshot(app),
           let el = page.elements.first(where: { $0.extra.range(of: #"(^| )focused( |$)"#, options: .regularExpression) != nil }) {
            adopt(page, into: &context)
            buddy.setTyping(true)
            await send(app.processIdentifier)
            return .init(ok: true, summary: "sent the keys \(text.prefix(60).debugDescription) to the focused \(el.role) \(el.text.prefix(40).debugDescription) "
                         + "(not a text box, so the result isn't checked)\(pressed)")
        }
        // The page lost focus to a dialog or sheet with no text field focused (a file picker's list): typing is what a
        // person would do there ("/" or "~" opens its Go-to-folder box; letters jump to a file).
        if !pageFocused, Self.dialogInFront(app) || (focus.map { $0.pid != app.processIdentifier } ?? false) {
            buddy.setTyping(true)
            await send(nil)
            context.fingerprint = await AXEngine.fingerprintAsync(of: app)
            return .init(ok: true, summary: "typed \(text.prefix(60).debugDescription) into the dialog in front (no text field in it had focus; "
                         + "check it took)\(pressed)")
        }
        return fail("nothing here can take the text: no text box on the page or in a dialog has focus. Type with the field's id, "
                    + "or click the field first (look if it isn't listed)")
    }

    /// The element with keyboard focus anywhere on the Mac (it can belong to a helper process, like the file picker,
    /// which neither the page nor the browser's own tree shows). Never Clinqy's own windows.
    private static func systemFocus() -> (element: AXUIElement, role: String, pid: pid_t)? {
        let system = AXUIElementCreateSystemWide()
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &ref) == .success,
              let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        let element = ref as! AXUIElement
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        guard pid != ProcessInfo.processInfo.processIdentifier else { return nil }
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
        return (element, role as? String ?? "", pid)
    }

    /// The field still shows what was just typed into it (so a Return meant to send it didn't).
    private static func stillHolds(_ field: AXUIElement, _ text: String) -> Bool {
        guard let value = axValue(field)?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return false }
        return AXEngine.similar(value, text)
    }

    /// A chat window's Send button (WhatsApp, Messages, Slack…): only there does a box that kept its text mean unsent.
    private static func sendButton(in app: NSRunningApplication) -> UIElementInfo? {
        AXEngine.elements(of: app).first {
            $0.role == "AXButton" && $0.label.range(of: #"(?i)^\s*send(\s+message)?\s*$"#, options: .regularExpression) != nil
        }
    }

    private static func axValue(_ element: AXUIElement) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &ref) == .success else { return nil }
        return ref as? String
    }

    /// Whether the app's front window is a dialog, or has a sheet over it (Open/Save panels, alerts).
    private static func dialogInFront(_ app: NSRunningApplication) -> Bool {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        func get(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
            var ref: CFTypeRef?
            return AXUIElementCopyAttributeValue(el, name as CFString, &ref) == .success ? ref : nil
        }
        guard let w = get(root, kAXFocusedWindowAttribute), CFGetTypeID(w) == AXUIElementGetTypeID() else { return false }
        let window = w as! AXUIElement
        if ["AXDialog", "AXSystemDialog", "AXFloatingWindow"].contains(get(window, kAXSubroleAttribute) as? String ?? "") { return true }
        let children = get(window, kAXChildrenAttribute) as? [AXUIElement] ?? []
        return children.contains { get($0, kAXRoleAttribute) as? String == "AXSheet" }
    }

    private func changed(_ app: NSRunningApplication, from fingerprint: Int, ms: Int) async -> Bool {
        for _ in 0..<max(1, ms / 60) {
            guard !Task.isCancelled else { return false }
            try? await Task.sleep(for: .milliseconds(60))
            if await AXEngine.fingerprintAsync(of: app) != fingerprint { return true }
        }
        return false
    }

    // MARK: - Progress

    /// Return is the one input with no application acknowledgement: the field must already hold exactly the typed text.
    private func submitBlocked(expected: String, actual: String?, unreadable: Bool = false, tolerant: Bool = false) -> ActionResult? {
        guard !SubmitReadback.allows(expected: expected, actual: actual, unreadable: unreadable, tolerant: tolerant) else { return nil }
        return .init(outcome: .unverified, summary: "UNVERIFIED: the text was typed but Return was NOT pressed, because the field reads "
            + (actual.map { $0.prefix(80).debugDescription } ?? "unreadable") + " instead of the exact text. Fix the field, verify its value, then submit.", effect: .look)
    }

    /// Arms an effect receipt before an input whose page reaction `settle` then waits for (nil: older extension).
    private func armSettle(_ page: BrowserBridge.Page, index: Int?) async -> String? {
        var args: [String: Any] = [:]
        if let index { args["index"] = index }
        return (try? await BrowserBridge.shared.perform("receiptArm", on: page, args))?["token"] as? String
    }

    /// After an input with no acknowledgement of its own (Return, an upload): the page reacting (navigation, or DOM
    /// changes that then go quiet for `quietMs`) ends the wait; a page showing nothing waits out `capMs`, the fixed sleep
    /// this replaced.
    private func settle(_ page: BrowserBridge.Page, watch token: String?, capMs: Int, quietMs: Int = 120) async {
        let clock = ContinuousClock()
        let started = clock.now
        if let token {
            let receipt = try? await BrowserBridge.shared.perform("receiptCollect", on: page, ["token": token, "quietMs": quietMs, "capMs": capMs],
                                                                  timeout: Double(capMs) / 1000 + 2)
            if SettleWait.reacted(receipt) { return }
        }
        let left = Duration.milliseconds(capMs) - started.duration(to: clock.now)
        if left > .zero { try? await Task.sleep(for: left) }
    }

    /// Why a Return press is not known to have been delivered.
    private func submitPress(_ page: BrowserBridge.Page) async -> ActionResult? {
        if await pagePress("return", page) { return nil }
        return .init(outcome: InputDelivery.returnPress(delivered: false), summary: "UNVERIFIED: pressing Return may not have been delivered. Read the page and verify before retrying.", effect: .look)
    }

    /// This is an explicit text predicate, not inferred success from a popup closing. The opener
    /// baseline only exists for a known-delivered ordinary click in this same live run.
    private func verifyOwnedOpenerText(_ expected: String, pending: PendingVerification, seconds: Double) async -> (BrowserBridge.Page, String)? {
        guard pending.kind == "click", pending.delivery == .delivered, !pending.consequential,
              let baseline = pending.opener, baseline.runID == runID, let id = baseline.page.tabId else { return nil }
        let deadline = Date().addingTimeInterval(seconds)
        repeat {
            guard !Task.isCancelled, isRunning, baseline.runID == runID,
                  BrowserBridge.shared.ownsBackgroundPage(baseline.page),
                  let current = await BrowserBridge.shared.snapshot(of: .init(id: id, url: baseline.page.url, connection: baseline.page.connection)),
                  current.connection == baseline.page.connection,
                  VisualEvidencePolicy.sameDocument(baseline.page.documentID, current.documentID),
                  let result = try? await BrowserBridge.shared.perform("read", on: current) else { return nil }
            if OwnedOpenerEvidencePolicy.accepts(kind: pending.kind, delivery: pending.delivery, consequential: pending.consequential,
                sameRun: baseline.runID == runID, sameConnection: current.connection == baseline.page.connection,
                expectedTab: baseline.page.tabId, currentTab: current.tabId,
                expectedDocument: baseline.page.documentID, currentDocument: current.documentID,
                expected: expected, before: baseline.text, after: VerificationEvidence.browserText(result)) {
                return (current, "new visible confirmation in the pre-observed owned opener: " + expected)
            }
            if Date() >= deadline { break }
            try? await Task.sleep(for: .milliseconds(250))
        } while true
        return nil
    }

    /// A model's claim of success is not evidence: execute its explicit postcondition against current state.
    private func verify(_ action: [String: Any], context: inout ActionContext) async -> ActionResult {
        let line = begin("Verify outcome")
        if pendingVerification?.kind == "connection_call" {
            return end(line, fail("A connection call has an uncertain outcome. Report it for manual verification in the original service. Do not repeat the call or use unrelated application evidence."))
        }
        if action["user_confirms"] != nil, !Self.askToCheck {
            return end(line, .init(outcome: .refused, summary: "NOT ASKED: Clinqy doesn't ask the user whether something happened. Check it yourself "
                + "(verify text/url/value/path, or look then verify visual for an ordinary click). If it still can't be confirmed, finish with "
                + "done:true and say plainly which item you couldn't confirm; Clinqy attaches a screenshot of the task for the user."))
        }
        if let kind = pendingVerification?.kind, ["image", "snap"].contains(kind) {
            return end(line, fail("The photo acknowledgment was lost. Inspect the Telegram chat before starting a new delivery. Browser or file evidence cannot confirm this send."))
        }
        if let claim = action["user_confirms"] as? String {
            let trimmed = claim.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.utf8.count <= 400 else { return end(line, fail("user_confirms needs a short statement of what should now be true")) }
            // Execute a fresh, scoped observation now. Explicit machine-checkable fields take precedence;
            // otherwise only an exact occurrence of the claim is eligible, never a semantic guess.
            let inspection = AutonomousInspectionPolicy.verificationAction(action, claim: trimmed)
            let inspected = await verify(inspection, context: &context)
            if inspected.outcome.isConfirmed { return end(line, inspected) }
            guard !Task.isCancelled else { return end(line, fail("Stopped")) }
            let key = runID + ":" + String((pendingVerification?.startedAt ?? started).timeIntervalSince1970) + ":" + claim
            if inspectionRequests.insert(key).inserted {
                return end(line, .init(outcome: .failed, summary: "Inspect the task target before asking the user. Take a fresh look, then verify visible text, URL, field value or saved artifact. If autonomous inspection cannot establish this claim, request user_confirms again: " + claim, effect: .look))
            }
            return end(line, await resolveByUser(claim))
        }
        if let claim = action["visual"] as? String { return end(line, resolveByVisual(claim)) }
        if let expected = action["text"] as? String, let pending = pendingVerification,
           let (opener, evidence) = await verifyOwnedOpenerText(expected, pending: pending,
               seconds: min(15, max(0, (action["seconds"] as? NSNumber)?.doubleValue ?? 2))) {
            guard TaskStore.shared.confirmAction(taskRecordID, evidence: evidence) else {
                cancel(); return end(line, fail("couldn't persist the verified opener result"))
            }
            pendingVerification = nil
            adopt(opener, into: &context)
            if Background.active, let id = opener.tabId { Background.tab = .init(id: id, url: opener.url, connection: opener.connection) }
            return end(line, .init(outcome: .confirmed, summary: "CONFIRMED: " + evidence))
        }
        var freshlyObserved = false
        if let pending = pendingVerification, let connection = pending.pageConnection, let tabID = pending.tabID,
           let page = await BrowserBridge.shared.snapshot(of: .init(id: tabID, url: pending.url ?? "", connection: connection)) {
            adopt(page, into: &context)
            if Background.active { Background.tab = .init(id: tabID, url: page.url, connection: page.connection) }
            freshlyObserved = true
        }
        if let pending = pendingVerification, pending.pageConnection == nil, pending.nativeWindow == nil, action["path"] == nil {
            return end(line, fail("this restored input has no trustworthy live target or observation baseline; verify a saved artifact or request explicit user review"))
        }
        let originalPage = context.page
        let originalNative = (action["id"] as? String).flatMap { AXEngine.lookup($0, in: context.elements) }
        let seconds = min(15, max(0, (action["seconds"] as? NSNumber)?.doubleValue ?? 2))
        let deadline = Date().addingTimeInterval(seconds)
        var evidence: String?
        var urlUnchanged = false
        repeat {
            guard !Task.isCancelled else { return end(line, fail("Stopped")) }
            // The pending tab was snapshotted just above: the first check uses it instead of observing twice.
            if freshlyObserved { freshlyObserved = false } else { await refresh(&context) }
            if let pending = pendingVerification, action["path"] == nil {
                if let connection = pending.pageConnection {
                    guard context.page?.connection == connection, context.page?.tabId == pending.tabID else {
                        return end(line, fail("verification is looking at a different browser tab; return to the task tab and read its outcome"))
                    }
                } else if pending.windowID != nil {
                    guard let current = context.nativeWindow, pending.nativeWindow?.containsVerificationWindow(current) == true else {
                        return end(line, fail("verification is looking at a different native window; return to the original task window or its attached sheet. If it cannot be inspected, the outcome needs your review."))
                    }
                }
            }
            if let path = action["path"] as? String {
                evidence = SavedFileEvidence.check(path: path, since: pendingVerification?.startedAt ?? started,
                                                    contains: action["contains"] as? String,
                                                    sha256: action["sha256"] as? String,
                                                    minBytes: (action["min_bytes"] as? NSNumber)?.intValue)
            } else if let expected = action["url"] as? String, !expected.isEmpty {
                // An unchanged URL is not evidence that the pending input did anything.
                switch URLEvidence.evaluate(expected: expected, current: context.page?.url, pendingURL: pendingVerification?.url, hasPending: pendingVerification != nil) {
                case .confirmed: evidence = "current URL is " + expected
                case .unchangedSincePending: urlUnchanged = true
                case .notReached: break
                }
            } else if let expected = action["value"] as? String, let ref = action["id"] {
                if Self.isWebRef(ref), let originalPage, let page = context.page,
                   let originalIndex = Self.webIndex(ref), let currentIndex = Self.rematch(originalIndex, from: originalPage, to: page),
                   let (el, _) = await liveWebTarget("w\(currentIndex)", &context),
                   let result = try? await BrowserBridge.shared.perform("value", on: page, ["index": el.index]),
                   result["value"] as? String == expected || TickControl.matches(expected: expected, actual: result["value"] as? String) {
                    if let pending = pendingVerification {
                        let unique = page.elements.filter { $0.role == el.role && $0.text == el.text && $0.question == el.question }.count == 1
                        let same = pending.webTargetUnique && unique && pending.documentID == page.documentID
                            && pending.webTarget.map { Self.signature($0) == Self.signature(el) } == true
                        if VerificationEvidence.changedValue(before: pending.beforeFieldValue, after: result["value"] as? String,
                                                             expected: expected, sameTarget: same, fieldInput: pending.fieldInput) {
                            evidence = "the targeted field changed to " + expected
                        }
                    } else { evidence = "field value matches " + expected }
                }
                else if !Self.isWebRef(ref), let originalNative,
                        let el = context.elements.first(where: { CFEqual($0.element, originalNative.element) }),
                        el.role == originalNative.role, el.label == originalNative.label,
                        Self.axValue(el.element) == expected {
                    if let pending = pendingVerification {
                        let same = pending.nativeTarget.map { CFEqual($0.element, el.element) } == true
                        if VerificationEvidence.changedValue(before: pending.beforeFieldValue, after: Self.axValue(el.element),
                                                             expected: expected, sameTarget: same, fieldInput: pending.fieldInput) {
                            evidence = "the targeted field changed to " + expected
                        }
                    } else { evidence = "field value matches " + expected }
                }
            } else if let text = action["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                var actual: String?
                if let page = context.page {
                    if let result = try? await BrowserBridge.shared.perform("read", on: page) {
                        actual = VerificationEvidence.browserText(result)
                    }
                    if pendingVerification == nil,
                       VerificationEvidence.browserReadShows(text, document: actual, viewport: page.viewportText) {
                        evidence = "visible confirmation: " + text
                    }
                    if pendingVerification == nil, evidence == nil,
                       let app = context.app, let window = context.nativeWindow, window.staleness() == nil {
                        let active = await BrowserBridge.shared.activeTab(in: app)
                        if active?.id == page.tabId, active?.connection == page.connection {
                            let recognized = await Reader.ocr(app, window: window)
                            let after = await BrowserBridge.shared.activeTab(in: app)
                            let refreshed = await BrowserBridge.shared.snapshot(of: .init(id: page.tabId ?? -1, url: page.url, connection: page.connection))
                            if after?.id == page.tabId, after?.connection == page.connection,
                               page.documentID != nil, refreshed?.documentID == page.documentID, window.staleness() == nil {
                                actual = recognized
                            }
                        }
                    }
                } else if let app = context.app, let window = context.nativeWindow, window.staleness() == nil {
                    actual = context.elements.map { $0.label + " " + ($0.value ?? "") }.joined(separator: "\n")
                    if pendingVerification == nil, actual.map({ VerificationEvidence.appears(text, in: $0) }) != true {
                        actual = await Reader.ocr(app, window: window)
                    }
                }
                // With an input pending, the text must be new, appear more often than before it, or be text the
                // input's own receipt saw the page add.
                if let pending = pendingVerification {
                    if VerificationEvidence.textEvidence(text, before: pending.beforeText, after: actual, added: pending.receiptAdded) {
                        if UploadEvidence.isFailureText(text) {
                            // The page reports that the pending action FAILED: never a confirmation of it.
                            return end(line, pendingFailedByPage(pending, shown: text))
                        }
                        if UploadEvidence.textMayConfirm(text, pendingKind: pending.kind, fileName: pendingUploadName) {
                            evidence = "new visible confirmation: " + text
                        }
                    }
                } else if actual.map({ VerificationEvidence.appears(text, in: $0) }) == true {
                    evidence = "visible confirmation: " + text
                }
            } else { return end(line, fail("verify requires text, an exact url, value with id, a saved-file path, visual (after a fresh look) or user_confirms")) }
            if evidence != nil { break }
            if Date() >= deadline { break }
            try? await Task.sleep(for: .milliseconds(250))
        } while true
        guard let evidence else {
            if urlUnchanged {
                return end(line, fail("the URL is still \(action["url"] as? String ?? "") — the same as before the pending input, so it is not evidence that the input did anything. Verify page text, a field value, a saved file, or (after a fresh look) visual."))
            }
            let visualHint = pendingVerification?.visualOK == true
                ? " For this ordinary UI input, take a fresh look at the task target and use verify visual with the specific outcome shown; do not repeat the input." : ""
            return end(line, fail("the expected outcome is not confirmed. Read the current state; do not repeat an uncertain submission." + visualHint))
        }
        guard TaskStore.shared.confirmAction(taskRecordID, evidence: evidence) else {
            cancel(); return end(line, fail("couldn't persist the verification result"))
        }
        pendingVerification = nil
        if let path = action["path"] as? String,
           !TaskStore.shared.satisfyDeliverable(taskRecordID, path: path, evidence: evidence) {
            cancel(); return end(line, fail("couldn't persist the verified deliverable"))
        }
        if workspaceID != nil, let path = action["path"] as? String {
            let file = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
            if !outputFiles.contains(file) {
                outputFiles.append(file)
                TaskStore.shared.setOutputs(taskRecordID, files: outputFiles)
            }
        }
        if let expected = action["value"] as? String { TaskStore.shared.satisfyRequirement(taskRecordID, kind: .exactValue, matching: expected, evidence: evidence) }
        return end(line, .init(outcome: .confirmed, summary: "CONFIRMED: " + evidence))
    }

    /// The file name of the latest upload step (what a pending upload's text evidence must name).
    private var pendingUploadName: String? {
        steps.last { $0.text.hasPrefix("Upload ") }.map { String($0.text.dropFirst("Upload ".count)).trimmingCharacters(in: .whitespaces) }
    }

    /// The page shows failure text for the pending action: the journal is resolved as not done (never confirmed), and
    /// the action's own step is marked FAILED so a not-ok finish names it ("Note: the upload of x failed").
    private func pendingFailedByPage(_ pending: PendingVerification, shown: String) -> ActionResult {
        let evidence = "the page shows a failure after the \(pending.kind): " + String(shown.prefix(80))
        _ = TaskStore.shared.resolveAction(taskRecordID, evidence: evidence)
        pendingVerification = nil
        let prefix = pending.kind == "upload" ? "Upload " : nil
        if let index = steps.lastIndex(where: { $0.state == .info && (prefix.map($0.text.hasPrefix) ?? true) }) { steps[index].state = .failed }
        log("    pending \(pending.kind) FAILED: " + evidence)
        return .init(outcome: .confirmed, summary: "OBSERVED FAILURE: \(evidence). The \(pending.kind) did NOT succeed; do not report it as done. Report it as failed (do not repeat it unless the request allows another try).")
    }

    /// Explicit user resolution of an uncertain effect: the answer is the evidence and its provenance is recorded.
    private func resolveByUser(_ claim: String) async -> ActionResult {
        let trimmed = claim.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 400 else { return fail("user_confirms needs a short statement of what should now be true") }
        let pendingKind = pendingVerification?.kind ?? TaskStore.shared.record(taskRecordID)?.unverifiedAction
        let reply = await askUser("Clinqy couldn't confirm this itself" + (pendingKind.map { " after \($0)" } ?? "") + ": " + trimmed + " Is that true right now?",
                                  options: ["Yes, that happened", "No, it did not happen"])
        guard !Task.isCancelled else { return fail("Stopped") }
        guard let reply else { return fail("no answer from the user; the outcome is still unverified") }
        if reply.lowercased().hasPrefix("yes") {
            guard TaskStore.shared.confirmAction(taskRecordID, evidence: "user confirmed: " + trimmed) else {
                cancel(); return fail("couldn't persist the verification result")
            }
            pendingVerification = nil
            completionEvidence.record(kind: "verify", outcome: .confirmed)
            return .init(outcome: .confirmed, summary: "CONFIRMED by the user: " + trimmed)
        }
        if reply.lowercased().hasPrefix("no") {
            // The user reports the effect is absent, so a single retry is no longer a duplicate of an unknown delivery.
            guard TaskStore.shared.resolveAction(taskRecordID, evidence: "user reported no effect: " + trimmed) else {
                cancel(); return fail("couldn't persist the verification result")
            }
            pendingVerification = nil
            return fail("the user reports it did NOT happen: " + trimmed + ". The earlier input had no effect; you may try a different approach.")
        }
        return fail("the user's answer was not a clear yes or no (\(reply.prefix(80).debugDescription)); the outcome is still unverified")
    }

    /// A screenshot taken after the pending input can resolve an ordinary UI input whose effect text cannot expose.
    /// Only ordinary UI inputs qualify; consequential operations still require independent evidence.
    private func resolveByVisual(_ claim: String) -> ActionResult {
        let trimmed = claim.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 400 else { return fail("visual needs a short description of what the screenshot shows") }
        guard let pending = pendingVerification else { return fail("nothing is waiting for verification; visual is only for resolving an uncertain input") }
        guard pending.visualOK else {
            return fail("\(pending.kind) can't be resolved from a screenshot alone (submissions, scripts, saves, deletions and unknown deliveries need text/url/value/path evidence; if none can be found, finish and say what you couldn't confirm)")
        }
        let sameTarget: Bool
        if let connection = pending.pageConnection {
            sameTarget = visualConnection == connection && visualTabID == pending.tabID
                && VisualEvidencePolicy.sameDocument(pending.documentID, visualDocumentID)
        } else if let window = visualWindow {
            sameTarget = pending.nativeWindow?.containsVerificationWindow(window) == true && window.staleness() == nil
        } else { sameTarget = false }
        guard VisualEvidencePolicy.accepts(run: runID, observedRun: visualRunID, sameTarget: sameTarget, observedAt: lastVisualAt, actionAt: pending.startedAt) else {
            return fail("the screenshot is not tied to this run and the original task window/document; take a fresh look at that target")
        }
        guard lastVisualAt > pending.startedAt else { return fail("no screenshot has been taken since \(pending.kind); send {\"do\":\"look\"} first and describe only what it shows") }
        guard TaskStore.shared.confirmAction(taskRecordID, evidence: "visual-only (screenshot after the input): " + trimmed) else {
            cancel(); return fail("couldn't persist the verification result")
        }
        pendingVerification = nil
        return .init(outcome: .confirmed, summary: "CONFIRMED by scoped screenshot: " + trimmed + ". This confirms only the described ordinary UI outcome.")
    }

    private func fail(_ why: String) -> ActionResult { .init(ok: false, summary: "FAILED: \(why)") }

    private static func nativeCoordinateNeedsLook(reason: String = "Coordinate input needs a fresh screenshot of the same pinned native window.") -> ActionResult {
        .init(outcome: .refused, summary: reason + " Take a look at the pinned window before choosing another action. Nothing was sent.",
              effect: .look, rejectedProposal: true)
    }

    /// Whether a code editor's rendered text matches what was typed. Editors draw only the lines on screen, wrap long
    /// lines (the wrap points read as line breaks) and the read is cut at 400 characters, so the part shown just has to
    /// be a piece of the typed text, ignoring spacing and line breaks.
    static func editorShows(_ shows: String, _ typed: String) -> Bool {
        let squash = { (s: String) in s.filter { !$0.isWhitespace } }
        var seen = squash(shows), want = squash(typed)
        if seen.isEmpty { return want.isEmpty }
        // The read can stop mid-line: drop its last few characters before comparing.
        if shows.count >= 400 { seen = String(seen.dropLast(min(8, seen.count / 2))) }
        if want.contains(seen) { return true }
        // Auto-closed brackets or quotes add a character or two; otherwise it's the old loose check.
        return AXEngine.similar(shows, typed) && seen.count <= want.count + 3
    }

    /// Hands a hard problem (an algorithm, maths, tricky logic) to a stronger model with more reasoning effort, in a
    /// fresh one-off session: THINK_MODEL (default opus) at THINK_EFFORT (default high). It gets the user's request,
    /// the text last read and the agent's question, but not the screen. It follows the run's provider (so an agy test
    /// run tests agy's opus too), and one session serves every question of the run.
    private func think(_ question: String) async -> ActionResult {
        let model = Config.value("THINK_MODEL") ?? "opus"
        let effort = Config.value("THINK_EFFORT") ?? "high"
        let system = """
        You are the expert a computer-use agent consults when a step needs real thinking. Work the problem out \
        carefully and check your answer (trace the examples and edge cases; for code, mind the limits and overflow). \
        Reply with the answer the agent can use directly: when code is asked for, the complete program in one block, \
        compact, with no commentary inside it, then at most two lines on the approach. No tool calls.
        """
        var prompt = "The user asked: \(request)\n\n"
        if let readText { prompt += "What's on screen (last read):\n\(readText.prefix(20_000))\n\n" }
        prompt += "The agent asks:\n\(question)"
        // Log the effort that really applies: on agy only Gemini ids take --effort (AgySession leaves it off the rest),
        // so for its Claude ids the -thinking model's own effort is what runs, whatever THINK_EFFORT says.
        let provider = providerOverride ?? Provider.current
        let id = provider.model(model)
        let shown = id.isEmpty ? model : id
        let ownEffort = provider == .agyCLI && AgySession.launchModel(provider: provider, model: model, effort: effort).effort == nil
        let effortNote = ownEffort ? " (agy: this model's own effort)" : " at \(effort) effort"
        log("  think: \(shown)\(effortNote)\(thinkSession?.isAlive == true ? " (same session)" : "")")
        // A long think is progress, not a stuck step: keep the watchdog quiet while it runs (up to 10 minutes).
        let heartbeat = Task { @MainActor [weak self] in
            for _ in 0..<60 {
                try? await Task.sleep(for: .seconds(10))
                if Task.isCancelled { return }
                self?.lastProgress = Date()
            }
        }
        defer { heartbeat.cancel() }
        let thinkStarted = Date()
        do {
            // Reused while alive: a later question then has the earlier ones as context, usually a help.
            let session: AgySession
            if let s = thinkSession, s.isAlive { session = s } else {
                thinkSession?.close()
                session = try AgySession(system: system, model: model, provider: provider, effort: effort)
                thinkSession = session
            }
            let reply: String
            do {
                reply = try await withTaskCancellationHandler {
                    try await session.send(prompt)
                } onCancel: { session.close() }
            } catch {
                session.close()
                if thinkSession === session { thinkSession = nil }
                throw error
            }
            let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else {
                // An empty reply may have left the session out of step: start the next question afresh.
                session.close()
                if thinkSession === session { thinkSession = nil }
                return fail("the stronger model gave no answer")
            }
            log("  think: answered in \(Int(Date().timeIntervalSince(thinkStarted))) s (\(text.count) chars)")
            return .init(ok: true, summary: "the stronger model's answer:\n\(text)")
        } catch {
            return fail("couldn't reach the stronger model (\(model)): \(error.localizedDescription)")
        }
    }

    private func journalText(_ text: String) -> String {
        var clean = Secrets.mask(text)
        for secret in secrets where secret.count >= 3 { clean = clean.replacingOccurrences(of: secret, with: "••••") }
        return clean
    }

    private func begin(_ text: String) -> Int {
        var text = text
        for secret in secrets where secret.count >= 3 { text = text.replacingOccurrences(of: secret, with: "••••") }
        steps.append(Step(text: text, state: .running))
        narration = text
        TaskStore.shared.update(taskRecordID, stage: text)
        log("  → \(text)")
        return steps.count - 1
    }

    private func end(_ index: Int, _ result: ActionResult) -> ActionResult {
        if index < steps.count { steps[index].state = result.ok ? .ok : result.outcome.needsVerification ? .info : .failed }
        if !result.ok { log("    ✗ \(result.summary)") }
        return result
    }

    /// Per-run counts for the receipt (benchmarks): model turns, action results left UNVERIFIED, questions asked.
    var runtimeCounts: [String: Int] {
        ["turns": turnCount, "fast_turns": fastTurnCount, "unverified_results": unverifiedCount, "asks": askCount]
    }

    var runtimeTimings: [String: Double] {
        var timings = phaseMilliseconds
        timings["model"] = modelSeconds * 1_000
        timings["total"] = Date().timeIntervalSince(started) * 1_000
        return timings
    }

    /// Done, with one item that couldn't be confirmed: never a failure and never a question. One screenshot of the task
    /// target is kept with the run's outputs (and sent along in a Telegram task) so the user can see it for themselves.
    /// A consequential item (pay, send, Return, a script) keeps the wording but is reported not-ok with the distinct
    /// status "unconfirmed" in receipts, stats and clinqy_run, and the notification says it needs a look.
    private func finishUnconfirmed(kind: String, say: String, app: NSRunningApplication?, consequential: Bool = false) async {
        var png: Data?
        if Background.active, let tab = Background.tab {
            png = await BrowserBridge.shared.taskScreenshot(of: tab)
        } else if Background.active, let id = Background.nativeWindowID, let app {
            png = await Screenshot.windowPNG(app: app, windowID: id)
        } else if !Background.active, let app {
            png = await Screenshot.windowPNG(app: app)
        }
        let claim = say.trimmingCharacters(in: .whitespacesAndNewlines)
        let caption = "Couldn't confirm: " + kind
        var file: URL?
        if let png {
            snaps.append((caption, png, true)); lastSnapAt = Date()
            file = saveSnap(png, caption: caption)
        }
        guard isRunning, !Task.isCancelled else { return }
        // Preserve uncertain consequential operations across explicit resume and process restart.
        let unresolvedKind = pendingVerification?.kind ?? TaskStore.shared.record(taskRecordID)?.unverifiedAction
        if !consequential, let unresolvedKind, !["image", "snap"].contains(unresolvedKind) {
            _ = TaskStore.shared.resolveAction(taskRecordID, evidence: "finished without confirming \(kind); reported to the user with a screenshot")
        }
        pendingVerification = nil
        completionEvidence.acknowledgeUnconfirmed()
        log("  finishing with an unconfirmed item: \(kind)")
        let text = "Done — one item I couldn't confirm: \(kind)." + (claim.isEmpty ? "" : " " + claim)
            + (file.map { " Screenshot: " + $0.path } ?? (png == nil ? " (no screenshot could be taken)" : ""))
        // Recorded structurally: `finish` turns any unconfirmed item into the not-ok "unconfirmed" status,
        // consequential or not, whatever the answer's wording says.
        if !unconfirmedItems.contains(kind) { unconfirmedItems.append(kind) }
        if consequential { log("  the unconfirmed item is consequential") }
        finish(ok: true, text, capturedView: png)
    }

    /// Items this run finished without confirming (reported to the user with a screenshot).
    private var unconfirmedItems: [String] = []

    /// Distinct terminal status for a consequential item finished without confirmation (not ok, not a plain failure).
    static let unconfirmedStatus = "unconfirmed"
    /// Set when the run ends with a distinct status (`unconfirmedStatus`); nil otherwise.
    private(set) var finishStatus: String?

    fileprivate func finish(ok: Bool, _ text: String, capturedView: Data? = nil, interrupted: Bool = false) {
        if let context = executionContext, TaskExecution.current !== context {
            TaskExecution.$current.withValue(context) { finish(ok: ok, text, capturedView: capturedView, interrupted: interrupted) }; return
        }
        guard isRunning else { return }
        delegation?.cancelAll()
        if let powerLease { TaskPowerAssertions.shared.end(powerLease); self.powerLease = nil }
        // Answered "ask the user …" steps and declined steps are settled, not left as "Still required".
        if !runDry, text != "Stopped" {
            if !answeredQuestions.isEmpty { resolveAnsweredOutcomes() }
            resolveDeclinedOutcomes()
        }
        let missingImages = !runDry && text != "Stopped" && deliveredImageOutputs < requiredImageOutputs
        let taskState = TaskStore.shared.record(taskRecordID)
        let unresolved = pendingVerification?.kind ?? taskState?.unverifiedAction ?? taskState?.pendingAction
        let unfinishedChecklist = runDry ? [] : openChecklist
        let openNeeds = TaskStore.shared.record(taskRecordID)?.openRequirements.filter { $0.kind == .deliverable && ($0.text.hasPrefix("~") || $0.text.hasPrefix("/")) } ?? []
        let partial = text == "Stopped" ? text : text + (unfinishedChecklist.isEmpty ? "" : "\nStill required: " + unfinishedChecklist.map(\.title).joined(separator: "; "))
            + (ok ? "" : outcomeChecklist.filter(\.complete).isEmpty ? "" : "\nVerified so far: " + outcomeChecklist.filter(\.complete).map(\.title).joined(separator: "; "))
        let noted = ok && !runDry && !openNeeds.isEmpty && text != "Stopped"
            ? partial + " (Not evidenced yet: " + openNeeds.prefix(3).map { String($0.text.prefix(60)) }.joined(separator: "; ") + ")" : partial
        var text = ok && !unfinishedChecklist.isEmpty ? "Task incomplete. " + noted : missingImages ? "Image delivery incomplete (\(deliveredImageOutputs)/\(requiredImageOutputs) acknowledged). " + noted : ok && unresolved != nil ? "Outcome needs checking: \(unresolved!). " + noted
            : ok && !runDry && completionEvidence.needsVerification ? "Final task outcome was not independently verified. " + noted : noted
        let inability = ok && !runDry && InabilityFinishPolicy.mustFail(answer: text, deliveredMutations: deliveredMutations,
            surfaceFailures: surfaceFailures, taskSurfaceReached: taskSurfaceReached)
        if inability { log("finish: the run never reached its task surface and reports it couldn't; recorded as not done") }
        // Never let the final answer claim an action this run saw FAIL ("…resume uploaded" after a failed upload).
        let falseClaim = text == "Stopped" ? nil : FailedClaimGuard.correction(answer: text, attempts: steps.map { .init(step: $0.text, failed: $0.state == .failed) })
        if let falseClaim { text += "\n" + falseClaim; log("finish: corrected a claim about a failed action — " + falseClaim) }
        let failedKinds = requiredActionFailures.kinds
        if ok, !runDry, !failedKinds.isEmpty {
            text = "Task incomplete. Required actions still failed: " + failedKinds.joined(separator: ", ") + "."
        }
        var ok = ok && (runDry || failedKinds.isEmpty) && falseClaim == nil && !inability && !TaskCompletionPolicy.reportsFailure(text) && !missingImages && unresolved == nil && unfinishedChecklist.isEmpty && (runDry || openNeeds.isEmpty) && (runDry || !completionEvidence.needsVerification)
        // Structural, never from wording: formatting that never read back from the text, or any item finished
        // unconfirmed, keeps the run from ending ok; it ends "unconfirmed" (Needs a look) instead.
        let stillUnconfirmed = runDry || text == "Stopped" ? []
            : unconfirmedItems + unconfirmedFormatting.map { "the \($0.rawValue) formatting" }.filter { !unconfirmedItems.contains($0) }
        if UnconfirmedFinishPolicy.verdict(ok: ok, unconfirmed: stillUnconfirmed) == .unconfirmed {
            ok = false
            finishStatus = Self.unconfirmedStatus
            if !text.contains(UnconfirmedFinishPolicy.needsLookNote) { text += " " + UnconfirmedFinishPolicy.needsLookNote }
            log("finish: unconfirmed at the end (\(stillUnconfirmed.joined(separator: "; "))); reported as needing a look, not ok")
        }
        // A run that ends not-ok always names the action that FAILED, even when its answer was already honest.
        if !ok, text != "Stopped", falseClaim == nil,
           let note = FailedClaimGuard.failureNote(attempts: steps.map { .init(step: $0.text, failed: $0.state == .failed) }) {
            text += "\n" + note
        }
        // Done, with the step the user declined reported as skipped (never as done).
        if ok, !declined.isEmpty, text != "Stopped", !text.lowercased().contains("skipped by you") { text += "\n" + declined.summary }
        let progressed = steps.filter { $0.state == .ok }.count >= 10
        let limit = progressed ? 12 : 3
        let continues = commandHistoryEligible && !interrupted && !isolatedBrowserJob && !externalRun && !existingBackgroundOnly && !ok && !isTest && !runDry && qa == nil && autoContinues < limit
            && pendingVerification?.kind != "connection_call" && declinedConnectionCalls.isEmpty
            && (text.hasPrefix("Ran out of steps") || text.hasPrefix("I got stuck on"))
        // Persist before publishing completion to callbacks, receipts, history or notifications.
        if !continues {
            if !TaskStore.shared.finish(taskRecordID, ok: ok, answer: journalText(text), interrupted: interrupted) {
                ok = false
                text = "Completion could not be saved. Inspect the existing outcome before retrying. " + text
            } else if ok, let saved = TaskStore.shared.record(taskRecordID), saved.state != .succeeded {
                ok = false
                text = saved.result ?? "Task outcome remains unresolved."
            }
        }
        providerOverride = nil
        modelOverride = nil
        controlLease = nil; controlContext = nil
        controlExpiry?.cancel(); controlExpiry = nil
        phase = ok ? .done : .failed
        narration = text
        answer = text
        buddy.mood = ok ? .success : .failure
        let linger = hand.lingerBeforeHome
        hand.lingerBeforeHome = 0
        let back = runBackground ? (ok && !text.hasPrefix("Done") ? "Done — " + text : text).replacingOccurrences(of: "\n", with: " ") : nil
        DispatchQueue.main.asyncAfter(deadline: .now() + linger + 0.35) { [buddy] in
            buddy.goHome()
            buddy.mood = .idle
            // Back from a background run: say what came of it beside the user's pointer.
            if let back { buddy.bubble(back, for: 5) }
        }
        log(ok ? "✓ \(text)" : "✗ \(text)")
        // Long answers are easier to read in the result card than in the status bar.
        if ok, runResult == nil, text.count > 140 {
            runResult = ResultCard(title: String(request.prefix(60)), text: text, items: [])
            result = runResult
            onResult()
        }
        hand.keepFrontApp = openedLast || Self.keepsFrontApp(request)
        hand.endRun()
        let wasBackground = Background.active
        let testCleanup = isTest && Background.active && Background.usesExtension ? BrowserBridge.shared.cleanUpBackgroundTestTabs() : nil
        completedBrowserTab = Background.tab
        BrowserBridge.shared.endActivityRun()
        // A run with a Telegram card gets its final view captured now, and the task tab's release waits for it.
        finalCapture = nil
        if !runDry, !interrupted, !Safety.screenLocked, telegramOwned || runBackground, Telegram.automaticScreenshots, Telegram.shared.hasCard(for: taskRecordID) {
            let capture = Task { [weak self] () -> Data? in
                if let capturedView { return capturedView }
                return await self?.telegramScreenshot()
            }
            finalCapture = (taskRecordID, capture)
            Background.holdCleanup(until: capture)
        }
        Background.end()
        buddy.quiet = false
        buddy.confine = nil
        WorkingBadge.shared.hide()
        Replay.Recorder.shared.end(ok: ok)
        if !isTest { recordStats(ok: ok, answer: text) }
        if !isTest, commandHistoryEligible {
            let freshWork = delegation?.hasJobs == true
            if freshWork { ReplayCache.shared.corrected(request: request) }
            // A run that worked becomes a hint for similar requests from the same place; one that was offered a hint
            // and failed counts against it.
            if ok, !runDry, !freshWork, !trace.isEmpty, !request.hasPrefix("Workflow:"), !request.hasPrefix("Correction for") {
                ReplayCache.shared.record(request: request, trace: trace, app: startPlace.app ?? targetApp?.cleanName,
                                          url: startPlace.url, title: startPlace.title, redact: secrets)
            } else {
                ReplayCache.shared.outcome(ok: ok)
            }
        }
        if !isTest, commandHistoryEligible { History.shared.add(.init(id: historyEntryID, date: started, request: runDry ? "Dry run: \(request)" : runBackground ? "In the background: \(request)" : request, answer: text, ok: ok,
                                 steps: steps.map(\.text), app: targetApp?.cleanName, result: runResult,
                                 trace: trace.isEmpty ? nil : trace, readText: readText.map { String($0.prefix(8_000)) },
                                 task: continuation.map { $0.task ?? $0.request },
                                 threadID: continuation.map { $0.threadID ?? $0.id }, parentID: continuation?.id,
                                 requiresFreshWork: delegation?.hasJobs == true)) }
        if !isTest, commandHistoryEligible, let problem = History.shared.saveError { log("⚠️ history: " + problem) }
        session = nil
        TaskStore.shared.setTimings(taskRecordID, milliseconds: runtimeTimings)
        if let workspaceID, let taskRecordID {
            var reply = journalText(text)
            if let card = runResult {
                let rows = card.items.map { [$0.title, $0.subtitle, $0.detail, $0.link].compactMap { $0 }.joined(separator: " · ") }
                let detail = ([card.text].compactMap { $0 } + rows).joined(separator: "\n")
                if !detail.isEmpty, detail != text { reply += "\n\n" + journalText(detail) }
            }
            WorkspaceModel.shared.finish(workspaceID, task: taskRecordID, reply: reply, files: outputFiles, failed: !ok)
        }
        onFinish(text, ok)
        // Out of steps or stalled on one step isn't the end of the task: carry on by itself (a few times), with the
        // history as context, instead of waiting for the user to type "continue". Only Stop really stops.
        // A run that got real work done (a long lab, a big form) keeps going longer than one that's flailing.

        // A background run tells the user when it's through (not at a pause it carries on from by itself).
        let needsLook = !ok && finishStatus == Self.unconfirmedStatus
        if wasBackground, !isolatedBrowserJob, !isTest, !continues {
            Notifier.finished(request: usedConnectionContext ? "Connection task" : request,
                              answer: usedConnectionContext ? "Open Clinqy for the result." : text, ok: ok,
                              result: usedConnectionContext ? nil : runResult, needsLook: needsLook)
        }
        if !continues, let receipt = runReceiptID {
            let completedSteps = steps.map(\.text)
            let timings = runtimeTimings
            let counts = runtimeCounts
            Task {
                await testCleanup?.value
                RunReceipt.write(id: receipt, ok: ok, answer: text, steps: completedSteps, timings: timings, counts: counts, status: needsLook ? Self.unconfirmedStatus : nil)
            }
            runReceiptID = nil
        }
        // Telegram shows its "couldn't confirm" card (⚠️) for an unconfirmed finish; the answer itself says "Needs a look".
        if !continues, telegramOwned || !isolatedBrowserJob { Telegram.shared.finished(answer: text, ok: ok || needsLook, result: runResult, from: self) }
        if continues {
            autoContinues += 1
            log("auto-continue \(autoContinues)/\(limit) after: \(text.prefix(60))")
            let originalRun = runID
            let originalTask = taskRecordID
            let originalEntry = finishedHistoryEntry
            let originalBackground = runBackground
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let id = originalTask, let record = TaskStore.shared.record(id), !record.state.terminal else { return }
                // Another request can start or even finish during this delay. Never change its context.
                guard let self, self.runID == originalRun, self.taskRecordID == id, !self.isRunning,
                      let originalEntry, !Safety.screenLocked, !self.inputPanelVisible, !Recorder.shared.isRecording else {
                    if self?.runID == originalRun || self?.taskRecordID != id {
                        TaskStore.shared.finish(id, ok: false, answer: "Automatic retry paused. Review the outcome in Tasks & Recovery.", interrupted: true)
                    }
                    return
                }
                self.continuation = originalEntry
                self.submit("continue", auto: true, background: originalBackground, taskID: id)
            }
        }
    }

    /// Last time the run made progress; a watchdog stops runs stuck on one step.
    private var lastProgress = Date()
    private var watchdog: Timer?

    private func startWatchdog() {
        lastProgress = Date()
        watchdog?.invalidate()
        watchdog = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, self.isRunning else { timer.invalidate(); return }
                if self.externalRun || self.coordinatingBrowserJobs || (self.inputPanelVisible && !self.runBackground) { return } // User input, child agents and external leases own their wait time.
                // A model reply with a screenshot and a long history can take well over 30 s; that's slow, not stuck.
                // MODEL_TIMEOUT raises it for slow models (agy's flash-high or opus-thinking can pass 90 s a turn).
                let modelLimit = max(60, Config.value("MODEL_TIMEOUT").flatMap { Double($0) } ?? 180)
                let limit: TimeInterval = self.phase == .thinking ? modelLimit : 30
                // A paused or taken-over run is waiting for the user, not stuck.
                if RunSupervisor.shared.isPaused(self.taskRecordID) { self.lastProgress = Date(); return }
                guard self.phase != .waiting, Date().timeIntervalSince(self.lastProgress) > limit else { return }
                if self.phase == .thinking {
                    // One retry on a fresh session (a hung CLI); a second miss is the model being too slow, so stop
                    // and name it instead of auto-continuing into more 3-minute waits.
                    let model = self.session?.sessionModel ?? "?"
                    self.task?.cancel()
                    self.session?.close()
                    if self.modelStalls == 0 {
                        self.modelStalls = 1
                        self.log("watchdog: model \(model) gave no reply in \(Int(limit)) s (retrying once)")
                        self.finish(ok: false, "I got stuck on “waiting for the model's reply” and stopped")
                    } else {
                        self.log("watchdog: model \(model) gave no reply in \(Int(limit)) s")
                        let wait = limit >= 120 ? "\(Int(limit / 60)) minutes" : "\(Int(limit)) seconds"
                        self.finish(ok: false, "The model (\(model)) didn't reply within \(wait), so I stopped. "
                                    + "Try a faster model or lower effort in Settings.")
                    }
                    return
                }
                let step = self.steps.last?.text ?? "a step"
                self.log("watchdog: no progress for \(Int(limit)) s on \(step)")
                self.task?.cancel()
                self.session?.close()
                self.finish(ok: false, "I got stuck on “\(step)” and stopped")
            }
        }
    }

    fileprivate func log(_ text: String) {
        lastProgress = Date()
        var text = text
        for secret in secrets where secret.count >= 3 { text = text.replacingOccurrences(of: secret, with: "••••") }
        let stamp = String(format: "[%6.2fs] ", Date().timeIntervalSince(started))
        if echo { print(stamp + text); fflush(stdout) }
        Self.writeLog(stamp + taggedRunLine(text))
    }

    private func taggedRunLine(_ text: String) -> String {
        let firstLine = text.firstIndex(of: "\n") ?? text.endIndex
        return text[..<firstLine] + " [run:\(runID)]" + text[firstLine...]
    }

    /// Every run is also written to ~/Library/Logs/Clinqy/agent.log (for debugging and tests).
    private static let logURL: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Clinqy")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("agent.log")
    }()

    private static let logLock = NSLock()
    static func writeLog(_ line: String) {
        guard let data = (Secrets.mask(line) + "\n").data(using: .utf8) else { return }
        logLock.lock()
        defer { logLock.unlock() }
        // Keep one old log (agent.log.1) once this one passes 5 MB.
        if let size = (try? FileManager.default.attributesOfItem(atPath: logURL.path)[.size]) as? Int, size > 5_000_000 {
            let old = logURL.appendingPathExtension("1")
            try? FileManager.default.removeItem(at: old)
            try? FileManager.default.moveItem(at: logURL, to: old)
        }
        if let handle = try? FileHandle(forWritingTo: logURL) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: logURL)
        }
    }
}

// MARK: - Observation

struct Observation {
    let app: NSRunningApplication?
    let elements: [UIElementInfo]
    let fingerprint: Int
    var page: BrowserBridge.Page? = nil
    var webArea: CGRect? = nil
    var window = ""
    var focused = ""
    var dialog: (kind: String, title: String)? = nil
    var nativeWindow: NativeWindowObservation? = nil

    /// Everything, as listed on a turn that shows the whole screen.
    @MainActor var text: String { render() }

    /// The screen for the model. `elementsDiff` / `pageDiff` stand in for the element or page list when the model
    /// still has the previous one in context (changes since then, ids unchanged).
    @MainActor
    func render(elementsDiff: String? = nil, pageDiff: String? = nil) -> String {
        guard let app else { return "No app is frontmost." }
        // With the page covered by the extension, list only the browser's own controls from Accessibility.
        let controls = elements.filter { e in webArea.map { !$0.contains(CGPoint(x: e.frame.midX, y: e.frame.midY)) } ?? true }
        let list = AXEngine.listing(controls, budget: 8000, window: nativeWindow)
        var text = """
        \(Background.active ? "Task app" : "Frontmost app"): \(app.cleanName ?? "?")\(Launcher.isBrowser(app) ? " (browser)" : "")\(Scripting.isScriptable(app) && !Launcher.isBrowser(app) ? " (scriptable)" : "")
        Window: \(window.isEmpty ? "(none)" : window)
        """
        if let dialog { text += "\nDialog: a \(dialog.kind) is open\(dialog.title.isEmpty ? "" : ": “\(dialog.title)”") — its controls are listed first" }
        text += "\nFocused: \(focused)\n"
        if let elementsDiff {
            text += "Element changes since your last look (e-ids unchanged; + new, - gone, ~ changed):\n\(elementsDiff.isEmpty ? "(none)" : elementsDiff)"
        } else {
            text += "\(page != nil ? "Browser controls" : "Elements"):\n\(list.isEmpty ? "(none readable — ask to look)" : list)"
        }
        if let page {
            text += "\n\nWeb page (via extension; use w-ids for anything on the page): \(page.title)\nURL: \(page.url)\n"
                + "Scroll: \(Int(page.scrollY)) of \(Int(page.scrollMax))"
            if let pageDiff {
                text += "\nPage changes since your last look (w-ids unchanged; + new, - gone, ~ changed):\n\(pageDiff.isEmpty ? "(none)" : pageDiff)"
            } else {
                text += (page.headings.isEmpty ? "" : "\nHeadings: " + page.headings.joined(separator: " | "))
                    + "\n" + Self.pageList(page)
                if !page.messages.isEmpty { text += "\nMessages on the page: " + page.messages.map { "“\($0)”" }.joined(separator: " · ") }
            }
            if page.above + page.below > 0 { text += "\nNot shown (scroll to reach): \(page.above) fields/buttons above, \(page.below) below." }
            if let panes = BrowserBridge.paneSummary(page) { text += "\nScrolled out of view \(panes)." }
            if !page.belowLabels.isEmpty {
                text += "\nField labels below this viewport (scroll and reobserve to get IDs): "
                    + page.belowLabels.map { $0.debugDescription }.joined(separator: " | ")
            } else if page.scrollMax > page.scrollY + 2 {
                text += "\nMore page content below this viewport (including embedded controls that may not be listed yet)."
            }
            if !page.text.isEmpty { text += "\nText on screen: \(page.text)" }
            if page.ready == "loading" { text += "\n(The page is still loading.)" }
            if let problem = page.problem { text += "\n(Couldn't read the page: \(problem). Use look and click by position, or read.)" }
        } else if Launcher.isBrowser(app) {
            text += Background.active
                ? "\n(Pinned browser window: use the Accessibility e-ids above or fresh screenshot coordinates in this window.)"
                : "\n(Foreground browser control: use the Accessibility e-ids above for page controls, or look and screenshot coordinates if needed. Use read for text, open_url for navigation, and key for browser shortcuts. The extension is optional; continue this task without requesting its installation.)"
        }
        return text
    }

    /// A page's element list, as the model reads it.
    static func pageList(_ page: BrowserBridge.Page) -> String {
        let items = page.elements.map { "w\($0.index) \($0.role): \($0.text)\($0.extra.isEmpty ? "" : " [\($0.extra)]")" }
        return "Page elements (visible part):\n" + (items.isEmpty ? "(none)" : items.joined(separator: "\n"))
    }

    @MainActor private static var webFrames: [pid_t: (CGRect, CGSize, CGRect)] = [:]
    @MainActor static func webFrame(_ app: NSRunningApplication, page: BrowserBridge.Page) async -> CGRect? {
        guard let bounds = AXEngine.windowFrame(of: app) else { return nil }
        if let cached = webFrames[app.processIdentifier], cached.0 == bounds, cached.1 == page.viewport { return cached.2 }
        let frame = await Task.detached(priority: .userInitiated) { AXEngine.webAreaFrame(of: app) }.value
        if let frame {
            if webFrames.count > 32 { webFrames.removeAll() }
            webFrames[app.processIdentifier] = (bounds, page.viewport, frame)
        }
        return frame
    }

    /// Reads the frontmost app's UI off the main thread, so the buddy never stutters while we look.
    @MainActor
    static func capture(_ preferred: NSRunningApplication?) async -> Observation {
        if Safety.screenLocked, !Background.active || Background.nativeWindowID != nil {
            return Observation(app: nil, elements: [], fingerprint: 0, window: "Mac locked. No desktop observation available.")
        }
        if Background.active {
            if NativeBackgroundCapability.enabled, Background.tab == nil, let app = Background.app,
               let windowID = Background.nativeWindowID {
                let scan = await AXEngine.scan(app, windowID: windowID)
                guard NativeBackgroundCapability.canObserve(app, window: scan.nativeWindow) == nil else {
                    return Observation(app: app, elements: [], fingerprint: 0, window: "Pinned native window unavailable; no input may be sent")
                }
                return Observation(app: app, elements: scan.elements, fingerprint: scan.fingerprint,
                    window: scan.window, focused: scan.focused, dialog: scan.dialog, nativeWindow: scan.nativeWindow)
            }
            let page: BrowserBridge.Page?
            if let tab = Background.tab { page = await BrowserBridge.shared.snapshot(of: tab) } else { page = nil }
            return Observation(app: Background.app ?? ChromeWorker.shared.app ?? NSRunningApplication.current, elements: [], fingerprint: 0, page: page, webArea: page?.estimatedArea)
        }
        let front = NSWorkspace.shared.frontmostApplication
        // A background run looks at its own app, never at what the user has in front.
        let app = Background.active ? preferred ?? Background.app
            : (front?.bundleIdentifier == Bundle.main.bundleIdentifier ? nil : front) ?? preferred
        guard let app else { return Observation(app: nil, elements: [], fingerprint: 0) }
        // The Accessibility scan, the page listing and the page's frame don't depend on each other: all at once
        // (in a browser that's the slowest two overlapping instead of adding up).
        let expectsDOM = Launcher.isBrowser(app) && BrowserBridge.shared.isConnected(app)
        async let scanning = AXEngine.scan(app, browserDOM: expectsDOM)

        // In a browser with the extension: the real page, element by element.
        var page: BrowserBridge.Page?
        var webArea: CGRect?
        if Launcher.isBrowser(app), BrowserBridge.shared.isConnected {
            page = await Agent.pageSnapshot(app)
            // Still arriving (or nothing listed yet on a page that isn't blocked): give it a moment, once.
            // Re-listed until it's interactive and lists something (at most the 700 ms this used to sleep).
            if let p = page, !SettleWait.pageSettled(ready: p.ready, elementCount: p.elements.count, hasProblem: p.problem != nil) {
                var latest = p
                await SettleWait.until(capMs: 700, stepMs: 120) {
                    guard let next = await Agent.pageSnapshot(app) else { return false }
                    latest = next
                    return SettleWait.pageSettled(ready: next.ready, elementCount: next.elements.count, hasProblem: next.problem != nil)
                }
                page = latest
            }
            if let p = page { webArea = await webFrame(app, page: p) ?? p.estimatedArea }
            if webArea == nil { page = nil }
        }
        var scan = await scanning
        if expectsDOM, page == nil || page?.problem != nil { scan = await AXEngine.scan(app) }
        return Observation(app: app, elements: scan.elements, fingerprint: scan.fingerprint, page: page, webArea: webArea,
                           window: scan.window, focused: scan.focused, dialog: scan.dialog, nativeWindow: scan.nativeWindow)
    }
}

extension AXEngine {
    struct Scan: @unchecked Sendable {
        let elements: [UIElementInfo]
        let fingerprint: Int
        let window: String
        let focused: String
        var dialog: (kind: String, title: String)?
        let nativeWindow: NativeWindowObservation?
    }

    static func scan(_ app: NSRunningApplication, browserDOM: Bool = false, windowID: CGWindowID? = nil) async -> Scan {
        await Task.detached(priority: .userInitiated) {
            enableManualAccessibility(app)
            let focus = focusSummary(of: app)
            let nativeWindow = NativeWindowObservation.capture(app, windowID: windowID, followAttachedSheet: windowID != nil)
            let elements = nativeWindow.map { AXEngine.elements(of: app, window: $0, limit: 150, excludingWebContent: browserDOM) } ?? []
            let title = nativeWindow.flatMap { attribute($0.element, kAXTitleAttribute) as String? } ?? focus.window
            return Scan(elements: elements, fingerprint: browserDOM ? 0 : nativeWindow.map { fingerprint(of: $0.element) } ?? 0,
                        window: title, focused: windowID == nil ? focus.focused : "Scoped to the pinned native window; use current element ids",
                        dialog: windowID == nil ? dialog(of: app) : nil, nativeWindow: nativeWindow)
        }.value
    }

    static func fingerprintAsync(of app: NSRunningApplication) async -> Int {
        await Task.detached(priority: .userInitiated) { fingerprint(of: app) }.value
    }
}

extension UIElementInfo {
    var shortLabel: String { String(label.prefix(32)) }
    var describe: String { "\(role.dropFirst(2)) \(label.prefix(60).debugDescription)" }
}

extension NSRunningApplication {
    var cleanName: String? { localizedName?.replacingOccurrences(of: "\u{200E}", with: "") }
}


// MARK: - Workflows: record, replay without a model, heal with one

struct QAContext {
    struct Check: Codable { let text: String; let pass: Bool; let note: String }
    let name: String
    var checks: [Check] = []
}

/// What a QA run produced (written as JSON for the `clinqy qa` command).
struct QAReport: Codable {
    let name: String
    let passed: Bool
    /// "replay" (no model), "learned" (first run, model), "healed" (replay fixed by the model)
    let mode: String
    let durationMs: Int
    let steps: [String]
    let checks: [QAContext.Check]
    let message: String
}

extension Agent {
    /// Adds a successful action to the trace in a replayable form.
    fileprivate func record(_ action: [String: Any]) {
        guard let kind = (action["do"] as? String)?.lowercased(),
              ["open_app", "open_url", "click", "type", "key", "scroll", "applescript", "assert"].contains(kind) else { return }
        var step = WorkflowStep(action: kind == "assert" ? "expect" : kind)
        step.name = action["name"] as? String
        step.url = action["url"] as? String
        step.text = action["text"] as? String
        step.keys = action["keys"] as? String
        step.dir = action["dir"] as? String
        step.script = action["script"] as? String
        step.submit = action["submit"] as? Bool
        if action["id"] != nil { step.target = lastTarget }
        if kind == "assert", action["pass"] as? Bool != true { return }   // only checks that held become expectations
        if kind == "click", step.target == nil { return }                 // position clicks can't be replayed reliably
        trace.append(step)
    }

    /// Replays a saved workflow with no model; if a step breaks, the model finishes the job and the workflow is updated.
    func runWorkflow(_ workflow: Workflow, params given: [String: String] = [:], background: Bool = false, taskID: UUID? = nil) {
        guard !isRunning else { return }
        let params = (workflow.defaults ?? [:]).merging(given) { _, new in new }
        guard let id = taskID ?? TaskStore.shared.enqueue("Workflow: \(workflow.name)", source: .mac, background: background),
              TaskStore.shared.record(id)?.state == .running || TaskStore.shared.start(id) else {
            phase = .failed
            answer = TaskStore.shared.storageError ?? "The workflow couldn't start. Review Tasks & Recovery."
            return
        }
        taskRecordID = id
        if background { targetApp = nil; selectedText = nil; selectedFiles = []; annotation = nil; copied = nil; continuation = nil }
        prepare("Workflow: \(workflow.name)", test: false, background: background)
        task = Task { await replayOrHeal(workflow, params: params) }
    }

    /// Runs a UI test: replays its compiled script (no model) or learns it (first run / --relearn), then writes a report.
    func runQA(name: String, test: String, compiled: URL, relearn: Bool, model: String?, provider: Provider? = nil, report out: URL) {
        guard !isRunning else {
            Self.writeReport(QAReport(name: name, passed: false, mode: "none", durationMs: 0, steps: [], checks: [],
                                      message: "Clinqy is busy with another task"), to: out)
            return
        }
        prepare("QA: \(name)", test: true)
        qa = QAContext(name: name)
        modelOverride = model
        providerOverride = provider
        buddy.qaMode = true
        let started = Date()
        task = Task {
            var mode = "learned"
            if !relearn, let data = try? Data(contentsOf: compiled),
               let saved = try? JSONDecoder.iso8601.decode(Workflow.self, from: data) {
                mode = await replayOrHeal(saved, params: [:], qaTest: test) ? "healed" : "replay"
            } else {
                await run(Self.qaPrompt(name: name, test: test))
            }
            let finishedOK = phase == .done
            let checks = qa?.checks ?? []
            let passed = finishedOK && !checks.contains { !$0.pass }
            // Keep (or refresh) the compiled script when this run went through with the model.
            if finishedOK, mode != "replay", !trace.isEmpty {
                // A replay must start from the test's own page, freshly loaded: if the model skipped "Go to" because
                // the page was already open, the script would run on whatever an earlier test left behind.
                var steps = trace
                if let first = test.range(of: #"(?im)^\s*(?:go to|open|visit|navigate to)\s+(https?://\S+)"#, options: .regularExpression),
                   let url = test[first].range(of: #"https?://\S+"#, options: .regularExpression).map({ String(test[first][$0]) }),
                   steps.first?.action != "open_url" {
                    steps.insert(WorkflowStep(action: "open_url", url: url), at: 0)
                }
                let wf = Workflow(name: name, summary: "QA test", params: [], steps: steps, created: Date())
                try? FileManager.default.createDirectory(at: compiled.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? JSONEncoder.iso8601.encode(wf).write(to: compiled, options: .atomic)
            }
            Self.writeReport(QAReport(name: name, passed: passed, mode: mode, durationMs: Int(Date().timeIntervalSince(started) * 1000),
                                      steps: steps.map(\.text), checks: checks, message: answer), to: out)
            buddy.qaMode = false
            qa = nil
            modelOverride = nil
            providerOverride = nil
        }
    }

    static func writeReport(_ report: QAReport, to url: URL) {
        try? JSONEncoder.iso8601.encode(report).write(to: url, options: .atomic)
    }

    static func qaPrompt(name: String, test: String) -> String {
        """
        QA TEST “\(name)”. You are an automated UI tester. Carry out these steps exactly as written, in order:
        \(test)

        For every line that states an expectation (Expect / Check / Verify / Should…), look at the screen and report it
        with {"do":"assert","text":"<the expected text, as it would literally appear on screen>","pass":true|false,"note":"<what you saw>"}.
        Prefer exact on-screen text (a heading, label, value, title or URL), so the check can be repeated automatically.
        Nobody is watching: never ask anything. If a step can't be done, assert it as failed with a note, then finish.
        Finish with done:true and a one-line verdict.
        """
    }

    /// Returns true if the model had to step in.
    @discardableResult
    fileprivate func replayOrHeal(_ workflow: Workflow, params: [String: String], qaTest: String? = nil) async -> Bool {
        guard runBackground || AXEngine.isTrusted else { finish(ok: false, "Turn on Accessibility for Clinqy."); return false }
        guard !Safety.screenLocked else { finish(ok: false, "The Mac is locked — unlock it and run again"); return false }
        var app = runBackground ? nil : targetApp ?? NSWorkspace.shared.frontmostApplication
        phase = .acting
        buddy.mood = .acting
        log("replay “\(workflow.name)” · \(workflow.steps.count) steps, no model")
        for (i, step) in workflow.steps.enumerated() {
            guard !Task.isCancelled else { return false }
            if !addedNotes.isEmpty {
                return await heal(workflow, from: i, reason: "the user added guidance; apply it before taking another saved step", params: params, qaTest: qaTest)
            }
            narration = step.summary
            if step.action == "expect" {
                let want = step.action(params: params, id: nil)["text"] as? String ?? ""
                var pass = false
                for _ in 0..<5 {
                    if await Self.textVisible(want, app: app) { pass = true; break }
                    try? await Task.sleep(for: .milliseconds(600))
                }
                steps.append(Step(text: "Check “\(want.prefix(50))”", state: pass ? .ok : .failed))
                log("  \(pass ? "✓" : "✗") expect \(want)")
                // A recorded expectation is a text check on the live screen after the steps before it: independent evidence.
                if pass { completionEvidence.record(kind: "verify", outcome: .confirmed) }
                buddy.signal(pass)
                if qa != nil {
                    qa?.checks.append(.init(text: want, pass: pass, note: pass ? "" : "not visible on screen"))
                    trace.append(step)
                    continue
                }
                if !pass { return await heal(workflow, from: i, reason: "expected “\(want)” isn't on screen", params: params, qaTest: qaTest) }
                continue
            }
            // Find the step's target on the current screen (UIs load at their own pace: retry a little).
            var obs = await Observation.capture(app)
            var id: String?
            if let target = step.target {
                for attempt in 0..<5 {
                    if attempt > 0 { try? await Task.sleep(for: .milliseconds(500)); obs = await Observation.capture(app) }
                    id = Self.find(target, in: obs)
                    if id != nil { break }
                }
                guard id != nil else {
                    return await heal(workflow, from: i, reason: "couldn't find \(target.role) “\(target.label)”", params: params, qaTest: qaTest)
                }
            }
            if !addedNotes.isEmpty {
                return await heal(workflow, from: i, reason: "the user added guidance while the screen was loading", params: params, qaTest: qaTest)
            }
            var context = ActionContext(app: obs.app, elements: obs.elements, fingerprint: obs.fingerprint,
                                        page: obs.page, webArea: obs.webArea)
            context.identity = obs.app.flatMap(AXEngine.identity(of:))
            context.nativeWindow = obs.nativeWindow
            lastTarget = nil
            let result = await perform(step.action(params: params, id: id), context: &context)
            guard result.ok else { return await heal(workflow, from: i, reason: result.summary, params: params, qaTest: qaTest) }
            trace.append(step)
            app = context.app
        }
        if var updated = Workflows.shared.all.first(where: { $0.id == workflow.id }) {
            updated.runs += 1
            Workflows.shared.update(updated)
        }
        finish(ok: true, qa != nil ? "Test finished (replayed, no model)" : "Done: \(workflow.name)")
        return false
    }

    /// A step broke: the model finishes from there, and the workflow is saved with the fixed steps.
    private func heal(_ workflow: Workflow, from index: Int, reason: String, params: [String: String], qaTest: String?) async -> Bool {
        guard !Task.isCancelled, isRunning else { return false }
        log("  heal from step \(index + 1): \(reason)")
        steps.append(Step(text: "Step \(index + 1) changed (\(reason.prefix(60))) — adapting", state: .info))
        let remaining = workflow.steps[index...].enumerated().map { "\($0.offset + 1). \($0.element.summary)" }.joined(separator: "\n")
        var request = """
        You're continuing the saved workflow “\(workflow.name)”. Steps before this point already ran. It got stuck at: \
        \(workflow.steps[index].summary) — \(reason). Finish it from there, adapting to what's on screen now. Remaining steps:
        \(remaining)
        """
        if !params.isEmpty { request += "\nValues: " + params.map { "\($0.key) = \($0.value)" }.joined(separator: ", ") }
        if let qaTest { request = Self.qaPrompt(name: qa?.name ?? workflow.name, test: qaTest) + "\n\n" + request }
        phase = .thinking
        await run(request)
        // Only keep the healed version if it still does the whole job (a model that gave up mustn't shrink it).
        let doneSteps = workflow.steps.prefix(index).filter { $0.action != "expect" }.count
        let enough = trace.count > doneSteps && Double(trace.count) >= Double(workflow.steps.count) * 0.6
        if phase == .done, qa == nil, enough, var healed = Workflows.shared.all.first(where: { $0.id == workflow.id }) {
            healed.steps = trace
            healed.healedAt = Date()
            healed.runs += 1
            Workflows.shared.update(healed)
            log("  workflow updated with the fixed steps")
        }
        return true
    }

    /// A replay target must resolve uniquely with its exact role and label; ambiguity returns control to the model.
    static func find(_ target: WorkflowStep.Target, in obs: Observation) -> String? {
        let want = target.label.lowercased()
        if target.kind == "web", let page = obs.page {
            let hits = page.elements.filter { $0.role == target.role && $0.text.lowercased() == want }
            return hits.count == 1 ? "w\(hits[0].index)" : nil
        }
        let hits = obs.elements.indices.filter { obs.elements[$0].role == target.role && obs.elements[$0].label.lowercased() == want }
        return hits.count == 1 ? "e\(hits[0])" : nil
    }

    /// Deterministic check: does this text appear on screen (page text, element labels, window title)?
    static func textVisible(_ text: String, app: NSRunningApplication?) async -> Bool {
        let want = text.lowercased().trimmingCharacters(in: .whitespaces)
        guard !want.isEmpty, let app else { return false }
        let obs = await Observation.capture(app)
        if obs.text.lowercased().contains(want) { return true }
        if let page = obs.page {
            if page.title.lowercased().contains(want) || page.url.lowercased().contains(want) { return true }
            if let r = try? await BrowserBridge.shared.perform("read", on: page), (r["text"] as? String ?? "").lowercased().contains(want) { return true }
        }
        return (await Reader.ocr(app))?.lowercased().contains(want) ?? false
    }
}
