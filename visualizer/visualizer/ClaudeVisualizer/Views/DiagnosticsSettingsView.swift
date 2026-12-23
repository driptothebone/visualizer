import SwiftUI
import TicToolsTheme
import ClaudeVisualizerCore

/// Settings › Diagnostics (#209): only checks and raw facts — where each limit
/// reading came from, the price list checks, and every folder visualizer
/// reads (read-only; a tool's folder is chosen on its page in Providers).
struct DiagnosticsSettingsView: View {
    /// One line per limit reader: its name and where its numbers came from.
    let quotaSources: [(provider: String, detail: String)]
    let pricing: PricingHealthMonitor
    var sources: [SourceRegistry.Source] = SourceRegistry.current.sources

    static func quotaSourceText(_ reading: PeerRules.QuotaReading?, localWeekly: String? = nil, now: Date) -> String {
        let missing = VisualizerLocalization.text("No reading yet")
        guard let reading else { return missing }
        let here = VisualizerLocalization.text("This Mac")
        var lines: [String] = []
        func append(_ name: String, _ window: RateLimits.RateWindow?, _ reader: String?) {
            guard let window, RateLimitDisplayValue(window: window, now: now).percentage != nil else { return }
            var parts = [VisualizerLocalization.text(name), reader ?? here]
            if let observed = window.observedAt {
                let today = Calendar.current.isDate(observed, inSameDayAs: now)
                parts.append(observed.formatted(date: today ? .omitted : .abbreviated, time: .shortened))
            }
            lines.append(parts.joined(separator: " · "))
        }
        append("5-hour", reading.limits.fiveHour, reading.fiveHourReader)
        append("Weekly", reading.limits.sevenDay, reading.weeklyReader ?? localWeekly)
        append("Fable · weekly", reading.limits.fableWeekly, reading.fableReader)
        return lines.isEmpty ? missing : lines.joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsGroup(title: String(localized: "Where the limit numbers come from", bundle: VisualizerLocalization.bundle)) {
                ForEach(Array(quotaSources.enumerated()), id: \.offset) { index, source in
                    if index > 0 { SettingsRowDivider() }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(source.provider)
                            .font(.callout)
                            .fontWeight(.medium)
                        Text(source.detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
                    .accessibilityElement(children: .combine)
                }
            }

            priceListSection

            SourceDiagnosticsView(sources: sources)
        }
    }

    // MARK: Price list (s125)

    /// Flags from `PricingHealthMonitor`: models in use without a verified
    /// price, and disagreements with the models.dev catalogue. They never
    /// change a price.
    private var priceListSection: some View {
        let monitor = pricing
        return SettingsGroup(title: String(localized: "Price list checks", bundle: VisualizerLocalization.bundle)) {
            VStack(alignment: .leading, spacing: 4) {
                if monitor.issues.isEmpty {
                    SettingsNote(monitor.checkedAt == nil ? "Not checked yet." : "No flags — every model in use has a verified price.")
                } else {
                    ForEach(monitor.issues) { issue in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: issue.kind == .unpricedModel ? "exclamationmark.triangle.fill" : "tag")
                                .font(.caption)
                                .foregroundStyle(issue.kind == .unpricedModel ? Color.orange : Color.secondary)
                            Text(issue.summary)
                                .font(.caption)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                    }
                }
                if let checked = monitor.checkedAt {
                    Text(statusLine(monitor, checked: checked))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 8)
            SettingsRowDivider()
            SettingsDisclosureRow(title: String(localized: "Check settings", bundle: VisualizerLocalization.bundle),
                                  summary: monitor.checkUnpriced ? String(localized: "On", bundle: VisualizerLocalization.bundle) : String(localized: "Off", bundle: VisualizerLocalization.bundle)) {
                SettingsSwitchRow(
                    title: String(localized: "Flag models without a verified price", bundle: VisualizerLocalization.bundle),
                    isOn: Binding(get: { monitor.checkUnpriced }, set: { monitor.checkUnpriced = $0 })
                )
                SettingsControlRow(title: String(localized: "Compare with models.dev", bundle: VisualizerLocalization.bundle)) { stacked in
                    ThemedMenuPicker(String(localized: "Compare with models.dev", bundle: VisualizerLocalization.bundle),
                                     selection: Binding(get: { monitor.catalogSource }, set: { monitor.catalogSource = $0 }),
                                     options: PricingHealthMonitor.CatalogSource.allCases.map { ($0, VisualizerLocalization.text($0.title)) },
                                     allowsCompression: stacked)
                    .accessibilityLabel(String(localized: "Compare with the models.dev catalogue", bundle: VisualizerLocalization.bundle))
                }
                // A real network consequence: Download goes online.
                if monitor.catalogSource == .download {
                    SettingsNote(String(localized: "Download fetches models.dev at most every two weeks.", bundle: VisualizerLocalization.bundle))
                        .padding(.bottom, 7)
                }
                SettingsSwitchRow(
                    title: String(localized: "Notify me about new flags", bundle: VisualizerLocalization.bundle),
                    isOn: Binding(get: { monitor.notify }, set: { monitor.notify = $0 })
                )
            }
        }
    }

    private func statusLine(_ monitor: PricingHealthMonitor, checked: Date) -> String {
        var parts = [VisualizerLocalization.format("Checked %@", VisualizerLocalization.argument(checked.formatted(date: .omitted, time: .shortened)))]
        if monitor.catalogSource != .off {
            if let error = monitor.catalogError {
                parts.append(error)
            } else if let observed = monitor.catalogObservedAt {
                parts.append(VisualizerLocalization.format("catalogue from %@", VisualizerLocalization.argument(observed.formatted(date: .abbreviated, time: .omitted))))
            }
        }
        return parts.joined(separator: " · ")
    }
}
