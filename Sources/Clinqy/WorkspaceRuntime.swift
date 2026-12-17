import AppKit
import Combine

/// Routes a chat to the existing execution lanes. The active task ID, never the selected row,
/// determines the recipient of every question, correction and completion.
@MainActor
final class WorkspaceRuntime {
    private let main: Agent
    private let model = WorkspaceModel.shared
    private let store = TaskStore.shared
    private let jobs = BrowserJobs.shared
    private let controller: WorkspaceController
    private var textRuns: [UUID: Task<Void, Never>] = [:]
    var hasTextCapacity: Bool {
        textRuns.count < 4 && store.activeBackground.count < max(1, store.backgroundLimit)
    }
    private var updates: AnyCancellable?
    private var activation: AnyCancellable?
    private var lastApp: NSRunningApplication?

    init(main: Agent, controller: WorkspaceController) {
        self.main = main
        self.controller = controller
        rememberExternalApp()
        activation = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didActivateApplicationNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.rememberExternalApp() }
        model.openTasks = { TasksPanel.shared.show() }
        model.openToday = { [weak controller] in controller?.showToday() }
        model.hasSchedules = { id in Scheduler.all.contains { $0.workspaceID == id } || Scheduler.storageError != nil }
        model.onEndSession = { Brain.endSession($0) }
        model.onSend = { [weak self] thread, prompt in self?.send(thread, request: prompt) }
        model.onReviewedSend = { [weak self] review in
            guard let self, !Safety.screenLocked, !Voice.shared.busy else { return false }
            let provider = Provider.current
            guard review.isCurrent(self.model.selected, providerID: provider.rawValue, modelID: Brain.defaultModel(for: provider)) else {
                self.model.error = "The draft, chat or model changed. Reopen the preview before sending."
                return false
            }
            return self.respond(review.original, request: review.original.draft.trimmingCharacters(in: .whitespacesAndNewlines),
                                reviewedInput: review)
        }
        model.onStop = { [weak self] task in self?.stop(task) }
        model.onAnswer = { [weak self] task, text in self?.answer(task, text: text) }
        updates = Publishers.MergeMany([
            store.objectWillChange.eraseToAnyPublisher(),
            main.$question.map { _ in () }.eraseToAnyPublisher(),
            jobs.objectWillChange.eraseToAnyPublisher()
        ]).receive(on: DispatchQueue.main).sink { [weak self] in self?.refresh() }
        refresh()
    }

    private func rememberExternalApp() {
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != ProcessInfo.processInfo.processIdentifier,
           front.activationPolicy == .regular { lastApp = front }
    }

    private func worker(_ task: UUID) -> Agent? {
        if main.taskRecordID == task, main.isRunning { return main }
        return jobs.jobs.first { $0.id == task && !$0.finished }?.agent
    }

    private func refresh() {
        let active = Set(model.threads.compactMap(\.activeTask))
        var other = (review: 0, running: 0)
        for item in store.records where !item.state.terminal && item.parentID == nil && !active.contains(item.id) {
            if item.requiresReview || item.state == .waiting || item.state == .needsAttention {
                other.review += 1
            } else {
                other.running += 1
            }
        }
        if model.otherTasks != other { model.otherTasks = other }
        for thread in model.threads {
            guard let task = thread.activeTask else { continue }
            if textRuns[task] != nil { continue }
            if let message = thread.messages.last, message.taskID == task, (message.responseMode ?? .act) != .act {
                model.finish(thread.id, task: task, reply: "This text reply was interrupted. Send your request again when you’re ready.", files: [], failed: true)
                continue
            }
            guard let item = store.record(task), item.workspaceID == thread.id else {
                model.finish(thread.id, task: task, reply: "Task unavailable. Check Tasks & Recovery before retrying.", files: [], failed: true)
                continue
            }
            if item.state.terminal || item.requiresReview {
                let reply = item.requiresReview ? "This queued request needs review in Tasks & Recovery." : item.result ?? item.stage
                model.finish(thread.id, task: task, reply: reply, files: (item.outputs ?? []).map(URL.init(fileURLWithPath:)),
                             failed: item.state != .succeeded)
            } else {
                let q = worker(task)?.question
                model.progress(thread.id, task: task, status: item.stage, question: q?.text, options: q?.options ?? [], sensitive: q?.sensitive ?? false)
            }
        }
    }

    private func answer(_ task: UUID, text: String) {
        guard let agent = worker(task), let q = agent.question, let id = store.record(task)?.workspaceID,
              let thread = model.thread(id), thread.activeTask == task,
              q.text == thread.question, q.options == thread.options, q.sensitive == thread.sensitive else {
            model.error = "That question has changed. Review it before answering."
            refresh()
            return
        }
        agent.answer(text)
    }

    private func stop(_ task: UUID) {
        if let work = textRuns[task] {
            work.cancel()
            if store.record(task)?.scheduledReply != nil { store.finish(task, ok: false, answer: "Stopped") }
            if let thread = model.threads.first(where: { $0.activeTask == task }) {
                model.finish(thread.id, task: task, reply: "Stopped", files: [], failed: true)
            }
            return
        }
        if main.taskRecordID == task, main.isRunning { main.cancel() }
        else { jobs.cancel(task) }
    }

    func address(_ raw: String) -> Bool {
        if let command = WorkspaceShortcut.parse(raw) {
            return controller.open(command.shortcut, text: command.text)
        }
        guard raw.hasPrefix("@") else { return false }
        if !raw.contains(":") {
            let name = raw.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)
            let matches = model.threads.filter { !$0.archived && $0.name.caseInsensitiveCompare(name) == .orderedSame }
            if matches.count == 1 { model.select(matches[0].id) }
            else if !name.isEmpty { model.error = "Choose an active chat, then use @Name: message." }
            controller.show()
            return true
        }
        guard let target = model.addressed(raw) else {
            controller.show()
            model.error = "Choose a unique, unarchived agent by name."
            return true
        }
        model.select(target.id)
        controller.show()
        guard !target.request.isEmpty else { return true }
        guard model.draft.isEmpty, model.attachments.isEmpty, model.selected?.question == nil,
              model.selected?.busy == false, Voice.shared.draftOwner != target.id else {
            model.saveRequest(target.request, for: target.id)
            return true
        }
        model.draft = target.request
        model.send()
        return true
    }

    private func send(_ thread: WorkspaceThread, request: String) {
        if let task = thread.activeTask {
            guard let agent = worker(task), agent.isRunning, agent.question == nil, agent.phase != .waiting else {
                model.error = "Wait for the task to start or answer its pending question."
                return
            }
            if model.steer(thread.id, task: task, text: request) { agent.addContext(request) }
            return
        }
        if let conflict = Brain.sessionConflict(thread.id, isolated: thread.mode != .act) {
            model.error = conflict + ". Choose End session or start a new chat."
            return
        }
        if thread.mode != .act { respond(thread, request: request); return }
        var stripped = request
        let mode = ExecutionMode.parse(&stripped)
        let background = mode.background ?? thread.background
        guard !stripped.isEmpty else { model.error = "Include a request with the execution mode."; return }
        guard thread.attachments.allSatisfy({ $0.isFileURL && FileManager.default.isReadableFile(atPath: $0.path) }) else {
            model.error = "An attachment is missing or unreadable. Reattach it before sending."
            return
        }
        guard canStart(request, background: background) else { return }
        guard let task = store.enqueue(request, files: thread.attachments, source: .mac, background: background,
                                       foregroundForbidden: mode.foregroundForbidden, workspaceID: thread.id),
              let item = store.record(task) else { model.error = store.storageError ?? "Couldn’t save this task."; return }
        if !start(item, reviewed: false, fromDraft: true) { store.cancelQueued(task) }
    }

    /// These tasks have a chat ID but no desktop task or action capabilities. Recovery is
    /// intentionally manual. Never turn a cancelled, interrupted or invalid question into automation.
    @discardableResult
    private func respond(_ thread: WorkspaceThread, request: String, occurrence: UUID? = nil,
                         reviewedInput: WorkspaceInput.Review? = nil) -> Bool {
        guard thread.mode != .act, !thread.busy else { return false }
        let provider = reviewedInput.flatMap { Provider(rawValue: $0.providerID) } ?? Provider.current
        guard WorkspaceTextReply.supported(by: provider) else {
            let message = "Choose a model with tools disabled in Settings. Codex requires app-server for Ask, Draft and Draw."
            if let occurrence { store.finish(occurrence, ok: false, answer: message) }
            else { model.error = message }
            return false
        }
        guard textRuns.count < 4 else {
            if let occurrence { store.finish(occurrence, ok: false, answer: "All reply slots were busy. Retry this schedule in Tasks & Recovery.") }
            else { model.error = "Four replies are already in progress. Wait for one to finish." }
            return false
        }
        let task = occurrence ?? UUID()
        let id = thread.id
        guard model.begin(id, task: task, request: request, files: thread.attachments, fromDraft: occurrence == nil, mode: thread.mode) else {
            if let occurrence { store.finish(occurrence, ok: false, answer: "Couldn’t save the scheduled reply in this conversation.") }
            return false
        }
        let writing = (thread.mode == .draw ? "Drawing with " : "Writing with ") + provider.displayName
        model.progress(id, task: task, status: thread.attachments.isEmpty || reviewedInput != nil ? writing : "Reading documents on this Mac", question: nil, options: [], sensitive: false)
        let model = self.model
        let store = self.store
        if let occurrence { store.update(occurrence, stage: writing) }
        textRuns[task] = Task { [weak self] in
            defer { self?.textRuns[task] = nil }
            do {
                let chat = occurrence == nil && reviewedInput == nil ? id : nil
                let includeHistory = chat.map { !Brain.hasSession($0) } ?? true
                let extraction = Task.detached(priority: .userInitiated) {
                    if let reviewedInput { return reviewedInput.input }
                    return try WorkspaceInput.collect(thread, request: request, history: includeHistory)
                }
                let input = try await withTaskCancellationHandler {
                    try await extraction.value
                } onCancel: { extraction.cancel() }
                try Task.checkCancellation()
                model.progress(id, task: task, status: writing, question: nil, options: [], sensitive: false)
                // Provider callbacks contain cumulative text. A slow frame needs only the latest
                // snapshot, and cancelling the turn must also drop buffered text.
                let (snapshots, sink) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
                let display = Task { @MainActor in
                    for await partial in snapshots {
                        guard !Task.isCancelled, model.thread(id)?.activeTask == task else { break }
                        model.stream(id, task: task, text: partial)
                        try? await Task.sleep(for: .milliseconds(model.selectedID == id && model.isVisible ? 70 : 300))
                    }
                }
                defer { sink.finish(); display.cancel() }
                let response = try await WorkspaceTextReply.respond(prompt: input.text, chat: chat, mode: thread.mode, provider: provider, requestedModel: reviewedInput?.modelID) { partial in
                    if thread.mode != .draw { sink.yield(partial) }
                }
                try Task.checkCancellation()
                let visual = thread.mode == .draw ? try WorkspaceVisual.parse(response) : nil
                let reply = visual?.answer ?? response
                if let occurrence { store.finish(occurrence, ok: true, answer: reply) }
                model.finish(id, task: task, reply: reply, files: [], failed: false,
                             sources: input.sources.isEmpty ? nil : input.sources, visual: visual)
            } catch {
                let message = Task.isCancelled ? "Stopped" : error.localizedDescription
                if let occurrence, store.record(occurrence)?.state.terminal == false {
                    store.finish(occurrence, ok: false, answer: message)
                }
                model.finish(id, task: task, reply: message, files: [], failed: true, restoreRequest: occurrence == nil && !Task.isCancelled)
            }
        }
        return true
    }

    private func browserTask(_ request: String, background: Bool) -> Bool {
        background && !main.dryRun && BackgroundRouting.lane(for: request) == .browserJob &&
            BackgroundRouting.existingApplication(in: request) == nil
    }

    private func canStart(_ request: String, background: Bool) -> Bool {
        guard !Recorder.shared.isRecording else { model.error = "Finish recording before sending."; return false }
        guard browserTask(request, background: background) || !main.isRunning else {
            model.error = "The Mac is busy. Wait for the current task or stop it in Tasks & Recovery."
            return false
        }
        return true
    }

    @discardableResult
    func start(_ item: TaskStore.Record, reviewed: Bool, fromDraft: Bool = false) -> Bool {
        guard item.state == .queued, !item.requiresReview || reviewed, let id = item.workspaceID else { return false }
        guard let thread = model.thread(id), !thread.archived else {
            store.update(item.id, state: .failed, stage: "The agent was archived or removed. Review the task before retrying.")
            return false
        }
        guard !thread.busy else { return false }
        if let reply = item.scheduledReply {
            guard store.start(item.id, explicitlyReviewed: reviewed) else { return false }
            // An unattended text reply has no access to unsent material in the composer.
            var snapshot = thread
            snapshot.responseMode = reply == .ask ? .ask : .draft
            if item.includeChatHistory != true { snapshot.messages = [] }
            snapshot.attachments = []
            snapshot.draft = ""
            snapshot.savedRequests = nil
            return respond(snapshot, request: item.request, occurrence: item.id)
        }
        guard canStart(item.request, background: item.background) else { return false }
        if item.dispatchKey?.hasPrefix("schedule") == true {
            var scheduledPrompt = item.request
            guard ExecutionMode.parse(&scheduledPrompt).background != false else {
                store.update(item.id, state: .failed, stage: "Scheduled requests must run in the background.")
                return false
            }
        }
        let files = item.files.map(URL.init(fileURLWithPath:))
        let browser = browserTask(item.request, background: item.background)
        if !browser, !store.start(item.id, explicitlyReviewed: reviewed) {
            model.error = store.storageError ?? "Couldn’t start the task. Check capacity and attachments in Tasks & Recovery."
            return false
        }
        guard model.begin(id, task: item.id, request: item.request, files: files, fromDraft: fromDraft) else {
            store.update(item.id, state: .failed, stage: "Couldn’t save the agent’s conversation.")
            return false
        }
        if browser {
            if jobs.submit(item.request, files: files, taskID: item.id, reviewed: reviewed) == nil {
                store.update(item.id, state: .failed, stage: "Couldn’t start the browser task. Review Tasks & Recovery.")
                return false
            }
        } else {
            main.targetApp = nil
            main.annotation = nil
            main.selectedFiles = files
            main.selectedText = nil
            main.copied = nil
            main.continuation = nil
            if !item.background {
                rememberExternalApp()
                controller.hide()
                if let app = lastApp, !app.isTerminated {
                    main.targetApp = app
                    app.activate()
                }
            }
            main.submit(item.request, background: item.background, taskID: item.id)
            if !main.isRunning, store.record(item.id)?.state == .running {
                store.update(item.id, state: .failed, stage: "Couldn’t start this task. Review Tasks & Recovery.")
                return false
            }
        }
        return true
    }
}
