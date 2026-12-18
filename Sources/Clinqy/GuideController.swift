import AppKit
import SwiftUI

private final class GuidePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

struct GuideControl: Identifiable, Sendable {
    static let roleNames = [
        "AXButton": "Button", "AXCheckBox": "Checkbox", "AXRadioButton": "Radio button",
        "AXPopUpButton": "Pop-up button", "AXMenuButton": "Menu button", "AXMenuItem": "Menu item",
        "AXTab": "Tab", "AXDisclosureTriangle": "Disclosure control", "AXSegmentedControl": "Segmented control",
        "AXSlider": "Slider", "AXSwitch": "Switch", "AXLink": "Link",
        "AXTextField": "Text field", "AXTextArea": "Text area", "AXSearchField": "Search field",
        "AXComboBox": "Combo box"
    ]

    let id: Int
    let label: String
    let target: UIElementInfo
    var roleName: String { Self.roleNames[target.role] ?? "Control" }
    var description: String { roleName + " · " + label }
}

@MainActor final class GuideController: NSObject, ObservableObject, NSWindowDelegate {
    private struct Inspection {
        let window: NativeWindowObservation
        let app: String
        let provider: Provider
        let controls: [GuideControl]
    }

    /// Model indexes only refer to the list sent for that step. Keep the exact native control and window.
    private struct StepAnchor: Sendable {
        let window: NativeWindowObservation
        let control: GuideControl
    }

    static let shared = GuideController()
    weak var buddy: Buddy?
    @Published var goal = ""
    @Published private(set) var appName = ""
    @Published private(set) var walkthrough = GuideWalkthrough()
    @Published private(set) var progress: String?
    @Published private(set) var issue: String?
    @Published private(set) var activeIndex: Int?
    @Published private var inspection: Inspection?
    private var stepAnchor: StepAnchor?
    private var panel: GuidePanel?
    private var timer: Timer?
    private var working: Task<Void, Never>?
    private var generation = UUID()

    var hasInspectedWindow: Bool { inspection != nil }
    var controls: [GuideControl] { inspection?.controls ?? [] }
    var providerName: String { (inspection?.provider ?? Provider.current).displayName }
    var providerCanSuggest: Bool { inspection?.provider != .agyCLI }
    var stepControl: GuideControl? { stepAnchor?.control }
    var canAsk: Bool {
        let trimmed = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        return walkthrough.isReviewing && hasInspectedWindow && progress == nil &&
            !trimmed.isEmpty && trimmed.count <= 2000 && providerCanSuggest
    }

