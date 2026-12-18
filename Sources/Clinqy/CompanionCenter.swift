import AppKit
import Combine
import SwiftUI

/// The panel only displays task state. It never captures the current selection or
/// starts a task while opening, navigating or moving between surfaces.
@MainActor
final class CompanionCenter: NSObject, ObservableObject, NSPopoverDelegate {
    enum Destination { case chats, live, dashboard, provider, projects, tasks, permissions, telegram }
    static let floatingKey = "clinqy.companion.floating"
    @Published private(set) var mood: CompanionMood = .idle
    @Published private(set) var snapshot: CompanionTasks.Snapshot?
    @Published private(set) var provider = Provider.current
    @Published var draft = ""
    @Published var act = false
    @Published var notice = ""
    @Published var floating = false
    @Published var sharing = false

    var navigate: (Destination) -> Void = { _ in }
    /// A nonempty composer moves to a fresh thread, never to another agent's existing draft.
    var handoff: (String, Bool, Bool) -> Bool = { _, _, _ in false }
    var stop: (UUID) -> Void = { _ in }
    private var item: NSStatusItem?
    private weak var fallback: NSMenu?
    private weak var agent: Agent?
    private var panel: NSPopover?
    private var bubble: NSPanel?
    private var observations = Set<AnyCancellable>()
    private var clock: Timer?
    private var moodSince = ProcessInfo.processInfo.systemUptime
    private var suspended = false
    private var recording = false
    private var terminalID: UUID?
    private var reaction: Task<Void, Never>?

