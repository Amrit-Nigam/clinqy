import SwiftUI
@testable import Clinqy

/// The wrapper provides a fresh home directory. Never connect to a provider or start a worker.
@main
@MainActor
struct CompanionCenterTests {
    static func main() throws {
        let home = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
        let files = FileManager.default
        precondition(files.homeDirectoryForCurrentUser.standardizedFileURL.path == home.path)
        precondition(home.lastPathComponent == "home" && home.path != "/home")
        let app = NSApplication.shared
        let checkMenu = CommandLine.arguments.last == "menu"
        app.setActivationPolicy(checkMenu ? .accessory : .prohibited)
        if checkMenu { app.finishLaunching() }
        Brand.registerFonts()
        let center = CompanionCenter()
        var destinations = [CompanionCenter.Destination]()
        center.navigate = { destinations.append($0) }
        center.draft = "Keep this while checking providers"
        center.visit(.provider)
        center.visit(.dashboard)
        precondition(destinations == [.provider, .dashboard] && center.draft == "Keep this while checking providers")
        center.draft = ""
        try render(CompanionCenterView(center: center), 400, 464, home, "companion")
        if checkMenu { checkPlacement(center, height: 464) }
        let guide = PermissionInstructions(name: "Accessibility", why: "Read buttons and fields in other apps, click and type",
                                           verified: false, open: {}, close: {})
        try render(guide, 324, 396, home, "guide")

        var sends = [String]()
        let workspace = WorkspaceModel(root: home.appendingPathComponent("fixture"))
        precondition(workspace.create(name: "Original", instructions: "Private", memory: "", starter: "Keep this"))
        let original = workspace.selectedID
        center.handoff = { request, act, sendNow in
            if sendNow { sends.append(request) }
            return workspace.create(name: "New chat", instructions: "", memory: "",
                                    mode: act ? .act : .ask, starter: request)
        }
        center.draft = "  "
        center.submit()
        center.draft = String(repeating: "X", count: 12_001)
        center.submit()
        precondition(sends.isEmpty && workspace.selectedID == original)
        center.draft = "  A local fixture  "
        center.submit()
        precondition(sends == ["A local fixture"] && center.draft.isEmpty)
        precondition(workspace.selected?.responseMode == .ask)
        center.act = true
        center.draft = "Review this"
        center.visit(.chats)
        precondition(sends.count == 1 && center.draft.isEmpty && !center.act)
        precondition(workspace.selected?.responseMode == .act && workspace.draft == "Review this")
        precondition(workspace.selected?.instructions == "")
        precondition(workspace.threads.first { $0.id == original }?.draft == "Keep this")
        center.handoff = { _, _, _ in false }
        center.draft = "Failed save"
        center.visit(.chats)
        precondition(center.draft == "Failed save" && !center.notice.isEmpty)

        center.draft = ""
        center.notice = ""
        let store = TaskStore.shared
        let id = store.enqueue("Plan five days in Japan", source: .mac)!
        precondition(store.start(id))
        let supervisor = RunSupervisor.shared
        supervisor.register(run: id, source: .mac, title: "Plan five days in Japan", background: true)
        store.update(id, stage: "Reviewing the sample city guides")
        center.refresh()
        let row = center.snapshot!.rows.first { $0.id == id }!
        precondition(row.phase == .running)
        try render(CompanionCenterView(center: center), 400, 548, home, "running")
        if checkMenu { checkPlacement(center, height: 548) }
        center.perform(.pause, on: row)
        precondition(supervisor.isPaused(id))
        center.perform(.takeOver, on: row)
        precondition(supervisor.state(id) == .paused && !center.notice.isEmpty)
        var stops = [UUID]()
        center.stop = { stops.append($0) }
        center.perform(.stop, on: row)
        center.perform(.stop, on: row)
        precondition(stops == [id])
        supervisor.finished(run: id)
        store.finish(id, ok: false, answer: "Stopped")
        center.suspend()
        center.handoff = { _, _, _ in fatalError("Handoff while suspended") }
        center.draft = "Wait"
        center.visit(.chats)
        center.submit()
        precondition(center.mood == .sleep && center.draft == "Wait")
        print("PASS native surfaces, chat handoff, draft preservation, stale controls, single stop and suspension")
    }

    /// Only run when explicitly requested. Exercises the real menu bar for both panel sizes.
    static func checkPlacement(_ center: CompanionCenter, height: CGFloat) {
        let item = NSStatusBar.system.statusItem(withLength: 32)
        defer { NSStatusBar.system.removeStatusItem(item) }
        let button = item.button!
        button.image = CompanionFace.image(mood: center.mood, time: 0, width: 28)
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        let screen = button.window!.screen!.visibleFrame
        center.toggle(relativeTo: button)
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        let window = NSApp.windows.first {
            $0.isVisible && $0.contentView?.bounds.size ==
                NSSize(width: min(400, screen.width - 26), height: min(height, screen.height - 50))
        }!
        let content = window.convertToScreen(window.contentView!.convert(window.contentView!.bounds, to: nil))
        precondition(screen.insetBy(dx: -1, dy: -1).contains(content), "Panel clipped: \(content) in \(screen)")
        if height == 464 { checkReturn(center, window) }
        center.close()
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        precondition(!window.isVisible)
        print("PASS menu panel is fully visible at \(content)")
    }

    /// Dispatch only to the test window, without posting system input.
    static func checkReturn(_ center: CompanionCenter, _ window: NSWindow) {
        var sends = [String]()
        let original = center.handoff
        defer { center.handoff = original }
        center.handoff = { text, act, now in
            precondition(now && !act)
            sends.append(text)
            return true
        }
        func key(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = []) {
            precondition(window.isVisible && window.isKeyWindow)
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags,
                                            timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil, characters: text,
                                            charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!
                window.sendEvent(event)
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.12))
        }
        key(0, "a")
        key(36, "\r", .shift)
        precondition(sends.isEmpty && center.draft == "a\n")
        key(11, "b")
        key(36, "\r")
        precondition(sends == ["a\nb"] && center.draft.isEmpty)
        print("PASS Shift-Return inserts a line break and Return sends exactly once")
    }

    static func render<Content: View>(_ body: Content, _ w: CGFloat, _ h: CGFloat,
                                      _ home: URL, _ name: String) throws {
        let view = NSHostingView(rootView: body.frame(width: w, height: h))
        let window = NSWindow(contentRect: NSRect(x: -5000, y: 0, width: w, height: h),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.42))
        let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: rep)
        precondition(rep.pixelsWide >= Int(w) && rep.pixelsHigh >= Int(h))
        try rep.representation(using: .png, properties: [:])!.write(to: home.appendingPathComponent(name + ".png"))
        window.orderOut(nil)
    }
}
