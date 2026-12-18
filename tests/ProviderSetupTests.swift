import Foundation

enum SetupDestination {}
enum OnboardingWindow { static let stepKey = "fixture" }
struct FixtureBrowser { var id: String }
enum UsageRange { case month }
enum UsageStore { static func summary(range: UsageRange) -> Int { 0 } }
enum Config {
    static var data = ["PROVIDER": "openai", "OPENAI_API_KEY": "saved", "HOTKEY": "ctrl+shift"]
    static func value(_ name: String) -> String? { data[name] }
    static func write(_ changes: [String: String?]) throws {
        for (key, value) in changes { data[key] = value }
    }
}
enum ProcessRunner {
    static func run(_ path: String, _ args: [String], timeout: Int, outputLimit: Int,
                    environment: [String:String]) async -> (status: Int32, output: String) { fatalError("Unexpected CLI") }
}
enum CLIEnvironment {
    static func child(for executable: String) -> [String:String] { [:] }
    static func resolve(_ name: String, explicit: String?) -> String? { nil }
}
enum Brain { static func defaultModel(for provider: Provider) -> String { "sonnet" } }
struct AgySession {
    static let claudePath: String? = nil, agyPath: String? = nil
    @MainActor static var pending: CheckedContinuation<String, Never>?
    init(system: String, model: String, provider: Provider) throws {}
    @MainActor func send(_ text: String) async throws -> String {
        await withCheckedContinuation { Self.pending = $0 }
    }
    @MainActor static func nextRequest() async throws -> CheckedContinuation<String, Never> {
        let deadline = ContinuousClock.now + .seconds(10)
        while pending == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard let reply = pending else { fatalError("No connection test reached the fixture") }
        pending = nil
        return reply
    }
    func close() {}
}

@main struct ProviderSetupTests {
    @MainActor static func main() async throws {
        var count = 0
        func check(_ result: Bool, _ description: String) {
            precondition(result, description)
            count += 1
        }
        let model = OnboardingModel(persistProgress: false)
        model.windowVisible = { false }
        check(model.choice == .openai && model.apiKey == "saved", "provider prefill")
        model.apiKey = "openai draft"
        model.chooseGroup(.local)
        check(model.choice == .ollama && model.apiKey.isEmpty && model.canSave, "local default")
        model.choice = .compatible
        check(!model.canSave, "missing endpoint")
        for bad in ["ftp://server", "server", "https://user:pass@server", "https://foo?k=1", "http://", "https://a b"] {
            model.baseURL = bad
            check(!model.canSave, "invalid endpoint")
        }
        model.baseURL = "http://localhost:1234/v1"
        model.apiKey = "compatible draft"
        check(model.canSave, "valid endpoint")
        model.chooseGroup(.api)
        check(model.choice == .openai && model.apiKey == "openai draft", "restore independent API draft")
        model.chooseGroup(.local)
        check(model.choice == .compatible && model.baseURL == "http://localhost:1234/v1" && model.apiKey == "compatible draft", "restore custom server")
        model.runTest()
        check(model.test == .running, "pending connection")
        let cancelled = model.pendingTest
        let lateReply = try await AgySession.nextRequest()
        model.apiKey = "other key"
        lateReply.resume(returning: "OK")
        await cancelled.value
        check(model.test == .idle, "a late reply cannot validate an edited key")
        check(Config.value("OPENAI_API_KEY") == "saved", "distinct saved credentials")
        model.runTest()
        let current = model.pendingTest
        let reply = try await AgySession.nextRequest()
        reply.resume(returning: "OK")
        await current.value
        check(model.test == .passed("Connected · OK"), "current reply validates the saved connection")
        model.localModel = "next model"
        check(model.test == .idle, "editing the model clears stale results")
        model.step = .browser
        model.editProvider(.gemini)
        check(model.editingProvider && model.step == .model && model.choice == .gemini, "edit from dashboard")
        model.showingDashboard = true
        check(!model.editingProvider && model.step == .browser, "restore interrupted setup")
        let dash = DashboardModel(providerChanged: {}, shortcutsChanged: {}, captureChanged: { _ in }, providerSetup: { _ in })
        dash.summonKey = "ctrl+alt"
        check(dash.savedSummonKey == "ctrl+shift" && dash.shortcutsChangedByUser, "draft shortcut not active")
        dash.chooseProvider(Provider.claudeCLI.rawValue)
        check(dash.currentProvider == .compatible && !dash.status.isEmpty, "missing provider refused")
        dash.page = "Shortcuts"
        check(dash.status.isEmpty, "feedback belongs to its page")
        print("PASS: \(count) provider setup and dashboard checks")
    }
}
