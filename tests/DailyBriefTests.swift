import Foundation

enum DailyBriefTests {
    static func run(_ check: (Bool, String) -> Void) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Kolkata")!
        func time(_ hour: Int, _ minute: Int = 0, day: Int = 13) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
        }
        typealias Meeting = DailyBrief.Meeting
        typealias Todo = DailyBrief.Todo
        let now = time(8, 42)
        let a = Meeting(id: "art", title: "Studio review", start: time(10), end: time(11))
        let b = Meeting(id: "planning", title: "Planning", start: time(10, 30), end: time(11, 30))
        let c = Meeting(id: "next", title: "Next", start: time(11), end: time(12))
        let d = Meeting(id: "past", title: "Yesterday", start: time(8), end: time(8, 41))
        let future = Meeting(id: "tomorrow", title: "Later", start: time(0, day: 14), end: time(1, day: 14))
        let earlier = Todo(id: "art", title: "Send feedback", due: time(18, day: 12), timed: true)
        let later = Todo(id: "shop", title: "Buy a frame", due: time(0), timed: false)
        let futureTodo = Todo(id: "skip", title: "Later", due: time(0, day: 14), timed: false)
        func plan(_ events: [Meeting], _ todos: [Todo] = [], at date: Date? = nil) -> [DailyBrief.Idea] {
            DailyBrief.plan(meetings: events, todos: todos, now: date ?? now, calendar: calendar)
        }
        check(!DailyBrief.Settings().enabled, "brief default does not opt into sources")
        check(plan([d, future], [futureTodo]).isEmpty, "finished and next-day work excluded")
        let ideas = plan([b, d, a, a, future], [earlier, later, futureTodo])
        check(ideas.map(\.kind) == [.conflict, .priorities, .prepare, .focus], "time-sorted agenda and actionable ideas")
        check(ideas[0].detail.contains("Planning") && ideas[0].expires == time(11), "true overlap ends at first end time")
        check(ideas[1].title.contains("1 overdue") && !ideas[1].prompt.contains("Later"), "undated time today is not overdue")
        check(ideas[2].prompt.contains("Studio review") && !ideas[2].prompt.contains("Planning"), "one title per preparation request")
        check(ideas[3].detail.hasPrefix("60 min"), "focus time within working hours")
        check(!ideas[3].prompt.contains("Studio review") && !ideas[3].prompt.contains("Planning"), "focus suggestion contains no event names")
        check(!ideas.contains { $0.id.contains("art") || $0.id.contains("planning") }, "private event identifiers not in dismissal keys")
        check(!plan([c,a]).contains { $0.kind == .conflict }, "back-to-back meetings have no clash")
        check(!plan([a,a]).contains { $0.kind == .conflict }, "duplicates have no clash")
        let full = Meeting(id: "full", title: "Busy", start: time(9), end: time(18))
        check(!plan([full,b,c]).contains { $0.kind == .focus }, "overlapping busy intervals cannot create fictional gaps")
        check(plan([a,b], [later, earlier]).map(\.id) == ideas.map(\.id), "stable identifiers after refresh")
        check(plan([a,b], at: time(11, 30)).isEmpty, "expired ideas do not survive")
        let secret = Meeting(id: "redact", title: "password=abcdefghijk", start: time(14), end: time(15))
        check(!plan([secret]).contains { $0.prompt.contains("abcdefghijk") || $0.detail.contains("abcdefghijk") }, "remove recognized credentials from titles")
    }
}
