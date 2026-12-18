import SwiftUI

/// Request counts are available for every provider, including terminal logins
/// which can omit token counts. Never present missing token data as zero.
struct UsageTrend: View {
    let summary: UsageSummary
    @State private var selectedDay: String?
    @State private var hoveredDay: String?
    @State private var tokens = false
    @Environment(\.accessibilityReduceMotion) private var reduced

    private var days: [DailyUsage] { Array(summary.days.suffix(14)) }
    private var tokenMode: Bool { tokens && summary.meteredRequests == summary.requests }
    private func count(_ day: DailyUsage) -> Int {
        tokenMode ? day.inputTokens + day.outputTokens : day.requests
    }
    private func label(_ day: DailyUsage) -> String {
        let value = count(day)
        let unit = tokenMode ? (value == 1 ? "token" : "tokens") : (value == 1 ? "request" : "requests")
        return day.day + " · " + value.formatted() + " " + unit
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Text("Daily activity").font(.headline)
                Spacer()
                if summary.meteredRequests == summary.requests && summary.requests > 0 {
                    Picker("Chart metric", selection: $tokens) {
                        Text("Requests").tag(false)
                        Text("Tokens").tag(true)
                    }.pickerStyle(.segmented).labelsHidden().frame(width: 178)
                }
            }
            if let latest = days.last {
                let selected = days.first { $0.day == (hoveredDay ?? selectedDay) } ?? latest
                let maximum = max(1, days.map(count).max() ?? 0)
                HStack {
                    Text(label(selected)).font(Brand.mono(12, .medium)).foregroundStyle(Brand.blue)
                    Spacer()
                    Text(days.count == 1 ? "1 active day" : "Last \(days.count) active days")
                        .font(.caption).foregroundStyle(Brand.soft)
                }
                HStack(alignment: .bottom, spacing: 8) {
                    ForEach(days) { day in
                        let isSelected = day.day == selected.day
                        Button { selectedDay = day.day } label: {
                            VStack(spacing: 6) {
                                ZStack(alignment: .bottom) {
                                    RoundedRectangle(cornerRadius: 4).fill(Brand.text.opacity(0.055))
                                    RoundedRectangle(cornerRadius: 4)
                                        .fill(Brand.blue.opacity(isSelected ? 1 : 0.48))
                                        .frame(height: count(day) == 0 ? 0 : max(3, 72 * CGFloat(count(day)) / CGFloat(maximum)))
                                }
                                .frame(height: 72)
                                Text(day.day.suffix(5)).font(Brand.mono(10))
                                    .foregroundStyle(isSelected ? Brand.text : Brand.soft)
                                    .lineLimit(1).minimumScaleFactor(0.75)
                            }
                            .frame(maxWidth: 54).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).help(label(day))
                        .onHover { inside in
                            if inside { hoveredDay = day.day }
                            else if hoveredDay == day.day { hoveredDay = nil }
                        }
                        .accessibilityLabel(label(day)).accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
                .animation(reduced ? nil : .easeOut(duration: 0.22), value: tokenMode)
            } else {
                Text("Your daily request count will appear here after the first reply.")
                    .font(.callout).foregroundStyle(Brand.soft)
            }
        }
        .onChange(of: summary.days) { _, _ in
            if !days.contains(where: { $0.day == selectedDay }) { selectedDay = nil }
            hoveredDay = nil
        }
        .dashboardSurface()
    }
}
