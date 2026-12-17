import SwiftUI
@testable import Clinqy

/// Run through dashboard.sh. All stores and provider settings live in the disposable home.
@main @MainActor
struct DashboardTests {
    static func main() async throws {
        let home = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
        precondition(home.lastPathComponent == "home" && home.path != "/home")
        let files = FileManager.default
        precondition(files.homeDirectoryForCurrentUser.standardizedFileURL.path == home.path)
        let support = files.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].standardizedFileURL
        precondition(support.path.hasPrefix(home.path + "/"))
        precondition(Config.fileURL.standardizedFileURL.path == home.appendingPathComponent(".config/clinqy/env").path)
        precondition(!files.fileExists(atPath: Config.fileURL.path))
        try Config.write(["PROVIDER": "ollama", "LOCAL_MODEL": "fixture", "HOTKEY": "ctrl+shift"])
        precondition(Provider.allCases.filter(\.isCLI).allSatisfy { $0.cliPath == nil })
        let original = try Data(contentsOf: Config.fileURL)
        NSApplication.shared.setActivationPolicy(.prohibited)
        NSApplication.shared.applicationIconImage = NSImage(contentsOf: home.deletingLastPathComponent().appendingPathComponent("AppIcon.icns"))
        Brand.registerFonts()

        // A nil window ensures the test can never read the desktop, even if the gate regresses.
        let defaults = UserDefaults.standard
        defaults.set(true, forKey: CompanionCenter.floatingKey)
        defaults.set(false, forKey: "hideChatNotch")
        PlaybackMode.setEnabled(true)
        precondition(PlaybackMode.enabled && !LiveWindow.canShare && AgentScreen.ensure() == nil)
        let result = await Screenshot.captureResult(app: .current, window: nil, elements: [])
        guard case .failure(.playbackPaused) = result else { fatalError("Expected a playback pause") }
        let windows = Set(NSApplication.shared.windows.map(ObjectIdentifier.init))
        let buddy = Buddy()
        let center = CompanionCenter()
        center.floating = true
        center.draft = "Keep this draft"
        center.placeBubble()
        center.toggleFloating()
        precondition(center.floating && center.draft == "Keep this draft")
        precondition(Set(NSApplication.shared.windows.map(ObjectIdentifier.init)) == windows)
        buddy.dismiss()
        PlaybackMode.setEnabled(false)
        precondition(!PlaybackMode.enabled && defaults.bool(forKey: CompanionCenter.floatingKey))
        precondition(!defaults.bool(forKey: "hideChatNotch"))
        let resumed = await Screenshot.captureResult(app: .current, window: nil, elements: [])
        guard case .failure(.noObservation) = resumed else { fatalError("Expected normal window validation") }
        print("PASS playback pause and resume, native screenshots, Live sharing and hidden companion windows")

        let setup = OnboardingModel(persistProgress: false)
        setup.run = { _ in fatalError("Unexpected setup command") }
        setup.showingDashboard = true
        var modelChanges = 0, shortcutChanges = 0
        let model = DashboardModel(providerChanged: { modelChanges += 1 },
                                   shortcutsChanged: { shortcutChanges += 1 },
                                   captureChanged: { _ in fatalError("Unexpected key capture") },
                                   providerSetup: { setup.editProvider($0) })
        precondition(model.currentProvider == .ollama && model.modelIdentifier == "fixture")
        model.requestLimit = "30"
        model.tokenLimit = "10000"
        model.summonKey = "ctrl+alt"
        model.modelIdentifier = "fixture-draft"
        model.destination = .chats
        model.page = "Shortcuts"
        model.status = "Previous page"
        model.open(.provider)
        precondition(model.destination == .home && model.page == "AI & Model" && model.status.isEmpty)
        model.open(.settings)
        precondition(model.destination == .settings)
        model.open(.overview)
        precondition(model.destination == .home && model.page == "Overview")
        precondition(model.modelIdentifier == "fixture-draft" && model.summonKey == "ctrl+alt")
        print("PASS Dashboard, Settings and provider deep links preserve unsaved fields")
        for size in [CGSize(width: 900, height: 640), CGSize(width: 1080, height: 680)] {
            checkLayout(setup, model, size)
        }
        let afterNavigation = try Data(contentsOf: Config.fileURL)
        precondition(original == afterNavigation && modelChanges == 0 && shortcutChanges == 0)
        precondition(TaskStore.shared.records.isEmpty && UsageStore.summary(range: .allTime).requests == 0)
        precondition(model.modelIdentifier == "fixture-draft" && model.summonKey == "ctrl+alt")
        precondition(model.requestLimit == "30" && model.tokenLimit == "10000")
        print("PASS dashboard navigation preserves drafts and leaves tasks, usage and settings untouched")

