import AppKit
@preconcurrency import UserNotifications

/// The note stays in the local store. macOS gets only an opaque identifier, a
/// generic prompt and a fire date. Changes are serialized, including permission UI.
@MainActor
final class SavedReminders {
    static let shared = SavedReminders()
    private let store = WorkspaceModel.shared.saved
    private var syncing = false
    private var pending = false
    private var mayRequest = false

    func start() {
        store.remindersChanged = { [weak self] userSetTime in self?.refresh(requestAccess: userSetTime) }
        refresh()
    }

    func refresh(requestAccess: Bool = false) {
        pending = true
        mayRequest = mayRequest || requestAccess
        guard !syncing else { return }
        syncing = true
        Task {
            while pending {
                pending = false
                let ask = mayRequest
                mayRequest = false
                await reconcile(ask: ask)
            }
            syncing = false
        }
    }

    private func reconcile(ask: Bool) async {
        let center = UNUserNotificationCenter.current()
        let scheduled = await center.pendingNotificationRequests()
        let prefix = "clinqy.saved."
        let owned = Set(scheduled.map(\.identifier).filter { $0.hasPrefix(prefix) })
        let delivered = await center.deliveredNotifications().map { $0.request.identifier }.filter { $0.hasPrefix(prefix) }
        let enabled = NotificationPolicy.enabled
        if enabled && !store.available {
            store.reminderIssue = "Some notes are unavailable. Check upcoming reminders after restoring Saved."
            return
        }
        let reminders = store.reminders
        let active = Set(reminders.compactMap(\.reminderID))
        let future = reminders.filter { ($0.reminder ?? .distantPast) > Date() }
        let upcoming = Array(future.prefix(48))
        let desired = enabled ? Set(upcoming.compactMap(\.reminderID)) : []
        center.removePendingNotificationRequests(withIdentifiers: Array(owned.subtracting(desired)))
        center.removeDeliveredNotifications(withIdentifiers: delivered.filter { !enabled || !active.contains($0) })
        store.reminderIssue = nil
        guard !upcoming.isEmpty else { return }
        guard enabled else {
            store.reminderIssue = "Banners are off in Clinqy. Reminders still appear in Today."
            return
        }
        var status = await center.notificationSettings().authorizationStatus
        if ask && status == .notDetermined && !Safety.screenLocked && !pending {
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
            status = await center.notificationSettings().authorizationStatus
        }
        guard !pending else { return }
        guard status == .authorized || status == .provisional else {
            store.reminderIssue = "Banners are unavailable. Allow Clinqy in System Settings → Notifications, or check Today."
            return
        }
        if future.count > upcoming.count {
            store.reminderIssue = "The next 48 reminders can show banners. All due notes appear in Today."
        }
        for entry in upcoming {
            guard !pending, NotificationPolicy.enabled else { return }
            guard let id = entry.reminderID, !owned.contains(id), let date = entry.reminder else { continue }
            let content = UNMutableNotificationContent()
            content.title = "Saved reminder"
            content.body = "Open Clinqy to review your note."
            content.sound = .default
            content.threadIdentifier = "clinqy.saved"
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, date.timeIntervalSinceNow), repeats: false)
            do { try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger)) }
            catch { store.reminderIssue = "macOS couldn’t schedule a banner. Your reminder is still in Today." }
        }
    }
}
