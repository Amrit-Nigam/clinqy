import Foundation

enum Secrets {
    static func mask(_ text: String) -> String { text.replacingOccurrences(of: "fixture-secret", with: "[private]") }
}

@main struct CompanionTaskTests {
    @MainActor static func main() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "CompanionTaskTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            try? FileManager.default.removeItem(at: root)
            defaults.removePersistentDomain(forName: suite)
        }
        let store = TaskStore(file: root.appendingPathComponent("tasks.sqlite"))
        let supervisor = RunSupervisor(defaults: defaults)
        supervisor.questionTimeout = nil
        var checks = 0
        var stopped: [UUID] = []
        var revealed: [UUID] = []
        supervisor.onReveal = { revealed.append($0) }
        func check(_ ok: Bool, _ reason: String) { precondition(ok, reason); checks += 1 }
        func screen() -> CompanionTasks.Snapshot {
            CompanionTasks.snapshot(store: store, supervisor: supervisor)
        }
        func dashboard() -> CompanionTasks.Activity {
            CompanionTasks.activity(store: store, supervisor: supervisor)
        }
        func row(_ id: UUID) -> CompanionTasks.Row { screen().rows.first { $0.id == id }! }
        func act(_ command: CompanionTasks.Action, _ selected: CompanionTasks.Row) -> Bool {
            CompanionTasks.perform(command, on: selected, store: store, supervisor: supervisor) { stopped.append($0) }
        }
        func register(_ id: UUID) {
            supervisor.register(run: id, source: .mac, title: "unredacted fixture-secret", background: true)
        }
        check(screen().rows.isEmpty && screen().latest == nil, "empty")
        check(dashboard().total == 0 && dashboard().recent.isEmpty, "empty dashboard")
        let a = store.enqueue("Write note", source: .mac)!
        let b = store.enqueue("Inspect project", source: .mac, background: false)!
        check(screen().queuedCount == 2 && screen().activeCount == 0, "queue separate")
        check(dashboard().total == 2 && dashboard().active == 0, "queued tasks are not active")
        check(row(a).actions.isEmpty, "no orphan controls")
        check(store.start(a) && store.start(b), "start two")
        check(row(a).actions.isEmpty, "no controls before registration")
        register(a)
        supervisor.register(run: b, source: .mac, title: "Inspect", background: false)
        check(screen().activeCount == 2 && screen().foreground?.id == b, "isolated counts")
        check(row(a).title == "Write note", "title from redacted source")
        let original = row(a)
        check(store.update(a, stage: "Reading", completedSteps: 37), "change durable state")
        check(row(a).total == 0 && row(a).verified == 0, "actions are not outcomes")
        check(!act(.pause, original), "stale pause")
        check(act(.pause, row(a)), "pause")
        let paused = row(a)
        check(paused.phase == .paused && row(b).phase == .running, "no cross-task pause")
        check(dashboard().active == 2 && dashboard().current.first == paused && dashboard().verified == 0,
              "paused work stays active and raw actions do not count as verified steps")
        supervisor.apply(.resume, to: a)
        supervisor.apply(.pause, to: a)
        check(!act(.resume, paused), "pause-resume-pause ABA")
        check(act(.takeOver, row(a)) && revealed == [a], "reveal exact target")
        check(act(.handBack, row(a)) && supervisor.entry(a)?.reobserve == true, "reobserve after takeover")
        let question = supervisor.question(run: b, text: "fixture-secret", options: [], sensitive: true) { _ in }
        check(screen().rows.first?.id == b && screen().attentionCount == 1, "question first")
        check(!row(b).status.contains(question.text), "private question excluded")
        supervisor.answered(run: b)
        let old = row(a)
        supervisor.finished(run: a)
        register(a)
        check(!act(.stop, old) && !act(.takeOver, old), "replacement attempt")
        let live = row(a)
        check(store.update(a, stage: "Next"), "progress update")
        check(act(.stop, live) && act(.stop, live) && stopped == [a], "same-attempt stop is idempotent")
        check(!act(.pause, row(a)) && row(a).actions.isEmpty, "stop blocks further input")
        supervisor.finished(run: a)
        store.finish(a, ok: false, answer: "Stopped")
        check(!act(.stop, live) && screen().latest?.phase == .stopped, "terminal revokes controls")
        check(store.addChecklist(b, titles: ["Check title", "Check body"]), "checklist")
        check(store.verifyChecklist(b, step: "s1", evidence: "title read back"), "verify")
        check(row(b).total == 2 && row(b).verified == 1, "verified progress")
        check(dashboard().verified == 1 && dashboard().recent.first?.id == a, "active and historical tasks")
        check(store.verifyChecklist(b, step: "s2", evidence: "body read back") && dashboard().verified == 2,
              "second verified result")
        check(store.supersedeChecklist(b, ids: ["s2"], reason: "Title only"), "remove obsolete")
        check(row(b).total == 1 && row(b).verified == 1, "no obsolete outcomes")
        store.finish(b, ok: true, answer: "OK")
        check(screen().latest?.phase == .verified, "verified result")
        check(dashboard().verified == 1 && dashboard().active == 0 && dashboard().recent.first?.id == b,
              "a superseded verification never counts in the ledger")
        let plain = store.enqueue("Plain answer", source: .mac)!
        store.finish(plain, ok: true, answer: "Done")
        check(screen().latest?.phase == .finished, "success without evidence never earns verified")
        let unknown = store.enqueue("External effect", source: .mac)!
        check(store.start(unknown) && store.beginAction(unknown, kind: "submit"), "reserve")
        store.finish(unknown, ok: false, answer: "Stopped")
        check(screen().latest?.phase == .unverified && screen().latest?.status.contains("Stopped") == true, "uncertain stop")
        let parent = store.enqueue("Parallel", source: .mac)!
        let child = store.enqueue("Child", source: .mac, parentID: parent)!
        check(store.start(parent), "start root")
        register(parent)
        store.coordinate(parent)
        check(store.start(child) && store.update(child, state: .waiting), "child question")
        check(screen().rows.count == 1 && row(parent).childCount == 1 && screen().attentionCount == 1, "group once")
        check(dashboard().total == 5 && dashboard().active == 1 && dashboard().recent.count == 3,
              "count all top-level tasks, with bounded recent rows")
        let history = CompanionTasks.activity(store: store, supervisor: supervisor, recentLimit: .max)
        check(history.recent.count == 4 && history.current.count == 1, "history includes older tasks without nested duplicates")
        let reviewFilter = CompanionTasks.Filter.review
        check(reviewFilter.matches(row(parent), active: true, query: "PARALLEL"), "review includes a child question under its parent")
        check(reviewFilter.matches(history.recent.first!, active: false, query: "#"+unknown.uuidString.prefix(8).lowercased()),
              "search finds an unverified result by short ID")
        check(!CompanionTasks.Filter.completed.matches(history.recent.first!, active: false, query: ""),
              "an unverified action is not a completed result")
        check(!CompanionTasks.Filter.active.matches(history.recent.first!, active: false, query: ""),
              "an ended task is never active")
        check(!CompanionTasks.Filter.all.matches(row(parent), active: true, query: "fixture-secret"),
              "history search cannot reveal a hidden worker title")
        check(dashboard().current == screen().rows && dashboard().recent.first?.phase == .unverified,
              "dashboard uses the same control and evidence states as the menu")
        check(row(parent).actions == [.stop], "coordinator cannot pause its children")
        check(act(.stop, row(parent)) && stopped == [a, parent], "owner stops group")
        let review = store.enqueue("fixture-secret", source: .mac)!
        check(row(review).phase == .attention && row(review).actions.isEmpty, "review is never dispatched")
        check(!row(review).title.contains("fixture-secret"), "masked title")
        check(!dashboard().current.contains { $0.title.contains("fixture-secret") }, "dashboard uses redacted titles")
        let reopened = TaskStore(file: root.appendingPathComponent("tasks.sqlite"))
        let recovered = CompanionTasks.activity(store: reopened, supervisor: RunSupervisor(defaults: defaults))
        check(recovered.total == 6 && recovered.active == 0 && recovered.verified == 1,
              "historical verification survives reopening without counting interrupted or queued tasks as active")
        check(recovered.current.first?.id == review && recovered.recent.contains { $0.id == parent && $0.phase == .attention },
              "recovery keeps the original task identities and groups interrupted children")
        print("PASS: \(checks) companion task and control checks")
    }
}
