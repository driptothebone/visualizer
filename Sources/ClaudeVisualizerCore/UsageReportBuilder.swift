#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

// MARK: - Safe labels

/// The only place a raw ledger value becomes display text. Reserved live paths,
/// filesystem-looking strings and unbounded text are refused rather than
/// printed, so a report can never carry a path or a transcript fragment.
public enum UsageReportLabel {
    public static let unavailable = UsageReportRow.unattributedLabel

    static let reservedSubstrings = [
        "/Users/", "/home/", "/private/", "/.claude", "/.codex", "/.hermes",
        "usage-ledger", "weekly-reports", "usage-reports", "state.json",
        "\\",
    ]

    public static func safe(_ raw: String?) -> String {
        guard let raw else { return unavailable }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return unavailable }
        guard trimmed.count <= UsageReportGenerator.maximumStringLength else { return unavailable }
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") { return unavailable }
        for reserved in reservedSubstrings where trimmed.contains(reserved) { return unavailable }
        return trimmed
    }
}

// MARK: - JSON documents

/// The per-period document shared by the report artifact and the dashboard
/// payload, so the two can never describe one period differently.
public struct UsagePeriodDocument: Sendable, Equatable, Codable {
    public struct Period: Sendable, Equatable, Codable {
        public let grain: String
        public let key: String
        public let status: String
        public let startDayKey: String?
        public let lastDayKey: String?
        public let dayCount: Int
    }

    public struct Filters: Sendable, Equatable, Codable {
        public let billingScope: String
        public let billingClasses: [String]
        public let includesUnknownBucket: Bool
        public let measurementAuthority: String
        public let measurementSources: [String]
        public let drillDownDimensions: [String]
    }

    public struct Totals: Sendable, Equatable, Codable {
        public let totalTokens: Int
        public let inputTokens: Int
        public let outputTokens: Int
        public let cacheReadTokens: Int
        public let cacheWriteTokens: Int
        public let reasoningTokens: Int
        public let apiCalls: Int
        public let toolCalls: Int
        public let activeMilliseconds: Int
        public let factCount: Int
        public let money: [Money]
        public let quality: [Quality]
        public let counterCoverage: [String: Int]
        public let selfHostedPriceLabel: String?
        public var apiPriceMicroUSD: Int64? = nil
        public var apiPriceIsEstimate: Bool? = nil
        public var apiUnpricedTokens: Int64? = nil
    }

    public struct Money: Sendable, Equatable, Codable {
        public let kind: String
        public let label: String
        public let microUSD: Int64
        public let usd: String
        public let isCharge: Bool
        public let isEquivalent: Bool
        /// A partition of this amount, absent on older documents.
        public var parts: [UsageMoneyBasis.Part]? = nil
    }

    public struct Quality: Sendable, Equatable, Codable {
        public let quality: String
        public let label: String
        public let factCount: Int
    }

    public struct Row: Sendable, Equatable, Codable {
        public let key: String?
        public let label: String
        public let totals: Totals
        public let measurementSources: [String]
    }

    /// #241: the rows a section does not list, added up. `rows` are the
    /// section's largest; these are all the others, so nothing of the
    /// dimension is left out of sight. Absent when every row is listed.
    public struct Omitted: Sendable, Equatable, Codable {
        public let rowCount: Int
        /// False when the ledger's own row bound was reached: `rowCount` and
        /// `totals` are then lower bounds.
        public let isComplete: Bool
        public let totals: Totals
        public let measurementSources: [String]
    }

    public struct Section: Sendable, Equatable, Codable {
        public let dimension: String
        public let dimensionLabel: String
        public let truncated: Bool
        public let rows: [Row]
        public var omitted: Omitted? = nil
    }

    public struct Reconciliation: Sendable, Equatable, Codable {
        public let label: String
        public let additiveSource: String
        public let fallbackSource: String
        public let additiveTotalTokens: Int
        public let fallbackTotalTokens: Int
        public let unreconciledDifferenceTokens: Int
        public let isSummed: Bool
    }

    public struct CapacityWindow: Sendable, Equatable, Codable {
        public let limitID: String
        public let durationMinutes: Int?
        public let windowLabel: String
        public let units: String
        public let usedPercent: Int
        public let isStale: Bool
        public let rendersPercentage: Bool
        public let resetsAt: String?
        public let observedAt: String?
    }

