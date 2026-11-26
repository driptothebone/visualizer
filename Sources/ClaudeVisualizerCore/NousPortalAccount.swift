import Foundation

// MARK: - Nous Portal balance + spend (s131, F-126, owner-directed)
//
// Nous has no balance route an API key can read: `/api/oauth/account` and
// `/api/billing/state` answer only the Portal SIGN-IN token, and the
// `x-nous-credits-*` response headers are not sent to `sk-` keys (s131: a free,
// a streamed and a paid completion with a real key all came back without
// them). The owner chose the sign-in route (2026-09-25), on two conditions
// that shape everything here:
//
//   * no agent is touched — the sign-in lives in its OWN Hermes home,
//     `~/Library/Application Support/visualizer/nous-login`, never in a profile. Signing in writes
//     `active_provider = nous` into that home's `auth.json`, which inside an
//     agent profile would change how the agent runs.
//   * Visualizer never refreshes the token itself. The Portal may rotate the
//     refresh token on every refresh; a second writer outside Hermes' own
//     file locks could log the sign-in out. The probe calls HERMES' OWN
//     `get_nous_portal_account_info(force_fresh=True)`, so the refresh, the
//     locking and the write-back are Hermes' code path, not a copy of it.
//
// Spend per Hermes profile comes from the usage ledger (provider route
// `nous-portal`), which already holds every Nous call Hermes recorded.

public enum NousPortalLogin {
    /// The Visualizer-only Hermes home that holds the Nous sign-in.
    public static let homeRelativePath = VisualizerPaths.relativeDirectory + "/nous-login"

    public static func homeDirectory(homeDirectory: String) -> String {
        URL(fileURLWithPath: homeDirectory, isDirectory: true)
            .appendingPathComponent(homeRelativePath, isDirectory: true)
            .path
    }

    /// The one command the owner runs to sign in (device code in the browser).
    public static let signInCommand =
        "HERMES_HOME=\"$HOME/\(homeRelativePath)\" hermes auth add nous --type oauth"
}

public enum NousPortalBalanceProbe {
    /// The probe contract's own version.
    public static let sourceVersion = "visualizer-nous-probe/1"
    /// Hermes' checkout, relative to the user's home. The probe imports Hermes
    /// from here and nowhere else.
    public static let agentRootRelativePath = ".hermes/hermes-agent"
    /// Refresh + one account read, each with Hermes' own 15s network timeout.
    public static let timeout: TimeInterval = 40
    public static let maximumOutputBytes = 16 * 1024

    /// `python -I -c <script>`: isolated mode, so no PYTHONPATH or user site
    /// reaches the child; the script puts Hermes' checkout on `sys.path`
    /// itself. `HERMES_HOME` must be the Visualizer sign-in home or the child
    /// refuses before importing anything.
    public static let arguments = ["-I", "-c", script]