    func install(agent: Agent, menu: NSMenu) {
        self.agent = agent
        fallback = menu
        Brand.registerFonts()
        let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item = status
        if let button = status.button {
            button.target = self
            button.action = #selector(clicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.imagePosition = .imageLeading
            button.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        }
        floating = UserDefaults.standard.bool(forKey: Self.floatingKey)
        terminalID = CompanionTasks.snapshot().latest?.id
        let live = LiveCompanion.shared
        Publishers.MergeMany([
            TaskStore.shared.$records.map { _ in () }.eraseToAnyPublisher(),
            RunSupervisor.shared.changes.map { _ in () }.eraseToAnyPublisher(),
            agent.$phase.map { _ in () }.eraseToAnyPublisher(),
            Voice.shared.$isListening.map { _ in () }.eraseToAnyPublisher(),
            live.$listening.map { _ in () }.eraseToAnyPublisher(),
            live.$sharing.map { _ in () }.eraseToAnyPublisher(),
            live.$review.map { _ in () }.eraseToAnyPublisher(),
            live.$busy.map { _ in () }.eraseToAnyPublisher()
        ]).receive(on: DispatchQueue.main)
          .throttle(for: .milliseconds(100), scheduler: DispatchQueue.main, latest: true)
          .sink { [weak self] in self?.refresh() }.store(in: &observations)
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification,
                     NSWorkspace.didWakeNotification] {
            workspace.publisher(for: name).receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.wake() }.store(in: &observations)
        }
        DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.screenIsUnlocked"))
            .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.wake() }.store(in: &observations)
        workspace.publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.startClock() }.store(in: &observations)
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.placeBubble() }.store(in: &observations)
        wake()
    }

    func suspend() {
        suspended = true
        reaction?.cancel()
        clock?.invalidate()
        panel?.close()
        bubble?.orderOut(nil)
        item?.button?.title = ""
        item?.button?.toolTip = "Clinqy"
        item?.button?.setAccessibilityLabel("Clinqy")
        mood = .sleep
        paint()
    }

    private func wake() {
        guard !Safety.screenLocked else { return }
        suspended = false
        refresh()
        startClock()
        placeBubble()
    }

    func captureChanged(_ active: Bool) {
        recording = active
        refresh()
    }

    func refresh() {
        guard !suspended, !Safety.screenLocked else { return }
        let value = CompanionTasks.snapshot()
        if value != snapshot { snapshot = value }
        let active = value.rows.first
        let live = LiveCompanion.shared
        let listening = Voice.shared.isListening || live.listening
        let shared = !live.sharing.isEmpty
        if shared != sharing { sharing = shared }
        var next: CompanionMood = .idle
        if listening { next = .listen }
        else if !live.review.isEmpty || value.attentionCount > 0 { next = .wait }
        else if let active {
            switch active.phase {
            case .queued: next = .think
            case .waiting, .attention, .unverified: next = .wait
            case .paused, .takenOver: next = .pause
            default: next = agent?.phase == .thinking ? .think : .busy
            }
        } else if agent?.isRunning == true || live.busy || recording { next = .busy }
        if let recent = value.latest, recent.id != terminalID {
            terminalID = recent.id
            if next == .idle, Date().timeIntervalSince(recent.updatedAt) < 4 {
                if recent.phase == .verified { next = .happy }
                if recent.phase == .failed || recent.phase == .unverified { next = .sad }
                reaction?.cancel()
                reaction = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    self?.refresh()
                }
            }
        }
        let count = value.rows.count
        let activity = [listening ? "Mic" : "", recording ? "REC" : "", shared ? "Live" : ""]
            .filter { !$0.isEmpty }.joined(separator: " ")
        let suffix = [activity, count > 0 ? String(count) : ""].filter { !$0.isEmpty }.joined(separator: " ")
        let label = ["Clinqy", next.label, listening ? "Microphone on" : "", recording ? "Recording" : "",
                     shared ? "Window shared" : "", count == 0 ? "" : "\(count) tasks"].filter { !$0.isEmpty }.joined(separator: ", ")
        item?.button?.title = suffix.isEmpty ? "" : " " + suffix
        item?.button?.toolTip = label + " · Right-click for menu"
        item?.button?.setAccessibilityLabel(label)
        if next != mood {
            mood = next
            moodSince = ProcessInfo.processInfo.systemUptime
            paint()
        }
    }

    private func paint() {
        guard let button = item?.button else { return }
        button.image = CompanionFace.image(mood: mood, time: ProcessInfo.processInfo.systemUptime - moodSince, width: 28)
    }

    private func startClock() {
        clock?.invalidate()
        paint()
        guard !suspended, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        // The tiny menu face does not need the full-size panel's frame rate.
        let timer = Timer(timeInterval: 1.0 / 12, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.item?.button?.window?.occlusionState.contains(.visible) == true else { return }
                self.paint()
            }
        }
        timer.tolerance = 0.014
        RunLoop.main.add(timer, forMode: .common)
        clock = timer
    }

    @objc private func clicked(_ sender: NSStatusBarButton) {
        if NSApp.currentEvent?.type == .rightMouseUp || NSApp.currentEvent?.modifierFlags.contains(.control) == true {
            panel?.close()
            fallback?.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.minY), in: sender)
        } else { toggle(relativeTo: sender) }
    }

    func toggle(relativeTo view: NSView? = nil) {
        guard !suspended, !Safety.screenLocked, let anchor = view ?? item?.button else { return }
        if panel?.isShown == true { panel?.close(); return }
        provider = Provider.current
        notice = ""
        refresh()
        let pop = NSPopover()
        pop.delegate = self
        pop.behavior = .transient
        pop.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        pop.appearance = NSAppearance(named: .darkAqua)
        let screen = anchor.window?.screen?.visibleFrame.size ?? CGSize(width: 900, height: 700)
        let size = NSSize(width: min(400, screen.width - 26),
                          height: min(snapshot?.rows.isEmpty == false ? 548 : 464, screen.height - 50))
        let view = CompanionCenterView(center: self).frame(width: size.width, height: size.height)
        pop.contentViewController = NSHostingController(rootView: view)
        // Position using the final size. Waiting for SwiftUI's first layout can
        // grow the popover upwards, placing the header behind the menu bar.
        pop.contentSize = size
        panel = pop
        pop.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        pop.contentViewController?.view.window?.makeKey()
    }

    func popoverDidClose(_ notification: Notification) {
        if let closing = notification.object as? NSPopover, closing === panel { panel = nil }
    }

    func close() { panel?.close() }

    func visit(_ destination: Destination) {
        guard !suspended, !Safety.screenLocked else { return }
        if destination == .chats, !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            transfer(sendNow: false)
            return
        }
        close()
        navigate(destination)
    }

    func submit() { transfer(sendNow: true) }

    private func transfer(sendNow: Bool) {
        let request = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !suspended, !Safety.screenLocked, !request.isEmpty else { return }
        guard request.count <= 12_000, Secrets.mask(request) == request else {
            notice = "Remove credentials or shorten your request before sending."
            return
        }
        if sendNow {
            let current = Provider.current
            guard !Provider.resolvingAutomaticChoice, current == provider else {
                provider = current
                notice = "The provider is changing. Check the account before sending again."
                return
            }
            guard current.isConfigured else { notice = "Connect \(current.displayName) in Dashboard first."; return }
        }
        guard Voice.shared.draftOwner == nil else { notice = "Finish dictation before sending."; return }
        if handoff(request, act, sendNow) { draft = ""; act = false; close() }
        else { notice = "Couldn’t create a chat. Your draft is still here." }
    }

    func perform(_ action: CompanionTasks.Action, on row: CompanionTasks.Row) {
        guard !suspended, !Safety.screenLocked else { return }
        if CompanionTasks.perform(action, on: row, stop: stop) {
            notice = ""
            if action == .takeOver { close() }
        } else { notice = "This task changed. Review its latest status before trying again." }
        refresh()
    }

    func toggleFloating() {
        guard !PlaybackMode.enabled else { return }
        floating.toggle()
        UserDefaults.standard.set(floating, forKey: Self.floatingKey)
        placeBubble()
    }

    func placeBubble() {
        guard !PlaybackMode.enabled, !suspended, floating, !Safety.screenLocked else { bubble?.orderOut(nil); return }
        if let bubble, bubble.screen != nil { bubble.orderFrontRegardless(); return }
        let screen = item?.button?.window?.screen ?? NSScreen.main
        guard let area = screen?.visibleFrame else { return }
        let panel = NSPanel(contentRect: NSRect(x: area.maxX - 114, y: area.maxY - 120, width: 84, height: 58),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.contentView = FloatingCompanionView(center: self)
        bubble = panel
        panel.orderFrontRegardless()
    }
}

