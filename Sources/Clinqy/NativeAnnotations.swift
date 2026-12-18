import AppKit
import QuartzCore

struct NativeAnnotation: Sendable {
    enum Anchor: Sendable {
        case element(UIElementInfo), screenshot(CGRect)

        var isScreenshot: Bool { if case .screenshot = self { return true }; return false }

        func bounds(in window: NativeWindowObservation) -> (current: Bool, rect: CGRect?) {
            switch self {
            case .element(let target): return AXEngine.annotationBounds(of: target, in: window)
            case .screenshot(let rect):
                let clipped = rect.intersection(window.frame)
                return (true, clipped.isEmpty ? nil : clipped)
            }
        }
    }

    struct Drawing: Equatable, Sendable {
        let shape: ActionContract.AnnotationShape
        let label: String?
        let from: CGRect
        let to: CGRect?
    }

    let shape: ActionContract.AnnotationShape
    let label: String?
    let from: Anchor
    let to: Anchor?

    var usesScreenshot: Bool { from.isScreenshot || to?.isScreenshot == true }

    func resolve(in window: NativeWindowObservation) -> (current: Bool, drawing: Drawing?) {
        let start = from.bounds(in: window), end = to?.bounds(in: window)
        guard start.current, end?.current != false else { return (false, nil) }
        guard let rect = start.rect, to == nil || end?.rect != nil else { return (true, nil) }
        return (true, Drawing(shape: shape, label: label, from: rect, to: end?.rect))
    }
}

@MainActor
final class NativeAnnotationTracker {
    private var task: Task<Void, Never>?
    private var monitors: [Any] = []
    private var generation = UUID()
    private var screenshotGeneration = UUID()

    func clear() {
        generation = UUID()
        task?.cancel(); task = nil
        monitors.forEach(NSEvent.removeMonitor); monitors.removeAll()
    }

    func invalidateScreenshotAnchors() { screenshotGeneration = UUID() }

