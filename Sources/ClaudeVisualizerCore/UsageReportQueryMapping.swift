import Foundation

// MARK: - Query results to read model

/// One billing class's query results for one period. The assembly never sums
/// two measurement authorities: each bundle names the class it holds.
public struct UsageReportQueryBundle: Sendable {
    public let billingClass: BillingClass
    /// The ungrouped aggregate over the period (`grouping: []`).
    public let overall: UsageLedgerQueryResult
    public let sections: [UsageReportDimension: UsageLedgerQueryResult]
    public let measurementSources: [String]

    public init(
        billingClass: BillingClass,
        overall: UsageLedgerQueryResult,
        sections: [UsageReportDimension: UsageLedgerQueryResult],
        measurementSources: [String]
    ) {
        self.billingClass = billingClass
        self.overall = overall
        self.sections = sections
        self.measurementSources = measurementSources
    }
}

public enum UsageReportReadModelAssembler {
    /// Each billing class is queried separately, so one key (a profile, a
    /// project, a machine) can arrive once per class. A drill-down row is one
    /// key: same-key rows are added together, keeping first-seen label and
    /// sources, then ordered largest first. Totals never change.
    public static func mergedRowsForTesting(_ rows: [UsageReportRow]) -> [UsageReportRow] { mergedRows(rows) }

    static func mergedRows(_ rows: [UsageReportRow]) -> [UsageReportRow] {
        var order: [String?] = []
        var merged: [String?: UsageReportRow] = [:]
        for row in rows {
            if let existing = merged[row.key] {
                merged[row.key] = UsageReportRow(dimension: existing.dimension, key: existing.key, label: existing.label,
                                                 totals: existing.totals.adding(row.totals),
                                                 measurementSources: Array(Set(existing.measurementSources).union(row.measurementSources)).sorted())
            } else { order.append(row.key); merged[row.key] = row }
        }
        let result = order.compactMap { merged[$0] }
        guard result.count < rows.count else { return rows }
        return result.enumerated().sorted { a, b in
            a.element.totals.totalTokens != b.element.totals.totalTokens
                ? a.element.totals.totalTokens > b.element.totals.totalTokens : a.offset < b.offset
        }.map(\.element)
    }

    /// The drill-down path plus the two dimensions that stay separate: the
    /// harness axis and the machine/profile axis.
    public static let defaultDimensions: [UsageReportDimension] =
        UsageReportDimension.drillDownPath + [.parentSession, .harness, .machine]

    /// Maps one ledger aggregate to report totals, keeping money BY KIND and
    /// reasoning out of the token total.
    public static func totals(_ aggregate: UsageLedgerAggregate) -> UsageReportTotals {
        // An absent amount and a recorded zero have different precedence.
        var money: [MoneyKind: MicroUSD] = [:]
        for kind in MoneyKind.factAttachableKinds {
            let amount = aggregate.money.amount(for: kind) ?? .zero
            if amount.value > 0 || (aggregate.money.factCounts[kind] ?? 0) > 0 {
                money[kind] = amount
            }
        }
        return UsageReportTotals(
            totalTokens: Int(aggregate.counters.totalTokens ?? 0),
            inputTokens: Int(aggregate.counters.inputTokens ?? 0),
            outputTokens: Int(aggregate.counters.outputTokens ?? 0),
            cacheReadTokens: Int(aggregate.counters.cacheReadTokens ?? 0),
            cacheWriteTokens: Int(aggregate.counters.cacheWriteTokens ?? 0),
            reasoningTokens: Int(aggregate.counters.reasoningTokens ?? 0),
            apiCalls: Int(aggregate.counters.apiCallCount ?? 0),
            toolCalls: Int(aggregate.counters.toolCallCount ?? 0),
            activeMilliseconds: Int(aggregate.counters.activeMilliseconds ?? 0),
            factCount: aggregate.factCount,
            moneyByKind: money,
            moneyBasis: aggregate.moneyBasis,
            reportPrice: aggregate.reportPrice,
            qualityCounts: aggregate.qualityCounts,
            counterCoverage: aggregate.counterCoverage,
            rateMissingFacts: aggregate.pricingGaps[UsagePricingResolution.Gap.rateMissing.rawValue] ?? 0,
            userPricedFacts: aggregate.userPricedFacts, noPriceTokens: aggregate.noPriceTokens
        )
    }

    public static func section(
        from result: UsageLedgerQueryResult,
        dimension: UsageReportDimension
    ) -> UsageReportSection {
        let rows = result.aggregates.filter { dimension != .profile || ($0.groupKey.first ?? nil) != nil }.map { aggregate -> UsageReportRow in
            let rawKey = aggregate.groupKey.first ?? nil
            // A refused label is a refused key: a path-like or reserved group key
            // never reaches a surface, not even as an opaque row identifier.
            let key: String?
            if dimension.isIdentifierDimension {
                key = rawKey.map(UsageReportPseudonym.make)
            } else if let rawKey, UsageReportLabel.safe(rawKey) != UsageReportLabel.unavailable {
                key = rawKey
            } else {
                key = nil
            }
            // A session identity is published ONLY as its pseudonym: the raw id
            // never becomes a label, a key, or a tooltip.
            var label = dimension.isIdentifierDimension
                ? (key.map { UsageReportDashboard.fallbackSessionLabel(pseudonym: $0, profile: nil, harness: nil).title } ?? UsageReportRow.unattributedLabel)
                : (dimension == .model ? UsageHistoryLabels.model(rawKey ?? "unspecified").label : UsageReportLabel.safe(rawKey))
            if dimension == .profile, let key, key.hasPrefix("pu2-") { label = UsageReportDashboard.profileDisplayName(key) }
            if dimension == .project { label = UsageProjectAssignments.projectLabel(key) }
            if dimension == .provider, key == "openai" { label = "OpenAI" }
            return UsageReportRow(
                dimension: dimension,
                key: key,
                label: label,
                totals: totals(aggregate),
                measurementSources: aggregate.measurementSources
            )
        }
        return UsageReportSection(dimension: dimension, rows: rows, truncated: result.truncated)
    }

