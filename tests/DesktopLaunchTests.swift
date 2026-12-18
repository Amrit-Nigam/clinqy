import AppKit
import Darwin

/// No application is launched. Test the lock using an isolated directory and a dummy bundle.
@main
enum DesktopLaunchTests {
    static func main() throws {
        let fm = FileManager.default
        func retries(_ preview: Bool, _ first: pid_t?, _ next: pid_t?) -> [Int] {
            (0..<60).filter { DesktopLaunch.retryStatus(poll: $0, preview: preview, originalPID: first, currentPID: next) }
        }
        precondition(retries(true, 42, 42) == [8, 32])
        precondition(retries(true, 42, 43).isEmpty && retries(true, nil, nil).isEmpty)
        precondition(retries(false, 42, 42).isEmpty && retries(true, 42, nil).isEmpty)
        let root = fm.temporaryDirectory.appendingPathComponent("Clinqy-Launch-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }

        let first = DesktopLaunch.claim(in: root)
        precondition(first >= 0 && fcntl(first, F_GETFD) & FD_CLOEXEC != 0)
        let other = DesktopLaunch.claim(in: root)
        precondition(other < 0 && errno == EWOULDBLOCK)
        close(first)
        let reopened = DesktopLaunch.claim(in: root)
        precondition(reopened >= 0)
        close(reopened)
        let lock = root.appendingPathComponent(".clinqy-desktop.lock")
        let moved = root.appendingPathComponent("old-lock")
        try fm.moveItem(at: lock, to: moved)
        try fm.createSymbolicLink(at: lock, withDestinationURL: moved)
        precondition(DesktopLaunch.claim(in: root) < 0)

        let app = root.appendingPathComponent("Clinqy Local.app")
        let contents = app.appendingPathComponent("Contents")
        try fm.createDirectory(at: contents, withIntermediateDirectories: true)
        let info = ["CFBundleIdentifier": "com.amritnigam.clinqy", "CFBundlePackageType": "APPL"]
        try PropertyListEncoder().encode(info).write(to: contents.appendingPathComponent("Info.plist"))
        let bundle = Bundle(url: app)!
        let alias = root.appendingPathComponent("Linked.app")
        try fm.createSymbolicLink(at: alias, withDestinationURL: app)
        precondition(DesktopLaunch.matches(alias, bundle: bundle))
        precondition(!DesktopLaunch.matches(root.appendingPathComponent("Other.app"), bundle: bundle))
        precondition(!DesktopLaunch.matches(nil, bundle: bundle))
        let url = URL(string: "clinqy://status?id=sample")!
        precondition(DesktopLaunch.openArguments(bundle: bundle) == ["-g", "-a", app.path])
        precondition(DesktopLaunch.openArguments(url: url, bundle: bundle) == ["-g", "-a", app.path, url.absoluteString])
        precondition(DesktopLaunch.openArguments() == ["-g", "-b", "com.amritnigam.clinqy"])
        print("PASS: desktop ownership, release, symlink refusal, bundle and URL routing")
    }
}
