import Foundation

/// Requests to run later, once or on repeat ("every weekday at 9 check my placement mail"). Stored in Application
/// Support as schedules.json; the app delegate's timer runs whatever is due, and the menu lists and removes them.
@MainActor
enum Scheduler {
    enum Repeat: String, Codable, CaseIterable {
        case none, daily, weekdays, weekly, hourly

        var label: String {
            switch self {
            case .none: return "once"
            case .daily: return "daily"
            case .weekdays: return "weekdays"
            case .hourly: return "hourly"
            case .weekly: return "weekly"
            }
        }
    }

    enum MissedRunPolicy: String, Codable, CaseIterable {
        /// One occurrence runs after wake/relaunch; older repeat occurrences are coalesced.
        case catchUpLatest
        case skipAfterTwoHours

        var label: String {
            switch self {
            case .catchUpLatest: return "Catch up once after wake or relaunch"
            case .skipAfterTwoHours: return "Skip when more than two hours late"
            }
        }
    }

    struct Item: Codable, Identifiable, Equatable {
        var id = UUID()
        var request: String
        var next: Date
        var rule: Repeat
        var lastRun: Date?
        var workspaceID: UUID?
        var reply: ScheduledReply?
        var includeChatHistory: Bool?
        // Optional for compatibility with schedules created before missed-run policy was explicit.
        var missedRunPolicy: MissedRunPolicy? = nil
        var timeZoneID: String?
        var paused: Bool?
        var end: Date?
        var localHour: Int?
        var localMinute: Int?

        var zone: TimeZone { timeZoneID.flatMap(TimeZone.init(identifier:)) ?? .current }
        var isPaused: Bool { paused == true }
        var calendar: Calendar {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = zone
            return cal
        }

        mutating func pinTime(to zone: TimeZone) {
            timeZoneID = zone.identifier
            localHour = calendar.component(.hour, from: next)
            localMinute = calendar.component(.minute, from: next)
            if rule == .weekdays && calendar.isDateInWeekend(next) { next = following(next) }
        }

        mutating func setTiming(_ date: Date, rule: Repeat, zone: TimeZone) {
            // An adjusted occurrence during a clock change is still on the original cadence.
            guard next != date || self.rule != rule || timeZoneID != zone.identifier || localHour == nil || localMinute == nil else { return }
            next = date
            self.rule = rule
            pinTime(to: zone)
        }

        /// Compute using wall time in the selected zone. An absent time on a spring-forward
        /// day moves to the next available time, then returns to its original hour the next day.
        func following(_ date: Date) -> Date {
            if rule == .none { return next }
            if rule == .hourly {
                let elapsed = max(0, date.timeIntervalSince(next))
                return next.addingTimeInterval((floor(elapsed / 3600) + 1) * 3600)
            }
            let cal = calendar
            var match = DateComponents(hour: localHour ?? cal.component(.hour, from: next),
                                       minute: localMinute ?? cal.component(.minute, from: next),
                                       second: cal.component(.second, from: next))
            if rule == .weekly { match.weekday = cal.component(.weekday, from: next) }
            var cursor = date
            for _ in 0..<8 {
                guard let candidate = cal.nextDate(after: cursor, matching: match, matchingPolicy: .nextTime,
                                                   repeatedTimePolicy: .first, direction: .forward), candidate > cursor else { break }
                if rule != .weekdays || !cal.isDateInWeekend(candidate) { return candidate }
                cursor = candidate
            }
            return .distantFuture
        }

        func upcoming(limit: Int = 3) -> [Date] {
            var dates = [Date]()
            var cursor = next
            while dates.count < limit, cursor < .distantFuture, end.map({ cursor <= $0 }) ?? true {
                dates.append(cursor)
                guard rule != .none else { break }
                cursor = following(cursor)
            }
            return dates
        }

        func resuming(at now: Date) -> Item? {
            var copy = self
            if copy.next <= now {
                guard rule != .none else { return nil }
                copy.next = following(now)
            }
            guard copy.next < .distantFuture, end.map({ copy.next <= $0 }) ?? true else { return nil }
            copy.paused = false
            return copy
        }

