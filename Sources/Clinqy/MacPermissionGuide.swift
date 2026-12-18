import AppKit
import SwiftUI

/// An illustration and a real file drag work even before Accessibility is granted.
/// Settings itself owns the toggle and authentication sheet.
@MainActor
final class MacPermissionGuide: NSObject, NSWindowDelegate {
    static let shared = MacPermissionGuide()
    private var panel: NSPanel?
    private var check: Task<Void, Never>?

    func dismiss() {
        check?.cancel()
        check = nil
        panel?.orderOut(nil)
        panel = nil
    }

    func windowWillClose(_ notification: Notification) {
        if let closing = notification.object as? NSPanel, closing === panel { dismiss() }
    }

    func show(_ permission: OnboardingModel.Perm, updated: @escaping () -> Void) {
        dismiss()
        guard !Safety.screenLocked else { return }
        if permission.granted() { updated(); return }
        let frame = (NSApp.keyWindow?.screen ?? NSScreen.main)?.visibleFrame ?? .zero
        let rect = NSRect(x: frame.maxX - 344, y: frame.maxY - 422, width: 324, height: 396)
        let panel = NSPanel(contentRect: rect, styleMask: [.titled, .closable, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.title = "Clinqy · " + permission.id
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.delegate = self
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.contentView = NSHostingView(rootView: PermissionInstructions(
            name: permission.id, why: permission.why, verified: false,
            open: { if let url = URL(string: permission.settingsURL) { NSWorkspace.shared.open(url) } },
            close: { [weak self] in self?.dismiss() }))
        self.panel = panel
        panel.orderFrontRegardless()
        permission.request()
        guard self.panel === panel else { return }
        check = Task { [weak self, weak panel] in
            do {
                try await Task.sleep(for: .milliseconds(400))
                guard let panel, self?.panel === panel, !Safety.screenLocked else { return }
                if !permission.granted(), let url = URL(string: permission.settingsURL) { NSWorkspace.shared.open(url) }
                while !Task.isCancelled, self?.panel === panel, panel.isVisible {
                    guard !Safety.screenLocked else { self?.dismiss(); return }
                    if permission.granted() {
                        guard self?.panel === panel, !Task.isCancelled else { return }
                        updated()
                        panel.contentView = NSHostingView(rootView: PermissionInstructions(
                            name: permission.id, why: permission.why, verified: true,
                            open: {}, close: { [weak self] in self?.dismiss() }))
                        try await Task.sleep(for: .seconds(2))
                        if self?.panel === panel { self?.dismiss() }
                        return
                    }
                    try await Task.sleep(for: .seconds(permission.id.hasPrefix("Automation") ? 3 : 1))
                }
            } catch { return }
        }
    }
}

struct PermissionInstructions: View {
    let name: String
    let why: String
    let verified: Bool
    let open: () -> Void
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                CompanionFace(mood: verified ? .happy : .wait, width: 52)
                Text(verified ? "Access verified" : name).font(Brand.pixel(21)).fixedSize(horizontal: false, vertical: true)
            }
            Text(why).font(.callout).foregroundStyle(Brand.soft)
            if verified {
                Label(name, systemImage: "checkmark.circle.fill").foregroundStyle(Brand.green)
            } else {
                Text(instruction).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 28, height: 28)
                    Text("Clinqy").font(Brand.mono(13))
                    Spacer()
                    Image(systemName: "arrow.right").foregroundStyle(Brand.blue)
                    Image(systemName: "switch.2").foregroundStyle(Brand.blue)
                }
                .padding(10).card(true)
                .accessibilityLabel("Example of the Clinqy row in Settings")
                if canAddApp {
                    Text("Missing from the list? Drag this copy into Settings if the pane allows it.")
                        .font(.caption).foregroundStyle(Brand.soft).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Label("Clinqy.app", systemImage: "hand.draw")
                            .font(Brand.mono(12)).padding(7).card()
                            .onDrag { NSItemProvider(object: Bundle.main.bundleURL as NSURL) }
                        Spacer()
                        Button("Show in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                        }.buttonStyle(.link)
                    }
                }
            }
            Spacer(minLength: 0)
            HStack {
                if !verified { Button("Open Settings", action: open).brand(primary: true) }
                Button(verified ? "Done" : "Later", action: close).brand()
            }
        }
        .padding(18).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(Brand.text).background(Brand.bg)
    }

    private var canAddApp: Bool { ["Accessibility", "Screen Recording", "Send input events"].contains(name) }

    private var instruction: String {
        if name.hasPrefix("Automation") { return "Expand Clinqy in Automation. Allow System Events when macOS asks." }
        if !canAddApp { return "Allow the macOS prompt or enable Clinqy in \(name). This feature is optional." }
        return "In \(name == "Send input events" ? "Accessibility" : name), turn on Clinqy and approve the Mac prompt. I’ll check again automatically."
    }
}
