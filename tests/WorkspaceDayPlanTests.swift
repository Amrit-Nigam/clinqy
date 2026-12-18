import Foundation

@main
struct WorkspaceDayPlanTests {
    static func main() {
        typealias Entry = WorkspaceDayPlan.Entry
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let reminder = Entry(source: .reminder, key: "shared-key", title: "Book a dentist appointment")!
        let draft = Entry(source: .draft, key: "shared-key", title: "Draft an outline\n\tfor the review", detail: "Project")!
        var plan = WorkspaceDayPlan()
        precondition(plan.checklist(for: now) == nil && plan.askPrompt(for: now) == nil, "empty selections cannot be exported")

        plan.include(reminder)
        plan.include(reminder)
        plan.include(draft)
        precondition(plan.entries == [reminder, draft], "deduplicate inclusion by source and key")
        plan.move(draft.id, earlier: true)
        plan.move(draft.id, earlier: true)
        precondition(plan.entries == [draft, reminder], "move entries one place and respect the boundary")

        let checklist = plan.checklist(for: now)!
        let lines = checklist.components(separatedBy: "\n")
        precondition(lines[2] == "- [ ] [Local draft] Draft an outline for the review · Project", "copy selected summary in chosen order")
        precondition(lines[3] == "- [ ] [Saved reminder] Book a dentist appointment", "label source in the exported checklist")
        let quote = lines.map { "> " + $0 }.joined(separator: "\n")
        precondition(plan.askPrompt(for: now)?.hasSuffix(quote) == true, "quote the exact checklist in the Ask prompt")

        let changed = Entry(source: .draft, key: "shared-key", title: "Changed draft")!
        precondition(plan.discardUnavailable(in: [reminder, changed]) && plan.entries == [reminder],
                     "an updated source requires a new selection")
        precondition(!plan.discardUnavailable(in: [reminder]), "retain a current source")
        plan.remove(reminder.id)
        precondition(plan.entries.isEmpty, "remove by stable identity")

        let fakeKey = "sk-" + String(repeating: "t", count: 24)
        precondition(Entry(source: .brief, key: "redacted", title: "Private [redacted]") == nil, "exclude pre-redacted entries")
        precondition(Entry(source: .reminder, key: "fake", title: "Reminder", detail: fakeKey) == nil, "exclude recognized credentials")
        precondition(Entry(source: .draft, key: "late", title: String(repeating: "a", count: 300) + " " + fakeKey) == nil,
                     "credential checks run before truncation")
        let excerpt = Entry(source: .draft, key: "excerpt", title: String(repeating: "x", count: 300))!
        precondition(excerpt.title.count == 260 && excerpt.title.hasSuffix("…"), "bounded excerpt is marked visibly")
        precondition(Entry(source: .draft, key: "blank", title: " \t\n ") == nil, "exclude empty excerpts")

        for number in 0...WorkspaceDayPlan.selectionLimit {
            plan.include(Entry(source: .schedule, key: String(number), title: "Local item \(number)")!)
        }
        precondition(plan.entries.count == WorkspaceDayPlan.selectionLimit, "bound plan size")
        print("PASS: local day plan selection, privacy and export")
    }
}