    public struct Capacity: Sendable, Equatable, Codable {
        public let provider: String
        public let providerLabel: String
        public let experimental: Bool
        public let typedState: String
        public let publicState: String
        public let rendersPercentage: Bool
        public let detail: String
        public let windows: [CapacityWindow]
    }

    public struct Coverage: Sendable, Equatable, Codable {
        public let completeness: String
        public let completenessLabel: String
        public let labels: [String]
        public let warnings: [String]
        public let sourceVersions: [String: String]
        /// #241: why the period is not complete (fixed words, see
        /// `UsageReportReadModel.incompleteReasons`). Absent when it is.
        public var reasons: [String]? = nil
    }

    public let period: Period
    public let filters: Filters
    public let completeness: String
    public let totals: Totals
    public let unknownBucket: Totals?
    /// #241: the tools whose usage is in `unknownBucket`, so a tool with
    /// usage in the period is listed even when none of it is in the total.
    public var unknownBucketTools: [Row]? = nil
    public let sections: [Section]
    public let reconciliation: Reconciliation?
    public let capacity: [Capacity]
    public let coverage: Coverage
    public var sessionParents: [String: String]? = nil
}

/// The full report artifact.
public struct UsageReportDocument: Sendable, Equatable, Codable {
    public let generator: String
    public let generatorVersion: Int
    public let schemaVersion: Int
    public let accountingZone: String
    public let generatedAt: String
    public let period: UsagePeriodDocument
    public let digest: String
}

/// The dashboard contract: versioned, privacy-reduced, one entry per period.
/// It is NOT the peer-shared `/api/state` document and carries no session
/// identifiers, no paths and no cross-machine usage.
public struct UsageSummaryDocument: Sendable, Equatable, Codable {
    public let schemaVersion: Int
    public let generator: String
    public let generatedAt: String
    public let accountingZone: String
    public let periods: [UsagePeriodDocument]
    public let digest: String
}

// MARK: - Builder

/// A rendered, deterministic report: canonical JSON plus the human-readable
/// Markdown and HTML renderings of the SAME document.
public struct UsageReport: Sendable, Equatable {
    public let readModel: UsageReportReadModel
    public let json: Data
    public let markdown: String
    public let html: String
    public let digest: String
    public let sealKey: String
    public let completeness: UsageReportCompleteness

    public var period: UsageReportPeriod { readModel.period }
}

