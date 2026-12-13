import AppKit
import SwiftUI

@MainActor
final class WorkspaceNotchController: NSObject, ObservableObject, NSWindowDelegate {
    enum Presentation: Equatable { case compact, hovered, interactive }

    struct ReplyPreview: Equatable {
        let threadID: UUID
        let messageID: UUID
        var speechSource: String { "notch-" + messageID.uuidString }
    }

    private enum Interruption: Hashable { case lock, inactiveSession, sleep, displaySleep }
    private let displayNumberKey = NSDeviceDescriptionKey("NSScreenNumber")

    @Published private(set) var presentation: Presentation = .compact
    @Published private(set) var size = CGSize(width: 180, height: 25)
    @Published private(set) var attachedToCamera = false
    @Published private(set) var preview: ReplyPreview?
    @Published private(set) var recordingThreadID: UUID?
    @Published private(set) var focusRequest = 0

    let model: WorkspaceModel
    private let openChat: (UUID?) -> Void
    private var enabled = true
    private var started = false
    private var interruptions = Set<Interruption>()
    private var hoverSuppressed = false
    private var hoverTask: Task<Void, Never>?
    private var trackingMenus = Set<ObjectIdentifier>()
    private var panel: WorkspaceNotchPanel?
    private var displayNumber: NSNumber?
    private var recordingRequest: UUID?
    var expanded: Bool { presentation != .compact }
    var interactive: Bool { presentation == .interactive }
    var visibleFrame: NSRect? { panel?.isVisible == true ? panel?.frame : nil }
    var onFrameChange: () -> Void = {}

    private var available: Bool { started && enabled && interruptions.isEmpty && !Safety.screenLocked }
    private var acceptsActions: Bool { available && panel?.isVisible == true }
    var editableThread: WorkspaceThread? {
        guard let thread = model.selected, !thread.archived, thread.question == nil else { return nil }
        return thread
    }

    init(model: WorkspaceModel, openChat: @escaping (UUID?) -> Void) {
        self.model = model
        self.openChat = openChat
        super.init()
    }

