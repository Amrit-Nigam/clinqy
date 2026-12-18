import Foundation

enum Secrets { static func mask(_ text: String) -> String { text } }
enum Agent { static func writeLog(_ line: String) {} }

@main struct SchedulerTests {
    @MainActor static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("clinqy-scheduler-tests-\(UUID())")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var checks = 0
        func check(_ value: Bool, _ label: String) { precondition(value, label); checks += 1 }
        func item(_ request: String = "Read report", late: TimeInterval = 60, rule: Scheduler.Repeat = .none,
                  policy: Scheduler.MissedRunPolicy? = .catchUpLatest) -> Scheduler.Item {
            Scheduler.Item(request: request, next: now.addingTimeInterval(-late), rule: rule, missedRunPolicy: policy)
        }
        let tasksFile = root.appendingPathComponent("tasks.json")
        let tasks = TaskStore(file: tasksFile)
        let schedulesFile = root.appendingPathComponent("schedules.json")
        let schedules = Scheduler.Store(file: schedulesFile)
        var first = item()
        first.workspaceID = UUID()
        check(schedules.add(first), "persists schedule")
        check(!schedules.add(first) && schedules.all.count == 1, "retrying a new schedule keeps a single record")
        check(schedules.dispatchDue(now: now, enqueue: { _, _ in nil }) == nil, "failed durable queue does not dispatch")
        check(schedules.all.first?.id == first.id, "failed enqueue does not acknowledge schedule")
        check(schedules.storageError != nil, "enqueue failure is surfaced")
        let dispatch = schedules.dispatchDue(now: now) { request, key in
            check(!schedules.all.isEmpty, "schedule remains due before durable enqueue")
            return tasks.enqueue(request.request, source: .mac, background: true, idempotencyKey: key, workspaceID: request.workspaceID)
        }!
        check(schedules.all.isEmpty, "one-off removed only after enqueue")
        check(tasks.record(dispatch.taskID)?.background == true, "scheduled task is background")
        check(tasks.record(dispatch.taskID)?.dispatchKey == first.occurrenceID, "occurrence key retained")
        check(tasks.start(dispatch.taskID), "starts queued task")
        check(tasks.beginAction(dispatch.taskID, kind: "send"), "side effect checkpoint saved")

        // Simulate crash after task creation but before schedule acknowledgement by restoring the old
        // schedule file while retaining tasks.json. An in-flight send is never started again.
        check(schedules.add(first), "restores unacknowledged schedule")
        let restoredTasks = TaskStore(file: tasksFile)
        let restoredSchedules = Scheduler.Store(file: schedulesFile)
        let recovered = restoredSchedules.dispatchDue(now: now) { request, key in
            restoredTasks.enqueue(request.request, source: .mac, background: true, idempotencyKey: key)
        }!
        check(recovered.taskID == dispatch.taskID, "handoff retry deduplicates existing task")
        check(restoredTasks.record(dispatch.taskID)?.workspaceID == first.workspaceID, "scheduled agent identity survives restart")
        check(restoredTasks.records.count == 1, "no duplicate task after crash")
        check(restoredTasks.record(recovered.taskID)?.state == .interrupted, "uncertain send remains interrupted")
        check(!restoredTasks.start(recovered.taskID, explicitlyReviewed: true), "interrupted side effect cannot replay")
        check(restoredTasks.record(recovered.taskID)?.unverifiedAction == "send", "uncertain outcome retained")
        check(restoredTasks.record(recovered.taskID)?.pendingProvenance?.delivery == .unknown, "restart does not invent delivery acknowledgement")

        // Crash before execution retains a reviewable queue rather than silently losing or replaying it.
        let second = item("Queued before crash")
        check(restoredSchedules.add(second), "adds queued crash case")
        let queued = restoredTasks.enqueue(second.request, source: .mac, background: true, idempotencyKey: second.occurrenceID)!
        let again = TaskStore(file: tasksFile)
        let queuedDispatch = restoredSchedules.dispatchDue(now: now) { request, key in
            again.enqueue(request.request, source: .mac, background: true, idempotencyKey: key)
        }!
        check(queuedDispatch.taskID == queued && again.record(queued)?.requiresReview == true, "restored queue requires explicit review")
        check(!again.start(queued), "restored schedule never auto-starts")

