// A disposable AppKit window for live-native-smoke.py. No browser, clipboard or user documents.
import AppKit

let application = NSApplication.shared
application.setActivationPolicy(.regular)
let window = NSWindow(contentRect: NSRect(x: 80, y: 160, width: 415, height: 202),
                      styleMask: [.titled, .closable], backing: .buffered, defer: false)
window.title = "Clinqy Lab"
let label = NSTextField(labelWithString: "Project title")
label.frame = NSRect(x: 22, y: 155, width: 350, height: 20)
let input = NSTextField(frame: NSRect(x: 22, y: 115, width: 355, height: 28))
input.placeholderString = "Project title"
input.setAccessibilityLabel("Project title")
let result = NSTextField(labelWithString: "Waiting for preview")
result.frame = NSRect(x: 22, y: 27, width: 350, height: 25)
let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)

final class Action: NSObject {
    private var count = 0

    @objc func preview() {
        count += 1
        let text = "Result " + input.stringValue + " " + String(count)
        result.stringValue = text
        window.title = text
        try? text.write(to: folder.appendingPathComponent("result"), atomically: true, encoding: .utf8)
    }
}

let action = Action()
let button = NSButton(title: "Preview result", target: action, action: #selector(Action.preview))
button.frame = NSRect(x: 22, y: 65, width: 140, height: 33)
for view in [input, button, label, result] { window.contentView!.addSubview(view) }
window.makeKeyAndOrderFront(nil)
// Allow initial focus and first-responder notifications to settle before binding an observation.
DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) {
    try? "ready".write(to: folder.appendingPathComponent("ready"), atomically: true, encoding: .utf8)
}
let end = Date().addingTimeInterval(120)
Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
    if Date() > end || !FileManager.default.fileExists(atPath: folder.path) || FileManager.default.fileExists(atPath: folder.appendingPathComponent("stop").path) {
        NSApplication.shared.terminate(nil)
    }
}
application.run()