    func start(_ marks: [NativeAnnotation], in window: NativeWindowObservation,
               render: @escaping ([NativeAnnotation.Drawing]) -> Void) async -> Bool {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == window.pid else { return false }
        let initial = await Task.detached {
            guard Self.windowIsCurrent(window) else { return [NativeAnnotation.Drawing]() }
            return marks.compactMap { $0.resolve(in: window).drawing }
        }.value
        guard !Task.isCancelled, initial.count == marks.count,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == window.pid else { return false }
        clear()
        let current = generation, coordinateEpoch = screenshotGeneration
        if marks.contains(where: \.usesScreenshot) {
            let input: NSEvent.EventTypeMask = [.scrollWheel, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
            if let global = NSEvent.addGlobalMonitorForEvents(matching: input, handler: { [weak self] _ in
                MainActor.assumeIsolated { self?.invalidateScreenshotAnchors() }
            }) { monitors.append(global) }
            if let local = NSEvent.addLocalMonitorForEvents(matching: input, handler: { [weak self] event in
                MainActor.assumeIsolated { self?.invalidateScreenshotAnchors() }
                return event
            }) { monitors.append(local) }
        }
        render(initial)
        task = Task { [weak self] in
            let clock = ContinuousClock(), started = clock.now
            var active = marks, drawn = initial
            while !Task.isCancelled, clock.now - started < .seconds(20) {
                try? await Task.sleep(for: .milliseconds(125))
                guard let self, self.generation == current, !Task.isCancelled else { return }
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == window.pid else { break }
                if self.screenshotGeneration != coordinateEpoch || clock.now - started >= .seconds(4) {
                    active.removeAll(where: \.usesScreenshot)
                }
                if active.isEmpty { break }
                let targets = active
                let observed = await Task.detached {
                    guard Self.windowIsCurrent(window) else { return [(Bool, NativeAnnotation.Drawing?)]() }
                    return targets.map { mark -> (Bool, NativeAnnotation.Drawing?) in
                        let result = mark.resolve(in: window)
                        return (result.current, result.drawing)
                    }
                }.value
                guard self.generation == current, !Task.isCancelled else { return }
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == window.pid else { break }
                if observed.isEmpty { break }
                let live = zip(targets, observed).filter { mark, result in
                    result.0 && (!mark.usesScreenshot || self.screenshotGeneration == coordinateEpoch)
                }
                active = live.map(\.0)
                let next = live.compactMap { $0.1.1 }
                if drawn != next { render(next); drawn = next }
            }
            guard let self, self.generation == current, !Task.isCancelled else { return }
            self.clear()
            render([])
        }
        return true
    }

    nonisolated private static func windowIsCurrent(_ window: NativeWindowObservation) -> Bool {
        guard !Safety.screenLocked, window.staleness() == nil, let app = NSRunningApplication(processIdentifier: window.pid),
              let selected = AXEngine.selectedWindow(of: app) else { return false }
        return CFEqual(selected, window.element) || AXEngine.blockingDialog(in: selected).map { CFEqual($0, window.element) } == true
    }
}

/// An independent render pass so live annotation geometry updates never keep Buddy's animation timer awake.
@MainActor
final class NativeAnnotationLayer: CALayer {
    func draw(_ drawings: [NativeAnnotation.Drawing], inside window: CGRect, on screen: CGRect) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        sublayers = nil
        let viewport = screen.intersection(window)
        guard !drawings.isEmpty, !viewport.isEmpty, !viewport.isNull else { return }
        frame = viewport.offsetBy(dx: -screen.minX, dy: -screen.minY)
        masksToBounds = true
        let colors = [NSColor.systemBlue, .systemGreen, .systemPurple, .systemOrange]
        for (index, mark) in drawings.enumerated() where screen.contains(CGPoint(x: mark.from.midX, y: mark.from.midY)) {
            let rect = mark.from.offsetBy(dx: -viewport.minX, dy: -viewport.minY)
            let color = colors[index % colors.count]
            let path = CGMutablePath()
            let center = CGPoint(x: rect.midX, y: rect.midY)
            var labelOrigin = CGPoint(x: rect.minX, y: rect.minY - 26)
            switch mark.shape {
            case .ring, .callout: path.addEllipse(in: rect.insetBy(dx: -6, dy: -5))
            case .highlight: path.addRoundedRect(in: rect.insetBy(dx: -3, dy: -3), cornerWidth: 5, cornerHeight: 5)
            case .arrow, .line: break
            }
            if [.arrow, .line, .callout].contains(mark.shape) {
                let right = center.x < bounds.midX
                var tip = CGPoint(x: right ? rect.maxX + 5 : rect.minX - 5, y: center.y)
                var tail = CGPoint(x: max(7, min(bounds.width - 7, tip.x + (right ? 65 : -65))), y: center.y + (center.y > 65 ? -45 : 45))
                if let end = mark.to {
                    tail = center
                    tip = CGPoint(x: end.midX - viewport.minX, y: end.midY - viewport.minY)
                } else if mark.shape == .line {
                    tail = CGPoint(x: rect.minX, y: rect.maxY + 3)
                    tip = CGPoint(x: rect.maxX, y: rect.maxY + 3)
                }
                path.move(to: tail); path.addLine(to: tip)
                if mark.shape != .line {
                    let heading = atan2(tip.y - tail.y, tip.x - tail.x)
                    for delta in [-0.55, 0.55] {
                        path.move(to: CGPoint(x: tip.x - 12 * cos(heading + delta), y: tip.y - 12 * sin(heading + delta)))
                        path.addLine(to: tip)
                    }
                }
                labelOrigin = CGPoint(x: tail.x, y: tail.y - 27)
            }
            let stroke = CAShapeLayer()
            stroke.path = path; stroke.strokeColor = color.cgColor
            stroke.fillColor = mark.shape == .highlight ? color.withAlphaComponent(0.2).cgColor : nil
            stroke.lineWidth = 3; stroke.lineCap = .round; stroke.lineJoin = .round
            stroke.shadowColor = NSColor.black.cgColor; stroke.shadowRadius = 2; stroke.shadowOpacity = 0.6
            addSublayer(stroke)
            if let label = mark.label { addLabel(label, at: labelOrigin, below: rect.maxY + 7) }
        }
    }

    private func addLabel(_ label: String, at suggested: CGPoint, below: CGFloat) {
        let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let width = min(bounds.width - 8, ceil((label as NSString).size(withAttributes: [.font: font]).width) + 14)
        guard width > 14 else { return }
        let x = max(4, min(bounds.width - width - 4, suggested.x))
        let y = max(4, min(bounds.height - 24, suggested.y < 4 ? below : suggested.y))
        let background = CALayer()
        background.frame = CGRect(x: x, y: y, width: width, height: 22)
        background.backgroundColor = NSColor(red: 0.07, green: 0.15, blue: 0.25, alpha: 0.96).cgColor
        background.cornerRadius = 5
        let text = CATextLayer()
        text.frame = CGRect(x: 7, y: 3, width: width - 14, height: 16)
        text.contentsScale = contentsScale; text.foregroundColor = NSColor.white.cgColor
        text.font = font; text.fontSize = 13; text.truncationMode = .end; text.string = label
        background.addSublayer(text); addSublayer(background)
    }
}