        // Acknowledgement failure after durable enqueue must retain both the due occurrence and task.
        let failureURL = root.appendingPathComponent("ack.json")
        let failure = Scheduler.Store(file: failureURL)
        let third = item("Ack failed")
        check(failure.add(third), "adds acknowledgement failure case")
        let original = try Data(contentsOf: failureURL)
        var durableID: UUID?
        let failed = failure.dispatchDue(now: now) { request, key in
            durableID = again.enqueue(request.request, source: .mac, background: true, idempotencyKey: key)
            try! fm.removeItem(at: failureURL)
            try! fm.createDirectory(at: failureURL, withIntermediateDirectories: false)
            return durableID
        }
        check(failed == nil && failure.storageError != nil, "acknowledgement write failure reported")
        check(again.record(durableID)?.state == .queued, "task survives failed acknowledgement in current process")
        try fm.removeItem(at: failureURL)
        try original.write(to: failureURL)
        let recoveredAck = failure.dispatchDue(now: now) { request, key in
            again.enqueue(request.request, source: .mac, background: true, idempotencyKey: key)
        }
        check(recoveredAck?.taskID == durableID, "acknowledgement retry returns same queued task")
        check(failure.all.isEmpty && failure.storageError == nil, "successful acknowledgement clears failure")

        let missed = Scheduler.Store(file: root.appendingPathComponent("missed.json"))
        check(missed.add(item("Catch up", late: 30 * 3600, rule: .hourly)), "adds missed repeat")
        var enqueues = 0
        check(missed.dispatchDue(now: now) { _, _ in enqueues += 1; return UUID() } != nil, "default catches up latest once")
        check(enqueues == 1 && missed.all.first!.next > now, "coalesces backlog into one occurrence")
        check(missed.dispatchDue(now: now) { _, _ in enqueues += 1; return UUID() } == nil && enqueues == 1, "does not replay missed backlog")
        let legacy = Scheduler.Store(file: root.appendingPathComponent("legacy.json"))
        check(legacy.add(item("Legacy skip", late: 3 * 3600, policy: nil)), "adds legacy schedule")
        check(legacy.all.first?.policy == .skipAfterTwoHours, "preserves legacy missed-run policy")
        check(legacy.dispatchDue(now: now) { _, _ in preconditionFailure("must not enqueue skipped job") } == nil, "legacy late occurrence skipped")
        check(legacy.all.isEmpty && legacy.lastNotice != nil, "skipped occurrence is visible")
        let explicitSkip = Scheduler.Store(file: root.appendingPathComponent("skip.json"))
        check(explicitSkip.add(item("Explicit skip", late: 3 * 3600, policy: .skipAfterTwoHours)), "adds explicit skip policy")
        check(explicitSkip.dispatchDue(now: now) { _, _ in preconditionFailure("must not enqueue") } == nil, "explicit skip is enforced")

        let recentRepeat = Scheduler.Store(file: root.appendingPathComponent("recent-repeat.json"))
        let asleep = item("Hourly after sleep", late: 8 * 3600 + 90, rule: .hourly, policy: .skipAfterTwoHours)
        check(recentRepeat.add(asleep), "persist hourly repeat before sleep")
        let recent = recentRepeat.dispatchDue(now: now) { _, key in
            check(key == asleep.occurrenceID, "coalescing recent repeat keeps the original durable identity")
            return UUID()
        }
        check(recent?.item.id == asleep.id && recentRepeat.all.first?.next == now.addingTimeInterval(3510),
              "a recent occurrence runs once even when older hourly slots were missed")
        check(recentRepeat.all.first?.hasNearbyOccurrence(at: now) == true, "flag an extra run near the last automatic dispatch")
        check(recentRepeat.all.first?.hasNearbyOccurrence(at: now.addingTimeInterval(600)) == false,
              "run now remains available between automatic occurrences")

