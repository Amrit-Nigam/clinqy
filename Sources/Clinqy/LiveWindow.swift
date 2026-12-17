import AppKit

enum LiveWindow {
    @MainActor static var frontApp: NSRunningApplication? {
        let app = NSWorkspace.shared.frontmostApplication
        return app?.processIdentifier == getpid() ? nil : app
    }

    static var canShare: Bool { !PlaybackMode.enabled && CGPreflightScreenCaptureAccess() && AXEngine.isTrusted }

    struct Target: @unchecked Sendable {
        let app: NSRunningApplication
        let window: NativeWindowObservation

        init?(_ app: NSRunningApplication, pinned: NativeWindowObservation? = nil) {
            guard app.processIdentifier != getpid(), AXEngine.isTrusted, AXEngine.allowsSelectionCapture(in: app),
                  let current = NativeWindowObservation.capture(app) else { return nil }
            if let pinned {
                guard pinned.identity == current.identity, pinned.windowID == current.windowID,
                      CFEqual(current.element, pinned.element) else { return nil }
            }
            self.app = app
            window = current
        }

        func current(content: Bool = true) -> Bool {
            guard !Task.isCancelled, AXEngine.allowsSelectionCapture(in: app),
                  let selected = AXEngine.selectedWindow(of: app), AXEngine.windowID(of: selected) == window.windowID,
                  window.staleness(includeContent: content) == nil else { return false }
            return true
        }
    }

    struct Frame: @unchecked Sendable {
        let target: Target
        let capture: Screenshot.Capture
        let timestamp = ContinuousClock.now

        static func take(_ app: NSRunningApplication, pinned: NativeWindowObservation?) async -> Frame? {
            guard let target = Target(app, pinned: pinned) else { return nil }
            let window = target.window
            let size = window.frame.size
            let scale = min(1, 1280 / max(size.width, size.height))
            let w = Int(size.width * scale), h = Int(size.height * scale)
            guard w >= 16, h >= 16, let image = await Screenshot.rawImage(window: window, width: w, height: h),
                  let data = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.72]),
                  data.count <= 2_000_000, target.current() else { return nil }
            let geometry = ObservationGeometry(frame: window.frame, imageSize: CGSize(width: image.width, height: image.height))
            return Frame(target: target, capture: Screenshot.Capture(window: window, image: image, rawImage: image,
                                                                      data: data, geometry: geometry))
        }

        func point(_ x: Double, _ y: Double) async -> CGPoint? {
            guard LiveSuggestion.valid(x, y), target.current(),
                  let point = await capture.validatedScreenPoint(x: x * capture.imageSize.width, y: y * capture.imageSize.height),
                  target.current() else { return nil }
            return point
        }

        // Use the actual Accessibility label for review. Never dispatch raw coordinates.
        func control(at point: CGPoint) -> Control? {
            var hit: AXUIElement?
            guard target.current(), AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success,
                  let hit, target.window.containsElement(hit),
                  let role: String = AXEngine.attribute(hit, kAXRoleAttribute),
                  ["AXButton", "AXLink", "AXTab", "AXDisclosureTriangle"].contains(role),
                  !Safety.isSecureField(hit), AXEngine.attribute(hit, kAXEnabledAttribute) as Bool? != false,
                  let rawLabel = (AXEngine.attribute(hit, kAXTitleAttribute) as String?) ?? AXEngine.attribute(hit, kAXDescriptionAttribute),
                  let label = LiveSuggestion.safeLabel(rawLabel), !Safety.isConsequential(label),
                  RiskClassifier.classify(label: label, context: "") == nil,
                  let rect = AXEngine.elementFrame(hit), rect.contains(point) else { return nil }
            return Control(element: hit, label: label, rect: rect)
        }
    }

    struct Control: @unchecked Sendable {
        let element: AXUIElement
        let label: String
        let rect: CGRect
        func matches(_ other: Self) -> Bool { CFEqual(element, other.element) && label == other.label && rect == other.rect }
    }

    struct Result {
        let delivered: Bool
        let message: String
        init(_ success: Bool, _ text: String) { delivered = success; message = text }
    }

    @MainActor static func perform(_ command: InstantCommand, target: Target?) async -> Result {
        guard !Task.isCancelled, !Safety.screenLocked, Safety.secureInputBlock() == nil, !Background.active else {
            return Result(false, "Screen control unavailable.")
        }
        if case .openApp(let name) = command {
            guard let id = InstantCommand.apps[name], let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id),
                  let app = try? await NSWorkspace.shared.openApplication(at: url, configuration: .init()),
                  app.bundleIdentifier == id, !app.isTerminated else { return Result(false, "Couldn't open " + name) }
            return Result(true, "Opened " + name)
        }
        guard let target, target.current() else { return Result(false, "Focus the original window and try again.") }
        let app = target.app, window = target.window
        switch command {
        case .openApp: return Result(false, "Unknown app")
        case .scroll(let amount):
            guard (-3...3).contains(amount), amount != 0,
                  let event = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                      wheel1: Int32(-6 * amount), wheel2: 0, wheel3: 0) else {
                return Result(false, "Can't scroll this window.")
            }
            event.location = CGPoint(x: window.frame.midX, y: window.frame.midY)
            event.postToPid(window.pid)
        case .press(let key):
            guard Launcher.isBrowser(app), let combo = InstantCommand.shortcuts[key],
                  case .delivered = AXEngine.press(combo: combo, in: app, window: window) else {
                return Result(false, "Focus a supported browser window and try again.")
            }
        }
        return Result(true, "Sent “" + command.description + "” to " + (app.cleanName ?? "the focused window"))
    }
}