        func display(_ date: Date) -> String {
            let formatter = DateFormatter()
            formatter.timeZone = zone
            formatter.setLocalizedDateFormatFromTemplate("EEE MMM d jmm z")
            return formatter.string(from: date)
        }
        var policy: MissedRunPolicy { missedRunPolicy ?? .skipAfterTwoHours }

        func hasNearbyOccurrence(at now: Date) -> Bool {
            let window: TimeInterval = 5 * 60
            return next.timeIntervalSince(now) <= window || lastRun.map { now.timeIntervalSince($0) <= window } == true
        }

        /// Compare the most recent possible occurrence with the grace window, while keeping the
        /// persisted occurrence ID stable until an enqueue is acknowledged.
        func isTooLate(at now: Date) -> Bool {
            let cutoff = now.addingTimeInterval(-2 * 3600)
            guard policy == .skipAfterTwoHours, next < cutoff else { return false }
            guard rule != .none else { return true }
            let nearest = following(cutoff.addingTimeInterval(-1))
            let firstInWindow = nearest < cutoff ? following(nearest) : nearest
            return firstInWindow > now
        }

        /// Stable across a crash between durable task creation and schedule acknowledgement.
        var occurrenceID: String {
            // The schedule file stores ISO 8601 timestamps at second precision. Keep the existing
            // millisecond key format and derive it from the same second that survives persistence.
            let milliseconds = Int64(floor(next.timeIntervalSince1970)) * 1000
            return "schedule:" + id.uuidString.lowercased() + ":" + String(milliseconds)
        }
    }

    struct Dispatch {
        let item: Item
        let taskID: UUID
    }

    /// File-backed state with injectable storage for recovery tests. The task store acts as a durable outbox:
    /// create/deduplicate the occurrence there BEFORE advancing the schedule here. Recovery can safely retry
    /// the handoff, but never replays an existing running, interrupted or completed task.
    @MainActor
    final class Store {
        let file: URL
        private var readError: String?
        private var writeError: String?
        var storageError: String? { readError ?? writeError }
        private(set) var lastNotice: String?

        init(file: URL) { self.file = file }

        var all: [Item] { (try? load()) ?? [] }

        private func load() throws -> [Item] {
            do {
                guard FileManager.default.fileExists(atPath: file.path) else {
                    readError = nil
                    return []
                }
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                let items = try decoder.decode([Item].self, from: Data(contentsOf: file))
                readError = nil
                return items.sorted { $0.next < $1.next }
            } catch {
                readError = "Schedules couldn't be read safely. The existing file was preserved; scheduled starts are disabled."
                throw error
            }
        }

        private func save(_ items: [Item]) throws {
            do {
                let fm = FileManager.default
                try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                try encoder.encode(items).write(to: file, options: .atomic)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                writeError = nil
            } catch {
                writeError = "Couldn't save schedules. Check the schedule before retrying."
                throw error
            }
        }

        private func publishChange() {
            NotificationCenter.default.post(name: Scheduler.didChange, object: nil)
        }

        @discardableResult
        func add(_ item: Item) -> Bool {
            do {
                var items = try load()
                guard !items.contains(where: { $0.id == item.id }) else { return false }
                items.append(item)
                try save(items)
                publishChange()
                return true
            }
            catch { return false }
        }

        /// Reject an editor that was left open while an occurrence fired or someone else edited it.
        func replace(_ original: Item, with updated: Item) -> Bool {
            do {
                var items = try load()
                guard original.id == updated.id, let index = items.firstIndex(of: original) else { return false }
                items[index] = updated
                try save(items)
                publishChange()
                return true
            } catch { return false }
        }

        @discardableResult
        func remove(_ id: UUID) -> Bool {
            do {
                try save(try load().filter { $0.id != id })
                publishChange()
                return true
            }
            catch { return false }
        }

