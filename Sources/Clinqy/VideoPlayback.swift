import AppKit
import CoreAudio
import IOKit.pwr_mgt

/// Look only for requests to keep the display awake for video. No window or
/// tab inspection, media titles, microphone input, or screen recording.
enum VideoPlayback {
    static let nativePlayers: Set<String> = ["com.amazon.aiv.AIVApp", "com.apple.TV"]

    static func matches(type: String, name: String, level: Int, nativePlayer: Bool) -> Bool {
        guard type == kIOPMAssertionTypePreventUserIdleDisplaySleep as String,
              level == Int(kIOPMAssertionLevelOn) else { return false }
        if nativePlayer { return true }
        let name = name.lowercased()
        // WebKit, Chromium and native media frameworks use different names.
        return ["htmlmediaelement playback", "video wake lock", "video playback",
                "playing video", "video is playing", "video-playback", "videoplayback",
                "avplayer preventing sleep", "avsamplebufferdisplaylayer"].contains { name.contains($0) }
    }

    /// nil means the OS query failed. A failed sample cannot end a viewing session.
    static func sample() -> Bool? {
        let players = nativePlayers.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0) }
        let pids = Set(players.map(\.processIdentifier))
        var raw: Unmanaged<CFDictionary>?
        let result = IOPMCopyAssertionsByProcess(&raw)
        let assertions = raw?.takeRetainedValue() as? [NSNumber: [[String: Any]]]
        if let assertions {
            for (pid, entries) in assertions where pid.int32Value != getpid() {
                for entry in entries {
                    guard let type = entry[kIOPMAssertionTypeKey as String] as? String,
                          let level = entry[kIOPMAssertionLevelKey as String] as? Int else { continue }
                    let name = entry[kIOPMAssertionNameKey as String] as? String ?? ""
                    if matches(type: type, name: name, level: level, nativePlayer: pids.contains(pid.int32Value)) {
                        return true
                    }
                }
            }
        }
        // Some native players keep their display assertion in a helper. Check
        // only the player's output-running flag. Browser audio alone never qualifies.
        if #available(macOS 14.2, *), pids.contains(where: outputRunning) { return true }
        return result == kIOReturnSuccess && assertions != nil ? false : nil
    }

    @available(macOS 14.2, *)
    private static func outputRunning(_ process: pid_t) -> Bool {
        var pid = process
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                         UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object) == noErr,
              object != kAudioObjectUnknown else { return false }
        address.mSelector = kAudioProcessPropertyIsRunningOutput
        var active: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &active) == noErr && active != 0
    }
}

struct PlaybackSession {
    static let grace: TimeInterval = 12
    private var lastVideo: TimeInterval?
    private(set) var active = false

    mutating func update(_ signal: Bool?, at now: TimeInterval) -> Bool {
        guard let signal else { return active }
        if signal { lastVideo = now }
        active = lastVideo.map { now - $0 < Self.grace } ?? false
        return active
    }
}

@MainActor
final class PlaybackMonitor {
    private(set) var preference: PlaybackMode.Preference = .automatic
    private var session = PlaybackSession()
    private var polling: Task<Void, Never>?
    var changed: () -> Void = {}

    func start() {
        let saved = UserDefaults.standard.string(forKey: PlaybackMode.preferenceKey)
        // Preserve an explicit manual pause when upgrading an older build.
        select(saved.flatMap(PlaybackMode.Preference.init(rawValue:)) ?? (PlaybackMode.enabled ? .on : .automatic))
    }

    func stop() {
        polling?.cancel()
        polling = nil
    }

    func select(_ value: PlaybackMode.Preference) {
        stop()
        preference = value
        UserDefaults.standard.set(value.rawValue, forKey: PlaybackMode.preferenceKey)
        session = PlaybackSession()
        guard value == .automatic else {
            apply(value == .on)
            return
        }
        // Sample before the first companion window can be created at launch.
        if let initial = VideoPlayback.sample() { receive(initial) }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1), tolerance: .milliseconds(200)) }
                catch { return }
                let signal = await Task.detached(priority: .utility) { VideoPlayback.sample() }.value
                guard !Task.isCancelled, let self else { return }
                self.receive(signal)
            }
        }
    }

    private func receive(_ signal: Bool?) {
        guard let signal else { return }
        apply(session.update(signal, at: ProcessInfo.processInfo.systemUptime))
    }

    private func apply(_ enabled: Bool) {
        guard enabled != PlaybackMode.enabled else { return }
        PlaybackMode.setEnabled(enabled)
        changed()
    }
}
