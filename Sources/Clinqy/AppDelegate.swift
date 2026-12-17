import AppKit
import CryptoKit
import AVFoundation
import Carbon
import Combine
import Speech
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private(set) var companion: CompanionCenter?
    private var companionEnabled: Bool {
        ProcessInfo.processInfo.environment["CLINQY_COMPANION"].map { $0 == "1" }
            ?? (UserDefaults.standard.object(forKey: "clinqy.companion.enabled") as? Bool)
            ?? Self.localPreview
    }
    private var backgroundMenuItem: NSMenuItem?
    private var notificationsMenuItem: NSMenuItem?
    private var onboarding: OnboardingWindow?
    private var buddy: Buddy!
    private var agent: Agent!
    private var voice: Voice!
    private var cursorStateObservers = Set<AnyCancellable>()
    private struct RequestTarget {
        var app: NSRunningApplication?
        var files: [URL] = []
        var selection: String?
        /// A queued background app request (CLI/MCP/agent submit): its own receipt and provider, and work out of sight.
        var background = false
        var receipt: String?
        var provider: Provider?
    }
    /// Test-mode background app requests waiting for the main agent (kept out of the task store, like test runs).
    private var queuedTestRequests: [(request: String, provider: Provider?, receipt: String?)] = []
    private var newRequestTarget = RequestTarget()
    private var selectionGeneration = UUID()
    private var editTarget: DictationTarget?
    private var quickEditor: QuickEditController?
    private var queuedNativeTargets: [UUID: RequestTarget] = [:]
    private var panel: CommandPanel!
    private var island: IslandPanel!
    private var resultPanel: ResultPanel!
    private lazy var workspace = WorkspaceController(model: .shared)
    private var workspaceRuntime: WorkspaceRuntime!
    private let playbackMonitor = PlaybackMonitor()
    private var playbackItem: NSMenuItem?
    private var notchEnabled: Bool { !PlaybackMode.enabled && !UserDefaults.standard.bool(forKey: "hideChatNotch") }
    private var hotKey: HotKey?
    private var talkHotKey: PushToTalkHotKey?
    /// fn+⌃: plain dictation. Hold and speak (or tap to start, tap to stop); the words are typed where the cursor is.
    private var dictateHotKey: HotKey?
    private var dictating = false
    private var dictationTarget: DictationTarget?
    private var dictateStarted: Date?
    private var openMenuItem: NSMenuItem?
    private var talkMenuItem: NSMenuItem?
    private var pressedAt: Date?
    private var holdTimer: Timer?
    private var holdToTalk = false
    private let overlay = AnnotationOverlay()
    /// The current request was spoken (so a follow-up can be spoken too).
    private var spokenTask: UUID?
    private var submittingSpeech = false
    /// The mic is open for a follow-up after a finished task ("now email that to Rahul").
    private var followUpOpen = false

    func applicationWillTerminate(_ notification: Notification) {
        playbackMonitor.stop()
        Brain.endAllSessions()
        LiveCompanion.shared.close()
        defer { TaskPowerAssertions.shared.shutdown() }
        // Nothing of Clinqy's hidden screen may land on the user's when it goes with the app.
        ControlSocket.stop()
        Updater.shared.stop()
        Efficiency.stop()
        Clipboard.stop()
        WorkingBadge.shared.hide()
        BrowserJobs.shared.shutdown()
        ChromeWorker.shared.shutdown()
        AgentScreen.quit()
        WorkspaceModel.shared.flush()
        Persist.flush()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if OnboardingWindow.isDone { showLaunchDestination(reopening: true) } else { showOnboarding() }
        return true
    }

    private func showLaunchDestination(reopening: Bool) {
        guard !Safety.screenLocked else { return }
        switch WorkspaceLaunch.current {
        case .today: workspace.showToday()
        case .chats: workspace.show()
        case .dashboard: showDashboard()
        case .menu:
            // A deliberate Finder reopen should still give the user a way back to settings.
            if reopening { showDashboard() }
        }
    }

    @discardableResult
    func openDashboardShortcut(_ key: WorkspaceShortcut, text: String) -> Bool {
        guard !Safety.screenLocked, Voice.shared.draftOwner == nil else { return false }
        if key == .schedule, let draft = workspace.scheduleDraft {
            workspace.showSchedules(draft: draft)
            return true
        }
        return workspace.open(key, text: text)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        playbackMonitor.start()
        buddy = Buddy()
        GuideController.shared.buddy = buddy
        agent = Agent(buddy: buddy)
        agent.enqueueNewRequest = { [weak self] text in self?.enqueueNewRequest(text) ?? false }
        // Native app names on this Mac decide whether a background request may become an isolated browser job.
        BackgroundRouting.installedApp = { name in
            Memory.installedApps.contains { $0.name.lowercased() == name || $0.spaced.lowercased() == name }
                || NSWorkspace.shared.runningApplications.contains { $0.activationPolicy == .regular && $0.cleanName?.lowercased() == name }
        }
        agent.enqueueBackgroundRequest = { [weak self] request, test, provider, receipt in
            guard let self else { return false }
            if test { self.queuedTestRequests.append((request, provider, receipt)); return true }
            var stripped = request
            let mode = ExecutionMode.parse(&stripped)
            guard let id = TaskStore.shared.enqueue(stripped, source: .mac, background: true, foregroundForbidden: mode.foregroundForbidden) else { return false }
            self.queuedNativeTargets[id] = RequestTarget(background: true, receipt: receipt, provider: provider)
            return true
        }
        agent.dispatchBrowserTask = { [weak self] request, test, model, provider, taskID, receipt in
            guard let self else { return false }
            // Telegram dispatches its own requests to the pool and binds questions to their originating task.
            if let taskID, TaskStore.shared.record(taskID)?.source == .telegram { return false }
            // The job's receipt is its own submission's; the foreground run's receipt is never read or cleared here.
            let id = BrowserJobs.shared.submit(request, test: test, model: model, provider: provider, files: self.agent.selectedFiles,
                taskID: taskID, browser: BrowserTaskRouting.browser(in: request) ?? self.agent.followUpBrowser ?? self.agent.targetApp.flatMap { Launcher.isBrowser($0) ? $0.cleanName : nil }, receipt: receipt)
            if id == nil {
                let message = "Couldn't queue this browser task. Check Tasks & Recovery or wait for a free queue slot."
                if let receipt { RunReceipt.write(id: receipt, ok: false, answer: message, steps: []) }
                self.buddy.bubble(message, for: 5)
            }
            return true // A failed background dispatch never falls through to native foreground input.
        }
        voice = Voice.shared
        let workspaceEvents = NSWorkspace.shared.notificationCenter
        DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.screenIsLocked"))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.companion?.suspend()
                MacPermissionGuide.shared.dismiss()
                Agent.expireConnectionApprovals()
                DailyBriefCenter.shared.suspend()
                LiveCompanion.shared.close()
                ScreenTextController.shared.close()
                ReplySpeaker.shared.stop()
                self?.voice.abort()
                GuideController.shared.close()
                DictationReview.shared.close()
                self?.discardQuickEdit()
                self?.agent.interruptDesktopForLock()
            }.store(in: &cursorStateObservers)
        Publishers.MergeMany([NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification,
                              NSWorkspace.screensDidSleepNotification].map { workspaceEvents.publisher(for: $0) })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.companion?.suspend()
                MacPermissionGuide.shared.dismiss()
                Agent.expireConnectionApprovals()
                DailyBriefCenter.shared.suspend()
                LiveCompanion.shared.close()
                ScreenTextController.shared.close()
                ReplySpeaker.shared.stop()
                self?.voice.abort()
                if DictationReview.shared.isWindowLoaded { DictationReview.shared.close() }
                self?.discardQuickEdit()
            }.store(in: &cursorStateObservers)
        ReplySpeaker.shared.microphoneBusy = { [weak self] in
            guard let voice = self?.voice else { return false }
            return voice.busy
        }
        Publishers.MergeMany([
            BrowserJobs.shared.objectWillChange.eraseToAnyPublisher(),
            BrowserBridge.shared.$pageCursorVisible.map { _ in () }.eraseToAnyPublisher(),
            agent.$inputPanelVisible.map { _ in () }.eraseToAnyPublisher(),
            agent.$phase.map { _ in () }.eraseToAnyPublisher()
        ]).receive(on: DispatchQueue.main).sink { [weak self] in self?.updateCursorVisibility() }.store(in: &cursorStateObservers)
        panel = CommandPanel(agent: agent, voice: voice, onMic: { [weak self] in self?.toggleMic() },
                             onWatch: { [weak self] in self?.startWatching() },
                             onCircle: { [weak self] in self?.startCircling() })
        island = IslandPanel(agent: agent, voice: voice)
        resultPanel = ResultPanel(agent: agent)
        agent.onResult = { [weak self] in
            guard let self, let result = self.agent.result else { return }
            Telegram.shared.present(result, from: self.agent)
            if !self.agent.runBackground { self.resultPanel.show() }
        }
        // Review before submit: the form's answers come up in the bar; it goes away once the user decides.
        UI.agent = agent
        UI.present = { [weak self] in self?.panel.showCentered(); self?.island.show() }
        UI.dismiss = { [weak self] in self?.panel.orderOut(nil) }
        // A plain kill (an update, a rebuild, logging out) quits like ⌘Q, so the hidden screen is emptied first.
        signal(SIGTERM, SIG_IGN)
        terminateSignal.setEventHandler { NSApp.terminate(nil) }
        terminateSignal.resume()
        // A background run's notifications: answered there, or tapped to come here.
        Notifier.start()
        Notifier.onSaved = { [weak self] id in
            guard let self, !Safety.screenLocked else { return }
            let note = self.workspace.model.saved.reminders.first { $0.reminderID == id }
            self.workspace.showSaved(note.map { SavedDraft(text: $0.text, origin: $0.origin, original: $0) })
        }
        SavedReminders.shared.start()
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: DispatchQueue.main)
            .sink { _ in SavedReminders.shared.refresh() }.store(in: &cursorStateObservers)
        Telegram.shared.agent = agent
        Telegram.shared.desktopLocked = { Safety.screenLocked }
        Telegram.shared.answerText = WorkspaceTextReply.telegram
        Telegram.shared.captureNote = { text, key in
            WorkspaceModel.shared.saved.capture(text, origin: .telegram, remoteKey: key)
        }
        Telegram.shared.transcribeNote = TelegramVoiceNote.transcribe
        Telegram.shared.submitBrowserTask = { request, files, id in
            BrowserJobs.shared.submit(request, files: files, taskID: id,
                browser: BrowserTaskRouting.browser(in: request) ?? BrowserJobs.shared.running.compactMap(\.browser).first) != nil
        }
        Telegram.shared.cancelBrowserTask = { BrowserJobs.shared.cancel($0) }
        Telegram.shared.bindWorkspace(workspace)
        Telegram.shared.start()
        // Switching to an app whose windows are on the hidden screen gets the user a window they can see.
        Background.onBusyApp = { [weak self] text in self?.buddy.bubble(text, for: 4) }
        Background.watchSwitches()
        AgentScreenView.shared.agent = agent
        // A browser job's question is answered back to that job; nil is the main agent's own question.
        Notifier.onAnswer = { [weak self] text, run in
            if let run, let job = BrowserJobs.shared.jobs.first(where: { $0.id == run && !$0.finished }) { BrowserJobs.shared.answer(job.id, text: text) }
            else { self?.agent.answer(text) }
        }
        // "Done": show the window it worked in. "Needs you": the bar (or the browser job's card), to answer.
        Notifier.onOpen = { [weak self] question, run in
            guard let self else { return }
            if question, let run, let job = BrowserJobs.shared.jobs.first(where: { $0.id == run }) { BrowserJobs.shared.details(job); return }
            if question || self.agent.question != nil { self.panel.showCentered(); self.island.show() }
            else { AgentScreenView.shared.show() }
        }
        configureRunSupervisor()
        enableOpenAtLogin()
        _ = Self.cliToken   // written now, so the clinqy command can read it before its first link
        startControlSocket()
        if !Self.localPreview { linkCommand() }
        installEditMenu()
        dismissOnOutsideClick()
        Brain.refreshProvider()
        // Vectors for memory and saved runs, in the background, so no request waits on embedding them: from the
        // retrieval model when it's downloaded (fetched once, in the background, the first time), else the system's.
        let texts = Memory.facts + ReplayCache.shared.all.map(\.request)
        if TextEncoder.downloaded {
            Embedder.shared.activate(warming: texts)
        } else {
            Embedder.shared.warm(texts)
            Task.detached(priority: .utility) {
                if await TextEncoder.fetch() { Embedder.shared.activate(warming: texts) }
            }
        }
        SpeechModel.shared.prepare()
        BrowserBridge.shared.start()
        Updater.shared.isBusy = { [weak self] in
            self?.agent.isRunning == true || !BrowserJobs.shared.running.isEmpty
        }
        Updater.shared.onChange = { [weak self] in
            guard let item = self?.updateMenuItem else { return }
            item.title = Updater.shared.available.map { "Update to Clinqy \($0.version)…" } ?? "Check for Updates…"
        }
        if !Self.localPreview { Updater.shared.start() }
        // First launch of a downloaded copy: walk through setup. A Mac that already has settings skips it.
        if !OnboardingWindow.isDone {
            if FileManager.default.fileExists(atPath: Config.fileURL.path) {
                UserDefaults.standard.set(true, forKey: OnboardingWindow.doneKey)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.showOnboarding() }
            }
        }
        Clipboard.start()
        workspaceRuntime = WorkspaceRuntime(main: agent, controller: workspace)
        DailyBriefCenter.shared.start()
        island.chatNotchFrame = { [weak self] in self?.workspace.notchFrame }
        workspace.onNotchFrameChange = { [weak self] in
            if let island = self?.island, island.isVisible { island.reposition() }
        }
        agent.addressWorkspace = { [weak self] in self?.workspaceRuntime.address($0) ?? false }
        WorkspaceModel.shared.openSettings = { [weak self] in self?.showSettings() }
        if notchEnabled { workspace.startNotch() }
        startScheduler()

        TaskStore.shared.recoveryBlock = { [weak self] item in
            guard let self else { return "Clinqy is shutting down." }
            if let problem = Telegram.shared.recoveryIssue(item) { return problem }
            if let id = item.workspaceID {
                guard let thread = WorkspaceModel.shared.thread(id), !thread.archived else {
                    return "Unarchive the original chat to continue this task."
                }
                if thread.busy { return "Wait for the current request in this chat to finish." }
            }
            if item.scheduledReply != nil {
                return self.workspaceRuntime.hasTextCapacity ? nil : "Wait for a reply slot to become available."
            }
            if Recorder.shared.isRecording { return "Finish recording before continuing this task." }
            if !item.background, Safety.screenLocked { return "Unlock the Mac to continue this task." }
            if item.source == .telegram { return nil } // Telegram queues its own desktop work.
            let browser = item.background && !self.agent.dryRun && BackgroundRouting.lane(for: item.request) == .browserJob
                && BackgroundRouting.existingApplication(in: item.request) == nil && !self.isScheduledTask(item)
            if !browser && self.agent.isRunning { return "Wait for the current Mac task to finish." }
            if item.background && TaskStore.shared.activeBackground.count >= TaskStore.shared.backgroundLimit {
                return "Wait for a background task to finish."
            }
            return nil
        }
        TaskStore.shared.onReady = { [weak self] id in
            guard let self, let item = TaskStore.shared.record(id) else { return }
            if item.workspaceID != nil {
                self.workspaceRuntime.start(item, reviewed: true)
                return
            }
            if item.source == .telegram { Telegram.shared.startQueued(id, reviewed: true); return }
            if self.isScheduledTask(item) { self.startScheduledTask(id, reviewed: true); return }
            if item.background, !self.agent.dryRun, BackgroundRouting.lane(for: item.request) == .browserJob,
               BackgroundRouting.existingApplication(in: item.request) == nil {
                if BrowserJobs.shared.submit(item.request, files: item.files.map { URL(fileURLWithPath: $0) }, taskID: id, reviewed: true) == nil {
                    TaskStore.shared.update(id, state: .failed, stage: "Couldn’t queue the browser task. Review available task slots.")
                }
                return
            }
            guard !self.agent.isRunning else { return }
            if TaskStore.shared.start(id, explicitlyReviewed: true) {
                // Never inherit an unrelated selection, clipboard or correction from the command bar.
                self.agent.targetApp = nil
                self.agent.selectedText = nil
                self.agent.copied = nil
                self.agent.annotation = nil
                self.agent.continuation = nil
                self.agent.selectedFiles = item.files.map { URL(fileURLWithPath: $0) }
                self.agent.submit(item.request, background: item.background, taskID: id)
            }
        }
        LiveCompanion.shared.buddy = buddy
        LiveCompanion.shared.canControl = { [weak self] in
            guard let self else { return false }
            return !self.agent.isRunning && !self.agent.dryRun && !Recorder.shared.isRecording &&
                ReviewCenter.shared.pending == nil && !Background.active && !Background.always
        }
        agent.onStart = { [weak self] in
            LiveCompanion.shared.close()
            guard let self else { return }
            if self.voice.isFollowUp {
                self.voice.abort()
                self.followUpOpen = false
            }
            self.spokenTask = self.submittingSpeech ? self.agent.taskRecordID : nil
            if self.spokenTask != nil { ReplySpeaker.shared.stop() }
            self.superviseMainRun()
            self.setStatusIcon(running: true, background: self.agent.runBackground)
            StepUndo.shared.clear()
            // Keystrokes must reach the target app, and clicks must not land on our windows.
            self.panel.orderOut(nil)
            if !self.notchEnabled || TaskStore.shared.record(self.agent.taskRecordID)?.workspaceID == nil { self.island.show() }
        }
        agent.onFinish = { [weak self] answer, ok in
            guard let self else { return }
            RunSupervisor.shared.finished(run: self.agent.taskRecordID)
            DispatchQueue.main.async { [weak self] in self?.startNextNativeRequest() }
            UI.cancelReview()
            self.setStatusIcon(running: false)
            if self.notchEnabled, TaskStore.shared.record(self.agent.taskRecordID)?.workspaceID != nil { self.island.hide() }
            else { self.island.show(for: 4.5) }
            let spoken = self.spokenTask != nil && self.spokenTask == self.agent.taskRecordID
            self.spokenTask = nil
            // Stopped by the user: bring the bar back so they can say what to do differently ("no, the other one").
            if !ok, answer == "Stopped", !self.agent.isTest, !self.agent.runBackground, !spoken {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    guard let self, !self.agent.isRunning, !self.panel.isVisible, !Recorder.shared.isRecording else { return }
                    self.panel.showCentered()
                }
            }
            guard spoken, ok, !self.agent.isTest, !Safety.screenLocked,
                  let entry = self.agent.finishedHistoryEntry, let id = self.agent.taskRecordID,
                  let record = TaskStore.shared.record(id), record.source == .mac, record.workspaceID == nil else { return }
            let next = { [weak self] in self?.listenForFollowUp(to: entry, task: id) }
            if self.agent.usedConnectionContext || !ReplySpeaker.shared.play(entry.answer, source: "answer", automatic: true, finished: { next() }) {
                next()
            }
        }
        // Paused for the user's input: bring the bar up with the question; hide it again once answered.
        agent.onQuestion = { [weak self] in
            guard let self else { return }
            self.superviseMainQuestion()
            // A background run asks through a notification instead: the bar would take the user's focus.
            if self.agent.runBackground {
                if !self.notchEnabled || TaskStore.shared.record(self.agent.taskRecordID)?.workspaceID == nil { self.island.show() }
                return
            }
            if self.panel.isVisible && self.agent.newTaskMode { return }
            self.agent.newTaskMode = false
            self.panel.showCentered()
            self.island.show()
        }
        agent.onAnswered = { [weak self] in
            guard let self else { return }
            self.panel.orderOut(nil)
            RunSupervisor.shared.answered(run: self.agent.taskRecordID)
            Telegram.shared.dismissQuestion(from: self.agent)
        }
        voice.onLevel = { [weak self] level in self?.buddy.level = level }
        voice.onFinal = { [weak self] text in
            guard let self else { return }
            self.buddy.mood = .idle
            if self.dictating {
                self.dictating = false
                self.dictateStarted = nil
                self.island.hide()
                self.typeDictation(text)
                return
            }
            self.submittingSpeech = true
            defer { self.submittingSpeech = false }
            let followUp = self.followUpOpen
            self.followUpOpen = false
            // A spoken reply to a question answers it; while working it steers; otherwise it's a new request.
            if self.agent.newTaskMode {
                if self.agent.submitNewRequest(text) { self.panel.orderOut(nil) }
            } else if self.agent.question != nil {
                self.agent.answer(text)
            } else if self.agent.isRunning {
                self.agent.addContext(text)
            } else if followUp, Router.isDismissal(text) {
                self.agent.continuation = nil
                self.island.hide()
            } else {
                self.agent.submit(text)
            }
        }
        voice.onGaveUp = { [weak self] in
            guard let self else { return }
            self.followUpOpen = false
            self.dictating = false
            self.dictationTarget = nil
            self.dictateStarted = nil
            if !self.agent.isRunning { self.agent.continuation = nil }
            self.buddy.mood = .idle
            self.island.hide()
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "cursorarrow.rays", accessibilityDescription: "Clinqy")
        let menu = NSMenu()
        @discardableResult
        func entry(_ title: String, _ symbol: String, _ action: Selector, in parent: NSMenu) -> NSMenuItem {
            let item = parent.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            item.target = self
            return item
        }
        func group(_ name: String, _ symbol: String, in parent: NSMenu) -> NSMenu {
            let item = parent.addItem(withTitle: name, action: nil, keyEquivalent: "")
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            let children = NSMenu(title: name)
            item.submenu = children
            return children
        }
        if Self.localPreview { menu.addItem(.sectionHeader(title: "Clinqy · Local preview")) }
        openMenuItem = entry("Open Clinqy", "cursorarrow.rays", #selector(togglePanel), in: menu)
        talkMenuItem = entry("Voice Command", "mic", #selector(toggleMic), in: menu)
        entry("Live Companion…", "waveform.and.magnifyingglass", #selector(showLive), in: menu)
        entry("Talk Without Actions…", "waveform", #selector(showConversation), in: menu)
        menu.addItem(.separator())
        if companionEnabled { entry("Explore JS/TS Project…", "terminal", #selector(showProject), in: menu) }
        entry("Today…", "sun.max", #selector(showToday), in: menu)
        entry("Chats & Agents…", "bubble.left.and.bubble.right", #selector(showWorkspace), in: menu)
        entry("Find in Clinqy…", "magnifyingglass", #selector(findInClinqy), in: menu)
        let schedulesMenu = group("Schedules", "calendar", in: menu)
        schedulesMenu.delegate = self
        entry("Tasks & Recovery…", "checklist", #selector(showTasks), in: menu)
        menu.addItem(.separator())
        entry("Read from Screen…", "text.viewfinder", #selector(readScreen), in: menu)
        entry("Guide Me…", "cursorarrow.click", #selector(showGuide), in: menu)
        entry("Circle Something…", "pencil.tip.crop.circle", #selector(startCircling), in: menu)
        menu.addItem(.separator())
        entry("Dashboard…", "square.grid.2x2", #selector(showDashboard), in: menu)
        let playback = group("Playback Mode", "play.tv", in: menu)
        playbackItem = playback.supermenu?.items.first { $0.submenu === playback }
        for option in PlaybackMode.Preference.allCases {
            let item = playback.addItem(withTitle: option.title, action: #selector(choosePlayback(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = option.rawValue
        }
        updatePlaybackMenu()
        playbackMonitor.changed = { [weak self] in self?.applyPlaybackMode() }
        let preferences = group("Preferences", "slider.horizontal.3", in: menu)
        entry("Voice & Playback…", "speaker.wave.2", #selector(showVoice), in: preferences)
        entry("Interactive Notch", "menubar.rectangle", #selector(toggleChatNotch(_:)), in: preferences).state = UserDefaults.standard.bool(forKey: "hideChatNotch") ? .off : .on
        let memory = group("Memory & Profile", "person.crop.circle", in: menu)
        entry("Edit Memory…", "note.text", #selector(openMemory), in: memory)
        entry("Tidy Memory", "sparkles", #selector(tidyMemory), in: memory)
        memory.addItem(.separator())
        entry("Job Profile…", "person.text.rectangle", #selector(openProfile), in: memory)
        entry("Applications…", "briefcase", #selector(showApplications), in: memory)
        entry("Stats…", "chart.bar", #selector(showStats), in: memory)
        let automation = group("Background & Browser", "macwindow.on.rectangle", in: menu)
        entry("Show Background Work", "rectangle.on.rectangle", #selector(showBackgroundWork), in: automation)
        let dry = entry("Dry Run (show, don't act)", "eye", #selector(toggleDryRun(_:)), in: automation)
        dry.state = agent.dryRun ? .on : .off
        let background = entry("Work in the Background", "rectangle.stack", #selector(toggleBackground(_:)), in: automation)
        background.state = Background.always ? .on : .off
        backgroundMenuItem = background
        automation.addItem(.separator())
        entry("Sign In to Worker Chrome…", "person.badge.key", #selector(workerLogin), in: automation)
        entry("Finish Worker Chrome Sign-in", "checkmark.circle", #selector(finishWorkerLogin), in: automation)
        // The Dashboard has the same switch.
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.backgroundMenuItem?.state = Background.always ? .on : .off
                self?.notificationsMenuItem?.state = NotificationPolicy.enabled ? .on : .off
            }
        }
        background.toolTip = "Choose an open app in the command bar to work in its existing window. General web tasks use the browser setting in Dashboard."
        let notes = entry("Notifications", "bell", #selector(toggleNotifications(_:)), in: preferences)
        notes.state = NotificationPolicy.enabled ? .on : .off
        notes.toolTip = "Banners when a background task finishes or needs you. Off: questions stay answerable in Clinqy and Telegram."
        notificationsMenuItem = notes
        entry("Connections…", "link", #selector(showConnections), in: menu)
        entry("Telegram…", "paperplane", #selector(showTelegram), in: menu)
        let pauseTelegram = entry("Pause Telegram", "pause.circle", #selector(pauseRemoteAccess), in: menu)
        Telegram.shared.$access.combineLatest(Telegram.shared.$configured).sink { [weak pauseTelegram] mode, configured in
            pauseTelegram?.isHidden = mode == .paused || !configured
        }.store(in: &cursorStateObservers)
        let follow = entry("Follow My Cursor", "cursorarrow", #selector(toggleFollowCursor(_:)), in: preferences)
        follow.state = buddy.followsMouse ? .on : .off
        let language = NSMenuItem(title: "Voice Language", action: nil, keyEquivalent: "")
        let languages = NSMenu()
        languages.delegate = self
        for (code, name) in SpeechModel.languages {
            let item = languages.addItem(withTitle: name, action: #selector(setVoiceLanguage(_:)), keyEquivalent: "")
            item.representedObject = code
            item.target = self
            item.state = SpeechModel.language == code ? .on : .off
        }
        language.submenu = languages
        language.image = NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
        preferences.addItem(language)
        preferences.addItem(.separator())
        entry("Check Permissions…", "lock.shield", #selector(checkPermissions), in: preferences)
        if !Self.localPreview {
            let login = entry("Open at Login", "power", #selector(toggleOpenAtLogin(_:)), in: preferences)
            login.state = SMAppService.mainApp.status == .enabled ? .on : .off
            updateMenuItem = entry("Check for Updates…", "arrow.down.circle", #selector(checkForUpdates), in: preferences)
        }
        menu.addItem(.separator())
        entry("Set Up Clinqy…", "wand.and.stars", #selector(showOnboarding), in: menu)
        menu.addItem(withTitle: "Quit Clinqy", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = menu
        self.menu = menu
        if companionEnabled { installCompanion(menu) }

        configureHotKeys()

        if !companionEnabled, !CommandLine.arguments.contains("--background-launch"), !Permissions.allGranted {
            Permissions.requestMissing()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.checkPermissions() }
        }

        #if DEBUG
        if CommandLine.arguments.contains("--ui-testing") {
            DispatchQueue.main.async { [weak self] in self?.togglePanel() }
            return
        }
        #endif
        if OnboardingWindow.isDone, !CommandLine.arguments.contains("--background-launch") {
            DispatchQueue.main.async { [weak self] in self?.showLaunchDestination(reopening: false) }
        }
    }

    /// A secret only local programs can read (~/.config/clinqy/cli-token, owner-only). Every clinqy:// link must
    /// carry it: any web page can open a clinqy:// link, and must never be able to start tasks, answer questions
    /// ("Yes, send it") or write files.
    static let cliToken: String = {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/clinqy/cli-token")
        if let saved = try? String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), saved.count >= 32 {
            return saved
        }
        let token = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: Data(token.utf8), attributes: [.posixPermissions: 0o600])
        return token
    }()

    /// `clinqy://run?task=…&token=…` runs a task in whatever app is in front (used for scripting and tests).
    func application(_ application: NSApplication, open urls: [URL]) {
        let urls = urls.filter { url in
            let token = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "token" }?.value
            guard url.scheme == "clinqy", token == Self.cliToken else {
                Agent.writeLog("ignored a clinqy:// link without the right token (host: \(url.host ?? "?"))")
                return false
            }
            return true
        }
        for url in urls where url.host == "browser" { Task { await answerBrowserQuery(url) } }
        for url in urls where url.host == "control-cancel" {
            if let session = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "session" })?.value {
                agent.cancelControl(session: session)
            }
        }
        for url in urls where url.host == "control" { Task { await answerControlQuery(url) } }
        for url in urls where url.host == "task" {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            guard let raw = items.first(where: { $0.name == "id" })?.value, let id = UUID(uuidString: raw) else { continue }
            switch items.first(where: { $0.name == "op" })?.value {
            case "cancel": BrowserJobs.shared.cancel(id)
            case "dismiss": BrowserJobs.shared.dismiss(id)
            case "answer":
                guard BrowserJobs.shared.jobs.first(where: { $0.id == id })?.agent?.question?.localOnly != true else { continue }
                BrowserJobs.shared.answer(id, text: items.first(where: { $0.name == "text" })?.value)
            default: break
            }
        }
        for url in urls where url.host == "status" { answerStatus(url) }
        for url in urls where url.host == "permissions" { askForPermissions() }
        for url in urls where url.host == "extension-install" {
            installExtension(browser: URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "browser" }?.value)
        }
        for url in urls where url.scheme == "clinqy" && url.host == "reload-extension" {
            Task { Agent.writeLog("extension reloaded in \(await BrowserBridge.shared.reloadAll()) browser(s)") }
        }
        for url in urls where url.scheme == "clinqy" && url.host == "answer" {
            guard agent.question?.localOnly != true else { continue }
            agent.answer(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "text" }?.value)
        }
        for url in urls where url.scheme == "clinqy" && url.host == "cancel" {
            if let receipt = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "receipt" })?.value {
                // Exactly the run owning this receipt: a queued/isolated job, else the foreground run if it is that run's.
                let owned = BrowserJobs.shared.cancelReceipt(receipt)
                if RunReceiptRouting.cancelTarget(receipt: receipt, jobOwnsReceipt: owned, foregroundReceipt: agent.runReceiptID) == .foreground { agent.cancel() }
            } else { agent.cancel() }
        }
        // Same as the Undo button on the latest reversible step (voice, scripts, tests/run.sh).
        for url in urls where url.scheme == "clinqy" && url.host == "undo" { Task { await StepUndo.shared.undoLast(agent: agent) } }
        for url in urls where url.scheme == "clinqy" && url.host == "add" {
            agent.addContext(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "text" }?.value ?? "")
        }
        for url in urls where url.scheme == "clinqy" && url.host == "watch" { rememberTarget(); startWatching() }
        for url in urls where url.scheme == "clinqy" && url.host == "stop-watching" { stopWatching() }
        for url in urls where url.scheme == "clinqy" && url.host == "qa" { startQA(url) }
        for url in urls where url.scheme == "clinqy" && url.host == "workflow" {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            guard let name = items.first(where: { $0.name == "name" })?.value, let wf = Workflows.shared.named(name) else { continue }
            var params: [String: String] = [:]
            for item in items where item.name != "name" { params[item.name] = item.value ?? "" }
            rememberTarget()
            let receipt = items.first { $0.name == "id" }?.value
            if agent.isRunning {
                if let receipt { RunReceipt.write(id: receipt, ok: false, answer: "The foreground controller is busy", steps: []) }
                continue
            }
            agent.runReceiptID = receipt
            agent.runWorkflow(wf, params: params)
        }
        for url in urls where url.scheme == "clinqy" && url.host == "run" {
            guard let task = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "task" })?.value else { continue }
            rememberTarget()
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let test = items.first { $0.name == "test" }?.value == "1"
            let dry = items.first { $0.name == "dry" }?.value == "1"
            let receipt = items.first { $0.name == "id" }?.value.flatMap { UUID(uuidString: $0) != nil ? $0 : nil }
            var runProvider: Provider? = nil
            if let requested = items.first(where: { $0.name == "provider" })?.value {
                let aliases = ["agy": "agy-cli", "claude": "claude-cli", "codex": "codex-cli", "compatible": "openai-compatible"]
                guard let provider = Provider(rawValue: aliases[requested] ?? requested) else {
                    if let receipt { RunReceipt.write(id: receipt, ok: false, answer: "Unsupported per-run provider", steps: []) }
                    continue
                }
                runProvider = provider
            } else if items.first(where: { $0.name == "agy" })?.value == "1" {
                runProvider = .agyCLI
            } else if items.first(where: { $0.name == "claude" })?.value == "1" {
                runProvider = .claudeCLI
            }
            var modeProbe = task
            let explicitMode = Background.choice(&modeProbe)
            let canQueue = !dry && explicitMode != false && (explicitMode == true || Background.always || (!test && BrowserTaskRouting.isBrowserTask(task)))
            if agent.isRunning && !canQueue {
                if let receipt { RunReceipt.write(id: receipt, ok: false, answer: "The foreground controller is busy. Browser tasks can run independently; wait or stop the foreground task before another native task.", steps: []) }
                continue
            }
            // The receipt travels with this submission only (a queued job or a new foreground run); it never replaces
            // the receipt of a foreground run that is already in progress.
            // Tests skip the review card unless they ask for it (tests/run.sh answers it through clinqy://answer).
            if !agent.isRunning {
                agent.reviewInTests = items.first { $0.name == "review" }?.value == "1"
                agent.saveInTests = items.first { $0.name == "save" }?.value == "1"
            }
            agent.submit(dry ? "dry run: " + task : task, test: test, provider: runProvider, receipt: receipt)
        }
    }

    /// Local control socket (owner-only, peer uid checked): the MCP relay's fast path; the clinqy://control file relay remains the fallback.
    private func startControlSocket() {
        guard let agent = self.agent else { return }
        let ok = ControlSocket.serve(handler: { box in
            UncheckedBox(await agent.control(box.value))
        }, cancel: { session in
            Task { @MainActor in agent.cancelControl(session: session) }
        })
        if !ok { Agent.writeLog("control socket unavailable; MCP falls back to the file relay") }
    }

    /// The authenticated URL names only an app-owned request file; callers cannot choose an output path.
    private func answerControlQuery(_ url: URL) async {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard let id = items.first(where: { $0.name == "id" })?.value, UUID(uuidString: id) != nil else { return }
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Clinqy/cli", isDirectory: true)
        let request = dir.appendingPathComponent(id + ".request.json")
        guard let values = try? request.resourceValues(forKeys: [.isSymbolicLinkKey, .fileSizeKey]),
              values.isSymbolicLink != true, (values.fileSize ?? 0) <= 200_000,
              let data = try? Data(contentsOf: request), let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        // Claim before the first await; duplicate URL delivery cannot execute a second request.
        try? FileManager.default.removeItem(at: request)
        guard let deadline = body["deadline"] as? Double, deadline >= Date().timeIntervalSince1970 else { return }
        let result = await agent.control(body)
        guard let response = try? JSONSerialization.data(withJSONObject: result, options: [.withoutEscapingSlashes]) else { return }
        let file = dir.appendingPathComponent(id + ".response.json")
        do {
            try response.write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch { Agent.writeLog("couldn't deliver control response; inspect task state before retrying input") }
    }

    /// `clinqy://browser?cmd=page|read|url&id=…`: what's in the focused browser tab, for the `clinqy page` command
    /// (read-only). The answer goes to Application Support/Clinqy/cli/<id>.txt, which the command waits for.
    private func answerBrowserQuery(_ url: URL) async {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard let id = items.first(where: { $0.name == "id" })?.value, id.range(of: #"^[A-Za-z0-9-]{1,40}$"#, options: .regularExpression) != nil
        else { return }
        let cmd = items.first { $0.name == "cmd" }?.value ?? "page"
        var out: String
        if !BrowserBridge.shared.isConnected {
            out = "ERROR: the browser extension isn’t connected. Open your browser and use Set Up Clinqy → Add the browser extension."
        } else if let page = await BrowserBridge.shared.snapshot() {
            switch cmd {
            case "url": out = "\(page.title)\n\(page.url)"
            case "read":
                let r = try? await BrowserBridge.shared.perform("read", on: page, timeout: 8)
                out = "\(page.title)\n\(page.url)\n\n\((r?["text"] as? String) ?? page.text)"
            default:
                var lines = ["\(page.title)", page.url]
                if let problem = page.problem { lines.append("(can't read this page: \(problem))") }
                lines += page.elements.map { "w\($0.index) \($0.role): \($0.text)\($0.extra.isEmpty ? "" : " [\($0.extra)]")" }
                if !page.messages.isEmpty { lines.append("Messages: " + page.messages.joined(separator: " · ")) }
                if page.above + page.below > 0 { lines.append("Not shown: \(page.above) fields/buttons above, \(page.below) below") }
                if !page.text.isEmpty { lines.append("Text on screen: " + page.text) }
                out = lines.joined(separator: "\n")
            }
        } else {
            out = "ERROR: no focused browser tab (click into the browser window first)"
        }
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Clinqy/cli", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? out.write(to: dir.appendingPathComponent("\(id).txt"), atomically: true, encoding: .utf8)
    }

    private func updateCursorVisibility() {
        buddy.suppressed = CursorVisibility.suppressPrimary(browserCursor: BrowserBridge.shared.pageCursorVisible,
            backgroundIndicators: BrowserJobs.shared.indicators.count, foregroundRunning: agent.isRunning, inputPanelVisible: agent.inputPanelVisible)
    }

    private func beginNewRequest() {
        let front = NSWorkspace.shared.frontmostApplication
        newRequestTarget = RequestTarget()
        if let front, front.bundleIdentifier != Bundle.main.bundleIdentifier {
            newRequestTarget.app = front
        }
        // A queued request never inherits selection chips that belong to a running task.
        // The visible composer is the only source of optional text and files.
        if !agent.isRunning {
            agent.selectedText = nil
            agent.selectedFiles = []
            agent.copied = nil
            agent.annotation = nil
            agent.continuation = nil
        }
        agent.newTaskMode = true
    }

    private func enqueueNewRequest(_ raw: String) -> Bool {
        var request = raw
        let mode = ExecutionMode.parse(&request)
        let explicit = mode.background
        let background = explicit ?? (Background.always || BrowserTaskRouting.isBrowserTask(request))
        let existingApp = explicit != false && BackgroundRouting.existingApplication(in: request) != nil
        // The composer captures Finder selections and text from the foreground app before its target menu opens.
        // An explicitly selected app uses only the task text and any attachments named in it.
        var target = existingApp ? RequestTarget() : newRequestTarget
        selectionGeneration = UUID()
        if !existingApp, !agent.isRunning {
            target.selection = agent.selectedText
            target.files = agent.selectedFiles
        }
        // A background request that is an app task ("in the background: in TextEdit, …") runs on this agent's
        // native lane, queued behind the current run if needed; only browser tasks become isolated jobs.
        if background, BackgroundRouting.lane(for: request) == .mainAgent {
            if agent.isRunning {
                guard let id = TaskStore.shared.enqueue(request, files: target.files, source: .mac, background: true,
                    foregroundForbidden: mode.foregroundForbidden || existingApp) else { return false }
                target.background = true
                queuedNativeTargets[id] = target
                return true
            }
            agent.targetApp = nil
            agent.selectedFiles = target.files
            agent.selectedText = target.selection
            if existingApp { agent.copied = nil; agent.annotation = nil }
            agent.continuation = nil
            agent.submit(raw, background: true)
            return true
        }
        if background {
            return BrowserJobs.shared.submit(raw, files: target.files,
                browser: BrowserTaskRouting.browser(in: request) ?? newRequestTarget.app.flatMap { Launcher.isBrowser($0) ? $0.cleanName : nil }
                    ?? BrowserJobs.shared.running.compactMap(\.browser).first) != nil
        }
        if agent.isRunning {
            guard let id = TaskStore.shared.enqueue(request, files: target.files, source: .mac, background: false) else { return false }
            queuedNativeTargets[id] = target
            return true
        }
        agent.targetApp = target.app
        agent.selectedFiles = target.files
        agent.selectedText = target.selection
        if existingApp { agent.copied = nil; agent.annotation = nil }
        agent.continuation = nil
        agent.submit(raw, background: false)
        return true
    }

    private func startNextNativeRequest() {
        guard !agent.isRunning, !Recorder.shared.isRecording else { return }
        if !queuedTestRequests.isEmpty {
            let next = queuedTestRequests.removeFirst()
            agent.submit(next.request, test: true, provider: next.provider, background: true, receipt: next.receipt)
            return
        }
        for item in TaskStore.shared.queued where !item.requiresReview && queuedNativeTargets[item.id] != nil {
            guard TaskStore.shared.start(item.id) else { continue }
            guard let target = queuedNativeTargets.removeValue(forKey: item.id) else { continue }
            agent.targetApp = target.app; agent.selectedFiles = target.files; agent.selectedText = target.selection
            agent.copied = nil; agent.annotation = nil; agent.continuation = nil
            agent.submit(item.request, provider: target.provider, background: target.background, taskID: item.id, receipt: target.receipt)
            return
        }
    }

    /// Puts the `clinqy` command on the PATH (~/.local/bin/clinqy → the copy inside the app) when it isn't there yet, so
    /// an app installed from the disk image works from terminals and coding agents too. A repo checkout's link is kept.
    private func linkCommand() {
        let fm = FileManager.default
        let link = fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/clinqy")
        guard let script = Bundle.main.url(forResource: "clinqy", withExtension: nil),
              (try? fm.destinationOfSymbolicLink(atPath: link.path)).map({ fm.fileExists(atPath: $0) }) != true,
              !fm.fileExists(atPath: link.path) || (try? fm.destinationOfSymbolicLink(atPath: link.path)) != nil else { return }
        try? fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: link)
        try? fm.createSymbolicLink(at: link, withDestinationURL: script)
    }

    /// `clinqy://status?id=…`: this app's permissions and whether the browser extension is connected, for `Clinqy
    /// doctor` and the other setup commands (a terminal's own permissions say nothing about Clinqy's). Written to
    /// Application Support/Clinqy/cli/<id>.json.
    private func answerStatus(_ url: URL) {
        guard let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "id" })?.value,
              id.range(of: #"^[A-Za-z0-9-]{1,40}$"#, options: .regularExpression) != nil else { return }
        var perms = Permissions.all.map { ["name": $0.name, "granted": $0.granted(), "purpose": $0.why, "settingsURL": $0.settingsURL] as [String: Any] }
        perms.append(["name": "Microphone", "granted": AVCaptureDevice.authorizationStatus(for: .audio) == .authorized])
        perms.append(["name": "Speech Recognition", "granted": SFSpeechRecognizer.authorizationStatus() == .authorized])
        var status: [String: Any] = [
            "permissions": perms,
            "appVersion": Updater.current,
            "nativeBackgroundEnabled": NativeBackgroundCapability.enabled,
            "nativeBackgroundInputAvailable": SkyLight.isAvailable,
            "recoveryTasks": TaskStore.shared.recovery.count,
            "taskStorageError": TaskStore.shared.storageError ?? "",
            "extensionStatuses": BrowserBridge.shared.extensionStatuses.map { [
                "browser": $0.browser, "version": $0.version, "expectedVersion": $0.expectedVersion,
                "build": $0.build ?? "Unknown", "expectedBuild": $0.expectedBuild, "compatible": $0.compatible,
                "capabilities": $0.capabilities, "profileIdentity": $0.profileIdentity ?? ""
            ] as [String: Any] },
            "extension": BrowserBridge.shared.isConnected,
            "backgroundBrowser": Background.browserName,
            "backgroundUsesExtension": Background.extensionPreferred,
            "backgroundBrowserConnected": NSWorkspace.shared.runningApplications.contains {
                $0.cleanName == Background.browserName && BrowserBridge.shared.isConnected($0)
            },
            "extensionFolder": extensionInstaller?.extensionFolder.path
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Clinqy/extension").path,
            "provider": Provider.current.rawValue,
            "foregroundRunning": agent.isRunning,
            "backgroundLimit": BrowserJobs.shared.limit,
            "backgroundIndicators": BrowserJobs.shared.indicators.count,
            "primaryCursorSuppressed": buddy.suppressed,
            "browserCursorActive": BrowserBridge.shared.pageCursorVisible,
            "composingNewTask": agent.newTaskMode && panel.isVisible,
            "inputPanelVisible": agent.inputPanelVisible,
            "browserConnections": BrowserBridge.shared.connectedBrowserNames,
            "backgroundJobs": BrowserJobs.shared.jobs.filter { !$0.finished }.map { ["id": $0.id.uuidString, "started": $0.started, "coordinating": $0.coordinating, "phase": String(describing: $0.agent?.phase ?? .idle)] as [String: Any] },
        ]
        if let issue = extensionInstaller?.extensionIssue { status["extensionInstall"] = issue }
        else if extensionInstaller?.autoLoad == .gaveUp { status["extensionInstall"] = "the run ended before the extension connected" }
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Clinqy/cli", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: status) { try? data.write(to: dir.appendingPathComponent("\(id).json")) }
    }

    /// `clinqy://permissions`: macOS asks for each missing permission, and System Settings opens at the first one.
    private func askForPermissions() {
        Permissions.requestMissing()
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined { AVCaptureDevice.requestAccess(for: .audio) { _ in } }
        if SFSpeechRecognizer.authorizationStatus() == .notDetermined { SFSpeechRecognizer.requestAuthorization { _ in } }
        if let first = Permissions.all.first(where: { !$0.granted() }), let url = URL(string: first.settingsURL) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { NSWorkspace.shared.open(url) }
        }
    }

    /// `clinqy://extension-install?browser=…`: Clinqy loads its own extension, as "Let Clinqy do it" does in setup.
    private var extensionInstaller: OnboardingModel?

    private func installExtension(browser: String?) {
        let model = OnboardingModel()
        model.run = { [weak self] task in self?.agent.submit(task, test: true) }
        model.isRunning = { [weak self] in self?.agent.isRunning ?? false }
        if let b = browser?.lowercased(), let match = model.browsers.first(where: { $0.name.lowercased().contains(b) || $0.id.lowercased().contains(b) }) {
            model.browserID = match.id
        } else if let def = NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://example.com")!),
                  let id = Bundle(url: def)?.bundleIdentifier, model.browsers.contains(where: { $0.id == id }) {
            model.browserID = id   // the default browser, when it can load extensions
        }
        extensionInstaller = model
        model.letClinqyLoadExtension()
    }

    private let terminateSignal = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)

    /// While a task runs the menu-bar icon becomes a stop button (one click stops everything).
    /// A background run gets a small menu instead (watch it or stop it): clicking the icon is how the user looks in on it.
    private var menu: NSMenu?
    private var runMenu: NSMenu?

    private func installCompanion(_ menu: NSMenu) {
        // Keep the old status item as a separate emergency stop target.
        statusItem.menu = nil
        statusItem.isVisible = false
        let center = CompanionCenter()
        companion = center
        center.stop = { [weak self] id in self?.stopTask(id) }
        center.navigate = { [weak self] destination in
            guard let self, !Safety.screenLocked else { return }
            switch destination {
            case .chats: self.showWorkspace()
            case .live: self.showLive()
            case .tasks: self.showTasks()
            case .dashboard: self.showDashboard()
            case .provider: self.sharedWindow().presentDashboard(.provider)
            case .projects: self.showProject()
            case .permissions: self.checkPermissions()
            case .telegram: self.showTelegram()
            }
        }
        center.handoff = { [weak self] text, act, sendNow in
            guard let self, !Safety.screenLocked else { return false }
            let model = self.workspace.model
            // Never inherit a previously selected chat's instructions, files or pending question.
            guard model.create(name: "New chat", instructions: "", memory: "",
                               mode: act ? .act : .ask, starter: text) else { return false }
            // From this point the workspace owns the persisted draft, even on a routing failure.
            self.workspace.show()
            if sendNow { model.send() }
            return true
        }
        center.install(agent: agent, menu: menu)
    }

    @objc func showProject() {
        guard !Safety.screenLocked else { return }
        ProjectWalkthrough.shared.open()
    }

    @objc func showCompanion() { companion?.toggle() }
    var hasCompanion: Bool { companion != nil }

    private func setStatusIcon(running: Bool, background: Bool = false) {
        if let companion {
            companion.captureChanged(Recorder.shared.isRecording)
            statusItem.isVisible = running && !background
            if !statusItem.isVisible { return }
            companion.close()
        }
        guard let button = statusItem.button else { return }
        // A background run: blue, as the corner badge, and saying so (it's working out of sight).
        button.toolTip = running ? (background ? "Clinqy is working in the background" : "Click to stop Clinqy") : nil
        if running && background {
            button.image = NSImage(systemSymbolName: "cursorarrow.rays", accessibilityDescription: "Clinqy (working in the background)")
            button.contentTintColor = .systemBlue
            button.action = nil
            if runMenu == nil {
                let m = NSMenu()
                m.delegate = self
                runMenu = m
            }
            statusItem.menu = runMenu
        } else if running {
            button.image = NSImage(systemSymbolName: "stop.circle.fill", accessibilityDescription: "Stop Clinqy")
            button.contentTintColor = .systemRed
            statusItem.menu = nil
            button.target = self
            button.action = #selector(stopFromMenuBar)
        } else {
            button.image = NSImage(systemSymbolName: "cursorarrow.rays", accessibilityDescription: "Clinqy")
            button.contentTintColor = nil
            button.action = nil
            statusItem.menu = menu
        }
    }

    func stopTask(_ id: UUID) {
        guard let item = TaskStore.shared.record(id), !item.state.terminal else { return }
        if item.scheduledReply != nil, let owner = item.workspaceID,
           WorkspaceModel.shared.thread(owner)?.activeTask == id {
            WorkspaceModel.shared.stop(owner)
            return
        }
        if agent.isRunning, agent.taskRecordID == id { agent.cancel() }
        else { BrowserJobs.shared.cancel(id) }
    }

    @objc private func stopFromMenuBar() {
        if Recorder.shared.isRecording { stopWatching() } else { agent.cancel() }
    }

    // MARK: - Watch & learn

    private func startWatching() {
        LiveCompanion.shared.close()
        panel.orderOut(nil)
        // Give the user their app back, then watch.
        if let target = agent.targetApp { target.activate() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self else { return }
            Recorder.shared.start()
            self.setStatusIcon(running: true)
            self.island.show()
            self.buddy.bubble("watching…", for: 2)
        }
    }

    private func stopWatching() {
        let recording = Recorder.shared.stop()
        setStatusIcon(running: false)
        island.hide()
        panel.showCentered()
        Task { await Skills.shared.learn(from: recording) }
    }

    // MARK: - Circle to point

    /// Hides the bar, lets the user draw a loop around something, then brings the bar back with it attached.
    /// While a task runs, the circle goes in as added context instead.
    @objc func startCircling() {
        rememberTarget()
        panel.orderOut(nil)
        overlay.begin { [weak self] circled in
            guard let self else { return }
            self.agent.targetApp?.activate()
            guard let circled else { if !self.agent.isRunning { self.panel.showCentered() }; return }
            if self.agent.isRunning {
                let r = circled.rect
                self.agent.addContext("I circled this area of the screen: x \(Int(r.minX))–\(Int(r.maxX)), y \(Int(r.minY))–\(Int(r.maxY)) (screen points).")
            } else {
                self.agent.annotation = circled
                self.panel.showCentered()
            }
        }
    }

    // MARK: - QA and schedules

    /// clinqy://qa?path=<test file>|text=<inline test>&out=<report.json>[&relearn=1][&model=…][&name=…]
    private func startQA(_ url: URL) {
        let q = Dictionary((URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") },
                           uniquingKeysWith: { a, _ in a })
        var qaProvider: Provider? = nil
        if q["agy"] == "1" { qaProvider = .agyCLI }
        else if q["claude"] == "1" { qaProvider = .claudeCLI }
        let out = URL(fileURLWithPath: q["out"] ?? NSTemporaryDirectory() + "clinqy-qa.json")
        var name = q["name"] ?? "Inline test"
        var test = q["text"] ?? ""
        var compiled: URL
        if let path = q["path"], !path.isEmpty {
            let file = URL(fileURLWithPath: path)
            let content = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            // A "# Title" line names the test; everything else is the steps.
            let lines = content.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            if let title = lines.first(where: { $0.hasPrefix("# ") }) { name = String(title.dropFirst(2)) }
            else { name = file.deletingPathExtension().lastPathComponent }
            test = lines.filter { !$0.hasPrefix("# ") }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            // Compiled scripts live next to the tests, in .clinqy/, so they can be committed with them.
            compiled = file.deletingLastPathComponent().appendingPathComponent(".clinqy")
                .appendingPathComponent(file.deletingPathExtension().lastPathComponent + ".json")
        } else {
            let key = SHA256.hash(data: Data(test.utf8)).prefix(10).map { String(format: "%02x", $0) }.joined()
            compiled = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Clinqy/qa/\(key).json")
        }
        guard !test.isEmpty else {
            Agent.writeReport(QAReport(name: name, passed: false, mode: "none", durationMs: 0, steps: [], checks: [],
                                       message: "empty test"), to: out)
            return
        }
        rememberTarget()
        agent.runQA(name: name, test: test, compiled: compiled, relearn: q["relearn"] == "1",
                    model: q["model"].flatMap { $0.isEmpty ? nil : $0 }, provider: qaProvider, report: out)
    }

    /// Durable dispatch happens before schedule acknowledgement. Every unattended run uses isolated
    /// background tools and starts without the foreground application's selection, clipboard or history.
    private var scheduler: Timer?
    private var lastScheduleIssue: String?

    private func startScheduler() {
        scheduler = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.dispatchSchedules() }
        }
    }

    private func dispatchSchedules(now: Date = Date()) {
        guard !Recorder.shared.isRecording else { return }
        let store = TaskStore.shared
        let desktopAvailable = !agent.isRunning && agent.question == nil && store.active == nil
        let textAvailable = workspaceRuntime.hasTextCapacity
        func available(_ owner: UUID?, _ reply: ScheduledReply?) -> Bool {
            guard reply == nil ? desktopAvailable : textAvailable else { return false }
            guard let owner else { return reply == nil }
            guard let thread = WorkspaceModel.shared.thread(owner) else { return false }
            return !thread.archived && !thread.busy
        }
        // A crash requires review, but a task queued by this process can still be started after a
        // previous handoff/acknowledgement failure. Never create a second occurrence to recover it.
        if let queued = store.queued.first(where: {
            self.isScheduledTask($0) && !$0.requiresReview && available($0.workspaceID, $0.scheduledReply)
        }) {
            startScheduledTask(queued.id)
            return
        }
        if let dispatch = Scheduler.dispatchDue(now: now, eligible: { available($0.workspaceID, $0.reply) }, enqueue: { item, key in
            store.enqueue(item.request, source: .mac, background: true, idempotencyKey: key,
                          workspaceID: item.workspaceID, scheduledReply: item.reply, includeChatHistory: item.includeChatHistory)
        }) {
            Agent.writeLog("scheduled request queued: \(dispatch.item.id) (\(dispatch.item.rule.label))")
            startScheduledTask(dispatch.taskID)
            reportScheduleIssue()
            return
        }
        reportScheduleIssue()
        guard desktopAvailable else { return }
        // Workflow occurrences use the same durable outbox/deduplication rule. Existing workflow schedules
        // retain minute-only eligibility; already queued task records survive acknowledgement failures.
        for var workflow in Workflows.shared.all {
            guard let time = workflow.schedule,
                  let occurrence = Scheduler.dailyOccurrence(time: time, now: now, lastRun: workflow.lastScheduledRun, catchUp: false) else { continue }
            let key = "workflow:" + workflow.id.uuidString.lowercased() + ":" + String(Int64(occurrence.timeIntervalSince1970))
            guard let id = store.enqueue("Workflow: " + workflow.name, source: .mac, background: true, idempotencyKey: key) else {
                reportScheduleIssue(store.storageError ?? "Scheduled workflow couldn't be saved; it remains due.")
                return
            }
            workflow.lastScheduledRun = now
            if !Workflows.shared.update(workflow) { reportScheduleIssue(Workflows.shared.storageError) }
            startScheduledTask(id)
            return
        }
    }

    // MARK: - Remote copilot (every run visible, pausable and answerable from the phone)

    private func configureRunSupervisor() {
        let supervisor = RunSupervisor.shared
        supervisor.questionTimeout = QuestionPolicy.timeout(config: Config.value("QUESTION_TIMEOUT_MINUTES"))
        supervisor.onChange = { [weak self] id in
            guard let self, id == self.agent.taskRecordID, self.agent.isRunning, self.agent.runBackground else { return }
            switch supervisor.state(id) {
            case .paused: WorkingBadge.shared.update(status: "Paused — resume from Telegram or Tasks", waiting: true)
            case .takenOver: WorkingBadge.shared.update(status: "You have control — hand back when done", waiting: true)
            case .running where supervisor.pendingQuestion(id) == nil && self.agent.question == nil: WorkingBadge.shared.update(status: "Continuing")
            default: break
            }
        }
        supervisor.onReveal = { [weak self] id in
            guard let self else { return }
            if let job = BrowserJobs.shared.jobs.first(where: { $0.id == id && !$0.finished }) { BrowserJobs.shared.reveal(job) }
            else if id == self.agent.taskRecordID { Task { await self.agent.revealTelegramTarget() } }
        }
    }

    /// The main agent started (or auto-continued) a run: register it and mirror it to Telegram when paired.
    private func superviseMainRun() {
        guard !agent.isTest, let id = agent.taskRecordID, let item = TaskStore.shared.record(id) else { return }
        let source: RunSource = item.source == .telegram ? .telegram : isScheduledTask(item) ? .scheduled : agent.runReceiptID != nil ? .mcp : .mac
        RunSupervisor.shared.register(run: id, source: source, title: item.request, background: agent.runBackground)
        if source != .telegram { Telegram.shared.mirror(agent, taskID: id, source: source) }
    }

    /// The main agent is waiting on the user: give the question a timeout with a safe default, and send it to the
    /// phone for mirrored runs (Telegram-owned runs are asked by the agent; Telegram ignores the repeat).
    private func superviseMainQuestion() {
        guard let question = agent.question, let id = agent.taskRecordID, RunSupervisor.shared.entry(id) != nil else { return }
        let publicQuestion = question.localOnly ? "Review the connection request in Clinqy" : question.text
        RunSupervisor.shared.question(run: id, text: publicQuestion, options: question.localOnly ? [] : question.options,
                                      sensitive: question.sensitive || question.localOnly) { [weak self] fallback in
            guard let self, self.agent.taskRecordID == id, self.agent.question == question else { return }
            Agent.writeLog("question timed out; using the safe default: " + (fallback.map { String($0.prefix(60)) } ?? "(no answer)"))
            // Marked as a timeout default even when it is a plain option ("No"): never filled in, remembered or read as a yes.
            self.agent.answer(AskApproval.timeoutReply(fallback))
        }
        if !question.localOnly {
            Telegram.shared.ask(question.text, options: question.options, sensitive: question.sensitive, requiresReply: question.requiresTelegramReply, from: agent)
        }
    }

    private func isScheduledTask(_ item: TaskStore.Record) -> Bool {
        item.isScheduled
    }

    private func startScheduledTask(_ id: UUID, reviewed: Bool = false) {
        let store = TaskStore.shared
        guard let item = store.record(id), item.state == .queued, !item.requiresReview || reviewed else { return }
        if item.workspaceID != nil {
            workspaceRuntime.start(item, reviewed: reviewed)
            return
        }
        var workflow: Workflow?
        if let key = item.dispatchKey, key.hasPrefix("workflow:") {
            let parts = key.split(separator: ":")
            workflow = parts.count > 1 ? Workflows.shared.all.first { $0.id.uuidString.lowercased() == parts[1] } : nil
            guard workflow != nil else {
                store.update(id, state: .failed, stage: "The scheduled workflow no longer exists. Create a new task.")
                return
            }
        }
        guard store.start(id, explicitlyReviewed: reviewed) else { return }
        agent.targetApp = nil
        agent.selectedText = nil
        agent.selectedFiles = []
        agent.copied = nil
        agent.annotation = nil
        agent.continuation = nil
        if let workflow { agent.runWorkflow(workflow, background: true, taskID: id) }
        else { agent.submit(item.request, background: true, taskID: id, unattended: true) }
    }

    private func reportScheduleIssue(_ issue: String? = nil) {
        let current = issue ?? Scheduler.storageError ?? Workflows.shared.storageError ?? Scheduler.lastNotice
        if let current, current != lastScheduleIssue { Agent.writeLog(current) }
        lastScheduleIssue = current
    }

    // MARK: - Hotkey

    private func hotKeyDown() {
        // While watching, ⌃⌥ stops the recording and learns from it.
        if Recorder.shared.isRecording { stopWatching(); return }
        if voice.isFollowUp { voice.abort() }
        guard !dictating, !voice.isTranscribing else { return }
        // Summon always starts a separate request; existing work keeps its own controller and queue slot.
        guard pressedAt == nil else { return }   // key repeat
        pressedAt = Date()
        // A dedicated push-to-talk shortcut is configured: the summon chord is tap-only.
        if Config.value("TALK_HOTKEY") != nil { return }
        holdTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.pressedAt != nil else { return }
                self.holdToTalk = true
                self.beginNewRequest()
                self.rememberTarget()
                self.panel.orderOut(nil)
                self.startListening(autoStop: false)
                self.island.show()
            }
        }
    }

    /// ⌃⌥ turned out to be part of another shortcut (⌃⌥ + some key): undo anything it started.
    private func hotKeyAbandoned() {
        holdTimer?.invalidate()
        if holdToTalk {
            voice.cancel()
            island.hide()
            buddy.mood = agent.isRunning ? .acting : .idle
        }
        pressedAt = nil
        holdToTalk = false
    }

    private func hotKeyUp() {
        holdTimer?.invalidate()
        defer { pressedAt = nil; holdToTalk = false }
        guard pressedAt != nil else { return }
        if holdToTalk {
            voice.stop()
            if voice.transcript.isEmpty { island.hide(); buddy.mood = .idle }
        } else {
            togglePanel()
        }
    }

    private func configureHotKeys() {
        let summon = Config.value("HOTKEY") ?? "ctrl+alt"
        hotKey = HotKey(spec: summon, onPress: { [weak self] in self?.hotKeyDown() },
                        onRelease: { [weak self] in self?.hotKeyUp() },
                        onOtherKey: { [weak self] in self?.hotKeyAbandoned() })
        talkHotKey = Config.value("TALK_HOTKEY").flatMap { spec in
            PushToTalkHotKey(spec: spec, onPress: { [weak self] in self?.dedicatedTalkDown() },
                             onRelease: { [weak self] in self?.dedicatedTalkUp() })
        }
        let dictate = Config.value("DICTATE_HOTKEY") ?? "fn+ctrl"
        dictateHotKey = dictate.lowercased() == "off" ? nil
            : HotKey(spec: dictate, onPress: { [weak self] in self?.dictateDown() },
                     onRelease: { [weak self] in self?.dictateUp() },
                     onOtherKey: { [weak self] in self?.dictateAbandoned() })
        openMenuItem?.title = "Open Clinqy  (\(menuShortcutLabel(summon)))"
        let talkLabel = talkHotKey == nil ? menuShortcutLabel(summon) + " · hold" : menuShortcutLabel(Config.value("TALK_HOTKEY") ?? "")
        talkMenuItem?.title = "Voice Command  (hold \(talkLabel))"
    }

    private func menuShortcutLabel(_ value: String) -> String {
        value.lowercased().replacingOccurrences(of: "control", with: "⌃")
            .replacingOccurrences(of: "ctrl", with: "⌃")
            .replacingOccurrences(of: "option", with: "⌥")
            .replacingOccurrences(of: "alt", with: "⌥")
            .replacingOccurrences(of: "shift", with: "⇧")
            .replacingOccurrences(of: "command", with: "⌘")
            .replacingOccurrences(of: "cmd", with: "⌘")
            .replacingOccurrences(of: "space", with: "Space")
            .replacingOccurrences(of: "+", with: "")
    }

    private func setHotKeysEnabled(_ enabled: Bool) {
        if !enabled {
            holdTimer?.invalidate()
            if holdToTalk {
                voice.cancel()
                island.hide()
                buddy.mood = agent.isRunning ? .acting : .idle
            }
            pressedAt = nil
            holdToTalk = false
        }
        hotKey?.enabled = enabled
        talkHotKey?.enabled = enabled
        dictateHotKey?.enabled = enabled
    }

    // MARK: - Dictation

    private func dictateDown() {
        if dictating {   // tapped on earlier: this press ends it
            dictateStarted = nil
            endDictation()
            return
        }
        guard !holdToTalk, !voice.busy else { return }
        if let window = DictationReview.shared.window, window.isVisible {
            window.makeKeyAndOrderFront(nil)
            buddy.bubble("Copy or dismiss your last dictation first.", for: 3)
            return
        }
        dictating = true
        dictateStarted = Date()
        dictationTarget = UserDefaults.standard.bool(forKey: "reviewDictation") ? nil : DictationTarget.capture()
        island.show()
        startListening(autoStop: false)
    }

    /// Held: done speaking. A quick tap: keep listening hands-free until the next press.
    private func dictateUp() {
        guard dictating, let started = dictateStarted else { return }
        dictateStarted = nil
        if Date().timeIntervalSince(started) < 0.35 { return }
        endDictation()
    }

    /// Keep this recording in dictation mode until finalization, even when recognition is slow.
    /// Voice calls onGaveUp when it has no words, including permission failures and cancellation.
    private func endDictation() {
        voice.stop()
    }

    /// fn+⌃ was part of another shortcut (fn+⌃+arrow…): drop the dictation.
    private func dictateAbandoned() {
        guard dictating, dictateStarted != nil else { return }
        dictating = false
        dictateStarted = nil
        dictationTarget = nil
        voice.cancel()
        island.hide()
        buddy.mood = agent.isRunning ? .acting : .idle
    }

    private func typeDictation(_ text: String) {
        let target = dictationTarget
        dictationTarget = nil
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty, !Safety.screenLocked else { return }
        if UserDefaults.standard.bool(forKey: "reviewDictation") {
            DictationReview.shared.present(words, reason: "Review your dictation. Nothing has been inserted.")
        } else if let target {
            if let reason = target.insert(words) { DictationReview.shared.present(words, reason: reason) }
            else { buddy.bubble("Dictation inserted", for: 1.5) }
        } else {
            DictationReview.shared.present(words, reason: "I couldn’t verify an editable field. Nothing was inserted.")
        }
    }

    private func dedicatedTalkDown() {
        if voice.isFollowUp { voice.abort() }
        guard pressedAt == nil, !dictating, !voice.isTranscribing else { return }
        pressedAt = Date()
        beginNewRequest()
        holdToTalk = true
        rememberTarget()
        panel.orderOut(nil)
        startListening(autoStop: false)
        island.show()
    }

    private func dedicatedTalkUp() {
        guard holdToTalk else { return }
        voice.stop()
        if voice.transcript.isEmpty { island.hide(); buddy.mood = .idle }
        pressedAt = nil
        holdToTalk = false
    }

    private func startListening(autoStop: Bool) {
        voice.cancelDraft()
        guard !voice.busy else { return }
        ReplySpeaker.shared.stop()
        buddy.mood = .listening
        voice.start(autoStop: autoStop)
    }

    /// After a spoken task, keep listening a few seconds for a follow-up that builds on it ("now email that to
    /// Rahul"), without pressing ⌃⌥ again. Silence closes the mic. FOLLOW_UP=off turns it off.
    private func listenForFollowUp(to entry: History.Entry, task: UUID) {
        let speaker = ReplySpeaker.shared
        guard speaker.followUp, speaker.source == nil else { return }
        let generation = speaker.generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self, !self.agent.isRunning, self.agent.question == nil, !self.voice.isListening,
                  !Recorder.shared.isRecording, !self.panel.isVisible, !self.voice.busy,
                  !Safety.screenLocked, !Safety.micInUse, self.agent.taskRecordID == task,
                  speaker.followUp, speaker.generation == generation, speaker.source == nil,
                  History.shared.entries.contains(where: { $0.id == entry.id }) else { return }
            self.agent.continuation = entry
            self.followUpOpen = true
            self.island.show()
            self.buddy.mood = .listening
            self.voice.start(autoStop: true, giveUpAfter: 5)
        }
    }

    private func rememberTarget() {
        editTarget = nil
        selectionGeneration = UUID()
        guard agent.question == nil, !agent.isRunning else { return }   // answering or steering, not starting anew
        let front = NSWorkspace.shared.frontmostApplication
        guard let front, front.bundleIdentifier != Bundle.main.bundleIdentifier else { return }
        agent.targetApp = front
        agent.selectedText = nil
        agent.selectedFiles = []
        agent.copied = nil
        guard AXEngine.allowsSelectionCapture(in: front) else { return }
        let generation = selectionGeneration
        // Files selected in Finder ride along instead of text ("compress this", "merge these").
        let files = front.bundleIdentifier == "com.apple.finder" ? AXEngine.copiedFiles(of: front) : []
        guard generation == selectionGeneration, !Safety.screenLocked, !agent.isRunning else { return }
        agent.selectedFiles = files
        guard agent.selectedFiles.isEmpty else { agent.selectedText = nil; return }
        // Whatever the user had highlighted goes along with their request.
        agent.selectedText = AXEngine.selectedText(of: front)
        if agent.selectedText == nil, !Launcher.isBrowser(front) {
            let selection = AXEngine.copiedSelection(of: front)
            guard generation == selectionGeneration, !Safety.screenLocked, !agent.isRunning else { return }
            agent.selectedText = selection
        }
        // Nothing highlighted: something they copied a moment ago may be what "this" means.
        if agent.selectedText == nil, let c = Clipboard.recent() {
            agent.copied = .init(text: c.text, files: c.files, age: c.age)
        }
        if agent.selectedText == nil, Launcher.isBrowser(front), BrowserBridge.shared.isConnected {
            Task { [weak self] in
                guard let text = await BrowserBridge.shared.selection(in: front), let self,
                      generation == self.selectionGeneration, !Safety.screenLocked, Safety.secureInputBlock() == nil,
                      self.agent.targetApp?.processIdentifier == front.processIdentifier, !self.agent.isRunning, self.agent.selectedText == nil,
                      self.agent.selectedFiles.isEmpty else { return }
                self.agent.selectedText = text
                self.agent.copied = nil
            }
        }
    }

    // MARK: - Menu actions

    /// Clicking anywhere outside the command bar puts it away, like Spotlight. Not while it's asking a question
    /// or listening (the answer is still needed). Clicks on Clinqy's own windows never reach a global monitor.
    private func dismissOnOutsideClick() {
        NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.panel.isVisible, self.agent.question == nil, ReviewCenter.shared.pending == nil,
                      !self.voice.isListening, !self.panel.frame.contains(NSEvent.mouseLocation) else { return }
                self.panel.orderOut(nil)
            }
        }
    }

    /// A menu-bar app has no main menu, and without an Edit menu ⌘V/⌘C/⌘X/⌘A/⌘Z never reach text fields.
    /// This one is never shown; it only carries the shortcuts.
    private func installEditMenu() {
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        editItem.submenu = edit
        let main = NSMenu()
        main.addItem(NSMenuItem(title: "Clinqy", action: nil, keyEquivalent: ""))
        let file = NSMenu(title: "File")
        file.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        file.addItem(withTitle: "Settings…", action: #selector(showSettings), keyEquivalent: ",").target = self
        let fileItem = NSMenuItem(title: file.title, action: nil, keyEquivalent: "")
        fileItem.submenu = file
        main.addItem(fileItem)
        main.addItem(editItem)
        NSApp.mainMenu = main
    }

    /// Starts with the Mac by default (installed copy only), unless the user switched it off in the menu.
    private func enableOpenAtLogin() {
        guard !Self.localPreview, Bundle.main.bundlePath.hasPrefix("/Applications/"),
              !UserDefaults.standard.bool(forKey: "openAtLoginOff"),
              SMAppService.mainApp.status != .enabled else { return }
        try? SMAppService.mainApp.register()
    }

    @objc func toggleOpenAtLogin(_ item: NSMenuItem) {
        let on = SMAppService.mainApp.status == .enabled
        do {
            if on { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() }
            UserDefaults.standard.set(on, forKey: "openAtLoginOff")
        } catch {
            NSLog("Clinqy: open at login: \(error)")
        }
        item.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    private func discardQuickEdit() {
        selectionGeneration = UUID()
        editTarget = nil
        quickEditor?.close()
        quickEditor = nil
    }

    func openQuickEdit(_ selected: String) {
        guard !Safety.screenLocked, !agent.isRunning, !voice.busy, agent.question == nil,
              ReviewCenter.shared.pending == nil, panel.isVisible,
              agent.selectedText?.utf8.elementsEqual(selected.utf8) == true else { return }
        let name = agent.targetApp?.localizedName ?? "Selection"
        let target = agent.dryRun ? nil : editTarget
        editTarget = nil
        selectionGeneration = UUID()
        agent.selectedText = nil
        agent.newTaskMode = false
        panel.orderOut(nil)
        if let editor = quickEditor, editor.window?.isVisible == true {
            editor.window?.makeKeyAndOrderFront(nil)
            return
        }
        let editor = QuickEditController()
        quickEditor = editor
        editor.present(selected, source: name, target: target)
    }

    @objc func togglePanel() {
        if panel.isVisible && agent.newTaskMode { panel.orderOut(nil); return }
        beginNewRequest()
        rememberTarget()
        if let selected = agent.selectedText, !agent.isRunning, let target = DictationTarget.capture(),
           target.matchesSelection(selected, app: agent.targetApp) { editTarget = target }
        island.hide()
        panel.showCentered()
    }

    @objc func toggleMic() {
        if voice.isListening || voice.starting { voice.stop(); return }
        rememberTarget()
        if !panel.isVisible { panel.showCentered() }
        startListening(autoStop: true)
    }

    @objc func showApplications() { agent.showApplications() }

    @objc func openProfile() { Profile.open() }

    @objc private func showLive() { workspace.open(.live) }
    @objc private func showConversation() { workspace.open(.talk) }
    @objc private func findInClinqy() { workspace.showSearch() }
    @objc private func showToday() { workspace.showToday() }
    @objc func showWorkspace() { workspace.show() }
    @objc private func pauseRemoteAccess() {
        Telegram.shared.setAccess(.paused)
        buddy.bubble("Telegram paused. Resume in Telegram settings.", for: 4)
    }

    @objc private func showTelegram() { workspace.showTelegram() }
    @objc private func readScreen() { workspace.open(.snip) }
    @objc private func showGuide() { GuideController.shared.show() }
    @objc private func showVoice() { workspace.showVoice() }
    @objc private func showConnections() { workspace.showConnections() }
    @objc private func choosePlayback(_ item: NSMenuItem) {
        guard let value = item.representedObject as? String,
              let preference = PlaybackMode.Preference(rawValue: value) else { return }
        setPlaybackPreference(preference)
    }

    func setPlaybackPreference(_ preference: PlaybackMode.Preference) {
        playbackMonitor.select(preference)
        updatePlaybackMenu()
    }

    private func updatePlaybackMenu() {
        let preference = playbackMonitor.preference
        playbackItem?.title = "Playback Mode · " + (preference == .automatic
            ? (PlaybackMode.enabled ? "Auto On" : "Auto Idle") : preference.title)
        for item in playbackItem?.submenu?.items ?? [] {
            item.state = (item.representedObject as? String) == preference.rawValue ? .on : .off
        }
    }

    private func applyPlaybackMode() {
        let enabled = PlaybackMode.enabled
        updatePlaybackMenu()
        workspace.setNotchEnabled(notchEnabled)
        companion?.placeBubble()
        if enabled {
            let live = LiveCompanion.shared
            if !live.sharing.isEmpty { live.stop() }
            ScreenTextController.shared.close()
            AgentScreenView.shared.closePreview()
            overlay.cancel()
            island?.hide()
            WorkingBadge.shared.hide()
        }
    }

    @objc private func toggleChatNotch(_ item: NSMenuItem) {
        let enabled = UserDefaults.standard.bool(forKey: "hideChatNotch")
        UserDefaults.standard.set(!enabled, forKey: "hideChatNotch")
        item.state = enabled ? .on : .off
        workspace.setNotchEnabled(notchEnabled)
    }

    @objc func showTasks() { TasksPanel.shared.show() }

    @objc func workerLogin() {
        guard !agent.isRunning else { buddy.bubble("Finish or stop the current task before signing in to Worker Chrome", for: 5); return }
        Task {
            do { try await ChromeWorker.shared.openLogin() }
            catch { buddy.bubble(error.localizedDescription, for: 8) }
        }
    }
    @objc func finishWorkerLogin() {
        guard !agent.isRunning else { return }
        Task { await ChromeWorker.shared.finishLogin() }
    }

    @objc func showStats() {
        agent.result = StatsCard.card
        agent.onResult()
    }

    // MARK: - Schedules menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu.items.first?.action == #selector(setVoiceLanguage(_:)) {
            for entry in menu.items { entry.state = (entry.representedObject as? String) == SpeechModel.language ? .on : .off }
            return
        }
        menu.removeAllItems()
        if menu === runMenu { return fillRunMenu(menu) }
        let items = Scheduler.all
        if let issue = Scheduler.storageError ?? Workflows.shared.storageError ?? Scheduler.lastNotice {
            let error = menu.addItem(withTitle: issue, action: nil, keyEquivalent: "")
            error.isEnabled = false
            menu.addItem(.separator())
        }
        let behavior = menu.addItem(withTitle: "Runs locally while Clinqy is open; missed runs follow each schedule's policy.", action: nil, keyEquivalent: "")
        behavior.isEnabled = false
        if items.isEmpty {
            let none = menu.addItem(withTitle: "Nothing scheduled", action: nil, keyEquivalent: "")
            none.isEnabled = false
        }
        for item in items {
            let owner = item.workspaceID.flatMap { WorkspaceModel.shared.thread($0)?.name }.map { $0 + " · " } ?? ""
            let title = owner + "\(item.request.prefix(50))\(item.request.count > 50 ? "…" : "")  ·  \(Scheduler.describe(item))"
            let row = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let sub = NSMenu()
            sub.addItem(withTitle: item.policy.label, action: nil, keyEquivalent: "").isEnabled = false
            let run = sub.addItem(withTitle: item.hasNearbyOccurrence(at: Date()) ? "Run Extra Copy Now…" : "Run Now",
                                  action: #selector(runScheduleNow(_:)), keyEquivalent: "")
            run.isEnabled = !item.isPaused
            run.representedObject = item.id
            run.target = self
            let remove = sub.addItem(withTitle: "Remove", action: #selector(removeSchedule(_:)), keyEquivalent: "")
            remove.representedObject = item.id
            remove.target = self
            row.submenu = sub
            menu.addItem(row)
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Manage Schedules…", action: #selector(manageSchedules), keyEquivalent: "").target = self
        let add = menu.addItem(withTitle: "New Schedule…", action: #selector(newSchedule), keyEquivalent: "")
        add.target = self
    }

    /// The background run's menu: what it's on now, watch it, stop it.
    private func fillRunMenu(_ menu: NSMenu) {
        let now = agent.question.map { $0.localOnly || $0.sensitive ? "Review a private question in Clinqy" : "Asks: " + $0.text } ?? agent.steps.last?.text ?? "Working…"
        let status = menu.addItem(withTitle: String(now.prefix(60)) + (now.count > 60 ? "…" : ""), action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(.separator())
        menu.addItem(withTitle: "Show Background Work", action: #selector(showBackgroundWork), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Chats & Agents…", action: #selector(showWorkspace), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Tasks & Recovery…", action: #selector(showTasks), keyEquivalent: "").target = self
        menu.addItem(.separator())
        if Telegram.shared.configured, Telegram.shared.access != .paused {
            menu.addItem(withTitle: "Pause Telegram", action: #selector(pauseRemoteAccess), keyEquivalent: "").target = self
        }
        menu.addItem(withTitle: "Stop", action: #selector(stopFromMenuBar), keyEquivalent: "").target = self
    }

    @objc func removeSchedule(_ item: NSMenuItem) {
        guard let id = item.representedObject as? UUID else { return }
        if !Scheduler.remove(id) { reportScheduleIssue() }
    }

    @objc func runScheduleNow(_ item: NSMenuItem) {
        guard let id = item.representedObject as? UUID, !Safety.screenLocked,
              let snapshot = Scheduler.all.first(where: { $0.id == id }) else { return }
        if snapshot.hasNearbyOccurrence(at: Date()) {
            let alert = NSAlert()
            alert.messageText = "Run an extra copy?"
            alert.informativeText = "An automatic run is due soon or was just queued. Running this task now adds an independent copy and keeps its normal schedule."
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Run extra copy")
            guard alert.runModal() == .alertSecondButtonReturn, !Safety.screenLocked else { return }
            guard Scheduler.all.first(where: { $0.id == id }) == snapshot else {
                buddy.bubble("The schedule changed. Check recent runs first.", for: 4)
                return
            }
        }
        if let error = runSchedule(id) { buddy.bubble(error, for: 4) }
    }

    func runSchedule(_ scheduleID: UUID) -> String? {
        guard let schedule = Scheduler.all.first(where: { $0.id == scheduleID }), !schedule.isPaused,
              schedule.end.map({ $0 >= Date() }) ?? true else { return "Check that the schedule is still active." }
        guard !Recorder.shared.isRecording else { return "Finish recording before running a schedule." }
        if schedule.reply != nil {
            guard workspaceRuntime.hasTextCapacity else { return "Wait for a background reply slot to open." }
        } else if agent.isRunning || agent.question != nil || TaskStore.shared.active != nil {
            return "Another task is active. Wait for it to finish, then try again."
        }
        if let owner = schedule.workspaceID {
            guard let thread = WorkspaceModel.shared.thread(owner), !thread.archived, !thread.busy else {
                return "That agent is busy or unavailable."
            }
        }
        guard let id = TaskStore.shared.enqueue(schedule.request, source: .mac, background: true,
                                                idempotencyKey: "schedule-now:" + schedule.id.uuidString.lowercased() + ":" + UUID().uuidString,
                                                workspaceID: schedule.workspaceID, scheduledReply: schedule.reply,
                                                includeChatHistory: schedule.includeChatHistory) else {
            return TaskStore.shared.storageError ?? "Couldn’t queue this task."
        }
        startScheduledTask(id)
        return nil
    }

    func scheduleForAgent(_ owner: UUID, request: String, sourceReply: ScheduledReply? = nil, fromConversation: Bool = false) {
        workspace.showSchedules(draft: ScheduleDraft(owner: owner, request: request, sourceReply: sourceReply, fromConversation: fromConversation))
    }

    @objc func newSchedule() { workspace.showSchedules(draft: ScheduleDraft()) }
    func reviewDashboardSchedules(_ draft: ScheduleDraft?) {
        guard !Safety.screenLocked, Voice.shared.draftOwner == nil else { return }
        workspace.showSchedules(draft: workspace.scheduleDraft ?? draft)
    }

    @objc func manageSchedules() { workspace.showSchedules() }

    @objc func toggleDryRun(_ item: NSMenuItem) {
        agent.dryRun.toggle()
        item.state = agent.dryRun ? .on : .off
    }

    @objc func showBackgroundWork() { AgentScreenView.shared.show() }

    /// Connects a Telegram bot (its token from @BotFather), then pairs the user's chat with a one-time link.
    @objc func setUpTelegram() {
        let bot = Telegram.shared
        guard bot.access != .paused else { workspace.showTelegram(); return }
        NSApp.activate(ignoringOtherApps: true)
        if bot.token != nil {
            let alert = NSAlert()
            alert.messageText = "Telegram"
            alert.informativeText = bot.chatID == nil ? "The bot is set up but no chat is paired yet."
                : bot.access == .files ? "Paired for Work folder requests. Mac control is off."
                : "Paired for tasks and files. Pairing another chat will stop current Telegram tasks and revoke Work access."
            alert.addButton(withTitle: "Pair a Chat")
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Disconnect")
            switch alert.runModal() {
            case .alertFirstButtonReturn: return pairTelegram()
            case .alertThirdButtonReturn:
                disconnectTelegram()
                return
            default: return
            }
        }
        let alert = NSAlert()
        alert.messageText = "Message Clinqy from Telegram"
        alert.informativeText = "In Telegram, message @BotFather, send /newbot and follow its steps. Paste the token it gives you here. "
            + "Only the chat you pair next can give Clinqy tasks."
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = "123456789:AA…"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: "Connect")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let token = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return }
        pairTelegram(proposed: token)
    }

    func disconnectTelegram() {
        let bot = Telegram.shared
        bot.setAccess(.paused)
        bot.enableVoiceNotes(false)
        bot.fileDesk.revoke()
        do {
            try Config.write(["TELEGRAM_BOT_TOKEN": nil, "TELEGRAM_CHAT_ID": nil])
            bot.start()
            if bot.token != nil || bot.chatID != nil {
                telegramSetupError("Telegram is paused. Remove TELEGRAM_BOT_TOKEN and TELEGRAM_CHAT_ID from your environment to finish disconnecting.")
            }
        } catch { telegramSetupError("Telegram is paused. Couldn’t remove the saved bot settings. Check write access to the configuration file.") }
    }

    private func telegramSetupError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Telegram setup"
        alert.informativeText = message
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private func pairTelegram(proposed: String? = nil) {
        Task { @MainActor in
            let bot = Telegram.shared
            guard let name = await bot.checkToken(proposed) else {
                if bot.access != .paused { telegramSetupError("Couldn’t verify the bot. Check your connection and the token from @BotFather, then try again.") }
                return
            }
            guard bot.access != .paused else { return }
            if let proposed {
                guard bot.token == nil else { return }
                do {
                    var changes: [String: String?] = ["TELEGRAM_BOT_TOKEN": proposed, "TELEGRAM_CHAT_ID": nil]
                    if Config.value("TELEGRAM_RUNS") == nil { changes["TELEGRAM_RUNS"] = "telegram" }
                    if Config.value("TELEGRAM_AUTO_SCREENSHOTS") == nil { changes["TELEGRAM_AUTO_SCREENSHOTS"] = "0" }
                    try Config.write(changes)
                    guard bot.token == proposed, bot.chatID == nil else {
                        bot.setAccess(.paused)
                        return telegramSetupError("Telegram is paused. An environment setting is overriding the saved bot or chat.")
                    }
                    bot.skipBacklog()
                    UserDefaults.standard.removeObject(forKey: "telegramOffset")
                } catch { return telegramSetupError("Couldn’t save the verified bot. Check write access to the configuration file.") }
            }
            bot.start()
            let (code, link) = bot.pairLink()
            let alert = NSAlert()
            alert.messageText = "Pair with @\(name)"
            alert.informativeText = "Open the bot and press Start, or send it:\n/pair \(code)\n\nThe code works for 10 minutes."
            alert.addButton(withTitle: "Open in Telegram")
            alert.addButton(withTitle: "Done")
            alert.addButton(withTitle: "Revoke code")
            NSApp.activate(ignoringOtherApps: true)
            let choice = alert.runModal()
            guard bot.pairingUntil != nil else { return }
            if choice == .alertFirstButtonReturn, let link { NSWorkspace.shared.open(link) }
            if choice == .alertThirdButtonReturn { bot.cancelPairing() }
        }
    }

    @objc func toggleBackground(_ item: NSMenuItem) {
        Background.always.toggle()
        item.state = Background.always ? .on : .off
    }

    @objc func toggleNotifications(_ item: NSMenuItem) {
        NotificationPolicy.enabled.toggle()
        SavedReminders.shared.refresh(requestAccess: NotificationPolicy.enabled)
        item.state = NotificationPolicy.enabled ? .on : .off
    }

    @objc func toggleFollowCursor(_ item: NSMenuItem) {
        buddy.followsMouse.toggle()
        item.state = buddy.followsMouse ? .on : .off
    }

    @objc func setVoiceLanguage(_ item: NSMenuItem) {
        guard let code = item.representedObject as? String else { return }
        UserDefaults.standard.set(code, forKey: "voiceLanguage")
        for other in item.menu?.items ?? [] { other.state = (other.representedObject as? String) == code ? .on : .off }
        SpeechModel.shared.prepare()   // the new language's model, fetched if this Mac doesn't have it yet
    }

    @objc func tidyMemory() {
        Task {
            let report = await MemoryTidy.run() ?? "Memory is already tidy (or the tidy-up would have lost details, so it was skipped)"
            let alert = NSAlert()
            alert.messageText = "Memory"
            alert.informativeText = report
            alert.runModal()
        }
    }

    @objc func openMemory() {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/clinqy/memory.md")
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? "".write(to: url, atomically: true, encoding: .utf8)
        }
        NSWorkspace.shared.open(url)
    }

    private func sharedWindow() -> OnboardingWindow {
        if let onboarding { return onboarding }
        let window = OnboardingWindow(onFinish: { [weak self] destination in
            Brain.refreshProvider()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                guard let self else { return }
                switch destination {
                case .workspace: self.workspace.show()
                case .example(let mode, let text): self.workspace.open(mode == .draw ? .draw : .draft, text: text)
                case .commandBar: self.panel.showCentered()
                case .schedule(let sample): self.workspace.showSchedules(draft: ScheduleDraft(example: sample))
                }
            }
        }, run: { [weak self] task in
            self?.agent.submit(task, test: true)
        }, isRunning: { [weak self] in
            self?.agent.isRunning ?? false
        }, providerChanged: { Brain.refreshProvider() }, shortcutsChanged: { [weak self] in
            self?.configureHotKeys()
        }, captureChanged: { [weak self] capturing in
            self?.setHotKeysEnabled(!capturing)
        })
        onboarding = window
        return window
    }

    @objc func showOnboarding() { sharedWindow().presentSetup() }

    private static var localPreview: Bool {
        DesktopLaunch.isPreview
    }
    private var updateMenuItem: NSMenuItem?

    /// Installs the update the background check found, or checks now.
    @objc func checkForUpdates() {
        if let release = Updater.shared.available { Updater.shared.offer(release) }
        else { Task { await Updater.shared.check(userAsked: true) } }
    }

    @objc func showDashboard() { sharedWindow().presentDashboard() }
    @objc private func showSettings() { sharedWindow().presentDashboard(.settings) }

    @objc func checkPermissions() {
        if companionEnabled {
            sharedWindow().presentPermissions()
            return
        }
        let lines = Permissions.all.map { "\($0.granted() ? "✅" : "❌")  \($0.name): \($0.why)" }
        let alert = NSAlert()
        alert.messageText = Permissions.allGranted ? "All permissions granted" : "Clinqy needs these permissions"
        alert.informativeText = lines.joined(separator: "\n") + """


        Model: \(Provider.current.label)
        Calendars & Reminders: \(Events.hasAccess ? "✅" : "asked the first time you schedule something")

        After enabling something in System Settings, click Check Again. \
        Screen Recording may need Clinqy to be restarted.
        """
        alert.addButton(withTitle: "Check Again")
        let missing = Permissions.all.first { !$0.granted() }
        if missing != nil {
            alert.addButton(withTitle: "Open Settings")
            alert.addButton(withTitle: "Later")
        } else {
            alert.addButton(withTitle: "Done")
        }
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            Permissions.requestMissing()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.checkPermissions() }
        case .alertSecondButtonReturn:
            if let missing, let url = URL(string: missing.settingsURL) {
                missing.request()
                NSWorkspace.shared.open(url)
            }
        default:
            break
        }
    }
}