public enum UsageReportBuilder {
    public static let dateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    public static func build(_ model: UsageReportReadModel, includeArchived: Bool = false, archivedProfiles: Set<String> = UsageProfileArchive.load()) throws -> UsageReport {
        try validate(model)
        let document = UsageReportDocument(
            generator: UsageReportGenerator.name,
            generatorVersion: UsageReportGenerator.version,
            schemaVersion: UsageReportGenerator.schemaVersion,
            accountingZone: UsageReportGenerator.accountingZone,
            generatedAt: dateFormatter.string(from: model.generatedAt),
            period: periodDocument(model, includeArchived: includeArchived, archivedProfiles: archivedProfiles),
            digest: ""
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let placeholder = try encoder.encode(document)
        let digest = try UsageReportDigest.digest(ofReportJSON: placeholder)
        let sealed = UsageReportDocument(
            generator: document.generator,
            generatorVersion: document.generatorVersion,
            schemaVersion: document.schemaVersion,
            accountingZone: document.accountingZone,
            generatedAt: document.generatedAt,
            period: document.period,
            digest: digest
        )
        let json = try encoder.encode(sealed)
        return UsageReport(
            readModel: model,
            json: json,
            markdown: markdown(sealed),
            html: html(sealed),
            digest: digest,
            sealKey: model.sealKey,
            completeness: model.completeness
        )
    }

    /// Deterministic ordering: sorted keys, stable arrays, capped sizes.
    static func validate(_ model: UsageReportReadModel) throws {
        guard !model.measurementSources.isEmpty else { throw UsageReportError.emptyMeasurementSources }
        guard model.measurementSources.count <= UsageLedgerQueryLimits.maximumMeasurementSources else {
            throw UsageReportError.tooManyMeasurementSources(model.measurementSources.count)
        }
        guard model.sessionParents.count <= UsageReportGenerator.maximumGroupsPerSection,
              model.sessionParents.allSatisfy({ entry in
                  [entry.key, entry.value].allSatisfy { key in
                      key.range(of: "^session-[0-9a-f]{12}$", options: .regularExpression) != nil
                  }
              }) else { throw UsageReportError.unboundedReport("invalid session ancestry") }
        guard model.sections.count <= UsageReportGenerator.maximumSections else {
            throw UsageReportError.unboundedReport("more than \(UsageReportGenerator.maximumSections) sections")
        }
        for section in model.sections {
            guard section.rows.count <= UsageReportGenerator.maximumGroupsPerSection else {
                throw UsageReportError.unboundedReport("section \(section.dimension.rawValue) has too many rows")
            }
        }
        guard model.capacity.count <= UsageReportGenerator.maximumCapacityRows else {
            throw UsageReportError.unboundedReport("too many capacity rows")
        }
    }

    static func periodDocument(_ model: UsageReportReadModel, includeArchived: Bool = false, archivedProfiles: Set<String> = UsageProfileArchive.load()) -> UsagePeriodDocument {
        UsagePeriodDocument(
            period: .init(
                grain: model.period.grain.rawValue,
                key: model.period.key,
                status: model.periodStatus.rawValue,
                startDayKey: model.period.startDayKey,
                lastDayKey: model.period.lastDayKey,
                dayCount: model.period.dayKeys.count
            ),
            filters: .init(
                billingScope: model.billing.scope.rawValue,
                billingClasses: model.billing.scope.includedBillingClasses.map(\.rawValue),
                includesUnknownBucket: model.billing.includesUnknownBucket,
                measurementAuthority: model.authority.rawValue,
                measurementSources: model.measurementSources.sorted(),
                drillDownDimensions: UsageReportDimension.drillDownPath.map(\.rawValue)
            ),
            completeness: model.completeness.rawValue,
            totals: totalsDocument(model.overall),
            unknownBucket: model.billing.includesUnknownBucket || model.unknownBucket.factCount > 0
                ? totalsDocument(model.unknownBucket) : nil,
            unknownBucketTools: model.unknownBucketTools.isEmpty ? nil : model.unknownBucketTools.map(rowDocument),
            sections: model.sections.filter { $0.dimension != .parentSession }.map { section in
                UsagePeriodDocument.Section(
                    dimension: section.dimension.rawValue,
                    dimensionLabel: section.dimension.displayName,
                    truncated: section.truncated,
                    rows: section.sortedRows.filter { section.dimension != .profile || includeArchived || !archivedProfiles.contains(($0.key ?? "").lowercased()) }.map(rowDocument),
                    omitted: section.omitted.map { omitted in
                        UsagePeriodDocument.Omitted(rowCount: omitted.rowCount, isComplete: omitted.isComplete,
                                                    totals: totalsDocument(omitted.totals), measurementSources: omitted.measurementSources)
                    }
                )
            },
            reconciliation: model.reconciliation.map { reconciliation in
                UsagePeriodDocument.Reconciliation(
                    label: UsageReconciliation.label,
                    additiveSource: reconciliation.additiveSource,
                    fallbackSource: reconciliation.fallbackSource,
                    additiveTotalTokens: reconciliation.additiveTotalTokens,
                    fallbackTotalTokens: reconciliation.fallbackTotalTokens,
                    unreconciledDifferenceTokens: reconciliation.differenceTokens,
                    isSummed: false
                )
            },
            capacity: model.capacity.map { row in
                UsagePeriodDocument.Capacity(
                    provider: row.provider.rawValue,
                    providerLabel: row.providerLabel,
                    experimental: row.isExperimental,
                    typedState: row.typedState,
                    publicState: row.publicState.rawValue,
                    rendersPercentage: row.rendersPercentage,
                    detail: row.detail,
                    windows: row.windows.map { window in
                        UsagePeriodDocument.CapacityWindow(
                            limitID: window.limitID,
                            durationMinutes: window.durationMinutes,
                            windowLabel: window.windowLabel,
                            units: window.units.code,
                            usedPercent: window.usedPercent,
                            isStale: window.isStale,
                            rendersPercentage: window.rendersPercentage,
                            resetsAt: window.resetsAt.map(dateFormatter.string(from:)),
                            observedAt: window.observedAt.map(dateFormatter.string(from:))
                        )
                    }
                )
            },
            coverage: .init(
                completeness: model.completeness.rawValue,
                completenessLabel: model.completeness.displayName,
                labels: model.coverageLabels.sorted(),
                warnings: model.qualityWarnings.sorted(),
                sourceVersions: model.sourceVersions,
                reasons: model.incompleteReasons.isEmpty ? nil : model.incompleteReasons
            ),
            sessionParents: model.sessionParents.isEmpty ? nil : model.sessionParents
        )
    }

    static func rowDocument(_ row: UsageReportRow) -> UsagePeriodDocument.Row {
        UsagePeriodDocument.Row(key: row.key, label: row.label, totals: totalsDocument(row.totals),
                                measurementSources: row.measurementSources)
    }

    /// #241: the words for one row that stands for the rows not listed.
    static func omittedLabel(_ omitted: UsagePeriodDocument.Omitted) -> String {
        let count = omitted.isComplete ? "\(omitted.rowCount)" : "at least \(omitted.rowCount)"
        return "Not listed (\(count) smaller \(omitted.rowCount == 1 && omitted.isComplete ? "row" : "rows"))"
    }

    /// #241: the sentence for each reason a period is not complete.
    public static func incompleteReasonText(_ reason: String) -> String {
        switch reason {
        case UsageReportReadModel.reasonUsageOutsideTotal:
            return "Some usage has no billing type yet and is outside this total; it is listed separately."
        case UsageReportReadModel.reasonUncountedTokens:
            return "Some records have no token count."
        case UsageReportReadModel.reasonCoverage:
            return "Not every machine in scope is covered."
        default:
            return reason
        }
    }

    static func totalsDocument(_ totals: UsageReportTotals) -> UsagePeriodDocument.Totals {
        var money: [UsagePeriodDocument.Money] = []
        for kind in MoneyKind.factAttachableKinds {
            let amount = totals.amount(kind)
            let parts = totals.moneyBasis.parts(for: kind, amount: amount)
            money.append(
                UsagePeriodDocument.Money(
                    kind: kind.rawValue,
                    label: UsageMoneyLabel.label(for: kind, hasBreakdown: !parts.isEmpty) ?? "",
                    microUSD: amount.value,
                    usd: usdString(amount),
                    // An estimate is never a charge; only a metered API amount
                    // the source itself recorded is labelled spend.
                    isCharge: kind == .actualAPI,
                    isEquivalent: kind != .actualAPI,
                    parts: parts.isEmpty ? nil : parts
                )
            )
        }
        let combined = totals.combinedAPIEquivalent
        money.append(
            UsagePeriodDocument.Money(
                kind: "combinedAPIEquivalent",
                label: UsageMoneyLabel.combinedAPIEquivalent,
                microUSD: combined.value,
                usd: usdString(combined),
                isCharge: false,
                isEquivalent: true
            )
        )
        let quality = UsageQualityLabel.ordered.map { measurementQuality in
            UsagePeriodDocument.Quality(
                quality: measurementQuality.rawValue,
                label: UsageQualityLabel.label(for: measurementQuality),
                factCount: totals.qualityCounts[measurementQuality] ?? 0
            )
        }
        let price = UsageReportDashboard.apiPrice(totals)
        return UsagePeriodDocument.Totals(
            totalTokens: totals.totalTokens,
            inputTokens: totals.inputTokens,
            outputTokens: totals.outputTokens,
            cacheReadTokens: totals.cacheReadTokens,
            cacheWriteTokens: totals.cacheWriteTokens,
            reasoningTokens: totals.reasoningTokens,
            apiCalls: totals.apiCalls,
            toolCalls: totals.toolCalls,
            activeMilliseconds: totals.activeMilliseconds,
            factCount: totals.factCount,
            money: money,
            quality: quality,
            counterCoverage: totals.counterCoverage,
            selfHostedPriceLabel: totals.selfHostedPriceLabel,
            apiPriceMicroUSD: price.isPresent ? price.microUSD : nil,
            apiPriceIsEstimate: price.isPresent ? price.includesEstimate : nil,
            apiUnpricedTokens: price.unpricedTokens > 0 ? price.unpricedTokens : nil
        )
    }

    static func usdString(_ amount: MicroUSD) -> String {
        usdString(amount.value)
    }

    private static func usdString(_ microUSD: Int64) -> String {
        let dollars = microUSD / 1_000_000
        let micros = microUSD % 1_000_000
        return String(format: "%lld.%06lld", dollars, micros)
    }

    private static func priceSources(_ totals: UsagePeriodDocument.Totals) -> [String] {
        totals.money.flatMap { money in
            (money.parts ?? []).map { "\($0.basis.label) · \(usdString($0.microUSD)) USD" }
        }
    }

    // MARK: Markdown

    static func markdown(_ document: UsageReportDocument) -> String {
        let period = document.period
        var lines: [String] = []
        lines.append("# Usage report — \(period.period.grain) \(period.period.key)")
        lines.append("")
        lines.append("- Generator: \(document.generator) v\(document.generatorVersion) (schema \(document.schemaVersion))")
        lines.append("- Accounting zone: \(document.accountingZone)")
        lines.append("- Generated: \(document.generatedAt)")
        lines.append("- Period status: \(period.period.status)")
        lines.append("- Completeness: \(period.coverage.completenessLabel)")
        for reason in period.coverage.reasons ?? [] { lines.append("  - \(incompleteReasonText(reason))") }
        lines.append("- Billing scope: \(period.filters.billingScope) (\(period.filters.billingClasses.joined(separator: ", ")))")
        lines.append("- Measurement authority: \(period.filters.measurementAuthority)")
        lines.append("- Measurement sources: \(period.filters.measurementSources.joined(separator: ", "))")
        lines.append("- Content digest: \(document.digest)")
        lines.append("")
        lines.append("## Totals")
        lines.append("")
        lines.append("| Counter | Value |")
        lines.append("| --- | --- |")
        for (name, value) in counterRows(period.totals) {
            lines.append("| \(name) | \(value) |")
        }
        lines.append("")
        lines.append("## Money (labelled)")
        lines.append("")
        if let label = period.totals.selfHostedPriceLabel { lines.append(label) }
        lines.append("| Label | USD | Kind | Charge? |")
        lines.append("| --- | --- | --- | --- |")
        for money in period.totals.money {
            lines.append("| \(money.label) | \(money.usd) | \(money.kind) | \(money.isCharge ? "yes" : "no") |")
            for part in money.parts ?? [] {
                lines.append("| of which \(part.basis.label) | \(usdString(part.microUSD)) | \(money.kind) | no |")
            }
        }
        lines.append("")
        if let unknown = period.unknownBucket, unknown.factCount > 0 {
            lines.append("## Unknown billing bucket (separately labelled, never summed into the totals above)")
            lines.append("")
            lines.append("| Label | USD | Kind |")
            lines.append("| --- | --- | --- |")
            for money in unknown.money {
                lines.append("| \(money.label) | \(money.usd) | \(money.kind) |")
            }
            lines.append("")
            lines.append("- Tokens outside the totals: \(unknown.totalTokens) in \(unknown.factCount) records")
            for tool in period.unknownBucketTools ?? [] {
                lines.append("- \(UsageReportDashboard.harnessTitle(tool.key ?? tool.label)): \(tool.totals.totalTokens) tokens")
            }
            lines.append("")
        }
        lines.append("## Quality")
        lines.append("")
        lines.append("| Quality | Facts |")
        lines.append("| --- | --- |")
        for quality in period.totals.quality {
            lines.append("| \(quality.label) | \(quality.factCount) |")
        }
        lines.append("")
        if let reconciliation = period.reconciliation {
            lines.append("## Reconciliation")
            lines.append("")
            lines.append("- Additive authority (\(reconciliation.additiveSource)): \(reconciliation.additiveTotalTokens) tokens")
            lines.append("- Reconciliation fallback (\(reconciliation.fallbackSource)): \(reconciliation.fallbackTotalTokens) tokens")
            lines.append("- \(reconciliation.label): \(reconciliation.unreconciledDifferenceTokens) tokens (never added to any total)")
            lines.append("")
        }
        for section in period.sections {
            lines.append("## \(section.dimensionLabel)")
            lines.append("")
            let showPrices = section.rows.contains { $0.totals.money.contains { $0.parts != nil } }
            lines.append("| Label | Tokens | Facts | Quality | Sources |" + (showPrices ? " Price sources (non-charges) |" : ""))
            lines.append("| --- | --- | --- | --- | --- |" + (showPrices ? " --- |" : ""))
            for row in section.rows {
                let rowsQuality = qualityLabel(for: row.totals)
                let prices = showPrices ? " " + priceSources(row.totals).joined(separator: ", ") + " |" : ""
                lines.append("| \(row.label) | \(row.totals.totalTokens) | \(row.totals.factCount) | \(rowsQuality) | \(row.measurementSources.joined(separator: " ")) |" + prices)
            }
            if let omitted = section.omitted {
                lines.append("| \(omittedLabel(omitted)) | \(omitted.totals.totalTokens) | \(omitted.totals.factCount) | \(qualityLabel(for: omitted.totals)) | \(omitted.measurementSources.joined(separator: " ")) |" + (showPrices ? " " + priceSources(omitted.totals).joined(separator: ", ") + " |" : ""))
            }
            if section.truncated, section.omitted?.isComplete != true {
                lines.append("")
                lines.append("_This section is truncated at the bounded group limit; totals are not affected._")
            }
            lines.append("")
        }
        lines.append("## Provider capacity")
        lines.append("")
        lines.append("| Provider | State | Public | Renders % | Detail |")
        lines.append("| --- | --- | --- | --- | --- |")
        for capacity in period.capacity {
            lines.append(
                "| \(capacity.providerLabel) | \(capacity.typedState) | \(capacity.publicState) "
                    + "| \(capacity.rendersPercentage ? "yes" : "no") | \(capacity.detail) |"
            )
        }
        lines.append("")
        for capacity in period.capacity where !capacity.windows.isEmpty {
            lines.append("### \(capacity.providerLabel)")
            lines.append("")
            lines.append("| Window | Used % | Stale | Renders % | Resets |")
            lines.append("| --- | --- | --- | --- | --- |")
            for window in capacity.windows {
                lines.append(
                    "| \(window.windowLabel) | \(window.usedPercent) | \(window.isStale ? "yes" : "no") "
                        + "| \(window.rendersPercentage ? "yes" : "no") | \(window.resetsAt ?? "—") |"
                )
            }
            lines.append("")
        }
        if !period.coverage.warnings.isEmpty {
            lines.append("## Quality warnings")
            lines.append("")
            for warning in period.coverage.warnings { lines.append("- \(warning)") }
            lines.append("")
        }
        lines.append("---")
        lines.append("")
        lines.append("This report contains no prompts, transcripts, titles, cwd/paths, raw session ids, credentials or environment values.")
        return lines.joined(separator: "\n") + "\n"
    }

    static func counterRows(_ totals: UsagePeriodDocument.Totals) -> [(String, String)] {
        [
            ("Total tokens", "\(totals.totalTokens)"),
            ("Input tokens", "\(totals.inputTokens)"),
            ("Output tokens", "\(totals.outputTokens)"),
            ("Cache read tokens", "\(totals.cacheReadTokens)"),
            ("Cache write tokens", "\(totals.cacheWriteTokens)"),
            ("Reasoning tokens (diagnostic — not added to totals)", "\(totals.reasoningTokens)"),
            ("API calls", "\(totals.apiCalls)"),
            ("Tool calls", "\(totals.toolCalls)"),
            ("Active milliseconds", "\(totals.activeMilliseconds)"),
            ("Contributing facts", "\(totals.factCount)"),
        ]
    }

    static func qualityLabel(for totals: UsagePeriodDocument.Totals) -> String {
        for quality in totals.quality where quality.factCount > 0 { return quality.label }
        return UsageQualityLabel.unavailable
    }

    // MARK: HTML

    static func html(_ document: UsageReportDocument) -> String {
        let period = document.period
        var body: [String] = []
        body.append("<h1>Usage report — \(escape(period.period.grain)) \(escape(period.period.key))</h1>")
        body.append("<dl class=\"meta\">")
        body.append("<dt>Generated</dt><dd>\(escape(document.generatedAt))</dd>")
        body.append("<dt>Period status</dt><dd>\(escape(period.period.status))</dd>")
        body.append("<dt>Completeness</dt><dd>\(escape(period.coverage.completenessLabel))</dd>")
        for reason in period.coverage.reasons ?? [] { body.append("<dd>\(escape(incompleteReasonText(reason)))</dd>") }
        body.append("<dt>Billing scope</dt><dd>\(escape(period.filters.billingScope))</dd>")
        body.append("<dt>Measurement authority</dt><dd>\(escape(period.filters.measurementAuthority))</dd>")
        body.append("<dt>Content digest</dt><dd><code>\(escape(document.digest))</code></dd>")
        body.append("</dl>")
        body.append("<h2>Money (labelled)</h2>")
        if let label = period.totals.selfHostedPriceLabel { body.append("<p>" + escape(label) + "</p>") }
        body.append("<table><thead><tr><th>Label</th><th>USD</th><th>Charge?</th></tr></thead><tbody>")
        for money in period.totals.money {
            let kindClass = money.isCharge ? "charge" : "equivalent"
            body.append(
                "<tr class=\"\(kindClass)\"><td>\(escape(money.label))</td><td>\(escape(money.usd))</td>"
                    + "<td>\(money.isCharge ? "yes" : "no")</td></tr>"
            )
            for part in money.parts ?? [] {
                body.append("<tr class=\"equivalent\"><td>of which \(escape(part.basis.label))</td><td>\(usdString(part.microUSD))</td><td>no</td></tr>")
            }
        }
        body.append("</tbody></table>")
        body.append("<h2>Totals</h2>")
        body.append("<table><thead><tr><th>Counter</th><th>Value</th></tr></thead><tbody>")
        for (name, value) in counterRows(period.totals) {
            body.append("<tr><td>\(escape(name))</td><td>\(escape(value))</td></tr>")
        }
        body.append("</tbody></table>")
        if let reconciliation = period.reconciliation {
            body.append("<h2>Reconciliation</h2>")
            body.append("<p>\(escape(reconciliation.label)): <strong>\(reconciliation.unreconciledDifferenceTokens)</strong> tokens</p>")
        }
        for section in period.sections {
            body.append("<h2>\(escape(section.dimensionLabel))</h2>")
            let showPrices = section.rows.contains { $0.totals.money.contains { $0.parts != nil } }
            let header = showPrices ? "<th>Price sources (non-charges)</th>" : ""
            body.append("<table><thead><tr><th>Label</th><th>Tokens</th><th>Quality</th>" + header + "</tr></thead><tbody>")
            for row in section.rows {
                let prices = showPrices ? "<td>" + priceSources(row.totals).map(escape).joined(separator: "<br>") + "</td>" : ""
                body.append(
                    "<tr><td>\(escape(row.label))</td><td>\(row.totals.totalTokens)</td>"
                        + "<td>\(escape(qualityLabel(for: row.totals)))</td>" + prices + "</tr>"
                )
            }
            if let omitted = section.omitted {
                let prices = showPrices ? "<td>" + priceSources(omitted.totals).map(escape).joined(separator: "<br>") + "</td>" : ""
                body.append(
                    "<tr class=\"omitted\"><td>\(escape(omittedLabel(omitted)))</td><td>\(omitted.totals.totalTokens)</td>"
                        + "<td>\(escape(qualityLabel(for: omitted.totals)))</td>" + prices + "</tr>"
                )
            }
            body.append("</tbody></table>")
        }
        body.append("<h2>Provider capacity</h2>")
        body.append("<ul class=\"capacity\">")
        for capacity in period.capacity {
            let experimental = capacity.experimental ? " <span class=\"experimental\">experimental</span>" : ""
            body.append(
                "<li data-public-state=\"\(escape(capacity.publicState))\"><strong>\(escape(capacity.providerLabel))</strong>\(experimental) "
                    + "<span class=\"state\">\(escape(capacity.typedState))</span> — \(escape(capacity.detail))</li>"
            )
        }
        body.append("</ul>")
        body.append("<footer>No prompts, transcripts, titles, cwd/paths, raw session ids, credentials or environment values are included.</footer>")
        return """
        <!DOCTYPE html>
        <html lang="en"><head><meta charset="utf-8">
        <title>Usage report \(escape(period.period.grain)) \(escape(period.period.key))</title>
        <style>
        body{font:13px -apple-system,BlinkMacSystemFont,sans-serif;margin:24px;color:#e8e8ee;background:#141419}
        table{border-collapse:collapse;margin:8px 0 16px}
        th,td{border:1px solid #2c2c36;padding:4px 8px;text-align:left}
        th{background:#1d1d24}
        code{color:#9ce5bf}
        .state,.experimental{color:#f0c674}
        </style></head><body>
        \(body.joined(separator: "\n"))
        </body></html>
        """
    }

    static func escape(_ text: String) -> String {
        var output = text
        output = output.replacingOccurrences(of: "&", with: "&amp;")
        output = output.replacingOccurrences(of: "<", with: "&lt;")
        output = output.replacingOccurrences(of: ">", with: "&gt;")
        output = output.replacingOccurrences(of: "\"", with: "&quot;")
        output = output.replacingOccurrences(of: "'", with: "&#39;")
        return output
    }
}

// MARK: - Dashboard summary payload

/// Builds the versioned, privacy-reduced dashboard payload. The payload is
/// deliberately NOT the peer-shared `/api/state` document: it carries no
/// session identifiers, no machine cross-talk and no local paths.
public enum UsageSummaryPayloadBuilder {
    public static func build(
        periods: [UsageReportReadModel],
        generatedAt: Date
    ) throws -> (document: UsageSummaryDocument, json: Data, digest: String) {
        var documents: [UsagePeriodDocument] = []
        for model in periods {
            try UsageReportBuilder.validate(model)
            documents.append(UsageReportBuilder.periodDocument(model))
        }
        let document = UsageSummaryDocument(
            schemaVersion: UsageReportGenerator.schemaVersion,
            generator: UsageReportGenerator.name + ".summary",
            generatedAt: UsageReportBuilder.dateFormatter.string(from: generatedAt),
            accountingZone: UsageReportGenerator.accountingZone,
            periods: documents,
            digest: ""
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let placeholder = try encoder.encode(document)
        let digest = try UsageReportDigest.digest(ofReportJSON: placeholder)
        let sealed = UsageSummaryDocument(
            schemaVersion: document.schemaVersion,
            generator: document.generator,
            generatedAt: document.generatedAt,
            accountingZone: document.accountingZone,
            periods: document.periods,
            digest: digest
        )
        return (sealed, try encoder.encode(sealed), digest)
    }
}

// MARK: - Forbidden-field scan

/// The redaction contract, executed rather than asserted in prose. Any surface
/// that renders a report can run this over its own bytes.
public enum UsageReportRedaction {
    /// Field/word names that must never appear in a rendered report.
    public static let forbiddenFieldNames: [String] = [
        "\"prompt\"", "\"prompts\"", "\"transcript\"", "\"transcripts\"",
        "\"title\"", "\"titles\"", "\"cwd\"", "\"pid\"", "\"pids\"",
        "\"environment\"", "\"env\"", "\"credential\"", "\"credentials\"",
        "\"apiKey\"", "\"api_key\"", "\"accessToken\"", "\"access_token\"",
        "\"rawDatabase\"", "\"ledgerPath\"", "\"reportPath\"",
    ]

    /// Path fragments that must never appear in a rendered report.
    public static let forbiddenPathFragments: [String] = [
        "/Users/", "/home/", "/private/", ".claude/", ".codex/", ".hermes/",
        "usage-ledger", "weekly-reports", "usage-reports", "state.json",
        "visualizer/visualizer/",
    ]

    /// Returns every violation found in `text`. Empty means the surface is clean.
    public static func violations(in text: String) -> [String] {
        var found: [String] = []
        let lowered = text.lowercased()
        for name in forbiddenFieldNames where lowered.contains(name.lowercased()) {
            found.append("field:\(name)")
        }
        for fragment in forbiddenPathFragments where text.contains(fragment) {
            found.append("path:\(fragment)")
        }
        return found.sorted()
    }

    /// Raw identifiers must not survive into a report: a session id is replaced
    /// by its deterministic pseudonym before it ever reaches a document.
    public static func containsRawSessionIdentifier(_ text: String, rawIdentifiers: [String]) -> Bool {
        for raw in rawIdentifiers where !raw.isEmpty && text.contains(raw) { return true }
        return false
    }
}