        model.page = "Usage"
        for invalid in ["-1", "1.5", "ten", String(repeating: "9", count: 25)] {
            model.requestLimit = invalid
            model.saveLimits()
            precondition(!model.status.isEmpty && Config.value("MONTHLY_TOKEN_LIMIT") == nil)
            precondition(Config.value("MONTHLY_REQUEST_LIMIT") == nil)
        }
        model.requestLimit = "30"
        model.saveLimits()
        Config.reload()
        precondition(Config.value("MONTHLY_TOKEN_LIMIT") == "10000" && Config.value("MONTHLY_REQUEST_LIMIT") == "30")
        model.tokenLimit = ""
        model.requestLimit = "0"
        model.saveLimits()
        precondition(Config.value("MONTHLY_TOKEN_LIMIT") == nil && Config.value("MONTHLY_REQUEST_LIMIT") == "0")
        UsageStore.record(provider: .ollama, model: "fixture", inputTokens: 89, outputTokens: 34)
        model.changeRange(.allTime)
        precondition(model.summary.requests == 1 && model.summary.inputTokens == 89 && model.summary.outputTokens == 34)

        model.page = "AI & Model"
        precondition(model.status.isEmpty)
        model.chooseProvider(Provider.claudeCLI.rawValue)
        precondition(model.currentProvider == .ollama && modelChanges == 0 && !model.status.isEmpty)
        model.modelIdentifier = "   "
        model.saveAppModel()
        precondition(!model.canSaveModel && modelChanges == 0 && Config.value("LOCAL_MODEL") == "fixture")
        model.modelIdentifier = " fixture-local "
        model.saveAppModel()
        precondition(modelChanges == 1 && Config.value("LOCAL_MODEL") == "fixture-local")
        model.setupProvider(.codexCLI)
        precondition(!setup.showingDashboard && setup.editingProvider && setup.choice.provider == .codexCLI)
        setup.showingDashboard = true
        precondition(!setup.editingProvider && Provider.current == .ollama)

