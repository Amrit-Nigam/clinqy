import AppKit

struct WorkspaceThread {
    enum Mode: String { case act }
    var id = UUID(), name = "Work", mode = Mode.act
    var unread = false, archived = false, busy = false, background = false
}

@MainActor final class Agent {
    var input = "/"
    var isRunning = false, newTaskMode = false
    var question: String?
}

@main struct CommandPresentationTests {
    @MainActor static func main() {
        let keys = CommandShortcutKeys()
        let agent = Agent()
        var count = 0
        func check(_ ok: Bool, _ note: String) { precondition(ok, note); count += 1 }
        func press(_ code: UInt16, _ modifiers: NSEvent.ModifierFlags = []) -> Bool {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                        timestamp: 0, windowNumber: 0, context: nil, characters: "",
                                        charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!
            return keys.handle(event, agent: agent)
        }
        func show(_ value: String) {
            agent.input = value
            keys.display(CommandChoice.matches(value, chats: [WorkspaceThread()]), for: value)
        }
        show("/")
        check(press(126) && keys.index == keys.choices.count - 1, "wrap up")
        check(press(125) && keys.index == 0, "wrap down")
        check(!press(125, .shift) && !press(48, .command), "modified keys stay native")
        show("/li")
        check(press(48) && agent.input == "/live", "complete Live without submission")
        check(!press(126), "reject stale rows")
        show("/ask text")
        check(!press(126) && !press(48), "native text navigation")
        show("@Wo")
        check(press(48) && agent.input == "@Work: ", "complete chat mention")
        show("/dr")
        agent.question = "question"
        check(!press(48), "hands off while answering")
        agent.newTaskMode = true
        check(press(48) && agent.input == "/draft ", "separate task owns shortcuts")
        keys.clear()
        check(!press(48), "hidden rows never capture input")
        check(CommandPresentation.summon("Control+Shift+Cmd") == "⌃⇧⌘", "custom summon")
        check(CommandPresentation.summon(nil) == "⌃⌥", "default summon")
        for link in ["file:///tmp/x", "clinqy://permissions", "custom:action", "https://user:pass@example.com",
                     "javascript:void(0)", "http://", "/path", "", "https://a b"] {
            check(CommandPresentation.webLink(link) == nil, "invalid web destination")
        }
        check(CommandPresentation.webLink("https://example.com/a?b=1")?.host == "example.com", "valid link")
        print("PASS: \(count) command navigation and result presentation checks")
    }
}
