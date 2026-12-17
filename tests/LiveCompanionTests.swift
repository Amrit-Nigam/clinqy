import SwiftUI
import AVFoundation

// Compile the production controller, panel, audio converter and protocol with inert adapters.
// No desktop actions, audio devices, CLI processes, accounts or network access.
enum Safety { static var screenLocked = false }
enum AXEngine {
    static var pressed = [Int]()
    static func axPress(_ element: Int) -> Bool { pressed.append(element); return true }
}
enum Config { static func value(_ key: String) -> String? { nil } }
enum Provider {
    case codexCLI, openai
    static var current = Provider.codexCLI
    var displayName: String { self == .codexCLI ? "Codex CLI" : "OpenAI API" }
    var key: String? { nil }
    var isConfigured: Bool { true }
}
enum WorkspaceTextReply { static func supported(by provider: Provider) -> Bool { true } }
enum Brain { static func defaultModel(for provider: Provider) -> String { "fixture" } }
final class AgySession {
    static var opened = 0
    var isAlive = true
    init(system: String, model: String, provider: Provider, timeout: Double, requiresToolIsolation: Bool) throws {
        precondition(requiresToolIsolation)
        Self.opened += 1
    }
    func close() { isAlive = false }
    func send(_ text: String, image: String?, partial: @escaping @Sendable (String) -> Void) async throws -> String {
        precondition(image == nil || image == "fixture")
        if text == "empty" { return "  " }
        if text == "recommend button" { return #"{"action":"click","x":0.4,"y":0.5,"label":"Fake title"}"# }
        if text == "slow" { try? await Task.sleep(for: .milliseconds(200)); return "stale" }
        if text == "recommend" { return #"{"action":"open","name":"Safari"}"# }
        partial("hello")
        return "hello world"
    }
}
final class ReplySpeaker { static let shared = ReplySpeaker(); func stop() {} }
final class Voice: ObservableObject {
    static let shared = Voice()
    var draftOwner: UUID?
    var busy = false
    var error: String?
    var transcript = ""
    func stop() {}
    func cancelDraft(for id: UUID) { draftOwner = nil }
    var delayed = false
    var callback: ((String) -> Void)?
    func dictateDraft(for id: UUID, completion: @escaping (String) -> Void) {
        if delayed { draftOwner = id; callback = completion } else { completion("hello") }
    }
}
final class Buddy { func clearMark() {}; func mark(_ rect: CGRect, label: String?) async {} }
extension NSRunningApplication { var cleanName: String? { "Test Window" } }
enum LiveWindow {
    static var frontApp: NSRunningApplication? { .current }
    static var canShare = true
    static var windowID = 1
    static var controlID = 4
    struct Target {
        var app: NSRunningApplication
        let window = LiveWindow.windowID
        init?(_ app: NSRunningApplication) { self.app = app }
        func current() -> Bool { window == LiveWindow.windowID }
    }
    struct Control {
        let element = LiveWindow.controlID
        let label = "Search this workspace for all matching files and folders in the project"
        func matches(_ other: Control) -> Bool { element == other.element }
    }
    struct Frame {
        let target: Target
        let timestamp = ContinuousClock.now
        let capture = (base64: "fixture", data: Data())
        static func take(_ app: NSRunningApplication, pinned: Int?) async -> Frame? {
            guard let target = Target(app), pinned == target.window else { return nil }
            return Frame(target: target)
        }
        func point(_ x: Double, _ y: Double) async -> CGPoint? { target.current() ? .zero : nil }
        func control(at point: CGPoint) -> Control? { Control() }
    }
    static var delivered: [InstantCommand] = []
    static func perform(_ command: InstantCommand, target: Target?) async -> (delivered: Bool, message: String) {
        delivered.append(command)
        return (true, "sent")
    }
}

@main struct LiveCompanionTests {
    @MainActor static func main() async throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let live = LiveCompanion.shared
        live.canControl = { false }
        live.show("open Safari", offscreen: true)
        guard let panel = app.windows.first(where: { $0 is LivePanel }), let view = panel.contentView else {
            fatalError("No panel")
        }
        precondition(!panel.isVisible)
        panel.appearance = NSAppearance(named: .darkAqua)
        func settle() async {
            for _ in 0..<150 where live.busy { try? await Task.sleep(for: .milliseconds(10)) }
            precondition(!live.busy)
        }
        precondition(live.draft == "open Safari" && LiveWindow.delivered.isEmpty)
        live.submit()
        await settle()
        precondition(LiveWindow.delivered.isEmpty && AgySession.opened == 0)
        live.canControl = { true }
        live.draft = "open Safari"
        live.submit()
        await settle()
        precondition(LiveWindow.delivered == [.openApp("Safari")] && AgySession.opened == 0)
        live.mic()
        await settle()
        precondition(live.output == "hello world" && !live.timing.isEmpty)
        live.draft = "recommend"
        live.submit()
        await settle()
        precondition(AgySession.opened == 1 && live.review == "Open Safari" && LiveWindow.delivered.count == 1)
        func render(_ suffix: String = "") throws {
            guard let path = ProcessInfo.processInfo.environment["CLINQY_TEST_RENDER"] else { return }
            view.layoutSubtreeIfNeeded()
            let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path + suffix))
        }
        try render()
        live.canControl = { false }
        live.approve()
        precondition(live.review == "Open Safari" && live.status == "Screen control paused" && LiveWindow.delivered.count == 1)
        live.canControl = { true }
        live.approve()
        await settle()
        precondition(LiveWindow.delivered.count == 2 && live.review.isEmpty)
        live.draft = "slow"
        live.submit()
        try await Task.sleep(for: .milliseconds(20))
        live.stop()
        try await Task.sleep(for: .milliseconds(230))
        precondition(live.output.isEmpty && live.review.isEmpty && !live.busy)
        try render("-idle.png")
        panel.appearance = NSAppearance(named: .aqua)
        try await Task.sleep(for: .milliseconds(80))
        try render("-light.png")
        live.draft = "recommend"
        live.submit()
        await settle()
        live.dismissReview()
        live.approve()
        await settle()
        precondition(live.review.isEmpty && LiveWindow.delivered.count == 2 && live.timing.isEmpty)
        live.draft = "slow"
        live.submit()
        try await Task.sleep(for: .milliseconds(20))
        live.draft = "replacement"
        live.submit()
        await settle()
        try await Task.sleep(for: .milliseconds(235))
        precondition(live.output == "hello world" && live.requestText == "replacement")
        try render("-answer.png")
        live.draft = "notes"
        live.mic()
        precondition(live.draft == "notes hello" && !live.busy)
        live.draft = ""
        Voice.shared.delayed = true
        live.mic()
        live.draft = "hello"
        live.submit()
        await settle()
        Voice.shared.callback?("open Safari")
        await settle()
        precondition(live.output == "hello world" && LiveWindow.delivered.count == 2 && Voice.shared.draftOwner == nil)
        live.draft = "empty"
        live.submit()
        await settle()
        precondition(live.status == "Empty reply" && !live.output.isEmpty)
        live.draft = "token=abcdefghijk"
        live.submit()
        precondition(live.status.contains("credentials") && !live.busy)
        live.draft = ""
        LiveWindow.canShare = false
        live.toggleSharing()
        precondition(live.sharing.isEmpty && live.status.contains("Screen Recording"))
        LiveWindow.canShare = true
        let defaults = UserDefaults.standard
        let arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        defaults.setVolatileDomain([PlaybackMode.key: true], forName: UserDefaults.argumentDomain)
        live.toggleSharing()
        precondition(live.sharing.isEmpty && live.status == PlaybackMode.hint)
        defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        live.toggleSharing()
        LiveWindow.windowID = 2
        await settle()
        precondition(live.sharing.isEmpty && live.status.contains("verify"))
        live.toggleSharing()
        await settle()
        precondition(live.sharing == "Test Window")
        live.draft = "recommend button"
        live.submit()
        await settle()
        precondition(live.review.contains("Search this workspace") && !live.review.contains("Fake title"))
        try render("-review.png")
        LiveWindow.controlID = 5
        live.approve()
        await settle()
        precondition(AXEngine.pressed.isEmpty && live.status == "Control changed" && live.review.isEmpty)
        live.draft = "recommend button"
        live.submit()
        await settle()
        live.approve()
        await settle()
        live.approve()
        precondition(AXEngine.pressed == [5])
        LiveWindow.windowID = 3
        for _ in 0..<100 where !live.sharing.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        precondition(live.sharing.isEmpty && live.review.isEmpty && live.output.isEmpty)
        live.toggleRealtime()
        precondition(!live.realtimeEnabled && live.status.contains("key"))
        Safety.screenLocked = true
        live.draft = "open Safari"
        live.submit()
        precondition(LiveWindow.delivered.count == 2)
        live.close()
        precondition(live.draft.isEmpty && !live.listening && !live.realtimeEnabled && !panel.isVisible)
        let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        let samples = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800)!
        samples.frameLength = 4800
        for ch in 0..<2 { for i in 0..<4800 { samples.floatChannelData![ch][i] = 0.25 } }
        let converter = LivePCM(format)!
        // Core Audio can buffer part of each packet. Check aggregate 48 kHz stereo
        // to 24 kHz mono output, allowing one packet of resampler delay.
        let blocks = (0..<50).map { _ in converter.convert(samples)! }
        let bytes = blocks.reduce(0) { $0 + $1.count }
        precondition(abs(bytes - 50 * 4800) < 4800)
        precondition(blocks.allSatisfy { $0.count.isMultiple(of: 2) } && blocks.contains { $0.contains { $0 != 0 } })
        print("PASS: Offscreen Live panel, local dispatch, review, interruptions, typed and spoken drafts, target changes, lock and 24 kHz mono conversion")
        exit(0)
    }
}
enum UsageStore { static func record(provider: Provider, model: String, inputTokens: Int?, outputTokens: Int?) {} }
