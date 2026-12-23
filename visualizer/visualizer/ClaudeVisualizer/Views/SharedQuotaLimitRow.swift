import SwiftUI
import TicToolsTheme
import ClaudeVisualizerCore

/// Shared by provider windows, per-account windows and last-known readings.
/// Current Claude rows retain their existing geometry and semantic colours.
struct SharedQuotaLimitRow: View {
    let label: String
    let percentage: Int?
    var resetsAt: Date? = nil
    var observedAt: Date? = nil
    var barHeight: CGFloat = 4
    var unavailable = false
    var waiting = false
    var historical = false
    var ownershipUnverified = false
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.visualTheme) private var theme

    var body: some View {
        let percent = percentage ?? 0
        return VStack(spacing: 4) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    ThemedBarShape(retro: theme.isRetro)
                        .fill(Color.secondary.opacity(historical ? 0.15 : 0.2))
                    if historical {
                        ThemedBarShape(retro: theme.isRetro).fill(Color.secondary.opacity(0.45))
                            .frame(width: max(0, geo.size.width * CGFloat(min(max(percent, 0), 100)) / 100))
                    } else {
                        ThemedBarShape(retro: theme.isRetro)
                            .fill(controlActiveState == .key ? rateLimitColor(percent: Double(percent)) : Color.secondary.opacity(0.5))
                            .retroMeterFill(glow: controlActiveState == .key ? rateLimitColor(percent: Double(percent)) : .clear)
                            .frame(width: max(0, geo.size.width * CGFloat(min(max(percent, 0), 100)) / 100))
                    }
                }
            }
            .frame(height: barHeight)
            .opacity(waiting ? 0 : 1)
            HStack(spacing: 4) {
                Text(label).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 4)
                if waiting {
                    Text(ClaudeQuotaLoginRules.waitingText).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                } else if unavailable {
                    Text(String(localized: "No recent reading", bundle: VisualizerLocalization.bundle))
                        .font(.caption2).foregroundStyle(.secondary)
                } else if historical {
                    Text("\(percent)%").font(.system(.caption2, design: .monospaced)).foregroundStyle(.secondary)
                } else {
                    Text(percentage.map { "\($0)%" } ?? "—")
                        .font(.system(.caption2, design: .monospaced)).fontWeight(.medium)
                        .foregroundStyle(percentage == nil ? Color.secondary : rateLimitColor(percent: Double(percent)))
                }
                if let resetsAt, !waiting {
                    SessionDisplayClock(deadlines: [resetsAt], quotaLabels: QuotaLabelClockPlan(calendarResets: [resetsAt])) { now in
                        Text("· " + Self.formatResetTime(resetsAt, isStale: false, now: now))
                            .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
            if let observedAt {
                let ageStarts = historical ? observedAt : observedAt.addingTimeInterval(15 * 60)
                SessionDisplayClock(quotaLabels: QuotaLabelClockPlan(relativeAgeStarts: [ageStarts])) { now in
                    let age = now >= ageStarts ? Self.observationAge(observedAt, historical: historical, now: now) : nil
                    if let age {
                        quotaNote(ownershipUnverified ? age + " · " + VisualizerLocalization.text("Account unverified") : age)
                    } else if ownershipUnverified {
                        quotaNote(VisualizerLocalization.text("Account unverified"))
                    }
                }
            } else if ownershipUnverified {
                quotaNote(VisualizerLocalization.text("Account unverified"))
            }
        }
    }

    private func quotaNote(_ text: String) -> some View {
        Text(text).font(.caption2).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    static func observationAge(_ observedAt: Date, historical: Bool, now: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        let age = formatter.localizedString(for: observedAt, relativeTo: now)
        return historical ? VisualizerLocalization.format("Last known %@", age) : age
    }

    static func formatResetTime(_ date: Date, isStale: Bool, now: Date = Date()) -> String {
        if isStale { return String(localized: "No recent reading", bundle: VisualizerLocalization.bundle) }
        if date <= now { return VisualizerLocalization.text("reset passed") }
        let calendar = Calendar.current
        let timeFormatter = DateFormatter()
        timeFormatter.locale = .autoupdatingCurrent
        timeFormatter.timeZone = .autoupdatingCurrent
        timeFormatter.dateStyle = .none
        timeFormatter.timeStyle = .short
        let time = timeFormatter.string(from: date)
        if calendar.isDate(date, inSameDayAs: now) {
            return VisualizerLocalization.format("resets %@", VisualizerLocalization.argument(time))
        } else if calendar.date(byAdding: .day, value: 1, to: now).map({ calendar.isDate(date, inSameDayAs: $0) }) == true {
            return VisualizerLocalization.format("resets tomorrow %@", VisualizerLocalization.argument(time))
        } else {
            let dayFormatter = DateFormatter()
            dayFormatter.locale = .autoupdatingCurrent
            dayFormatter.timeZone = .autoupdatingCurrent
            dayFormatter.setLocalizedDateFormatFromTemplate("EEE")
            return VisualizerLocalization.format("resets %@ %@", dayFormatter.string(from: date), VisualizerLocalization.argument(time))
        }
    }
}
