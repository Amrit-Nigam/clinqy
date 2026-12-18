import SwiftUI

enum SetupDestination {
    case commandBar
    case workspace
    case example(WorkspaceReplyMode, String)
    case schedule(Scheduler.Item)
}

/// Try the real schedule parser without creating a schedule, contacting a model, or opening another app.
struct SetupPractice: View {
    let review: (Scheduler.Item) -> Void
    @State private var phrase = "every Monday at 9am"
    @State private var reference = Date()
    private let request = "Help me plan the week. List three priorities and leave them here for review."

    private var sample: Scheduler.Item? {
        guard let (when, rule) = Scheduler.parse(phrase, now: reference) else { return nil }
        var item = Scheduler.Item(request: request, next: when, rule: rule, missedRunPolicy: .skipAfterTwoHours)
        item.pinTime(to: .current)
        return item
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Try planning your week", systemImage: "calendar").font(.headline)
            Text("Change the time to see when Clinqy would run. This preview stays on your Mac and creates no tasks.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("When should the task run?", text: $phrase)
                .textFieldStyle(.roundedBorder).onChange(of: phrase) { reference = Date() }
            ViewThatFits {
                HStack { presets }
                VStack(alignment: .leading) { presets }
            }
            if let sample {
                ForEach(sample.upcoming(), id: \.self) { date in
                    Label(sample.display(date), systemImage: "clock").font(.callout)
                }
                HStack {
                    Text("Preview only").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Review schedule…") { review(sample) }.buttonStyle(.bordered)
                }
            } else {
                Text("Try a day and time, like “Friday at 4pm”.").font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(15)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder private var presets: some View {
        ForEach(["in 20 minutes", "every weekday at 9am", "every Monday at 9am"], id: \.self) { time in
            Button(time) { phrase = time; reference = Date() }.controlSize(.small)
        }
    }
}
