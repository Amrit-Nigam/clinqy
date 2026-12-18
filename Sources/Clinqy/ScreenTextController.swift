import AppKit
import ScreenCaptureKit
@preconcurrency import Vision
import SwiftUI

/// One explicit drag, one display, one in-memory image. No workspace or pasteboard
/// changes until the user reviews the text and chooses a destination.
@MainActor
final class ScreenTextController: NSObject, NSWindowDelegate {
    static let shared = ScreenTextController()
    private var overlays: [NSPanel] = []
    private var review: NSPanel?
    private var pending: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var ticket = UUID()
    private weak var workspace: WorkspaceController?
    private var question = ""

    @discardableResult
    func start(_ controller: WorkspaceController, question: String) -> Bool {
        guard !Safety.screenLocked else { return false }
        if let review {
            NSApp.activate()
            review.makeKeyAndOrderFront(nil)
            return question.isEmpty
        }
        guard overlays.isEmpty, pending == nil else { return false }
        if PlaybackMode.enabled {
            workspace = controller
            show(problem: PlaybackMode.hint)
            return true
        }
        self.workspace = controller
        self.question = String(question.prefix(2000))
        let current = ticket
        pending = Task { [weak self] in
            // Let the command bar return focus and remove its window before picking.
            try? await Task.sleep(for: .milliseconds(160))
            guard let self, current == ticket, !Task.isCancelled else { return }
            pending = nil
            guard !Safety.screenLocked else { close(); return }
            guard Safety.secureInputBlock() == nil else {
                show(problem: "Finish using the protected field before selecting screen text.")
                return
            }
            guard CGPreflightScreenCaptureAccess() else {
                show(problem: "Allow Screen Recording for Clinqy in System Settings, then try again. You may need to quit and reopen Clinqy.", needsPermission: true)
                return
            }
            showPicker()
        }
        return true
    }

    private func showPicker() {
        NSApp.activate()
        for screen in NSScreen.screens {
            guard let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value else { continue }
            let overlay = ScreenTextOverlay(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            overlay.setFrame(screen.frame, display: false)
            overlay.isOpaque = false
            overlay.backgroundColor = .clear
            overlay.hasShadow = false
            overlay.isReleasedWhenClosed = false
            overlay.hidesOnDeactivate = false
            overlay.level = .statusBar
            overlay.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
            let picker = ScreenTextPicker(frame: NSRect(origin: .zero, size: screen.frame.size))
            picker.cancel = { [weak self] in self?.close() }
            picker.chosen = { [weak self, weak overlay] rect in
                guard let self, let overlay, self.overlays.contains(overlay) else { return }
                self.capture(rect, displayID: id, screen: screen, overlay: overlay)
            }
            overlay.contentView = picker
            overlays.append(overlay)
            overlay.orderFrontRegardless()
            if screen.frame.contains(NSEvent.mouseLocation) { overlay.makeKey() }
            overlay.makeFirstResponder(picker)
        }
        guard !overlays.isEmpty else { show(problem: "No display is available. Try again after reconnecting it."); return }
        if !overlays.contains(where: { $0.isKeyWindow }) { overlays.first?.makeKey() }
        NotificationCenter.default.addObserver(self, selector: #selector(cancelPicking), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(cancelPicking), name: NSApplication.didResignActiveNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(cancelPicking),
                                                          name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        let current = ticket
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(60))
            if !Task.isCancelled, self?.ticket == current { self?.close() }
        }
    }

    @objc private func cancelPicking(_ notification: Notification) {
        if !overlays.isEmpty { close() }
    }