    /// Assembles the read model from already-fetched per-billing-class results.
    ///
    /// `scope` classes are summed into `overall`; the `unknown` class is NEVER
    /// summed there — it lands in the separately labelled `unknownBucket`.
    public static func model(
        period: UsageReportPeriod,
        status: UsageReportPeriodStatus,
        billing: UsageBillingSelection,
        authority: UsageMeasurementAuthority,
        bundles: [UsageReportQueryBundle],
        capacity: [UsageCapacityRow] = [],
        generatedAt: Date,
        sourceVersions: [String: String] = [:],
        qualityWarnings: [String] = [],
        coverageLabels: [String] = [],
        reconciliation: UsageReconciliation? = nil
    ) throws -> UsageReportReadModel {
        let scopeClasses = Set(billing.scope.includedBillingClasses)
        var overall = UsageReportTotals.zero
        var unknown = UsageReportTotals.zero
        var sectionsByDimension: [UsageReportDimension: [UsageReportRow]] = [:]
        var truncatedByDimension: [UsageReportDimension: Bool] = [:]
        var sources: Set<String> = []

        for bundle in bundles {
            let aggregate = bundle.overall.aggregates.first
            let bundleTotals = aggregate.map(totals) ?? .zero
            // The unknown billing class is ALWAYS retained in its own labelled
            // bucket — an unclassifiable measurement is never silently dropped —
            // but it can never enter a scoped total, whether or not the caller
            // asked for it explicitly.
            if bundle.billingClass == .unknown {
                unknown = unknown.adding(bundleTotals)
            } else if scopeClasses.contains(bundle.billingClass) {
                overall = overall.adding(bundleTotals)
            }
            // A class outside the scope contributes to NEITHER total and no
            // drill-down row either, so the sections always sum to the scoped
            // total they sit under.
            guard scopeClasses.contains(bundle.billingClass) else { continue }
            sources.formUnion(bundle.measurementSources)
            for (dimension, result) in bundle.sections {
                let section = section(from: result, dimension: dimension)
                sectionsByDimension[dimension, default: []].append(contentsOf: section.rows)
                if section.truncated { truncatedByDimension[dimension] = true }
            }
        }

        let orderedDimensions = defaultDimensions.filter { sectionsByDimension[$0] != nil }
        var sections = orderedDimensions.map { dimension in
            UsageReportSection(
                dimension: dimension,
                rows: mergedRows(sectionsByDimension[dimension] ?? []),
                truncated: truncatedByDimension[dimension] ?? false
            )
        }
        // One row per in-scope class, straight from that class's own overall
        // query, so the section sums to the scoped total exactly. The web
        // dashboard's billing-scope block reads these rows; without them every
        // class printed "—". A queried class with no facts is a real 0, not a
        // missing value; `unknown` stays in its own bucket, never a row here.
        let classRows = billing.scope.includedBillingClasses.compactMap { billingClass -> UsageReportRow? in
            guard let bundle = bundles.first(where: { $0.billingClass == billingClass }) else { return nil }
            return UsageReportRow(
                dimension: .billingClass,
                key: billingClass.rawValue,
                label: billingClass.rawValue,
                totals: bundle.overall.aggregates.first.map(totals) ?? .zero,
                measurementSources: bundle.measurementSources
            )
        }
        if !classRows.isEmpty {
            sections.append(UsageReportSection(dimension: .billingClass, rows: classRows, truncated: false))
        }

        var labels = coverageLabels
        if labels.isEmpty {
            labels = UsageQualityLabel.ordered.map { UsageQualityLabel.label(for: $0) }
        }

        return UsageReportReadModel(
            period: period,
            periodStatus: status,
            billing: billing,
            authority: authority,
            measurementSources: Array(sources).sorted(),
            overall: overall,
            unknownBucket: unknown,
            sections: sections,
            reconciliation: reconciliation,
            capacity: capacity,
            generatedAt: generatedAt,
            sourceVersions: sourceVersions,
            qualityWarnings: qualityWarnings,
            coverageLabels: labels,
            revisionVector: revisionVector(overall: overall, unknown: unknown, sources: Array(sources).sorted())
        )
    }

    /// The coverage facts a seal identity is built from. Nothing volatile (no
    /// wall clock, no elapsed time) may enter this vector — a rebuilt-identical
    /// report must produce an identical vector.
    public static func revisionVector(
        overall: UsageReportTotals,
        unknown: UsageReportTotals,
        sources: [String]
    ) -> [String: String] {
        [
            "coverage.factCount": "\(overall.factCount)",
            "coverage.unknownFactCount": "\(unknown.factCount)",
            "coverage.totalTokens": "\(overall.totalTokens)",
            "coverage.measurementSources": sources.joined(separator: "+"),
            "coverage.quality.exact": "\(overall.qualityCounts[.exactSourceRecorded] ?? 0)",
            "coverage.quality.unavailable": "\(overall.qualityCounts[.unavailable] ?? 0)",
        ]
    }

    /// The labelled unreconciled difference between the two authorities.
    public static func reconciliation(
        additive: UsageReportTotals,
        fallback: UsageReportTotals
    ) -> UsageReconciliation {
        UsageReconciliation(
            additiveTotalTokens: additive.totalTokens,
            fallbackTotalTokens: fallback.totalTokens
        )
    }
}
