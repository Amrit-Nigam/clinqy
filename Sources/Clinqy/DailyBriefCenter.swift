import AppKit
import EventKit
import Combine

/// EventKit objects stay with their store. Planning receives only identifiers, titles and times.
private actor BriefReader {
    private let store = EKEventStore()

    func choices(reminders: Bool) async throws -> [DailyBriefCenter.Source] {
        let type: EKEntityType = reminders ? .reminder : .event
        let status = EKEventStore.authorizationStatus(for: type)
        if status == .notDetermined || (!reminders && status == .writeOnly) {
            if reminders { _ = try await store.requestFullAccessToReminders() }
            else { _ = try await store.requestFullAccessToEvents() }
        }
        guard EKEventStore.authorizationStatus(for: type) == .fullAccess else {
            throw ReadFailure(reminders ? "Allow Reminders access in System Settings → Privacy & Security." :
                                  "Allow Calendar access in System Settings → Privacy & Security.")
        }
        return store.calendars(for: type).map {
            DailyBriefCenter.Source(id: $0.calendarIdentifier, name: $0.title, account: $0.source?.title ?? "")
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    struct ReadFailure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    func plan(_ settings: DailyBrief.Settings, now: Date) async throws -> [DailyBrief.Idea] {
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: now)
        guard let end = calendar.date(byAdding: .day, value: 1, to: start) else { return [] }
        func selected(_ ids: Set<String>, _ type: EKEntityType) throws -> [EKCalendar] {
            guard !ids.isEmpty else { return [] }
            guard EKEventStore.authorizationStatus(for: type) == .fullAccess else {
                throw ReadFailure("A permission changed. Review your daily brief sources.")
            }
            let values = store.calendars(for: type).filter { ids.contains($0.calendarIdentifier) }
            guard values.count == ids.count else {
                throw ReadFailure("A selected calendar or list is no longer available. Choose your sources again.")
            }
            return values
        }
        let lists = try selected(settings.lists, .reminder)
        let calendars = try selected(settings.calendars, .event)
        var meetings = [DailyBrief.Meeting]()
        if !calendars.isEmpty {
            let predicate = store.predicateForEvents(withStart: start, end: end, calendars: calendars)
            for event in store.events(matching: predicate) {
                guard !event.isAllDay, event.status != .canceled, event.availability != .free,
                      event.attendees?.contains(where: { $0.isCurrentUser && $0.participantStatus == .declined }) != true,
                      let begins = event.startDate, let finish = event.endDate else { continue }
                meetings.append(.init(id: event.calendarItemIdentifier, title: event.title ?? "", start: begins, end: finish))
            }
        }
        try Task.checkCancellation()
        var todos = [DailyBrief.Todo]()
        if !lists.isEmpty {
            // Limit the local review to this week’s backlog and today. Undated reminders are excluded.
            let since = calendar.date(byAdding: .day, value: -7, to: start) ?? start
            let predicate = store.predicateForIncompleteReminders(withDueDateStarting: since, ending: end, calendars: lists)
            let values: [DailyBrief.Todo]? = await withCheckedContinuation { result in
                store.fetchReminders(matching: predicate) { records in
                    let values = records?.compactMap { reminder -> DailyBrief.Todo? in
                        guard !reminder.isCompleted, var parts = reminder.dueDateComponents else { return nil }
                        let timed = parts.hour != nil
                        if !timed { parts.timeZone = calendar.timeZone }
                        guard let due = calendar.date(from: parts), due >= since, due < end else { return nil }
                        return .init(id: reminder.calendarItemIdentifier, title: reminder.title ?? "", due: due, timed: timed)
                    }
                    result.resume(returning: values)
                }
            }
            guard let values else { throw ReadFailure("Reminders could not be read. Try refreshing the brief.") }
            todos = values
        }
        try Task.checkCancellation()
        return DailyBrief.plan(meetings: meetings, todos: todos, now: now, calendar: calendar)
    }
}

@MainActor
final class DailyBriefCenter: ObservableObject {
    struct Source: Identifiable {
        let id: String
        let name: String
        let account: String
    }

    static let shared = DailyBriefCenter()
    @Published private(set) var settings = DailyBrief.Settings()
    @Published private(set) var ideas = [DailyBrief.Idea]()
    @Published private(set) var issue: String?
    @Published private(set) var updated: Date?
    @Published private(set) var loading = false
    @Published private(set) var hiddenCount = 0
    private let key = "clinqy.dailyBrief.settings"
    private let hiddenKey = "clinqy.dailyBrief.hidden"
    private lazy var reader = BriefReader()
    private var observers = Set<AnyCancellable>()
    private var timer: AnyCancellable?
    private var fetching: Task<Void, Never>?
    private var generation = UUID()
    private var started = false
    private var inactive = false
    private var hidden = [String: Date]()
    private var lastAttempt: Date?
    var notchCount: Int { settings.showAtNotch ? ideas.count : 0 }

    func start() {
        guard !started else { return }
        started = true
        if let data = UserDefaults.standard.data(forKey: key),
           let saved = try? JSONDecoder().decode(DailyBrief.Settings.self, from: data) { settings = saved }
        hidden = UserDefaults.standard.dictionary(forKey: hiddenKey) as? [String: Date] ?? [:]
        let workspace = NSWorkspace.shared.notificationCenter
        Publishers.MergeMany([workspace.publisher(for: NSWorkspace.sessionDidBecomeActiveNotification),
                              workspace.publisher(for: NSWorkspace.screensDidWakeNotification),
                              workspace.publisher(for: NSWorkspace.didWakeNotification),
                              DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.screenIsUnlocked"))])
            .receive(on: DispatchQueue.main).sink { [weak self] _ in
                self?.inactive = false
                self?.refresh()
            }.store(in: &observers)
        NotificationCenter.default.publisher(for: .EKEventStoreChanged)
            .debounce(for: .seconds(2), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }.store(in: &observers)
        NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }.store(in: &observers)
        updateTimer()
        refresh()
    }

    private func updateTimer() {
        timer?.cancel()
        timer = nil
        guard started, settings.enabled else { return }
        timer = Timer.publish(every: 60, tolerance: 5, on: .main, in: .common).autoconnect()
            .sink { [weak self] now in
                guard let self, self.settings.enabled, !self.inactive else { return }
                if let last = self.lastAttempt, !Calendar.current.isDate(last, inSameDayAs: now) {
                    self.reset()
                }
                guard Calendar.current.component(.hour, from: now) >= self.settings.hour else { return }
                if self.ideas.contains(where: { $0.expires <= now }) ||
                    self.hidden.values.contains(where: { $0 <= now }) ||
                    self.lastAttempt.map({ now.timeIntervalSince($0) >= 600 || now < $0 }) ?? true {
                    self.refresh()
                }
            }
    }

    func suspend() {
        inactive = true
        reset()
    }

    func choices(reminders: Bool) async throws -> [Source] {
        guard !inactive, !Safety.screenLocked else { throw CancellationError() }
        return try await reader.choices(reminders: reminders)
    }

    func apply(_ settings: DailyBrief.Settings) {
        guard (0...23).contains(settings.hour) else { return }
        self.settings = settings
        UserDefaults.standard.set(try? JSONEncoder().encode(settings), forKey: key)
        hidden.removeAll()
        saveHidden()
        updateTimer()
        reset()
        refresh()
    }

    func hide(_ idea: DailyBrief.Idea, forHour: Bool) {
        guard ideas.contains(idea) else { return }
        let now = Date()
        let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: now))
        let until = forHour ? now.addingTimeInterval(3600) : (tomorrow ?? idea.expires)
        hidden[idea.id] = min(idea.expires, until)
        ideas.removeAll { $0.id == idea.id }
        saveHidden()
    }

    func restore() {
        hidden.removeAll()
        saveHidden()
        refresh()
    }

    private func saveHidden() {
        hidden = hidden.filter { $0.value > Date() }
        hiddenCount = hidden.count
        UserDefaults.standard.set(hidden, forKey: hiddenKey)
    }

    private func reset() {
        generation = UUID()
        fetching?.cancel()
        loading = false
        updated = nil
        lastAttempt = nil
        issue = nil
        ideas = []
    }

    func refresh() {
        guard started, settings.enabled else { return }
        let now = Date()
        guard !inactive, !Safety.screenLocked, Calendar.current.component(.hour, from: now) >= settings.hour else {
            reset()
            return
        }
        if !hidden.isEmpty { saveHidden() }
        let id = UUID()
        generation = id
        fetching?.cancel()
        loading = true
        lastAttempt = now
        fetching = Task { [weak self, reader, settings] in
            do {
                let items = try await reader.plan(settings, now: now)
                guard let self, self.generation == id, !Task.isCancelled else { return }
                guard !Safety.screenLocked else { reset(); return }
                let current = Date()
                ideas = items.filter { $0.expires > current && (self.hidden[$0.id] ?? .distantPast) <= current }
                updated = current
                issue = nil
                loading = false
            } catch {
                guard let self, self.generation == id, !Task.isCancelled else { return }
                ideas = []
                issue = error.localizedDescription
                loading = false
            }
        }
    }
}
