import Foundation
import IOKit.pwr_mgt

@main @MainActor
struct PlaybackTests {
    static func main() async throws {
        if CommandLine.arguments.contains("--video") {
            var assertion: IOPMAssertionID = 0
            let result = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                                      IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                      "com.apple.WebCore: HTMLMediaElement playback" as CFString, &assertion)
            precondition(result == kIOReturnSuccess)
            defer { IOPMAssertionRelease(assertion) }
            FileHandle.standardOutput.write(Data([1]))
            try await Task.sleep(for: .seconds(3))
            return
        }

        let home = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
        precondition(home.lastPathComponent == "home" && home.path != "/home")
        precondition(home == FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL)
        let display = kIOPMAssertionTypePreventUserIdleDisplaySleep as String
        let level = Int(kIOPMAssertionLevelOn)
        func matches(_ name: String, type: String = display, active: Int = level, native: Bool = false) -> Bool {
            VideoPlayback.matches(type: type, name: name, level: active, nativePlayer: native)
        }
        precondition(matches("com.apple.WebCore: HTMLMediaElement playback"))
        precondition(matches("Video Wake Lock") && matches("Playing video"))
        precondition(matches("Player", native: true))
        precondition(!matches("com.apple.audio.BuiltInSpeakerDevice.context.preventuseridlesleep"))
        precondition(!matches("Running a Clinqy task") && !matches("Preventing idle sleep"))
        precondition(!matches("Video Wake Lock", active: 0))
        precondition(!matches("video playback", type: "PreventUserIdleSystemSleep", native: true))
        print("PASS display assertion matching, disabled assertions, audio-only and ordinary sleep blockers")

        var session = PlaybackSession()
        precondition(!session.update(nil, at: 0))
        precondition(!session.update(false, at: 1))
        precondition(session.update(true, at: 2))
        precondition(session.update(false, at: 13))
        precondition(session.update(true, at: 13.5))
        precondition(session.update(false, at: 25))
        precondition(session.update(nil, at: 26))
        precondition(!session.update(false, at: 27))
        precondition(session.update(true, at: 28))
        precondition(!session.update(false, at: 40))
        print("PASS start, pause, buffering, resumed playback, failed sample and stop")

        let monitor = PlaybackMonitor()
        UserDefaults.standard.removeObject(forKey: PlaybackMode.preferenceKey)
        UserDefaults.standard.removeObject(forKey: PlaybackMode.key)
        defer {
            UserDefaults.standard.removeObject(forKey: PlaybackMode.preferenceKey)
            UserDefaults.standard.removeObject(forKey: PlaybackMode.key)
        }
        var changes = [Bool]()
        monitor.changed = { changes.append(PlaybackMode.enabled) }
        PlaybackMode.setEnabled(true)
        monitor.start()
        precondition(monitor.preference == .on && PlaybackMode.enabled)
        monitor.select(.off)
        monitor.select(.off)
        monitor.start()
        precondition(!PlaybackMode.enabled && monitor.preference == .off)
        monitor.select(.on)
        precondition(changes == [false, true])
        monitor.select(.automatic)
        monitor.select(.off)
        try await Task.sleep(for: .milliseconds(1300))
        precondition(!PlaybackMode.enabled && monitor.preference == .off)
        monitor.stop()
        print("PASS legacy preference, manual overrides, persistence, change deduplication and cancellation")

        if CommandLine.arguments.contains("--system") {
            guard VideoPlayback.sample() == false else {
                print("SKIP system transition test while another player is active or the query is unavailable")
                return
            }
            monitor.select(.automatic)
            changes.removeAll()
            let child = Process()
            let pipe = Pipe()
            child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            child.arguments = ["--video"]
            child.standardOutput = pipe
            try child.run()
            precondition(pipe.fileHandleForReading.readData(ofLength: 1) == Data([1]))
            precondition(VideoPlayback.sample() == true)
            try await Task.sleep(for: .seconds(2))
            precondition(PlaybackMode.enabled)
            child.waitUntilExit()
            precondition(child.terminationStatus == 0)
            try await Task.sleep(for: .seconds(2))
            precondition(PlaybackMode.enabled)
            try await Task.sleep(for: .seconds(13))
            monitor.stop()
            precondition(changes == [true, false], "Keep other video players stopped during --system")
            print("PASS live IOKit signal from another process, delayed restore and exactly two transitions")
        }
    }
}