    public static let script = #"""
import json
import math
import os
import sys
import time
import unicodedata

HOME = os.path.expanduser("~")
AGENT_ROOT = os.environ.get("HERMES_RUNTIME") or os.path.join(HOME, ".hermes", "hermes-agent")
LOGIN_HOME = os.path.realpath(os.path.join(HOME, "Library", "Application Support", "visualizer", "nous-login"))
SOURCE_VERSION = "visualizer-nous-probe/1"
real_stdout = sys.stdout


def emit(payload):
    payload["version"] = SOURCE_VERSION
    real_stdout.write(json.dumps(payload, separators=(",", ":"), allow_nan=False, ensure_ascii=False) + "\n")
    real_stdout.flush()


def money(value):
    # Hermes coerces the Portal's dollar amounts to floats. Only a finite
    # number survives, as a decimal string so Swift never reads a binary float.
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    if not math.isfinite(value):
        return None
    return "%.4f" % value


def text(value, limit=64):
    return value[:limit] if isinstance(value, str) else None


def safe_label(value, fallback):
    if not isinstance(value, str):
        return fallback
    value = " ".join("".join(c for c in value if not unicodedata.category(c).startswith("C")).split())[:80]
    # Display labels only, not arbitrary account metadata, paths or markup.
    unsafe = any(marker in value.lower() for marker in ("bearer ", "sk-", "ghp_", "xoxb-", "-----begin"))
    return value if value and not unsafe and all(c.isalnum() or c in " -_.()" for c in value) else fallback


def usage_window(info):
    window = getattr(info, "usage_window", None)
    raw = getattr(window, "gauges", None)
    gauges, seen = [], set()
    if isinstance(raw, (list, tuple)):
        for item in raw[:32]:
            field = item.get if isinstance(item, dict) else lambda key, default=None: getattr(item, key, default)
            gid, scope, bp = field("id"), field("scope"), field("used_bp")
            if (not isinstance(gid, str) or not 0 < len(gid) <= 64
                    or not all(c.isascii() and (c.isalnum() or c in "-_.") for c in gid)
                    or gid in seen or scope not in ("all", "top_tier")
                    or isinstance(bp, bool) or not isinstance(bp, int) or not 0 <= bp <= 10000):
                continue
            reset = field("resets_at_ms")
            if (isinstance(reset, bool) or not isinstance(reset, int)
                    or not 0 < reset <= time.time() * 1000 + 366 * 86400000):
                reset = None
            seen.add(gid)
            gauges.append({"id": gid, "scope": scope, "label": safe_label(field("label"), gid),
                           "used_bp": bp, "resets_at_ms": reset})
    reason = getattr(window, "paused_reason", None)
    # A new/malformed nonempty reason still means paused, never a claimed payment failure.
    paused = "payment_past_due" if reason == "payment_past_due" else "unknown" if reason else None
    return {"gauges": gauges, "pausedReason": paused}


def failure(error):
    # A bounded category, never Hermes' own message (it can quote a response).
    lowered = str(error or "").lower()
    for marker in ("relogin", "not logged", "expired", "invalid_grant", "no refresh token",
                   "no access token", "unauthorized", "invalid_token", "401"):
        if marker in lowered:
            return "signInExpired"
    return "unavailable"


try:
    home = os.environ.get("HERMES_HOME", "")
    if not home or os.path.realpath(home) != LOGIN_HOME:
        emit({"state": "refused"})
        sys.exit(0)
    if not os.path.isfile(os.path.join(LOGIN_HOME, "auth.json")):
        emit({"state": "signedOut"})
        sys.exit(0)
    sys.path.insert(0, AGENT_ROOT)
    # Hermes may print while importing; only the final envelope is ours.
    sys.stdout = sys.stderr
    from hermes_cli.nous_account import get_nous_portal_account_info
    info = get_nous_portal_account_info(force_fresh=True)
    sys.stdout = real_stdout
except SystemExit:
    raise
except Exception as exc:
    sys.stdout = real_stdout
    emit({"state": "unavailable"})
    sys.exit(0)

source = getattr(info, "source", None)
if not getattr(info, "logged_in", False) or source in ("none", "inference_key"):
    emit({"state": "signedOut"})
elif source == "error":
    emit({"state": failure(getattr(info, "error", None))})
else:
    paid = getattr(info, "paid_service_access_info", None)
    sub = getattr(info, "subscription", None)
    emit({
        "state": "ok",
        **usage_window(info),
        "totalUsable": money(getattr(paid, "total_usable_credits", None)),
        "subscriptionRemaining": money(getattr(paid, "subscription_credits_remaining", None)
                                       if paid is not None else None)
                                 or money(getattr(sub, "credits_remaining", None)),
        "purchasedRemaining": money(getattr(paid, "purchased_credits_remaining", None)),
        "monthlyCredits": money(getattr(sub, "monthly_credits", None)),
        "rolloverCredits": money(getattr(sub, "rollover_credits", None)),
        "periodEnd": text(getattr(sub, "current_period_end", None)),
        "plan": text(getattr(sub, "plan", None)),
        "paidAccess": getattr(paid, "paid_access", None) if isinstance(getattr(paid, "paid_access", None), bool) else None,
    })
"""#
}

/// One balance reading, in US dollars.
public struct NousPortalBalanceObservation: Equatable, Sendable {
    /// What can still be spent: subscription credits + purchased credits.
    public let balance: Decimal
    public let subscriptionRemaining: Decimal?
    public let purchasedRemaining: Decimal?
    public let monthlyCredits: Decimal?
    public let rolloverCredits: Decimal?
    public let periodEnd: String?
    public let plan: String?
    public let paidAccess: Bool?
    public let observedAt: Date
    public var usageWindow: NousUsageWindowObservation? = nil
}

public enum NousPortalProbeOutcome: Equatable, Sendable {
    case balance(NousPortalBalanceObservation)
    /// Successful account read on a window plan need not contain dollar credits.
    case usageWindow(NousUsageWindowObservation)
    /// No sign-in in the Visualizer sign-in home.
    case signedOut
    /// Signed in once, but Hermes could not renew the sign-in.
    case signInExpired
    /// Anything else (network, Portal down, Hermes missing) — try again later.
    case unavailable
}

public enum NousPortalProbeParser {
    private struct Envelope: Decodable {
        let state: String
        let totalUsable: String?
        let subscriptionRemaining: String?
        let purchasedRemaining: String?
        let monthlyCredits: String?
        let rolloverCredits: String?
        let periodEnd: String?
        let plan: String?
        let paidAccess: Bool?
        let gauges: [FailableDecodable<NousUsageGauge>]?
        let pausedReason: String?
    }

    /// The probe's LAST non-empty stdout line is the envelope.
    public static func parse(_ data: Data, observedAt: Date) -> NousPortalProbeOutcome {
        guard let text = String(data: data, encoding: .utf8),
              let line = text.split(whereSeparator: \.isNewline).last(where: { !$0.allSatisfy(\.isWhitespace) }),
              let envelope = try? JSONDecoder().decode(Envelope.self, from: Data(line.utf8))
        else { return .unavailable }
        switch envelope.state {
        case "signedOut": return .signedOut
        case "signInExpired": return .signInExpired
        case "ok": break
        default: return .unavailable
        }
        let window = envelope.gauges.map {
            NousUsageWindowObservation(gauges: $0.compactMap(\.value), pausedReason: envelope.pausedReason,
                                       observedAt: observedAt)
        }
        let subscription = amount(envelope.subscriptionRemaining)
        let purchased = amount(envelope.purchasedRemaining)
        let balance: Decimal
        if let total = amount(envelope.totalUsable) {
            balance = total
        } else if subscription != nil || purchased != nil {
            balance = (subscription ?? 0) + (purchased ?? 0)
        } else {
            return window.map(NousPortalProbeOutcome.usageWindow) ?? .unavailable
        }
        return .balance(NousPortalBalanceObservation(
            balance: balance,
            subscriptionRemaining: subscription,
            purchasedRemaining: purchased,
            monthlyCredits: amount(envelope.monthlyCredits),
            rolloverCredits: amount(envelope.rolloverCredits),
            periodEnd: envelope.periodEnd,
            plan: envelope.plan,
            paidAccess: envelope.paidAccess,
            observedAt: observedAt,
            usageWindow: window
        ))
    }

    /// Plain decimal strings only; a bound keeps an absurd value out.
    static func amount(_ raw: String?) -> Decimal? {
        guard let raw, raw.count <= 24,
              raw.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == "." || $0 == "-") }),
              let value = Decimal(string: raw, locale: Locale(identifier: "en_US_POSIX")),
              abs(value) < 10_000_000
        else { return nil }
        var rounded = Decimal()
        var copy = value
        NSDecimalRound(&rounded, &copy, 2, .plain)
        return rounded
    }
}

// MARK: - Spend per Hermes profile (from the usage ledger)

/// One Hermes profile's Nous spend, in micro-USD, over the accounting zone's
/// today / Monday-to-today week / calendar month.
public struct NousPortalProfileSpend: Equatable, Sendable, Identifiable {
    public let profile: String
    public let todayMicroUSD: Int64
    public let weekMicroUSD: Int64
    public let monthMicroUSD: Int64
    /// Hermes' own cost estimate rather than a provider-reported amount.
    public let isEstimated: Bool
    public var id: String { profile }
}

public enum NousPortalSpendRules {
    /// The usage ledger's provider route for every Nous Portal call.
    public static let providerRoute = "nous-portal"

    public struct Window: Equatable, Sendable {
        public let today: String
        public let weekStart: String
        public let monthStart: String
        /// The earliest day any of the three needs (a week can start in the
        /// previous month).
        public var from: String { min(weekStart, monthStart) }
    }

    /// Day keys in the ledger's accounting zone. nil only for a date the
    /// accounting calendar cannot key.
    public static func window(now: Date) -> Window? {
        let today = AccountingCalendar.dayKey(for: now)
        guard let week = UsageReportPeriod.containing(now, grain: .week)?.startDayKey,
              let month = UsageReportPeriod.containing(now, grain: .month)?.startDayKey
        else { return nil }
        return Window(today: today, weekStart: week, monthStart: month)
    }

    /// One aggregate per (profile, day). Money per group: provider-reported
    /// (`actualAPI`) when every fact has it, Hermes' estimate when none does,
    /// and the larger of the two for a mixed group — never their sum, which
    /// would count a fact carrying both twice.
    public static func profileSpends(
        _ aggregates: [UsageLedgerAggregate],
        grouping: [UsageLedgerGrouping],
        window: Window
    ) -> [NousPortalProfileSpend] {
        guard let profileIndex = grouping.firstIndex(of: .profile),
              let dayIndex = grouping.firstIndex(of: .day)
        else { return [] }
        struct Totals { var today: Int64 = 0; var week: Int64 = 0; var month: Int64 = 0; var estimated = false }
        var byProfile: [String: Totals] = [:]
        for aggregate in aggregates {
            guard aggregate.groupKey.count == grouping.count,
                  let day = aggregate.groupKey[dayIndex]
            else { continue }
            let profile = aggregate.groupKey[profileIndex] ?? "default"
            let money = aggregate.money
            let actualFacts = money.factCounts[.actualAPI] ?? 0
            let amount: Int64
            let estimated: Bool
            if actualFacts > 0 && actualFacts >= aggregate.factCount {
                amount = money.actualAPI.value
                estimated = false
            } else if actualFacts == 0 {
                amount = money.estimatedAPI.value
                estimated = true
            } else {
                amount = max(money.actualAPI.value, money.estimatedAPI.value)
                estimated = true
            }
            var totals = byProfile[profile] ?? Totals()
            if day == window.today { totals.today += amount }
            if day >= window.weekStart && day <= window.today { totals.week += amount }
            if day >= window.monthStart && day <= window.today { totals.month += amount }
            if amount > 0 && estimated { totals.estimated = true }
            byProfile[profile] = totals
        }
        return byProfile
            .map { NousPortalProfileSpend(
                profile: $0.key,
                todayMicroUSD: $0.value.today,
                weekMicroUSD: $0.value.week,
                monthMicroUSD: $0.value.month,
                isEstimated: $0.value.estimated
            ) }
            .filter { $0.monthMicroUSD > 0 || $0.weekMicroUSD > 0 }
            .sorted { $0.profile < $1.profile }
    }

    /// The bounded ledger read: this installation's day facts on the
    /// `nous-portal` route from `window.from` to today, by profile and day.
    public static func readSpends(
        ledgerPath: String,
        measurementSources: [String],
        now: Date
    ) throws -> [NousPortalProfileSpend] {
        guard let window = window(now: now) else { return [] }
        let store = try UsageLedgerStore.openReadOnly(path: ledgerPath)
        defer { store.close() }
        // Only this Mac's own facts: another Mac's imported usage is its own.
        guard let installation = try store.metadataValue(forKey: UsageLedgerStore.localInstallationKey),
              !installation.isEmpty
        else { return [] }
        let grouping: [UsageLedgerGrouping] = [.profile, .day]
        let result = try store.query(
            UsageLedgerFilter(
                grain: .day,
                periodFrom: window.from,
                periodTo: window.today,
                measurementSources: measurementSources,
                installationID: installation,
                provider: providerRoute
            ),
            grouping: grouping,
            limit: UsageLedgerQueryLimits.maximumLimit
        )
        return profileSpends(result.aggregates, grouping: grouping, window: window)
    }
}
