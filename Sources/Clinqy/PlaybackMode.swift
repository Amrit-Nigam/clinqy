import Foundation

/// Applies to Clinqy's native Mac display features. Browser automation and chat
/// have their own lifecycles. Never change TCC permissions or the user's overlay preferences.
enum PlaybackMode {
    enum Preference: String, CaseIterable {
        case automatic, on, off
        var title: String {
            switch self {
            case .automatic: return "Automatic"
            case .on: return "Always On"
            case .off: return "Off"
            }
        }
    }

    static let preferenceKey = "clinqy.playbackPreference"
    static let key = "clinqy.playbackMode"
    static let didChange = Notification.Name("clinqy.playbackModeChanged")
    static var enabled: Bool { UserDefaults.standard.bool(forKey: key) }
    static let hint = "Mac screen capture is paused. Turn off Playback mode in Clinqy Settings to resume."

    @MainActor static func setEnabled(_ value: Bool) {
        guard enabled != value else { return }
        UserDefaults.standard.set(value, forKey: key)
        NotificationCenter.default.post(name: didChange, object: nil)
    }
}