@MainActor
private final class FloatingCompanionView: NSHostingView<FloatingFace> {
    private weak var center: CompanionCenter?
    init(center: CompanionCenter) {
        self.center = center
        super.init(rootView: FloatingFace(center: center))
        setAccessibilityLabel("Open Clinqy")
    }
    @available(*, unavailable) required init(rootView: FloatingFace) { fatalError() }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override func hitTest(_ point: NSPoint) -> NSView? { bounds.contains(point) ? self : nil }
    override func mouseDown(with event: NSEvent) {
        guard let window, let follow = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) else { return }
        if follow.type == .leftMouseDragged { window.performDrag(with: event) }
        else { center?.toggle(relativeTo: self) }
    }
    override func rightMouseDown(with event: NSEvent) { center?.toggleFloating() }
}

private struct FloatingFace: View {
    @ObservedObject var center: CompanionCenter
    var body: some View { CompanionFace(mood: center.mood, width: 78) }
}

struct CompanionCenterView: View {
    @AppStorage(PlaybackMode.key) private var playback = false
    @ObservedObject var center: CompanionCenter
    @FocusState private var composing: Bool
    private var rows: [CompanionTasks.Row] { center.snapshot?.rows ?? [] }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("clinqy").font(Brand.pixel(21))
                if playback {
                    Image(systemName: "play.tv").foregroundStyle(Brand.soft)
                        .accessibilityLabel("Playback mode on").help("Playback mode is on. Manage it in Settings.")
                }
                Spacer()
                Button("Chats", systemImage: "bubble.left.and.bubble.right") { center.visit(.chats) }
                    .help("Open Chats & Agents")
                tool("Dashboard", "slider.horizontal.3") { center.visit(.dashboard) }
                tool("Close", "xmark") { center.close() }.keyboardShortcut(.cancelAction)
            }
            .font(Brand.mono(12)).padding(.horizontal, 18).padding(.vertical, 14)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(rows.isEmpty ? "Hey, \(userName)." : "\(rows.count) open task\(rows.count == 1 ? "" : "s")")
                                .font(Brand.pixel(26)).lineLimit(1).minimumScaleFactor(0.7)
                            Text(center.sharing ? "Sharing a window in Live" : rows.isEmpty ? "What can I help with?" : "Progress on this Mac")
                                .font(.callout).foregroundStyle(Brand.soft)
                        }
                        Spacer()
                        CompanionFace(mood: center.mood, width: 78, interactive: true)
                    }
                    if !rows.isEmpty {
                        ForEach(rows.prefix(4)) { row in taskCard(row) }
                        Button("All tasks & recovery", systemImage: "checklist") { center.visit(.tasks) }
                            .foregroundStyle(Brand.blue)
                    }
                    composer
                    if !center.notice.isEmpty {
                        Text(center.notice).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    }
                    if rows.isEmpty {
                        Text("Start here").font(Brand.mono(11)).foregroundStyle(Brand.soft)
                        action("Plan a Japan trip", "Draft a request for a five-day itinerary in Notes", "note.text") {
                            guard center.draft.isEmpty else {
                                center.notice = "Send or clear your draft before using a starter."
                                return
                            }
                            center.draft = "Research a five-day itinerary for Tokyo, Lake Kawaguchi and Kyoto. Save it as one new Apple Note titled “Five days in Japan” and verify all five days."
                            center.act = true
                            center.notice = "Review the request. Sending it can change apps and files."
                            composing = true
                        }
                        Divider()
                        action("Explore a codebase", "Inspect a JavaScript or TypeScript project locally", "terminal") { center.visit(.projects) }
                    }
                }.padding(18)
            }
            Divider()
            HStack(spacing: 14) {
                Button("Live", systemImage: "waveform") { center.visit(.live) }
                Button("Tasks", systemImage: "checklist") { center.visit(.tasks) }
                Spacer()
                tool("Permissions", "lock.shield") { center.visit(.permissions) }
                tool("Telegram", "paperplane") { center.visit(.telegram) }
                tool(center.floating ? "Hide floating face" : "Float on desktop",
                     center.floating ? "pin.fill" : "pin") { center.toggleFloating() }.disabled(playback)
            }.font(Brand.mono(12)).padding(.horizontal, 18).padding(.vertical, 13)
        }
        .foregroundStyle(Brand.text).buttonStyle(.plain)
        .background(Brand.bg).preferredColorScheme(.dark)
        .onAppear { composing = rows.isEmpty }
    }

    private var userName: String {
        let first = NSFullUserName().split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        return first.isEmpty || first.count > 18 ? "there" : first
    }

    private var composer: some View {
        VStack(spacing: 10) {
            TextField("Ask Clinqy anything…", text: $center.draft, axis: .vertical)
                .textFieldStyle(.plain).lineLimit(2...5).font(.system(size: 15)).focused($composing)
                // Handle Return once. A separate onSubmit also fires for Shift-Return.
                .onKeyPress(.return, phases: [.down, .repeat]) { key in
                    let editor = NSApp.keyWindow?.firstResponder as? NSTextView
                    guard editor?.hasMarkedText() != true else { return .ignored }
                    if key.modifiers.contains(.shift) || key.modifiers.contains(.option) {
                        if let editor { editor.insertText("\n", replacementRange: editor.selectedRange()) }
                    } else if key.phase == .down && key.modifiers.isDisjoint(with: [.command, .control]) {
                        center.submit()
                    }
                    return .handled
                }
                .onChange(of: center.draft) { _, _ in center.notice = "" }
            HStack(spacing: 8) {
                Button { center.visit(.provider) } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "cpu").foregroundStyle(Brand.blue)
                        Text(center.provider.displayName).lineLimit(1)
                    }
                }.help("Open AI & Model settings")
                Spacer(minLength: 0)
                Picker("Execution mode", selection: $center.act) {
                    Text("Ask").tag(false)
                    Text("Task").tag(true)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 99)
                Button(action: center.submit) {
                    Image(systemName: "arrow.up.square.fill").font(.system(size: 25))
                        .foregroundStyle(center.draft.isEmpty ? Brand.soft : Brand.blue)
                }.accessibilityLabel(center.act ? "Start task" : "Send question")
                    .disabled(center.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }.font(Brand.mono(11))
            Text(center.act ? "Can change apps and files. Background by default." : "Text reply only · Opens in a new chat")
                .font(.caption).foregroundStyle(Brand.soft).frame(maxWidth: .infinity, alignment: .leading)
        }.padding(12).background(Brand.raised, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(composing ? Brand.blue : Brand.line))
    }

    private func tool(_ name: String, _ symbol: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Image(systemName: symbol).frame(width: 20, height: 20).foregroundStyle(Brand.blue).contentShape(Rectangle())
        }.help(name).accessibilityLabel(name)
    }

    private func action(_ title: String, _ detail: String, _ icon: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            HStack(spacing: 12) {
                Image(systemName: icon).foregroundStyle(Brand.blue).frame(width: 22)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: 14, weight: .medium))
                    Text(detail).font(.caption).foregroundStyle(Brand.soft).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(Brand.soft)
            }.contentShape(Rectangle())
        }
    }

    private func taskCard(_ row: CompanionTasks.Row) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(row.title).font(.headline).lineLimit(2)
            Text(row.status).font(.callout).foregroundStyle(Brand.soft).lineLimit(3)
            if row.total > 0 {
                ProgressView(value: Double(row.verified), total: Double(row.total))
                Text("\(row.verified) of \(row.total) verified").font(Brand.mono(11))
            }
            if !row.actions.isEmpty {
                HStack {
                    ForEach(row.actions, id: \.rawValue) { action in
                        Button(action.label) { center.perform(action, on: row) }
                            .foregroundStyle(action == .stop ? Color.red : Brand.blue)
                    }
                }.font(Brand.mono(12, .medium))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(12)
        .background(Brand.raised, in: RoundedRectangle(cornerRadius: 8))
    }
}
