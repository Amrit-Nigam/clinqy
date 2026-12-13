import AppKit
import ApplicationServices
import SwiftUI

@MainActor
struct DictationTarget {
    private let pid: pid_t
    private let window: AXUIElement
    private let field: AXUIElement
    private let role: String
    private let state: DictationFieldState

    private static func value<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? T
    }

    static func capture() -> Self? {
        guard !Safety.screenLocked, Safety.secureInputBlock() == nil, AXIsProcessTrusted(),
              let app = NSWorkspace.shared.frontmostApplication, let bundle = app.bundleIdentifier?.lowercased(),
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        let excluded = ["terminal", "iterm", "wezterm", "alacritty", "ghostty", "warp", "kitty", "scripteditor", "console", "hyperterm", "password", "keychain"]
        guard !excluded.contains(where: bundle.contains) else { return nil }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.20)
        guard let field: AXUIElement = value(root, kAXFocusedUIElementAttribute),
              let window: AXUIElement = value(root, kAXFocusedWindowAttribute),
              let owner: AXUIElement = value(field, kAXWindowAttribute), CFEqual(owner, window),
              let role: String = value(field, kAXRoleAttribute), [kAXTextFieldRole, kAXTextAreaRole].contains(role),
              value(field, kAXFocusedAttribute) == true, value(field, kAXEnabledAttribute) != false else { return nil }
        let subrole: String = value(field, kAXSubroleAttribute) ?? ""
        guard subrole != kAXSecureTextFieldSubrole, subrole != "AXSearchField", value(field, "AXProtectedContent") != true else { return nil }
        let description = [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute, kAXIdentifierAttribute]
            .compactMap { value(field, $0) as String? }.joined(separator: " ").lowercased()
        let sensitive = ["address bar", "urlbar", "url field", "location bar", "omnibox", "search or enter", "search or type", "secure", "password", "passcode", "one-time", "terminal", "command line", "shell prompt"]
        guard !sensitive.contains(where: description.contains) else { return nil }
        // Browser chrome and embedded terminals can present as ordinary text fields.
        let browser = ["safari", "chrome", "chromium", "brave", "firefox", "edgemac", "thebrowser", "vivaldi", "opera", "browser"].contains(where: bundle.contains)
        var insidePage = false
        var parent: AXUIElement? = field
        for _ in 0..<20 {
            guard let node = parent else { break }
            let ancestor: String = value(node, kAXRoleAttribute) ?? ""
            if ancestor == kAXToolbarRole { return nil }
            if ancestor == "AXWebArea" { insidePage = true; break }
            if ancestor == kAXWindowRole { break }
            parent = value(node, kAXParentAttribute)
        }
        guard !browser || insidePage else { return nil }
        var writable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(field, kAXSelectedTextAttribute as CFString, &writable) == .success,
              writable.boolValue, let range = AXEngine.selection(of: field), let text = AXEngine.textValue(of: field),
              let state = DictationFieldState(text: text, selection: range) else { return nil }
        return Self(pid: app.processIdentifier, window: window, field: field, role: role, state: state)
    }

    func matchesSelection(_ selected: String, app: NSRunningApplication?) -> Bool {
        guard app?.processIdentifier == pid, let value = AXEngine.textValue(of: field) else { return false }
        return state.matchesSelection(in: value, selected: selected)
    }

    /// A nil reason means a verified insertion. An unconfirmed write must never be retried.
    func insert(_ words: String) -> String? {
        guard let live = Self.capture(), pid == live.pid, role == live.role,
              CFEqual(window, live.window), CFEqual(field, live.field), state == live.state,
              let current = AXEngine.textValue(of: field), let expected = state.replaced(in: current, by: words),
              AXEngine.selection(of: field) == state.selection, !Safety.screenLocked,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              Self.value(field, kAXFocusedAttribute) == true, Safety.secureInputBlock() == nil else {
            return "The field, selection or text changed. Nothing was inserted."
        }
        let status = AXUIElementSetAttributeValue(field, kAXSelectedTextAttribute as CFString, words as CFString)
        if AXEngine.textValue(of: field)?.utf8.elementsEqual(expected.utf8) == true { return nil }
        if status == .success || status == .cannotComplete {
            return "The app didn’t confirm the change. Check the field before using this copy."
        }
        return "This app didn’t accept the change. You can copy the text here."
    }
}

/// Local recovery for apps that don't expose a verifiable selection. Nothing is copied
/// until the user chooses Copy. The window keeps no history and disappears on lock.
@MainActor final class DictationReview: NSWindowController, NSWindowDelegate {
    static let shared = DictationReview()
    private var timer: Timer?

    private init() {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 490, height: 300),
                            styleMask: [.titled, .closable, .resizable, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.title = "Clinqy Dictation"
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.sharingType = .none
        panel.contentMinSize = NSSize(width: 390, height: 240)
        panel.level = .floating
        super.init(window: panel)
        panel.delegate = self
    }
    required init?(coder: NSCoder) { fatalError() }

    func present(_ text: String, reason: String) {
        guard let window, !Safety.screenLocked else { return }
        window.contentView = NSHostingView(rootView: DictationReviewView(words: text, reason: reason) { [weak self] in self?.close() })
        window.center()
        window.makeKeyAndOrderFront(nil)
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { if Safety.screenLocked { self?.close() } }
        }
    }

    func windowWillClose(_ notification: Notification) {
        timer?.invalidate()
        timer = nil
        window?.contentView = nil
    }
}

private struct DictationReviewView: View {
    @State var words: String
    let reason: String
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Label(reason, systemImage: "waveform").foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $words).font(.system(size: 15)).lineSpacing(3)
                .scrollContentBackground(.hidden).padding(9)
                .background(WorkspacePalette.paper, in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(WorkspacePalette.line))
            HStack {
                Button("Dismiss", action: dismiss).keyboardShortcut(.cancelAction)
                Spacer()
                Button("Copy text") {
                    guard !Safety.screenLocked else { dismiss(); return }
                    NSPasteboard.general.clearContents()
                    if NSPasteboard.general.setString(words, forType: .string) { dismiss() }
                }
                .buttonStyle(.borderedProminent).tint(WorkspacePalette.button)
                .keyboardShortcut("c", modifiers: [.command, .shift]).disabled(words.isEmpty)
            }
        }
        .padding(18)
    }
}