        func dispatchDue(now: Date = Date(), eligible: (Item) -> Bool = { _ in true }, enqueue: (Item, String) -> UUID?) -> Dispatch? {
            let priorError = storageError
            var changed = false
            defer { if changed || storageError != priorError { publishChange() } }
            do {
                let stored = try load()
                var missed: [Item] = []
                var items = stored.compactMap { item -> Item? in
                    if let end = item.end, end < now { return nil }
                    if !item.isPaused, item.next <= now, item.isTooLate(at: now) {
                        missed.append(item)
                        return advanced(item, at: now, dispatched: false)
                    }
                    return item
                }
                if items != stored {
                    try save(items)
                    changed = true
                    if let first = missed.first {
                        lastNotice = missed.count == 1
                            ? "Skipped “\(first.request.prefix(100))\(first.request.count > 100 ? "…" : "")” because it was more than two hours late."
                            : "Skipped \(missed.count) schedules that were more than two hours late."
                    }
                }
                for index in items.indices where !items[index].isPaused && items[index].next <= now {
                    let item = items[index]
                    // A busy lane is not a queue failure. Leave that item due and allow the
                    // next eligible occurrence to proceed without changing its identity.
                    guard eligible(item) else { continue }
                    guard let taskID = enqueue(item, item.occurrenceID) else {
                        writeError = "Scheduled task couldn't be saved. Its schedule stays due; check Tasks & Recovery."
                        return nil
                    }
                    if let next = advanced(item, at: now, dispatched: true) { items[index] = next }
                    else { items.remove(at: index) }
                    try save(items)
                    changed = true
                    return Dispatch(item: item, taskID: taskID)
                }
                return nil
            } catch { return nil }
        }

        private func advanced(_ item: Item, at now: Date, dispatched: Bool) -> Item? {
            guard item.rule != .none else { return nil }
            var copy = item
            copy.next = item.following(now)
            guard copy.next < .distantFuture, item.end.map({ copy.next <= $0 }) ?? true else { return nil }
            if dispatched { copy.lastRun = now }
            return copy
        }
    }

    static let didChange = Notification.Name("ClinqySchedulesChanged")
    static func save(_ item: Item, replacing original: Item?) -> Bool {
        guard !item.request.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              item.reply == nil || item.workspaceID != nil,
              item.request == Secrets.mask(item.request),
              item.end.map({ $0 >= item.next }) ?? true else { return false }
        if let original { return store.replace(original, with: item) }
        return store.add(item)
    }

    private static let store = Store(file: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Clinqy/schedules.json"))
    static var all: [Item] { store.all }
    static var storageError: String? { store.storageError }
    static var lastNotice: String? { store.lastNotice }

    /// Schedules `request` at `when`. Missed repeating runs coalesce into one catch-up by default.
    @discardableResult
    static func add(request: String, when: Date, repeat rule: Repeat = .none, missed: MissedRunPolicy = .catchUpLatest, workspaceID: UUID? = nil) -> String {
        let text = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "FAILED: nothing to schedule" }
        guard text == Secrets.mask(text) else { return "FAILED: remove credentials from the scheduled request" }
        var first = when
        if first < Date() {
            first = rule == .none ? Calendar.current.date(byAdding: .day, value: 1, to: first) ?? first : nextOccurrence(after: Date(), from: first, rule: rule)
        }
        if rule == .weekdays, Calendar.current.isDateInWeekend(first) { first = nextOccurrence(after: first, from: first, rule: .weekdays) }
        var item = Item(request: text, next: first, rule: rule, workspaceID: workspaceID, missedRunPolicy: missed)
        item.pinTime(to: .current)
        guard store.add(item) else { return "FAILED: " + (store.storageError ?? "Couldn't save schedule") }
        Agent.writeLog("scheduled: “\(text)” · \(describe(item))")
        return "scheduled: “\(text)” — \(describe(item)); \(missed.label.lowercased())"
    }

    /// Schedules from a natural phrase: "at 9am", "tomorrow 8:30", "in 20 minutes", "every weekday at 9",
    /// "daily at 18:00", "every hour". nil when the phrase can't be read.
    @discardableResult
    static func add(request: String, phrase: String, missed: MissedRunPolicy = .catchUpLatest, workspaceID: UUID? = nil) -> String? {
        guard let (when, rule) = parse(phrase) else { return nil }
        return add(request: request, when: when, repeat: rule, missed: missed, workspaceID: workspaceID)
    }

    @discardableResult
    static func remove(_ id: UUID) -> Bool { store.remove(id) }