        model.page = "Shortcuts"
        model.talkKey = "space"
        model.saveShortcuts()
        precondition(shortcutChanges == 0 && Config.value("HOTKEY") == "ctrl+shift" && !model.status.isEmpty)
        model.talkKey = "ctrl+space"
        model.saveShortcuts()
        precondition(shortcutChanges == 1 && !model.shortcutsChangedByUser)
        precondition(Config.value("HOTKEY") == "ctrl+alt" && Config.value("TALK_HOTKEY") == "ctrl+space")
        model.page = "Background"
        model.autonomy = Autonomy.plan.rawValue
        model.trustedSites = "example.org, example.com"
        model.saveAutonomy()
        Config.reload()
        precondition(Config.value("AUTONOMY") == "plan" && Config.value("ALLOWED_ORIGINS") == "example.org,example.com")
        print("PASS usage, validation, provider setup, model persistence, shortcuts and background settings")
        try populatedViews(setup, model, home: home)
    }

    static func populatedViews(_ setup: OnboardingModel, _ model: DashboardModel, home: URL) throws {
        let store = TaskStore.shared
        for index in 1...16 {
            let id = store.enqueue("Review project brief \(index)", source: .mac)!
            precondition(store.start(id))
            store.finish(id, ok: true, answer: "Ready")
        }
        let review = store.enqueue("Review the latest design changes", source: .mac)!
        precondition(store.start(review) && store.update(review, state: .waiting))
        let running = store.enqueue("Prepare the weekly studio report", source: .mac)!
        precondition(store.start(running) && store.update(running, stage: "Reading project notes"))
        let state = CompanionTasks.activity(store: store, supervisor: .shared, recentLimit: .max)
        precondition(state.active == 2 && state.total == 18 && state.recent.count == 16)
        let days = (1...14).map { day in
            DailyUsage(day: String(format: "2026-12-%02d", day), requests: (day * 13) % 17 + 2,
                       inputTokens: day * 100, outputTokens: day * 20)
        }
        let count = days.reduce(0) { $0 + $1.requests }
        let row = ProviderUsage(provider: "ollama", requests: count, inputTokens: 10_500,
                                outputTokens: 2_100, meteredRequests: count)
        let usage = UsageSummary(requests: count, inputTokens: row.inputTokens, outputTokens: row.outputTokens,
                                 meteredRequests: count, providers: [row], days: days)
        model.open(.overview)
        let host = NSHostingController(rootView: OnboardingView(model: setup, dashboardModel: model))
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: -5000, y: 0, width: 1080, height: 680),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentViewController = host
        defer { window.contentViewController = nil }
        for compact in [false, true] {
            let size = compact ? CGSize(width: 900, height: 640) : CGSize(width: 1080, height: 680)
            window.appearance = NSAppearance(named: compact ? .aqua : .darkAqua)
            window.setContentSize(size)
            for page in ["Overview", "Usage", "Agents"] {
                model.destination = page == "Agents" ? .agents : .home
                if page != "Agents" { model.page = page }
                RunLoop.current.run(until: Date().addingTimeInterval(0.3))
                model.summary = usage
                RunLoop.current.run(until: Date().addingTimeInterval(0.28))
                let fit = host.sizeThatFits(in: size)
                precondition(fit.width <= size.width + 1 && fit.height <= size.height + 1)
                if CommandLine.arguments.contains("--renders") {
                    host.view.layoutSubtreeIfNeeded()
                    let rep = host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds)!
                    host.view.cacheDisplay(in: host.view.bounds, to: rep)
                    let file = page + (compact ? "-compact" : "") + ".png"
                    try rep.representation(using: .png, properties: [:])!.write(to: home.appendingPathComponent(file))
                }
            }
        }
        precondition(store.records.count == 18 && store.record(running)?.state == .running)
        print("PASS populated dashboard, 14-day data and long task history in both appearances")
    }

    static func checkLayout(_ setup: OnboardingModel, _ model: DashboardModel, _ size: CGSize) {
        let host = NSHostingController(rootView: OnboardingView(model: setup, dashboardModel: model))
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(origin: CGPoint(x: -5000, y: 0), size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentViewController = host
        window.setContentSize(size)
        defer { window.contentViewController = nil }

        func checkPage() {
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
            host.view.layoutSubtreeIfNeeded()
            let fit = host.sizeThatFits(in: size)
            precondition(host.view.bounds.size == size && fit.width > 0 && fit.width <= size.width + 1 &&
                         fit.height > 0 && fit.height <= size.height + 1,
                         "Dashboard \(model.destination) / \(model.page) needs \(fit) in \(size)")
        }
        model.destination = .home
        for tab in ["Overview", "Usage", "AI & Model", "Background", "Shortcuts"] {
            model.page = tab
            checkPage()
        }
        for destination in DashboardModel.Destination.allCases where destination != .home {
            model.destination = destination
            checkPage()
        }
        model.destination = .home
        model.page = "Overview"
        print("PASS dashboard tabs and workspace destinations fit \(Int(size.width)) × \(Int(size.height))")
    }
}