        let partialSecond = item("Subsecond schedule", late: 19.4)
        check(recentRepeat.add(partialSecond), "persist a time with fractional seconds")
        check(recentRepeat.all.first?.occurrenceID == partialSecond.occurrenceID, "durable identity survives ISO 8601 precision")

        let backlog = Scheduler.Store(file: root.appendingPathComponent("backlog.json"))
        check(backlog.add(item("Missed one", late: 6 * 3600, policy: .skipAfterTwoHours))
            && backlog.add(item("Missed two", late: 5 * 3600, policy: .skipAfterTwoHours)),
              "persist multiple stale occurrences")
        let fresh = item("Within grace", late: 2 * 3600, policy: .skipAfterTwoHours)
        check(backlog.add(fresh), "persist occurrence at the grace boundary")
        let processed = backlog.dispatchDue(now: now) { _, _ in UUID() }
        check(processed?.item.id == fresh.id && backlog.all.isEmpty, "stale occurrences do not block an eligible schedule")
        check(backlog.lastNotice?.contains("2 schedules") == true, "missed status survives a successful dispatch in the same tick")

        let zone = TimeZone(identifier: "America/New_York")!
        let iso = ISO8601DateFormatter()
        let spring = iso.date(from: "2026-03-07T07:30:00Z")!
        var dst = Scheduler.Item(request: "Wall clock", next: spring, rule: .daily)
        dst.pinTime(to: zone)
        let slots = dst.upcoming()
        check(slots.count == 3 && slots[2] == iso.date(from: "2026-03-09T06:30:00Z"), "DST gap never drifts the following day")
        dst.next = slots[1]
        dst.setTiming(dst.next, rule: dst.rule, zone: zone)
        check(dst.upcoming()[1] == slots[2], "saving unrelated edits during a DST gap preserves the original cadence")
        let week = Scheduler.parse("every Monday at 9am", now: spring, zone: zone)!
        check(week.1 == .weekly && week.0 == iso.date(from: "2026-03-09T13:00:00Z"), "Monday is weekly in the selected zone")
        let weekly = Scheduler.parse("weekly at 9am", now: spring, zone: zone)
        check(weekly?.1 == .weekly && weekly?.0 == iso.date(from: "2026-03-07T14:00:00Z"), "weekly time keeps a weekly repeat")
        let tomorrow = Scheduler.parse("tomorrow 8", now: spring, zone: zone)
        check(tomorrow?.0 == iso.date(from: "2026-03-08T12:00:00Z") && tomorrow?.1 == Scheduler.Repeat.none,
              "tomorrow without at selects the time in the chosen zone")
        check(Scheduler.parse("today at 01:00", now: spring, zone: zone) == nil, "explicit today cannot roll into tomorrow")
        check(Scheduler.parse("every month at 9am", now: spring, zone: zone) == nil, "unsupported repeat cannot silently schedule once")
        check(Scheduler.parse("hourly at :92", now: now) == nil && Scheduler.parse("at 15pm", now: now) == nil, "reject impossible clock times")
        check(Scheduler.parse("in 99999999999999999999 hours", now: now) == nil, "reject overflowing duration")
        var paused = item("Paused", rule: .daily)
        paused.paused = true
        let states = Scheduler.Store(file: root.appendingPathComponent("states.json"))
        check(states.add(paused), "add paused item")
        check(states.dispatchDue(now: now) { _, _ in preconditionFailure("unexpected paused run") } == nil, "paused never dispatches")
        let loaded = states.all.first!
        let resumed = loaded.resuming(at: now)!
        check(resumed.next > now && !resumed.isPaused, "resume skips paused occurrences")
        var pastOneOff = item("Paused one-off")
        pastOneOff.paused = true
        check(pastOneOff.resuming(at: now) == nil, "an overdue paused one-off requires a new date to resume")
        check(states.replace(loaded, with: resumed), "persist edited time")
        check(!states.replace(loaded, with: resumed), "stale editor cannot overwrite changed state")
        var expired = item("Expired", rule: .hourly)
        expired.end = now.addingTimeInterval(-10)
        check(states.add(expired), "add bounded routine")
        check(states.dispatchDue(now: now) { _, _ in preconditionFailure("expired schedules cannot catch up") } == nil && states.all.count == 1, "end date takes priority over catch up")
        let brokenURL = root.appendingPathComponent("broken.json")
        try Data("broken".utf8).write(to: brokenURL)
        let broken = Scheduler.Store(file: brokenURL)
        check(!broken.add(item()) && broken.storageError != nil, "corrupt schedules reject writes")
        check(broken.dispatchDue(now: now) { _, _ in preconditionFailure("must not enqueue") } == nil, "corrupt schedules never dispatch")
        check(try String(contentsOf: brokenURL, encoding: .utf8) == "broken", "corrupt original preserved")
        try Data("[]".utf8).write(to: brokenURL)
        check(broken.all.isEmpty && broken.storageError == nil, "load clears a recovered read failure")
        let scheduleMode = try fm.attributesOfItem(atPath: schedulesFile.path)[.posixPermissions] as? Int
        check(scheduleMode == 0o600, "schedule contents are private")
        check(Scheduler.dailyOccurrence(time: "99:00", now: now, lastRun: nil) == nil, "invalid daily time rejected")
        let midnight = Calendar.current.startOfDay(for: now)
        check(Scheduler.dailyOccurrence(time: "00:00", now: now, lastRun: nil) == midnight, "daily workflow catches up today")
        check(Scheduler.dailyOccurrence(time: "00:00", now: now, lastRun: now) == nil, "acknowledged daily workflow not repeated")
        check(Scheduler.dailyOccurrence(time: "00:00", now: midnight.addingTimeInterval(30), lastRun: nil, catchUp: false) == midnight, "legacy workflow remains eligible within its scheduled minute")
        check(Scheduler.dailyOccurrence(time: "00:00", now: midnight.addingTimeInterval(60), lastRun: nil, catchUp: false) == nil, "legacy workflow does not unexpectedly catch up later")
        check(BackgroundPolicy.route(["do": "verify", "path": "/tmp/report.pdf"], hasWorkerPage: false) == .api, "saved-file verification uses direct tools")
        check(BackgroundPolicy.route(["do": "verify", "text": "Submitted"], hasWorkerPage: true) == .browser, "owned browser verification allowed")
        if case .attention = BackgroundPolicy.route(["do": "verify", "id": "e2", "value": "changed"], hasWorkerPage: true) { checks += 1 }
        else { preconditionFailure("background verification must not inspect native field") }
        if case .attention = BackgroundPolicy.route(["do": "verify", "text": "Submitted"], hasWorkerPage: false) { checks += 1 }
        else { preconditionFailure("no worker must not inspect foreground") }
        let textPath = root.appendingPathComponent("text-requests.sqlite")
        let turns = TaskStore(file: textPath)
        let owner = UUID()
        var note = item("Draft a recap")
        note.workspaceID = owner
        note.reply = .draft
        let lanes = Scheduler.Store(file: root.appendingPathComponent("lanes.json"))
        let desktop = item("Check the browser")
        check(lanes.add(desktop) && lanes.add(note), "independent due schedules")
        let firstEligible = lanes.dispatchDue(now: now, eligible: { $0.reply != nil }) { item, _ in
            check(item.reply == .draft, "only text-only lane dispatched when Mac is occupied")
            return UUID()
        }
        check(firstEligible?.item.id == note.id && lanes.all.first?.id == desktop.id, "deferred schedule remains due")
        check(lanes.dispatchDue(now: now, eligible: { _ in false }, enqueue: { _, _ in UUID() }) == nil &&
              lanes.storageError == nil && lanes.all.first?.occurrenceID == desktop.occurrenceID, "blocked lane is neither consumed nor reported as storage failure")
        check(lanes.dispatchDue(now: now, enqueue: { _, _ in UUID() })?.item.id == desktop.id, "deferred schedule starts when capacity returns")
        let noHistory = turns.enqueue(note.request, source: .mac, idempotencyKey: "schedule-now:test", workspaceID: owner, scheduledReply: .ask)!
        check(turns.record(noHistory)?.includeChatHistory == false, "no recent messages by default")
        note.includeChatHistory = true
        let scheduleData = try JSONEncoder().encode(note)
        let restoredNote = try JSONDecoder().decode(Scheduler.Item.self, from: scheduleData)
        check(restoredNote.reply == .draft && restoredNote.workspaceID == owner, "preserve scheduled mode and owner")
        check(turns.enqueue(note.request, source: .mac, idempotencyKey: note.occurrenceID, scheduledReply: .ask) == nil, "no text job without chat")
        let turnID = turns.enqueue(note.request, source: .mac, idempotencyKey: note.occurrenceID, workspaceID: owner, scheduledReply: note.reply, includeChatHistory: restoredNote.includeChatHistory)!
        check(turns.start(turnID), "scheduled draft starts")
        let reopened = TaskStore(file: textPath)
        check(reopened.record(turnID)?.state == .interrupted && reopened.record(turnID)?.scheduledReply == .draft, "crash keeps draft capability boundary")
        check(reopened.record(turnID)?.includeChatHistory == true, "history choice survives crash with the occurrence")
        check(reopened.requestResume(turnID) && reopened.record(turnID)?.scheduledReply == .draft, "retry remains text-only")
        check(reopened.enqueue("new request", source: .mac, idempotencyKey: note.occurrenceID) == turnID &&
              reopened.record(turnID)?.scheduledReply == .draft, "duplicate dispatch cannot promote a draft to actions")
        let protected = TaskStore(file: root.appendingPathComponent("background-only.sqlite"))
        let automatic = protected.enqueue("Automatic", source: .mac, background: false, idempotencyKey: "schedule:a")!
        let extra = protected.enqueue("Extra", source: .mac, idempotencyKey: "schedule-now:b")!
        let child = protected.enqueue("Part", source: .mac, parentID: automatic)!
        let workflow = protected.enqueue("Workflow", source: .mac, idempotencyKey: "workflow:w")!
        for id in [automatic, extra, child, workflow] {
            check(protected.record(id)?.background == true && protected.record(id)?.foregroundForbidden == true, "unattended lane is durable")
            check(!protected.update(id, background: false) && protected.record(id)?.localCommand == false, "no escalation or command history for unattended records")
        }
        check(protected.start(workflow) && protected.update(workflow, completedSteps: 1), "workflow made progress")
        let reloaded = TaskStore(file: root.appendingPathComponent("background-only.sqlite"))
        check(!reloaded.requestResume(workflow) && reloaded.record(workflow)?.state == .interrupted, "a partially completed workflow cannot restart from step one")
        var legacyTask = protected.record(extra)!
        legacyTask.foregroundForbidden = nil
        legacyTask.background = false
        let legacyJSON = root.appendingPathComponent("pre-policy.json")
        try JSONEncoder().encode([legacyTask]).write(to: legacyJSON)
        let migrated = TaskStore(file: root.appendingPathComponent("pre-policy.sqlite"), legacyFile: legacyJSON)
        check(migrated.record(extra)?.background == true && migrated.record(extra)?.foregroundForbidden == true, "legacy schedule gains background boundary before review")
        check(migrated.find(legacyTask.shortID)?.foregroundForbidden == true, "SQL lookup preserves legacy boundary")
        let local = migrated.enqueue("regular task", source: .mac, background: false)!
        check(migrated.record(local)?.localCommand == true && migrated.record(local)?.background == false, "command bar can still start normal foreground work")
        print("PASS: \(checks) durable scheduling and recovery checks")
    }
}