    func show(_ prompt: String = "") {
        guard !Safety.screenLocked else { return }
        if let panel {
            if !prompt.isEmpty && prompt != goal { reset(); goal = prompt }
            panel.orderFrontRegardless()
            return
        }
        goal = prompt
        let panel = GuidePanel(contentRect: NSRect(x: 0, y: 0, width: 362, height: 470),
                               styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
                               backing: .buffered, defer: true)
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.title = "Clinqy Guide"
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentMinSize = NSSize(width: 324, height: 390)
        panel.sharingType = .none
        panel.delegate = self
        panel.contentView = NSHostingView(rootView: GuideView(guide: self))
        self.panel = panel
        if let frame = (NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main)?.visibleFrame {
            panel.setFrameTopLeftPoint(CGPoint(x: frame.maxX - panel.frame.width - 16, y: frame.maxY - 20))
        }
        updateTarget()
        panel.orderFrontRegardless()
        timer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateTarget() }
        }
    }

    func close() { panel?.close() }

    func windowWillClose(_ notification: Notification) {
        timer?.invalidate()
        timer = nil
        panel?.contentView = nil
        panel = nil
        reset()
    }

    private var front: NSRunningApplication? {
        guard let app = NSWorkspace.shared.frontmostApplication, app.activationPolicy == .regular,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        return app
    }

    private func updateTarget() {
        guard !Safety.screenLocked else { close(); return }
        let app = front
        let name = app.map { $0.localizedName ?? "Mac app" } ?? ""
        if name != appName { appName = name }
        if let inspection, app?.processIdentifier != inspection.window.pid {
            cancel()
            self.inspection = nil
            if walkthrough.isReviewing {
                issue = "Inspect the front window to review its controls."
            }
        }
    }

    func cancel() {
        generation = UUID()
        working?.cancel()
        working = nil
        progress = nil
        buddy?.clearGuide()
        activeIndex = nil
    }

    func reset() {
        cancel()
        inspection = nil
        goal = ""
        stepAnchor = nil
        walkthrough = GuideWalkthrough()
        issue = nil
    }

    func beginReview(_ followUp: GuideWalkthrough.FollowUp) {
        walkthrough.beginReview(followUp)
        inspect()
    }

    func returnToStep() {
        cancel()
        inspection = nil
        issue = nil
        walkthrough.returnToStep()
    }

    func inspect() {
        cancel()
        inspection = nil
        issue = nil
        guard !Safety.screenLocked, let app = front else {
            issue = "Bring the app you want help with to the front."
            return
        }
        guard AXEngine.isTrusted else {
            issue = "Allow Clinqy in System Settings → Privacy & Security → Accessibility to find controls."
            return
        }
        let pid = app.processIdentifier
        let appName = app.localizedName ?? "Mac app"
        let stamp = generation
        progress = "Finding controls locally…"
        working = Task { [weak self] in
            let scan = Task.detached(priority: .userInitiated) { Self.observe(pid) }
            let snapshot = await withTaskCancellationHandler {
                await scan.value
            } onCancel: {
                scan.cancel()
            }
            guard let self, !Task.isCancelled, self.generation == stamp else { return }
            self.working = nil
            self.progress = nil
            guard self.front?.processIdentifier == pid, !Safety.screenLocked else {
                self.issue = "The front app changed. Inspect the window you want help with."
                return
            }
            guard let (window, controls) = snapshot else {
                self.issue = "Couldn’t inspect this window. Bring it forward and try again."
                return
            }
            let provider = Provider.current
            self.inspection = Inspection(window: window, app: appName, provider: provider, controls: controls)
            if provider == .agyCLI {
                self.issue = "Choose a provider that can disable tools to ask for written steps."
            }
        }
    }

    nonisolated private static func observe(_ pid: pid_t) -> (NativeWindowObservation, [GuideControl])? {
        guard let app = NSRunningApplication(processIdentifier: pid),
              let window = NativeWindowObservation.capture(app, followAttachedSheet: true) else { return nil }
        let elements = AXEngine.elements(of: app, window: window, limit: 220)
        var controls = [GuideControl]()
        for element in elements where GuideControl.roleNames[element.role] != nil && element.enabled != false {
            guard !Task.isCancelled else { return nil }
            let ax = element.element
            let subrole: String = AXEngine.attribute(ax, kAXSubroleAttribute) ?? ""
            guard subrole != kAXSecureTextFieldSubrole, AXEngine.attribute(ax, "AXProtectedContent") != true else { continue }
            // The AX engine's fallback label can contain an edit field's current value.
            let titles: [String] = [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute]
                .compactMap { AXEngine.attribute(ax, $0) as String? }
            guard let label = titles.first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
                  label.count <= 80, !label.contains("@"), !label.contains("://"), label.rangeOfCharacter(from: .newlines) == nil,
                  Secrets.mask(label) == label,
                  AXEngine.annotationBounds(of: element, in: window).rect != nil else { continue }
            controls.append(GuideControl(id: controls.count + 1, label: label, target: element))
            if controls.count >= 70 { break }
        }
        guard !Task.isCancelled, isCurrent(window) else { return nil }
        return (window, controls)
    }

    nonisolated private static func isCurrent(_ window: NativeWindowObservation) -> Bool {
        guard !Safety.screenLocked, window.staleness() == nil,
              let app = NSRunningApplication(processIdentifier: window.pid),
              let selected = AXEngine.selectedWindow(of: app) else { return false }
        return CFEqual(selected, window.element) || AXEngine.blockingDialog(in: selected).map { CFEqual($0, window.element) } == true
    }

    func point(_ index: Int) {
        guard let inspection, let control = inspection.controls.first(where: { $0.id == index }) else { return }
        highlight(StepAnchor(window: inspection.window, control: control), forStep: false)
    }

    func pointStep() {
        guard let stepAnchor else { return }
        highlight(stepAnchor, forStep: true)
    }

    private func highlight(_ anchor: StepAnchor, forStep: Bool) {
        guard !Safety.screenLocked, front?.processIdentifier == anchor.window.pid else {
            issue = forStep ? "Return to the step’s window, or choose I’m stuck." : "Inspect the front window again."
            return
        }
        cancel()
        issue = nil
        progress = "Locating \(anchor.control.label)…"
        let stamp = generation
        working = Task { [weak self] in
            let window = await Task.detached(priority: .userInitiated) { () -> NativeWindowObservation? in
                if Self.isCurrent(anchor.window) { return anchor.window }
                guard let app = NSRunningApplication(processIdentifier: anchor.window.pid),
                      let refreshed = NativeWindowObservation.capture(app, followAttachedSheet: true),
                      refreshed.identity == anchor.window.identity, refreshed.windowID == anchor.window.windowID,
                      CFEqual(refreshed.element, anchor.window.element) else { return nil }
                return refreshed
            }.value
            guard let self, !Task.isCancelled, self.generation == stamp else { return }
            guard let window, !Safety.screenLocked, self.front?.processIdentifier == window.pid else {
                self.working = nil
                self.progress = nil
                self.issue = forStep ? "Return to the step’s window, or choose I’m stuck." : "The window changed. Refresh its controls."
                return
            }
            let bounds = await Task.detached(priority: .userInitiated) {
                AXEngine.annotationBounds(of: anchor.control.target, in: window)
            }.value
            guard !Task.isCancelled, self.generation == stamp else { return }
            guard let rect = bounds.rect else {
                self.working = nil
                self.progress = nil
                if bounds.current {
                    self.issue = "Scroll the app until \(anchor.control.label) is visible, then highlight it again."
                } else {
                    self.issue = forStep ? "This control changed. Choose I’m stuck to look for it again." : "This control changed. Refresh the list."
                }
                return
            }
            let shown = await self.buddy?.pointForGuide(anchor.control.target, in: window) == true
            guard !Task.isCancelled, self.generation == stamp else { return }
            self.progress = nil
            guard shown else {
                self.working = nil
                self.issue = forStep ? "The highlight is unavailable. Use the written step, or choose I’m stuck." : "The highlight is unavailable. Try refreshing the controls."
                return
            }
            self.activeIndex = anchor.control.id
            if let frame = self.panel?.frame, AXEngine.flipped(frame).contains(CGPoint(x: rect.midX, y: rect.midY)) {
                self.issue = "Move Clinqy Guide aside to reach \(anchor.control.label)."
            }
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled, self.generation == stamp else { return }
            self.activeIndex = nil
            self.working = nil
        }
    }

    func suggest() {
        guard canAsk, let inspection else { return }
        guard inspection.provider == Provider.current else {
            issue = "The provider changed. Refresh the controls to review the new provider."
            return
        }
        let goal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Secrets.mask(goal) == goal else { issue = "Remove credentials from the goal."; return }
        let walkthrough = walkthrough
        let window = inspection.window
        cancel()
        let stamp = generation
        issue = nil
        progress = "Preparing one step…"
        working = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.generation == stamp {
                    self.progress = nil
                    self.working = nil
                }
            }
            do {
                let verified = await Task.detached { Self.isCurrent(window) }.value
                guard !Task.isCancelled, self.generation == stamp else { return }
                guard verified, !Safety.screenLocked, self.front?.processIdentifier == window.pid else {
                    self.inspection = nil
                    self.issue = "The window changed. Inspect it again to review the current controls."
                    return
                }
                let labels = inspection.controls.map(\.description)
                let prompt = try GuideStep.prompt(goal: goal, app: inspection.app, previous: walkthrough.completed, labels: labels,
                                                   current: walkthrough.current, followUp: walkthrough.followUp)
                let model = Brain.defaultModel(for: inspection.provider)
                let session = try AgySession(system: GuideStep.system, model: model, provider: inspection.provider, requiresToolIsolation: true)
                defer { session.close() }
                let answer = try await session.send(prompt)
                try Task.checkCancellation()
                let stillCurrent = await Task.detached { Self.isCurrent(window) }.value
                guard !Task.isCancelled, self.generation == stamp else { return }
                guard stillCurrent, !Safety.screenLocked, self.front?.processIdentifier == window.pid else {
                    self.inspection = nil
                    self.issue = "The window changed while preparing the step. Inspect it again."
                    return
                }
                guard let step = GuideStep.parse(answer, count: labels.count) else {
                    self.issue = "The model didn’t return a usable step. Try again or highlight a control below."
                    return
                }
                self.stepAnchor = step.target.map { StepAnchor(window: window, control: inspection.controls[$0 - 1]) }
                self.walkthrough.show(step)
                self.progress = nil
                if self.stepAnchor != nil {
                    self.pointStep()
                }
            } catch {
                guard !Task.isCancelled, self.generation == stamp else { return }
                self.issue = "Couldn’t get a step. Check the model settings, then try again. Local highlighting is available."
            }
        }
    }
}
