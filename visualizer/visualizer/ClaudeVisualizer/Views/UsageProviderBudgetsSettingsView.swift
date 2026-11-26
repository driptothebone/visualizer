import ClaudeVisualizerCore
import SwiftUI
import TicToolsTheme

/// The "Monthly spending limits" section of Settings → Usage & reports.
///
/// A budget is an optional monthly USD limit for ONE normalized metered-API
/// provider route (for example a gateway portal). It is never keyed by a model
/// family, never attached to subscription capacity, `subscriptionAPIEquivalent`
/// money, fixed fees or the `sourceReportedUnknown` bucket. Actual API spend
/// drives the budget's progress; estimated spend is a separate, labelled
/// secondary amount and is never silently added to actual.
///
/// Defaults are empty and off: with no budgets configured this section says so,
/// and nothing is written to disk until the owner adds one.
struct UsageProviderBudgetsSettingsView: View {
    @Bindable private var coordinator = UsageProviderBudgetCoordinator.shared

    /// Draft entry state for the add row.
    @State private var draftRouteID = ""
    @State private var draftLimitText = ""
    @State private var draftInvalidReason: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingsGroup(
                title: String(localized: "Monthly spending limits", bundle: VisualizerLocalization.bundle),
                note: String(localized: "Set a monthly dollar limit for a pay-as-you-go API account. Usage reports then show how much of it you've used.", bundle: VisualizerLocalization.bundle)
            ) {
                budgetRows
                SettingsRowDivider()
                // #65: the add form is collapsed until the owner wants it.
                SettingsDisclosureRow(title: String(localized: "Add a limit", bundle: VisualizerLocalization.bundle), icon: "plus.circle") {
                    addRow
                }
            }
            if coordinator.stateNeedsAttention {
                SettingsNote(String(localized: "The spending-limits file couldn't be read, so editing is paused. Nothing was reset.", bundle: VisualizerLocalization.bundle), tint: .red)
                    .help(coordinator.unreadableReason ?? "")
            }
            if let reason = coordinator.lastSaveFailedReason {
                SettingsNote(VisualizerLocalization.format("Couldn't save that change: %@", VisualizerLocalization.argument(reason)), tint: .red)
            } else if let receipt = coordinator.lastSaveReceipt, receipt.verifiedReadBack {
                SettingsNote(receiptText(receipt), tint: .green)
            }
            SettingsNote(String(localized: "Stored only on this Mac.", bundle: VisualizerLocalization.bundle))
                .help("\(coordinator.store.displayDirectory)/\(UsageProviderBudgetStore.fileName)")
        }
    }

    // MARK: - Rows

    @ViewBuilder
    private var budgetRows: some View {
        if coordinator.budgets.isEmpty {
            SettingsNote(String(localized: "No limits set yet.", bundle: VisualizerLocalization.bundle))
                .padding(.vertical, 8)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(coordinator.budgets.enumerated()), id: \.element.providerRouteID) { index, budget in
                    if index > 0 { SettingsRowDivider() }
                    budgetRow(budget)
                }
            }
        }
    }

    private func budgetRow(_ budget: UsageProviderBudget) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(budget.providerRouteID)
                    .font(.callout)
                spendText(for: budget)
            }
            Spacer()
            Button(String(localized: "Remove", bundle: VisualizerLocalization.bundle)) {
                coordinator.removeBudget(providerRouteID: budget.providerRouteID)
            }
            .settingsActionButton()
            .accessibilityLabel(VisualizerLocalization.format("Remove limit for %@", VisualizerLocalization.argument(budget.providerRouteID)))
        }
        .padding(.vertical, 6)
    }

    /// "$12.00 of $50.00 this month" once spend is known; plain words otherwise.
    @ViewBuilder
    private func spendText(for budget: UsageProviderBudget) -> some View {
        let limit = formatUSD(budget.monthlyLimitMicroUSD)
        Group {
            switch coordinator.currentMonthSpendEvidence(forProviderRoute: budget.providerRouteID) {
            case .loading:
                Text(VisualizerLocalization.format("Limit %@ a month · checking spending…", VisualizerLocalization.argument(limit)))
                    .foregroundStyle(.secondary)
            case .matched(let actualDisplay):
                Text(VisualizerLocalization.format("%@ of %@ this month", VisualizerLocalization.argument(actualDisplay), VisualizerLocalization.argument(limit)))
                    .foregroundStyle(.secondary)
            case .noMatchingActualSpend:
                Text(VisualizerLocalization.format("No spending yet · limit %@ a month", VisualizerLocalization.argument(limit)))
                    .foregroundStyle(.secondary)
            case .unavailable:
                Text(VisualizerLocalization.format("Limit %@ a month · spending couldn't be read", VisualizerLocalization.argument(limit)))
                    .foregroundStyle(.orange)
            case nil:
                Text(VisualizerLocalization.format("Limit %@ a month", VisualizerLocalization.argument(limit)))
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption)
        .help(String(localized: "Only actual API spend counts toward the limit.", bundle: VisualizerLocalization.bundle))
    }

    private var addRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField(String(localized: "API account name, e.g. openrouter", bundle: VisualizerLocalization.bundle), text: $draftRouteID)
                .textFieldStyle(.themed)
            HStack(spacing: 8) {
                TextField(String(localized: "USD per month", bundle: VisualizerLocalization.bundle), text: $draftLimitText)
                    .textFieldStyle(.themed)
                    .frame(width: 150)  // fits the placeholder in the wider Retro font
                Button(String(localized: "Save", bundle: VisualizerLocalization.bundle)) { saveDraft() }
                    .settingsActionButton()
                    .disabled(draftRouteID.trimmingCharacters(in: .whitespaces).isEmpty
                              || draftLimitText.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            SettingsNote(String(localized: "Use the account name exactly as Usage reports show it under Providers. Subscriptions don't need a limit here.", bundle: VisualizerLocalization.bundle))
            if let reason = draftInvalidReason {
                SettingsNote(reason, tint: .red)
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: - Actions

    private func saveDraft() {
        draftInvalidReason = nil
        let route = draftRouteID.trimmingCharacters(in: .whitespacesAndNewlines)
        let limitText = draftLimitText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let dollars = Decimal(string: limitText, locale: Locale(identifier: "en_US_POSIX")),
              dollars >= 0 else {
            draftInvalidReason = String(localized: "Enter a dollar amount of 0 or more, like 50.", bundle: VisualizerLocalization.bundle)
            return
        }
        // Fixed-point conversion: whole cents from the decimal input, then to
        // micro-USD. No binary floating point is ever persisted.
        let cents = (dollars * 100 as NSDecimalNumber).rounding(accordingToBehavior: nil)
        let microUSD = cents.int64Value * 10_000
        guard microUSD >= 0, microUSD <= UsageProviderBudget.maximumMonthlyMicroUSD else {
            draftInvalidReason = String(localized: "That amount is too large.", bundle: VisualizerLocalization.bundle)
            return
        }
        if coordinator.setBudget(providerRouteID: route, monthlyLimitMicroUSD: microUSD) {
            draftRouteID = ""
            draftLimitText = ""
        }
    }

    // MARK: - Formatting

    private func formatUSD(_ microUSD: Int64) -> String {
        let dollars = Double(microUSD) / 1_000_000
        return String(format: "$%.2f", dollars)
    }

    private func receiptText(_ receipt: UsageProviderBudgetSaveReceipt) -> String {
        switch receipt.action {
        case .saved:
            return VisualizerLocalization.format("Saved: %@, %@ a month", VisualizerLocalization.argument(receipt.providerRouteID), VisualizerLocalization.argument(formatUSD(receipt.monthlyLimitMicroUSD ?? 0)))
        case .removed:
            return VisualizerLocalization.format("Removed the limit for %@", VisualizerLocalization.argument(receipt.providerRouteID))
        }
    }
}
