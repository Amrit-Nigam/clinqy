import AppKit
import Darwin

/// The menu app owns one shared workspace, scheduler, Telegram poller and control socket.
/// Terminal subcommands also run this executable, but they must never claim the workspace.
enum DesktopLaunch {
    static let isPreview = Bundle.main.object(forInfoDictionaryKey: "ClinqyLocalPreview") as? Bool == true
    private static let identifier = "com.amritnigam.clinqy"

    static var running: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: identifier).first {
            $0.processIdentifier != getpid() && !$0.isTerminated && $0.activationPolicy != .prohibited
        }
    }

    static func matches(_ url: URL?, bundle: Bundle = .main) -> Bool {
        guard bundle.bundleURL.pathExtension == "app", bundle.bundleIdentifier == identifier else { return true }
        return url?.resolvingSymlinksInPath().standardizedFileURL.path ==
            bundle.bundleURL.resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// A preview can be waiting for the user at its startup dialog. CLI tools must
    /// never open it implicitly or send an operation to another copy with the same ID.
    static var relayIssue: String? {
        let app = running
        if let app, !matches(app.bundleURL) {
            return "A different copy of Clinqy is open. Quit it and open the copy that contains this command."
        }
        if isPreview && app?.isFinishedLaunching != true {
            return "Open this Clinqy preview and confirm startup before using its desktop commands."
        }
        return nil
    }

    // Launch Services can report a preview as launched while its startup sheet is
    // waiting for a decision. Only the read-only status query may be retried.
    static func retryStatus(poll: Int, preview: Bool, originalPID: pid_t?, currentPID: @autoclosure () -> pid_t?) -> Bool {
        preview && (poll == 8 || poll == 32) && originalPID != nil && originalPID == currentPID()
    }

    static var noStatusMessage: String {
        if let issue = relayIssue { return issue }
        if isPreview { return "The preview didn’t respond. Choose Open preview in its startup window, wait for the dashboard or menu icon, then try again." }
        return "Clinqy didn’t respond. Open the matching copy of Clinqy, wait for its menu icon, then try again."
    }

    /// Target the invoking bundle, including when a preview and an installed version both exist.
    static func openArguments(url: URL? = nil, bundle: Bundle = .main) -> [String] {
        let target = bundle.bundleURL
        let app = target.pathExtension == "app" && bundle.bundleIdentifier == identifier
            ? ["-a", target.path] : ["-b", identifier]
        return ["-g"] + app + (url.map { [$0.absoluteString] } ?? [])
    }

    @MainActor private static var workspaceLock: Int32 = -1

    static func claim(in directory: URL) -> Int32 {
        let file = directory.appendingPathComponent(".clinqy-desktop.lock")
        return Darwin.open(file.path, O_RDWR | O_CREAT | O_CLOEXEC | O_EXLOCK | O_NONBLOCK | O_NOFOLLOW, 0o600)
    }

    @MainActor static func prepare() {
        guard workspaceLock == -1 else { return }
        // Older builds have no advisory lock. Check Launch Services as well.
        if running != nil { alreadyOpen() }
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Keep the descriptor for the app's lifetime. Crash and normal exit both release the lock.
        workspaceLock = claim(in: directory)
        if workspaceLock < 0 {
            if errno == EWOULDBLOCK { alreadyOpen() }
            alert("Clinqy couldn’t open its workspace", "Check that Application Support is writable, then try again.").runModal()
            exit(1)
        }
        guard isPreview else { return }
        let prompt = alert("Open the local Clinqy preview?",
                           "This build uses your usual chats and settings. If enabled, Telegram and scheduled tasks can start as soon as you continue. The preview won’t install updates or register at login.")
        prompt.addButton(withTitle: "Open preview")
        prompt.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        guard prompt.runModal() == .alertFirstButtonReturn else { exit(0) }
    }

    @MainActor private static func alreadyOpen() -> Never {
        if !CommandLine.arguments.contains("--background-launch") {
            alert("Clinqy is already open", "Both copies use the same chats, settings and background services. Quit the running copy before switching builds.").runModal()
        }
        exit(0)
    }

    @MainActor private static func alert(_ title: String, _ detail: String) -> NSAlert {
        let app = ClinqyApplication.shared
        app.setActivationPolicy(.accessory)
        let notice = NSAlert()
        notice.messageText = title
        notice.informativeText = detail
        app.activate()
        return notice
    }
}
