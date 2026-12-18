import Foundation

@main struct InstantCommandTests {
    static func main() {
        var checks = 0
        func check(_ value: Bool, _ message: String) {
            precondition(value, message)
            checks += 1
        }
        for name in InstantCommand.apps.keys {
            check(InstantCommand(" Open " + name + "!") == .openApp(name), name)
            check(LiveSuggestion.decode(#"{"action":"open","name":"\#(name)"}"#) == .command(.openApp(name)), name)
        }
        for (key, value) in InstantCommand.shortcuts {
            check(InstantCommand(key) == .press(key), key)
            guard case .success = KeyChord.parse(value) else { fatalError("Invalid shortcut " + value) }
            check(LiveSuggestion.decode(#"{"action":"press","name":"\#(key)"}"#) == .command(.press(key)), key)
        }
        check(InstantCommand("Scroll DOWN.") == .scroll(1), "down")
        check(InstantCommand("scroll up") == .scroll(-1), "up")
        check(InstantCommand("open chrome") == .openApp("Google Chrome"), "alias")
        for text in ["", "open terminal", "open safari and click", "go back?", "back\nforward", "ctrl+t", "delete",
                     "scroll down 20", "open settings.app", "open /Applications/Notes.app", "open https://example.test", "/live"] {
            check(InstantCommand(text) == nil, text)
        }
        for text in [#"{"action":"open","name":"Safari","then":"delete"}"#,
                     #"{"action":"press","name":"back","amount":3}"#, #"{"action":"scroll","amount":true}"#,
                     #"{"action":"point","x":0.5,"y":0.5,"label":"    "}"#,
                     #"{"action":"click","x":0.5,"y":0.5,"label":"Continue\nDelete"}"#,
                     #"{"action":"point","x":0.5,"y":0.5,"label":"token=abcdefghijk"}"#,
                     #"{"action":"click","x":1.1,"y":0.3,"label":"x"}"#, #"{"action":"point","x":true,"y":0,"label":"x"}"#,
                     #"{"action":"press","name":"cmd+q"}"#, #"{"action":"scroll","amount":-4}"#, #"{"action":"scroll","amount":0}"#,
                     #"{"action":"open","name":"Terminal"}"#, #"{"action":"run","name":"command"}"#] {
            check(LiveSuggestion.decode(text) == nil, text)
        }
        check(LiveSuggestion.decode(#"{"action":"click","x":0.6,"y":0.1,"label":"Search"}"#) == .click(0.6, 0.1, "Search"), "review")
        check(InstantCommand.endpoint(text: "scroll up", quiet: 0.7, unchanged: 1, dictating: false), "command")
        check(!InstantCommand.endpoint(text: "scroll up", quiet: 0.1, unchanged: 1, dictating: false), "continued")
        check(!InstantCommand.endpoint(text: "scroll up", quiet: 1, unchanged: 1, dictating: true), "dictation")
        check(!InstantCommand.endpoint(text: "edit this line", quiet: 1, unchanged: 1, dictating: false), "normal")
        let start = DispatchTime.now().uptimeNanoseconds
        var count = 0
        for n in 0..<10000 {
            if InstantCommand(n % 2 == 0 ? "open Safari" : "scroll down") != nil { count += 1 }
        }
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        check(count == 10000, "all repetitions")
        print("\(checks) command checks passed. Mean parse only: \(elapsed / 10000) ns")
    }
}