    func start() {
        guard !started else { return }
        started = true
        let applicationEvents = NotificationCenter.default
        applicationEvents.addObserver(self, selector: #selector(refresh),
                                      name: NSApplication.didChangeScreenParametersNotification, object: nil)
        applicationEvents.addObserver(self, selector: #selector(menuDidBeginTracking(_:)),
                                      name: NSMenu.didBeginTrackingNotification, object: nil)
        applicationEvents.addObserver(self, selector: #selector(menuDidEndTracking(_:)),
                                      name: NSMenu.didEndTrackingNotification, object: nil)
        let distributed = DistributedNotificationCenter.default()
        distributed.addObserver(self, selector: #selector(screenDidLock), name: .init("com.apple.screenIsLocked"), object: nil)
        distributed.addObserver(self, selector: #selector(screenDidUnlock), name: .init("com.apple.screenIsUnlocked"), object: nil)
        let workspace = NSWorkspace.shared.notificationCenter
        for (name, handler) in [
            (NSWorkspace.sessionDidResignActiveNotification, #selector(sessionDidResign)),
            (NSWorkspace.sessionDidBecomeActiveNotification, #selector(sessionDidActivate)),
            (NSWorkspace.willSleepNotification, #selector(willSleep)),
            (NSWorkspace.didWakeNotification, #selector(didWake)),
            (NSWorkspace.screensDidSleepNotification, #selector(displaysDidSleep)),
            (NSWorkspace.screensDidWakeNotification, #selector(displaysDidWake)),
            (NSWorkspace.activeSpaceDidChangeNotification, #selector(activeSpaceChanged)),
        ] {
            workspace.addObserver(self, selector: handler, name: name, object: nil)
        }
        refresh()
    }

    func setEnabled(_ value: Bool) {
        enabled = value
        if enabled && !started { start() } else { refresh() }
    }

    @objc private func screenDidLock() { interrupt(.lock) }
    @objc private func screenDidUnlock() {
        resume(.lock)
        if Safety.screenLocked {
            // The distributed notification can arrive before the Core Graphics session changes.
            Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                self?.refresh()
            }
        }
    }
    @objc private func sessionDidResign() { interrupt(.inactiveSession) }
    @objc private func sessionDidActivate() { resume(.inactiveSession) }
    @objc private func willSleep() { interrupt(.sleep) }
    @objc private func didWake() { resume(.sleep) }
    @objc private func displaysDidSleep() { interrupt(.displaySleep) }
    @objc private func displaysDidWake() { resume(.displaySleep) }
    @objc private func activeSpaceChanged() { collapse() }

    private func interrupt(_ reason: Interruption) {
        interruptions.insert(reason)
        refresh()
    }

    private func resume(_ reason: Interruption) {
        interruptions.remove(reason)
        refresh()
    }

    func hover(_ inside: Bool) {
        hoverTask?.cancel()
        guard acceptsActions, !interactive, trackingMenus.isEmpty else { return }
        if !inside, visibleFrame?.contains(NSEvent.mouseLocation) == false { hoverSuppressed = false }
        guard !hoverSuppressed, inside != expanded else { return }
        hoverTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(inside ? 170 : 250)) } catch { return }
            guard let self, acceptsActions, !interactive, !hoverSuppressed, trackingMenus.isEmpty,
                  visibleFrame?.contains(NSEvent.mouseLocation) == inside else { return }
            presentation = inside ? .hovered : .compact
            refresh()
        }
    }

    @discardableResult private func enterInteractive() -> Bool {
        guard acceptsActions, let panel else { return false }
        hoverTask?.cancel()
        if !interactive {
            presentation = .interactive
            refresh()
        }
        guard interactive else { return false }
        panel.makeKey()
        if panel.isKeyWindow { return true }
        collapse()
        return false
    }

    func focusComposer() {
        guard recordingThreadID == nil, enterInteractive() else { return }
        closeReply()
        if editableThread != nil { focusRequest &+= 1 }
    }

    func collapse() {
        resetPresentation()
        refresh()
        hoverSuppressed = visibleFrame?.contains(NSEvent.mouseLocation) == true
    }

    private func resetPresentation() {
        hoverTask?.cancel()
        trackingMenus.removeAll()
        cancelDictation()
        stopPreviewSpeech()
        if preview != nil { preview = nil }
        if expanded { presentation = .compact }
        if panel?.isKeyWindow == true { panel?.resignKey() }
    }

    func windowDidResignKey(_ notification: Notification) {
        if interactive && trackingMenus.isEmpty { collapse() }
    }

    @objc private func menuDidBeginTracking(_ notification: Notification) {
        guard acceptsActions, expanded, let panel, let menu = notification.object as? NSMenu,
              !trackingMenus.isEmpty || NSApp.currentEvent?.window === panel || panel.frame.contains(NSEvent.mouseLocation)
        else { return }
        hoverTask?.cancel()
        trackingMenus.insert(ObjectIdentifier(menu))
    }

    @objc private func menuDidEndTracking(_ notification: Notification) {
        guard let menu = notification.object as? NSMenu, trackingMenus.remove(ObjectIdentifier(menu)) != nil,
              trackingMenus.isEmpty else { return }
        if interactive {
            if panel?.isKeyWindow != true { collapse() }
        } else {
            hover(visibleFrame?.contains(NSEvent.mouseLocation) == true)
        }
    }

    func showChat(_ id: UUID? = nil) {
        guard acceptsActions else { return }
        collapse()
        openChat(id)
    }

    func showTasks() {
        guard acceptsActions else { return }
        collapse()
        model.openTasks()
    }

    func showToday() {
        guard acceptsActions else { return }
        collapse()
        model.openToday()
    }

    func showGuide() {
        guard acceptsActions else { return }
        collapse()
        GuideController.shared.show()
    }

    func chooseChat(_ id: UUID) {
        guard acceptsActions, recordingThreadID == nil, model.thread(id)?.archived == false else { return }
        closeReply()
        model.select(id)
        focusComposer()
    }

    func newChat() {
        guard acceptsActions, recordingThreadID == nil,
              model.create(name: "New chat", instructions: "", memory: "", mode: .ask) else { return }
        focusComposer()
    }

    func chooseMode(_ mode: WorkspaceReplyMode, background: Bool? = nil, for threadID: UUID) {
        guard acceptsActions, recordingThreadID == nil, let thread = editableThread,
              thread.id == threadID, !thread.busy else { return }
        model.chooseMode(mode, inBackground: background)
    }

    func draftBinding(for threadID: UUID) -> Binding<String> {
        Binding(get: { self.model.thread(threadID)?.draft ?? "" }, set: { value in
            guard self.acceptsActions, self.interactive, self.preview == nil,
                  self.editableThread?.id == threadID else { return }
            self.model.draft = value
        })
    }

    func attach(_ urls: [URL], to threadID: UUID?) -> Bool {
        guard acceptsActions, recordingThreadID == nil, let thread = editableThread,
              thread.id == threadID, !thread.busy, !urls.isEmpty,
              urls.allSatisfy({ $0.isFileURL && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }) else { return false }
        model.attachments += urls
        showChat(thread.id)
        return true
    }

    func send(in threadID: UUID) {
        let voice = Voice.shared
        guard acceptsActions, interactive, preview == nil, panel?.isKeyWindow == true,
              editableThread?.id == threadID, model.canSend, voice.draftOwner == nil, !voice.busy else { return }
        model.send()
    }

    func stop(_ task: UUID, in threadID: UUID) {
        guard acceptsActions, model.thread(threadID)?.activeTask == task else { return }
        model.stop(threadID)
    }

    func startDictation(in threadID: UUID) {
        let voice = Voice.shared
        guard editableThread?.id == threadID, recordingThreadID == nil,
              voice.draftOwner == nil, !voice.busy, enterInteractive() else { return }
        closeReply()
        let request = UUID()
        recordingRequest = request
        recordingThreadID = threadID
        voice.dictateDraft(for: threadID) { [weak self] words in
            guard let self, recordingRequest == request else { return }
            clearDictation()
            guard acceptsActions, interactive, editableThread?.id == threadID else { return }
            guard !words.isEmpty else { model.error = Voice.shared.error ?? "No words heard."; return }
            let draft = model.draft
            model.draft = draft + (draft.isEmpty || draft.last?.isWhitespace == true ? "" : " ") + words
            focusRequest &+= 1
        }
    }

    func finishDictation() {
        let voice = Voice.shared
        guard acceptsActions, let recordingThreadID, voice.draftOwner == recordingThreadID, voice.isListening else { return }
        voice.stop()
    }

    func cancelDictation() {
        guard let recordingThreadID else { return }
        clearDictation()
        Voice.shared.cancelDraft(for: recordingThreadID)
    }

    private func clearDictation() {
        recordingRequest = nil
        recordingThreadID = nil
    }

    func checkDictationOwnership() {
        if let recordingThreadID, Voice.shared.draftOwner != recordingThreadID { clearDictation() }
    }

    func validateSelection() {
        if let recordingThreadID, editableThread?.id != recordingThreadID { cancelDictation() }
        if let preview, reply(for: preview) == nil { closeReply() }
    }

    func showReply(_ messageID: UUID, in threadID: UUID) {
        guard model.selectedID == threadID, let thread = model.selected, !thread.archived,
              thread.lastNotchReply?.id == messageID, recordingThreadID == nil, enterInteractive() else { return }
        stopPreviewSpeech()
        preview = ReplyPreview(threadID: threadID, messageID: messageID)
        if thread.unread { model.select(threadID) }
        refresh()
    }

    func closeReply() {
        guard preview != nil else { return }
        stopPreviewSpeech()
        preview = nil
        refresh()
    }

    func reply(for target: ReplyPreview) -> WorkspaceMessage? {
        guard preview == target, model.selectedID == target.threadID,
              let thread = model.selected, !thread.archived else { return nil }
        return thread.messages.last { !$0.isUser && $0.id == target.messageID }
    }

    func copyReply(_ target: ReplyPreview) -> Bool {
        guard acceptsActions, let message = reply(for: target), !message.text.isEmpty else { return false }
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(message.text, forType: .string)
    }

    func prepareFollowUp(_ suggestion: WorkspaceThread.Suggestion, for target: ReplyPreview) {
        guard acceptsActions, interactive, recordingThreadID == nil, !Voice.shared.busy,
              let thread = editableThread, thread.id == target.threadID, preview == target,
              thread.messages.last?.id == target.messageID, thread.suggestions.contains(where: {
                  $0.id == suggestion.id && $0.prompt == suggestion.prompt
              }) else { return }
        model.draft = suggestion.prompt
        focusComposer()
    }

    func readReply(_ target: ReplyPreview) {
        guard acceptsActions, let message = reply(for: target), !message.text.isEmpty else { return }
        let speaker = ReplySpeaker.shared
        if speaker.source == target.speechSource { speaker.stop() }
        else { speaker.play(message.text, source: target.speechSource) }
    }

    private func stopPreviewSpeech() {
        guard let preview, ReplySpeaker.shared.source == preview.speechSource else { return }
        ReplySpeaker.shared.stop()
    }

    @objc private func refresh() {
        let previousFrame = visibleFrame
        defer { if visibleFrame != previousFrame { onFrameChange() } }
        guard available, let screen = preferredScreen() else {
            resetPresentation()
            panel?.orderOut(nil)
            hoverSuppressed = false
            return
        }
        if panel == nil { makePanel() }
        guard let panel else { return }
        let nextDisplay = screen.deviceDescription[displayNumberKey] as? NSNumber
        if let displayNumber, displayNumber != nextDisplay { resetPresentation() }
        displayNumber = nextDisplay

        let cameraGap = cameraGap(on: screen)
        let isAttached = cameraGap != nil
        let centerX = cameraGap?.midX ?? screen.visibleFrame.midX
        let top = isAttached ? screen.frame.maxY - screen.safeAreaInsets.top + 1 : screen.visibleFrame.maxY - 5
        let desiredWidth: CGFloat = expanded ? 372 : max(152, (cameraGap?.width ?? 0) + 12)
        let desiredHeight: CGFloat = expanded ? (preview == nil ? 174 : 280) : 25
        let w = min(desiredWidth, screen.visibleFrame.width)
        let h = min(desiredHeight, max(1, top - screen.visibleFrame.minY - 5))
        let x = max(screen.visibleFrame.minX, min(centerX - w / 2, screen.visibleFrame.maxX - w))
        let targetSize = CGSize(width: w, height: h)
        if attachedToCamera != isAttached { attachedToCamera = isAttached }
        if size != targetSize { size = targetSize }
        let frame = NSRect(x: floor(x), y: top - h, width: w, height: h)
        if panel.frame != frame { panel.setFrame(frame, display: true) }
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    private func preferredScreen() -> NSScreen? {
        let screens = NSScreen.screens
        if let camera = screens.first(where: { cameraGap(on: $0) != nil }) { return camera }
        if let displayNumber, let current = screens.first(where: { $0.deviceDescription[displayNumberKey] as? NSNumber == displayNumber }) {
            return current
        }
        return screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main ?? screens.first
    }

    private func cameraGap(on screen: NSScreen) -> NSRect? {
        guard screen.safeAreaInsets.top > 0, let left = screen.auxiliaryTopLeftArea,
              let right = screen.auxiliaryTopRightArea, left.maxX < right.minX else { return nil }
        return NSRect(x: left.maxX, y: left.minY, width: right.minX - left.maxX, height: left.height)
    }

    private func makePanel() {
        let notch = WorkspaceNotchPanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless],
                                         backing: .buffered, defer: false)
        notch.level = .statusBar
        notch.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        notch.backgroundColor = .clear
        notch.appearance = NSAppearance(named: .darkAqua)
        notch.isOpaque = false
        notch.hasShadow = true
        notch.hidesOnDeactivate = false
        notch.becomesKeyOnlyIfNeeded = true
        notch.isReleasedWhenClosed = false
        notch.sharingType = .none
        notch.animationBehavior = .none
        notch.delegate = self
        notch.onEscape = { [weak self] in self?.collapse() }
        let hosting = WorkspaceNotchHostingView(rootView: WorkspaceNotchView(controller: self, model: model))
        hosting.sizingOptions = []
        notch.contentView = hosting
        panel = notch
    }
}

private final class WorkspaceNotchPanel: NSPanel {
    var onEscape: () -> Void = {}
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onEscape() }
}

private final class WorkspaceNotchHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private extension WorkspaceThread {
    var lastNotchReply: WorkspaceMessage? {
        messages.last { !$0.isUser && (!$0.text.isEmpty || !$0.files.isEmpty || $0.visual != nil) }
    }
}

@MainActor
private struct WorkspaceNotchView: View {
    @ObservedObject var controller: WorkspaceNotchController
    @ObservedObject var model: WorkspaceModel
    @ObservedObject private var voice = Voice.shared
    @ObservedObject private var brief = DailyBriefCenter.shared
    @ObservedObject private var speaker = ReplySpeaker.shared
    @FocusState private var inputFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dropTargeted = false
    @State private var copyFeedback: String?

    private var activity: WorkspaceThread? {
        model.threads.first { $0.busy && $0.question != nil } ?? model.threads.first { $0.busy }
    }
    private var unread: WorkspaceThread? { model.threads.first { $0.unread && !$0.archived } }
    private var needsInput: Bool { activity?.question != nil || model.otherTasks.review > 0 }
    private var working: Bool { activity != nil || model.otherTasks.running > 0 }
    private var recording: Bool { controller.recordingThreadID != nil }

    private var indicator: Color {
        if needsInput { return Color(red: 1, green: 0.70, blue: 0.34) }
        if working { return Color(red: 0.49, green: 0.88, blue: 0.74) }
        return Color(red: 0.51, green: 0.75, blue: 1.0)
    }

    private var compactTitle: String {
        if needsInput { return "Needs your input" }
        if working { return "Clinqy is working" }
        if unread != nil { return "New reply" }
        if brief.notchCount > 0 { return "Today · \(brief.notchCount)" }
        return "Clinqy"
    }
    private var compactSymbol: String {
        if needsInput { return "hand.raised.fill" }
        if working { return "waveform" }
        if unread != nil { return "bubble.left.fill" }
        if brief.notchCount > 0 { return "sun.horizon" }
        return "cursorarrow.rays"
    }

    private var outline: AnyShape {
        if controller.attachedToCamera {
            return AnyShape(UnevenRoundedRectangle(bottomLeadingRadius: controller.expanded ? 18 : 12,
                                                   bottomTrailingRadius: controller.expanded ? 18 : 12))
        }
        return AnyShape(RoundedRectangle(cornerRadius: controller.expanded ? 18 : 13))
    }

    var body: some View {
        let previewReply = controller.preview.flatMap { controller.reply(for: $0) }
        return surface(previewReply, threadID: model.selectedID)
            .onHover { controller.hover($0) }
            .onChange(of: controller.presentation) {
                if !controller.interactive { inputFocused = false }
            }
            .onChange(of: controller.editableThread?.id) { controller.validateSelection() }
            .onChange(of: previewReply?.id) { controller.validateSelection() }
            .onChange(of: controller.preview) {
                copyFeedback = nil
                if controller.preview != nil { inputFocused = false }
            }
            .onChange(of: voice.draftOwner) { controller.checkDictationOwnership() }
            .onExitCommand { controller.collapse() }
    }

    private func surface(_ previewReply: WorkspaceMessage?, threadID: UUID?) -> some View {
        let acceptsDrop = dropTargeted && controller.editableThread?.busy == false && !recording
        return Group {
            if controller.expanded { expanded(previewReply) }
            else { compact }
        }
        .frame(width: controller.size.width, height: controller.size.height)
        .foregroundStyle(.white)
        .background(Color.black, in: outline)
        .overlay {
            outline.stroke(acceptsDrop ? indicator : Color.white.opacity(0.16), lineWidth: acceptsDrop ? 4 : 2)
                .allowsHitTesting(false)
        }
        .clipShape(outline)
        .contentShape(outline)
        .preferredColorScheme(.dark)
        .dropDestination(for: URL.self) { urls, _ in
            dropTargeted = false
            return controller.attach(urls, to: threadID)
        } isTargeted: { dropTargeted = $0 }
    }

    private var compact: some View {
        Button(action: controller.focusComposer) {
            HStack(spacing: 6) {
                Image(systemName: compactSymbol)
                    .font(.system(size: 11, weight: .semibold))
                    .symbolEffect(.pulse, isActive: working && !needsInput && !reduceMotion)
                    .foregroundStyle(indicator)
                Text(compactTitle)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.64))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Expand quick chat")
        .accessibilityValue(compactTitle)
    }

    private func expanded(_ previewReply: WorkspaceMessage?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let target = controller.preview, let previewReply {
                header
                reply(previewReply, target: target)
            } else {
                composer
                header
                controls
            }
            Divider().overlay(.white.opacity(0.13))
            status
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var header: some View {
        HStack(spacing: 7) {
            WorkspaceAvatar(name: model.selected?.name ?? "Clinqy", size: 21)
            chats
            Spacer(minLength: 2)
            Button { controller.showChat() } label: {
                Label("Workspace", systemImage: "arrow.up.right.square")
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 6)
                    .frame(height: 27)
                    .contentShape(Rectangle())
            }
            .foregroundStyle(.white.opacity(0.85))
            iconButton("chevron.up", label: "Collapse quick chat", action: controller.collapse)
        }
        .frame(height: 27)
        .buttonStyle(.plain)
    }

    private var chats: some View {
        Menu {
            ForEach(model.threads.filter { !$0.archived }) { thread in
                Button { controller.chooseChat(thread.id) } label: {
                    Label(thread.name, systemImage: thread.id == model.selectedID ? "checkmark" :
                          thread.question != nil ? "hand.raised" : thread.busy ? "clock" : thread.unread ? "circle.fill" : "bubble.left")
                }
            }
            Divider()
            Button("New chat", action: controller.newChat)
        } label: {
            Text(model.selected?.name ?? "Choose a chat")
                .lineLimit(1)
                .font(.system(size: 13, weight: .semibold))
        }
        .menuStyle(.borderlessButton)
        .frame(maxWidth: 170, alignment: .leading)
        .disabled(recording)
        .help("Switch chats")
        .accessibilityLabel("Switch chats")
        .accessibilityValue(model.selected?.name ?? "No chat selected")
    }

    private var controls: some View {
        HStack(spacing: 8) {
            modes
            Spacer(minLength: 0)
            if let error = model.error {
                Button { controller.showChat() } label: {
                    Label(error, systemImage: "exclamationmark.circle")
                        .lineLimit(1)
                        .foregroundStyle(.orange)
                }
                .help(error)
                .accessibilityHint("Open Workspace")
            } else if let thread = model.selected, let message = thread.lastNotchReply {
                Button { controller.showReply(message.id, in: thread.id) } label: {
                    Label("Last reply", systemImage: "text.bubble")
                }
                .disabled(recording)
            }
        }
        .frame(height: 23)
        .buttonStyle(.plain)
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(.white.opacity(0.82))
    }

    private var modes: some View {
        let threadID = model.selectedID
        let title: String
        switch model.selected?.mode {
        case .act: title = model.selected?.background == true ? "Background task" : "Foreground task"
        case .ask: title = "Ask"
        case .draft: title = "Draft"
        case .draw: title = "Draw"
        case nil: title = "Mode"
        }
        return Menu {
            if let threadID {
                Button("Ask · text only") { controller.chooseMode(.ask, for: threadID) }
                Button("Draft · text only") { controller.chooseMode(.draft, for: threadID) }
                Button("Draw · visual answer") { controller.chooseMode(.draw, for: threadID) }
                Divider()
                Button("Background task") { controller.chooseMode(.act, background: true, for: threadID) }
                Button("Foreground task") { controller.chooseMode(.act, background: false, for: threadID) }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: model.selected?.mode == .act ? "cursorarrow" : "text.bubble")
                Text(title).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 8))
            }
            .foregroundStyle(indicator)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(controller.editableThread?.busy != false || recording)
        .accessibilityLabel("Message mode")
        .accessibilityValue(title)
    }

    private var composer: some View {
        HStack(spacing: 6) {
            if recording {
                Text(voice.starting ? "Opening microphone…" : voice.isTranscribing ? "Finishing dictation…" :
                     voice.transcript.isEmpty ? "Listening…" : voice.transcript)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .frame(maxWidth: .infinity, alignment: .leading)
                iconButton("xmark", label: "Discard dictation", action: controller.cancelDictation)
                iconButton("checkmark", label: "Finish dictation", action: controller.finishDictation)
                    .foregroundStyle(indicator)
                    .disabled(!voice.isListening)
            } else if let thread = controller.editableThread {
                messageEntry(thread)
                if !thread.attachments.isEmpty {
                    Button { controller.showChat(thread.id) } label: {
                        Label("\(thread.attachments.count)", systemImage: "paperclip")
                            .font(.caption)
                            .padding(3)
                    }
                    .help("Review attached files")
                    .accessibilityLabel("Review attached files")
                    .accessibilityValue("\(thread.attachments.count)")
                }
                iconButton("mic", label: "Dictate a draft") { controller.startDictation(in: thread.id) }
                    .disabled(voice.busy || voice.draftOwner != nil)
                if controller.interactive { sendButton(in: thread.id) }
            } else if let thread = model.selected, thread.question != nil {
                composerAction("Open the chat to reply", icon: "hand.raised.fill") { controller.showChat(thread.id) }
            } else {
                composerAction("Start a new chat", icon: "square.and.pencil", action: controller.newChat)
            }
        }
        .buttonStyle(.plain)
        .font(.system(size: 13))
        .padding(.horizontal, 8)
        .frame(height: 38)
        .background(.white.opacity(0.11), in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(inputFocused ? indicator.opacity(0.74) : .white.opacity(0.12))
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder private func messageEntry(_ thread: WorkspaceThread) -> some View {
        if controller.interactive {
            TextField("Message \(thread.name)…", text: controller.draftBinding(for: thread.id))
                .textFieldStyle(.plain)
                .focused($inputFocused)
                .onSubmit { controller.send(in: thread.id) }
                .accessibilityLabel("Message to \(thread.name)")
                .task(id: controller.focusRequest) {
                    guard !Task.isCancelled, controller.focusRequest != 0, controller.interactive,
                          controller.editableThread?.id == thread.id else { return }
                    inputFocused = true
                }
                .id(thread.id)
        } else {
            composerAction(thread.draft.isEmpty ? "Message \(thread.name)…" : "Continue your draft",
                           icon: "pencil", action: controller.focusComposer)
        }
    }

    private func composerAction(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .lineLimit(1)
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                .contentShape(Rectangle())
        }
        .foregroundStyle(.white.opacity(0.85))
    }

    private func sendButton(in threadID: UUID) -> some View {
        let ready = model.canSend && !voice.busy && voice.draftOwner == nil
        return Button { controller.send(in: threadID) } label: {
            Image(systemName: "arrow.up")
                .font(.system(size: 12, weight: .bold))
                .frame(width: 28, height: 27)
                .background(ready ? indicator : .white.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
                .foregroundStyle(ready ? .black : .white.opacity(0.65))
                .contentShape(Rectangle())
        }
        .disabled(!ready)
        .keyboardShortcut(.return, modifiers: [.command])
        .help("Send message (⌘Return)")
        .accessibilityLabel("Send quick message")
    }

    private var status: some View {
        HStack(spacing: 7) {
            if model.otherTasks.review > 0 && activity?.question == nil {
                statusLink("Review tasks (\(model.otherTasks.review))", icon: "hand.raised.fill", action: controller.showTasks)
            } else if let activity {
                Button { controller.showChat(activity.id) } label: {
                    HStack(spacing: 7) {
                        Image(systemName: activity.question == nil ? "waveform" : "hand.raised.fill")
                            .foregroundStyle(indicator)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(activity.name).fontWeight(.semibold)
                            Text(activity.question == nil ? activity.status : "Needs your input")
                                .font(.system(size: 10))
                                .foregroundStyle(.white.opacity(0.72))
                        }
                        .lineLimit(1)
                    }
                    .frame(minHeight: 27)
                    .contentShape(Rectangle())
                }
                .accessibilityHint("Open chat")
                if let task = activity.activeTask {
                    iconButton("stop.fill", label: "Stop " + activity.name) { controller.stop(task, in: activity.id) }
                        .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
                }
            } else if model.otherTasks.running > 0 {
                statusLink("Tasks in progress (\(model.otherTasks.running))", icon: "waveform", action: controller.showTasks)
            } else if let unread {
                statusLink("New reply from \(unread.name)", icon: "bubble.left.fill") { controller.showChat(unread.id) }
            } else if brief.notchCount > 0 {
                statusLink("Daily brief (\(brief.notchCount))", icon: "sun.horizon", action: controller.showToday)
            } else {
                statusLink("Guide me", icon: "cursorarrow.rays", action: controller.showGuide)
            }
            Spacer(minLength: 0)
            Button(action: controller.showTasks) {
                Label("Tasks", systemImage: "checklist")
                    .padding(.horizontal, 8)
                    .frame(height: 26)
                    .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
            }
            .fixedSize()
        }
        .buttonStyle(.plain)
        .font(.system(size: 11, weight: .medium))
        .frame(height: 29)
    }

    private func statusLink(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .lineLimit(1)
                .frame(minHeight: 27)
                .contentShape(Rectangle())
        }
        .foregroundStyle(indicator)
    }

    private func iconButton(_ name: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 27, height: 27)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }

    private func reply(_ message: WorkspaceMessage, target: WorkspaceNotchController.ReplyPreview) -> some View {
        let excerpt = message.text.prefix(6000)
        let playing = speaker.source == target.speechSource
        let copyLabel = copyFeedback ?? "Copy reply"
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 3) {
                iconButton("chevron.left", label: "Back to quick chat", action: controller.focusComposer)
                Text(message.failed ? "Couldn’t finish" : "Last reply")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.86))
                Spacer()
                if !message.text.isEmpty {
                    iconButton(playing ? "stop.fill" : "speaker.wave.2", label: playing ? "Stop speaking" : "Read aloud") {
                        controller.readReply(target)
                    }
                    .disabled(voice.busy && !playing)
                    iconButton(copyFeedback == "Copied" ? "checkmark" : "doc.on.doc", label: copyLabel) {
                        copyFeedback = controller.copyReply(target) ? "Copied" : "Couldn’t copy reply"
                    }
                }
            }
            if !excerpt.isEmpty {
                ScrollView {
                    Text(WorkspaceMarkup.inertPreview(String(excerpt)))
                        .font(.system(size: 13))
                        .lineSpacing(3)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 7)
                        .padding(.horizontal, 9)
                }
                .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }
            if excerpt.endIndex != message.text.endIndex || !message.files.isEmpty || message.visual != nil {
                Button { controller.showChat(target.threadID) } label: {
                    Label("Open full reply in Workspace", systemImage: "arrow.up.right.square")
                }
                .buttonStyle(.plain)
                .foregroundStyle(indicator)
                .font(.system(size: 11, weight: .medium))
            }
            if let thread = model.selected, thread.messages.last?.id == message.id, !thread.suggestions.isEmpty {
                HStack(spacing: 8) {
                    ForEach(thread.suggestions.prefix(2)) { suggestion in
                        Button {
                            controller.prepareFollowUp(suggestion, for: target)
                        } label: {
                            Label(suggestion.title, systemImage: "pencil")
                                .font(.system(size: 11, weight: .medium)).lineLimit(1)
                                .padding(.horizontal, 9).frame(height: 26)
                                .background(.white.opacity(0.1), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("Prepare for review · " + suggestion.prompt)
                        .accessibilityHint("Fills the composer without sending")
                        .disabled(voice.busy)
                    }
                }.padding(.top, 2)
            }
        }
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .task(id: copyFeedback) {
            guard copyFeedback != nil else { return }
            do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
            copyFeedback = nil
        }
    }
}
