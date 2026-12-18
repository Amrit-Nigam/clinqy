import AppKit
import SwiftUI

/// A separate read-only surface. No clipboard, chat history, model or task mirroring.
@MainActor
final class ProjectWalkthrough: NSObject, NSWindowDelegate, ObservableObject {
    static let shared = ProjectWalkthrough()
    @Published private(set) var result: ProjectOverview?
    @Published private(set) var failure: String?
    private var window: NSWindow?
    private var picker: NSOpenPanel?
    private var worker: Task<ProjectOverview, Error>?
    private var request = UUID()

    func open() {
        NSApp.activate(ignoringOtherApps: true)
        if let picker { picker.makeKeyAndOrderFront(nil); return }
        if let window { window.makeKeyAndOrderFront(nil); return }
        choose()
    }

    fileprivate func choose() {
        guard picker == nil else { return }
        let panel = NSOpenPanel()
        panel.title = "Explore a JavaScript or TypeScript project"
        panel.message = "Choose the folder containing package.json. Clinqy checks the manifest, a likely entry file and nearby imports on this Mac. Nothing runs or goes to a model."
        panel.prompt = "Read project"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.canCreateDirectories = false
        picker = panel
        let finished: (NSApplication.ModalResponse) -> Void = { [weak self, weak panel] response in
            guard let self, let panel, self.picker === panel else { return }
            self.picker = nil
            if response == .OK, let folder = panel.url { self.inspect(folder) }
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: finished) }
        else { panel.begin(completionHandler: finished) }
    }

    private func inspect(_ folder: URL) {
        worker?.cancel()
        let id = UUID()
        request = id
        result = nil
        failure = nil
        if window == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 630, height: 595),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                  backing: .buffered, defer: false)
            window.title = "Clinqy · Project walkthrough"
            window.contentMinSize = NSSize(width: 440, height: 330)
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = NSHostingView(rootView: ProjectOverviewView(model: self))
            window.center()
            self.window = window
        }
        window?.makeKeyAndOrderFront(nil)
        let job = Task.detached(priority: .userInitiated) { try ProjectWalkthroughReader.inspect(folder) }
        worker = job
        Task { [weak self] in
            let outcome = await job.result
            guard let self, self.request == id, self.window != nil else { return }
            self.worker = nil
            switch outcome {
            case .success(let result): self.result = result
            case .failure(let error):
                self.failure = (error as? ProjectWalkthroughReader.Failure)?.rawValue ?? "Couldn’t read the selected project."
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        request = UUID()
        worker?.cancel()
        worker = nil
        picker?.cancel(nil)
        picker = nil
        window = nil
        result = nil
        failure = nil
    }
}

private struct ProjectOverviewView: View {
    @ObservedObject var model: ProjectWalkthrough
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label("Local · Read only", systemImage: "lock").foregroundStyle(Brand.green)
                Spacer()
                Button("[ Choose folder… ]") { model.choose() }
            }
            .font(Brand.mono(12, .medium)).padding(20)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let summary = model.result {
                        Text(verbatim: summary.folder.lastPathComponent).font(Brand.pixel(30))
                        Text(verbatim: summary.folder.path).font(Brand.mono(11)).foregroundStyle(Brand.soft)
                        if let entry = summary.entry {
                            Text(verbatim: (summary.declared ? "Declared entry · " : "Possible entry · ") + entry)
                                .font(.system(size: 16, weight: .semibold))
                        } else {
                            Text("No conventional entry file found in the root or src folder. Check the project’s build settings.")
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            if let command = summary.command {
                                Text("Possible launch command").font(.headline)
                                Text(verbatim: command).font(Brand.mono(16, .medium)).foregroundStyle(Brand.blue)
                                Text("The script exists in package.json. Review its contents before running it. Nothing was executed.")
                            } else {
                                Text("No launch command suggested. Check the package manager and the dev or start script in package.json.")
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).padding(15)
                        .background(Brand.raised, in: RoundedRectangle(cornerRadius: 8))
                        Text("Source files").font(Brand.pixel(22))
                        ForEach(summary.files, id: \.path) { file in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(alignment: .firstTextBaseline) {
                                    Text(verbatim: file.path).font(Brand.mono(13, .semibold))
                                    Spacer()
                                    Text(verbatim: "SHA256 " + file.digest).font(Brand.mono(10)).foregroundStyle(Brand.soft)
                                }
                                Text(verbatim: file.detail).foregroundStyle(Brand.soft)
                                Divider()
                            }
                        }
                        if !summary.rules.isEmpty {
                            Text(verbatim: "Project guidance found · " + summary.rules.joined(separator: ", "))
                                .font(Brand.mono(12))
                        }
                        Text("Snapshot of the manifest, one entry candidate and up to six direct sibling imports. Linked, oversized and unsupported files are skipped. Choose the folder again to refresh.")
                            .font(.caption).foregroundStyle(Brand.soft)
                    } else if let error = model.failure {
                        Text("Choose a project").font(Brand.pixel(26))
                        Text(verbatim: error)
                    } else { ProgressView("Reading project files…") }
                }
                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(24)
            }
        }
        .foregroundStyle(Brand.text).background(Brand.bg)
    }
}