    private func capture(_ rect: CGRect, displayID: CGDirectDisplayID, screen: NSScreen, overlay: NSPanel) {
        guard pending == nil else { return }
        guard let region = ScreenTextRegion(selection: rect, display: screen.frame.size, scale: screen.backingScaleFactor) else {
            (overlay.contentView as? ScreenTextPicker)?.retry()
            return
        }
        guard !Safety.screenLocked, Safety.secureInputBlock() == nil else { close(); return }
        let current = ticket
        // Picking and reading have separate deadlines. A late drag still gets a full OCR attempt.
        timeout?.cancel()
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(25))
            guard let self, !Task.isCancelled, ticket == current else { return }
            ticket = UUID()
            pending?.cancel()
            show(problem: "Reading took too long. Try selecting a smaller area.")
        }
        let windowID = CGWindowID(overlay.windowNumber)
        let originalFrame = screen.frame
        for panel in overlays { (panel.contentView as? ScreenTextPicker)?.reading = true }
        pending = Task { [weak self] in
            guard let self, current == ticket, !Task.isCancelled, !PlaybackMode.enabled else { return }
            do {
                let available = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard current == ticket, !Task.isCancelled else { return }
                guard !Safety.screenLocked, Safety.secureInputBlock() == nil else { close(); return }
                guard let display = available.displays.first(where: { $0.displayID == displayID }),
                      screen.frame == originalFrame, overlay.frame == originalFrame,
                      let picker = available.windows.first(where: { $0.windowID == windowID && $0.owningApplication?.processID == ProcessInfo.processInfo.processIdentifier }) else {
                    show(problem: "The display changed. Select the text again.")
                    return
                }
                let filter = SCContentFilter(display: display, excludingWindows: [picker])
                let config = SCStreamConfiguration()
                config.sourceRect = region.rect
                config.width = region.width
                config.height = region.height
                config.showsCursor = false
                let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                guard current == ticket, !Task.isCancelled else { return }
                guard !Safety.screenLocked, Safety.secureInputBlock() == nil else { close(); return }
                let request = VNRecognizeTextRequest()
                let worker = Task.detached(priority: .userInitiated) { WorkspaceDocuments.recognize(image, request: request) }
                let raw = await withTaskCancellationHandler { await worker.value } onCancel: {
                    worker.cancel()
                    request.cancel()
                }
                guard current == ticket, !Task.isCancelled else { return }
                guard !raw.isEmpty else {
                    show(problem: "No readable text found. Try a larger area or zoom in first.")
                    return
                }
                let masked = Secrets.mask(raw)
                guard masked.count <= 20000 else {
                    show(problem: "This area has more than 20,000 characters. Select a smaller part.")
                    return
                }
                show(image: image, text: masked, redacted: raw != masked, screen: screen)
            } catch {
                if current == ticket && !Task.isCancelled {
                    show(problem: "Clinqy couldn’t read this area. Check Screen Recording access and try again.")
                }
            }
        }
    }

    private func show(image: CGImage? = nil, text: String = "", redacted: Bool = false, problem: String? = nil,
                      needsPermission: Bool = false, screen: NSScreen? = nil) {
        pending = nil
        removePicker()
        guard !Safety.screenLocked, let workspace else { close(); return }
        let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 570, height: problem == nil ? 535 : 230),
                            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: true)
        panel.title = "Read from Screen"
        panel.isReleasedWhenClosed = false
        panel.sharingType = .none
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.delegate = self
        panel.contentMinSize = NSSize(width: 480, height: problem == nil ? 445 : 205)
        review = panel
        let initial = question
        let view = ScreenTextReview(image: redacted ? nil : image, text: text, question: initial, redacted: redacted,
                                    problem: problem, needsPermission: needsPermission, controller: workspace,
                                    retry: { [weak self, weak workspace] in
            self?.close()
            if let workspace { self?.start(workspace, question: initial) }
        }, dismiss: { [weak self] in self?.close() })
        panel.contentView = NSHostingView(rootView: view)
        if let frame = screen?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.midY - panel.frame.height / 2))
        } else { panel.center() }
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
    }

    private func removePicker() {
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self, name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        timeout?.cancel()
        timeout = nil
        for panel in overlays { panel.orderOut(nil); panel.contentView = nil; panel.close() }
        overlays = []
    }

    func windowWillClose(_ notification: Notification) {
        if let panel = notification.object as? NSPanel, panel === review {
            panel.delegate = nil
            panel.contentView = nil
            review = nil
            close()
        }
    }

    func close() {
        ticket = UUID()
        pending?.cancel()
        pending = nil
        removePicker()
        review?.delegate = nil
        review?.contentView = nil
        review?.close()
        review = nil
        question = ""
        workspace = nil
    }
}

private final class ScreenTextOverlay: NSPanel {
    // The picker works in display coordinates, including areas behind the menu bar and Dock.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { ScreenTextController.shared.close() }
}

private final class ScreenTextPicker: NSView {
    var chosen: ((CGRect) -> Void)?
    var cancel: (() -> Void)?
    private var start: CGPoint?
    private var box: CGRect?
    private var tooSmall = false
    var reading = false { didSet { needsDisplay = true } }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }
    override func cancelOperation(_ sender: Any?) { cancel?() }
    override func rightMouseDown(with event: NSEvent) { cancel?() }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { cancel?() } else { super.keyDown(with: event) }
    }

    func retry() { tooSmall = true; box = nil; start = nil; needsDisplay = true }
    override func mouseDown(with event: NSEvent) {
        guard !reading else { return }
        window?.makeKey()
        start = convert(event.locationInWindow, from: nil)
        box = nil
        tooSmall = false
        needsDisplay = true
    }
    override func mouseDragged(with event: NSEvent) {
        guard !reading, let start else { return }
        let end = convert(event.locationInWindow, from: nil)
        box = CGRect(x: start.x, y: start.y, width: end.x - start.x, height: end.y - start.y).standardized.intersection(bounds)
        needsDisplay = true
    }
    override func mouseUp(with event: NSEvent) {
        guard !reading, start != nil else { return }
        mouseDragged(with: event)
        start = nil
        if let box { chosen?(box) } else { retry() }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.32).setFill()
        bounds.fill(using: .copy)
        if let box, !box.isNull {
            NSColor.black.withAlphaComponent(0.01).setFill()
            box.fill(using: .copy)
            NSColor.white.setStroke()
            let outline = NSBezierPath(rect: box.insetBy(dx: -1, dy: -1))
            outline.lineWidth = 1.5
            outline.stroke()
        }
        if box != nil && !reading { return }
        let prompt = reading ? "Reading on this Mac…   ·   Esc to cancel" :
            tooSmall ? "Drag over a larger area   ·   Esc to cancel" : "Drag over text to read it on this Mac   ·   Esc to cancel"
        let label = NSAttributedString(string: prompt, attributes: [.font: NSFont.systemFont(ofSize: 15, weight: .medium),
                                                                   .foregroundColor: NSColor.white])
        let text = CGRect(x: bounds.midX - label.size().width / 2, y: bounds.maxY - 116,
                          width: label.size().width, height: label.size().height)
        NSColor.black.withAlphaComponent(0.82).setFill()
        NSBezierPath(roundedRect: text.insetBy(dx: -18, dy: -12), xRadius: 15, yRadius: 15).fill()
        label.draw(in: text)
    }
}