    /// "Tomorrow 9:00 AM · weekdays".
    static func describe(_ item: Item) -> String {
        if item.isPaused { return "Paused · " + item.rule.label }
        if item.zone.identifier != TimeZone.current.identifier { return item.rule.label + " · " + item.display(item.next) }
        let cal = Calendar.current
        let time = item.next.formatted(date: .omitted, time: .shortened)
        let day = cal.isDateInToday(item.next) ? "today" : cal.isDateInTomorrow(item.next) ? "tomorrow"
            : item.next.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
        switch item.rule {
        case .none: return "\(day) \(time)"
        case .weekly: return "weekly · " + item.display(item.next)
        case .hourly: return "every hour, next \(time)"
        case .daily: return "daily at \(time)"
        case .weekdays: return "weekdays at \(time)"
        }
    }

    static func dispatchDue(now: Date = Date(), eligible: (Item) -> Bool = { _ in true }, enqueue: (Item, String) -> UUID?) -> Dispatch? {
        store.dispatchDue(now: now, eligible: eligible, enqueue: enqueue)
    }

    /// Latest daily occurrence already due today. Restarts use its stable timestamp for task deduplication.
    static func dailyOccurrence(time: String, now: Date = Date(), lastRun: Date?, catchUp: Bool = true) -> Date? {
        let parts = time.split(separator: ":")
        guard parts.count == 2, let hour = Int(parts[0]), let minute = Int(parts[1]),
              (0..<24).contains(hour), (0..<60).contains(minute),
              let occurrence = Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: now),
              occurrence <= now, lastRun.map({ $0 < occurrence }) ?? true else { return nil }
        // Legacy workflow schedules have no explicit missed-run policy. Preserve their original minute-only
        // behavior; durable queued occurrences still resume through TaskStore after dispatch.
        if !catchUp, now.timeIntervalSince(occurrence) >= 60 { return nil }
        return occurrence
    }

    private static func nextOccurrence(after now: Date, from base: Date, rule: Repeat) -> Date {
        var item = Item(request: "", next: base, rule: rule)
        item.pinTime(to: .current)
        if item.next > now { return item.next }
        return item.following(now)
    }

    // MARK: - Natural phrases

    /// Reads "in 20 minutes", "at 9", "at 9:30 pm", "tomorrow at 8", "tonight", "every weekday at 9am",
    /// "daily 18:00", "every morning", "every hour", "monday at 10". Returns the first run and the repeat rule.
    static func parse(_ phrase: String, now: Date = Date(), zone: TimeZone = .current) -> (Date, Repeat)? {
        let p = phrase.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = zone
        func has(_ pattern: String) -> Bool { p.range(of: pattern, options: .regularExpression) != nil }
        func match(_ pattern: String) -> [String]? {
            guard let re = try? NSRegularExpression(pattern: pattern),
                  let m = re.firstMatch(in: p, range: NSRange(p.startIndex..., in: p)) else { return nil }
            return (0..<m.numberOfRanges).map { Range(m.range(at: $0), in: p).map { String(p[$0]) } ?? "" }
        }

        // "in 20 minutes", "in 2 hours", "in an hour"
        if let m = match(#"\bin (\d+|an?|half an) ?(min|minute|minutes|mins|hour|hours|hr|hrs)\b"#) {
            let n = Int(m[1]) ?? (m[1] == "half an" ? 0 : ["a", "an"].contains(m[1]) ? 1 : -1)
            guard (1...525600).contains(n) || m[1] == "half an" else { return nil }
            let minutes = m[2].hasPrefix("h") ? (m[1] == "half an" ? 30 : n * 60) : n
            return (now.addingTimeInterval(TimeInterval(minutes * 60)), .none)
        }

        var rule: Repeat = has(#"\bevery ?hour\b|\bhourly\b"#) ? .hourly
            : has(#"\b(every )?(weekday|weekdays|working day|workday)s?\b|\bmon(day)?\s*(-|to|–)\s*fri(day)?\b"#) ? .weekdays
            : has(#"\b(every ?day|daily|every (morning|evening|night|afternoon))\b"#) ? .daily
            : .none
        if rule == .hourly {
            let minute = match(#":(\d{2})"#).flatMap { Int($0[1]) } ?? cal.component(.minute, from: now)
            guard (0..<60).contains(minute) else { return nil }
            var d = cal.date(bySettingHour: cal.component(.hour, from: now), minute: minute, second: 0, of: now) ?? now
            if d <= now { d = cal.date(byAdding: .hour, value: 1, to: d) ?? d }
            return (d, .hourly)
        }

        // Time of day: "9", "9:30", "9am", "9.30 pm", "18:00", "noon", or a part of the day.
        let namedDay = #"\b(sun|mon|tue|wed|thu|fri|sat)(day|s|sday|nesday|rsday|urday)?\b"#
        var hour: Int?, minute = 0
        if has(#"\bnoon\b"#) { hour = 12 } else if has(#"\bmidnight\b"#) { hour = 0 }
        else if let m = match(#"\b(\d{1,2})(?:[:.](\d{2}))?\s*(am|pm|a\.m\.|p\.m\.)?(?![\d/])"#), !m[1].isEmpty,
                (p.range(of: #"\b(at|@|by|around)\s*\d"#, options: .regularExpression) != nil || !m[3].isEmpty || !m[2].isEmpty
                 || has(#"^\d|\b(today|tomorrow|weekly)\b"#) || has(namedDay) || rule != .none) {
            var h = Int(m[1]) ?? 0
            minute = Int(m[2]) ?? 0
            if !m[3].isEmpty, !(1...12).contains(h) { return nil }
            if m[3].hasPrefix("p"), h < 12 { h += 12 }
            if m[3].hasPrefix("a"), h == 12 { h = 0 }
            // "at 7" with no am/pm, said after 7 am: the 7 o'clock still ahead today (7 pm).
            if m[3].isEmpty, h >= 1, h < 12, !m[1].hasPrefix("0"), rule == .none, !has(#"\b(tomorrow|morning|sun|mon|tue|tues|wed|thu|thurs|fri|sat|sunday|monday|tuesday|wednesday|thursday|friday|saturday)\b"#),
               let today = cal.date(bySettingHour: h, minute: minute, second: 0, of: now), today <= now,
               let later = cal.date(bySettingHour: h + 12, minute: minute, second: 0, of: now), later > now { h += 12 }
            guard h < 24, minute < 60 else { return nil }
            hour = h
        }
        else if has(#"\bmorning\b"#) { hour = 9 } else if has(#"\bafternoon\b"#) { hour = 14 }
        else if has(#"\bevening\b"#) { hour = 18 } else if has(#"\b(tonight|night)\b"#) { hour = 21 }

        // Day: today (default), tomorrow, or a weekday name.
        var day = now
        var explicitDay = has(#"\btoday\b"#)
        if has(#"\btomorrow\b"#) { day = cal.date(byAdding: .day, value: 1, to: now) ?? now; explicitDay = true }
        else if let m = match(namedDay), rule == .none {
            let names = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]
            if let idx = names.firstIndex(of: m[1]) {
                let delta = (idx + 1 - cal.component(.weekday, from: now) + 7) % 7
                day = cal.date(byAdding: .day, value: delta, to: now) ?? now
                if has(#"\b(every|weekly)\b"#) { rule = .weekly }
                if delta == 0, let hour, let today = cal.date(bySettingHour: hour, minute: minute, second: 0, of: now), today <= now {
                    day = cal.date(byAdding: .day, value: 7, to: now) ?? now
                }
                explicitDay = true
            }
        }
        if rule == .none {
            if has(#"\bweekly\b"#) { rule = .weekly }
            else if has(#"\bevery\b"#) { return nil }
        }
        guard let hour else { return nil }
        guard var d = cal.date(bySettingHour: hour, minute: minute, second: 0, of: day) else { return nil }
        if d <= now {
            if explicitDay { return nil }
            guard let tomorrow = cal.date(byAdding: .day, value: 1, to: day),
                  let next = cal.date(bySettingHour: hour, minute: minute, second: 0, of: tomorrow) else { return nil }
            d = next
        }
        if rule == .weekdays, cal.isDateInWeekend(d) {
            var first = Item(request: "", next: d, rule: .weekdays)
            first.pinTime(to: zone)
            d = first.next
        }
        return (d, rule)
    }
}
