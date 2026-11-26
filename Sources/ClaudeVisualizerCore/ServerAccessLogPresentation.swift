import Foundation

/// Plain-English wording for the Settings access log (#65).
///
/// The log used to print every row as one machine line ("Sep 30, 2026 at
/// 14:02 · dashboard · lan · 192.168.1.3 · state_or_report · 200 · ×12") and
/// list up to 50 of them, always expanded. The page now shows ONE summary line
/// ("124 events · last 2 min ago") that expands to readable rows built here.
public enum ServerAccessLogPresentation {
    /// "No access yet", "1 event · last just now", "124 events · last 2 min ago".
    /// `events` is newest first, as `ServerAccessLog.recent()` returns them.
    public static func summary(_ events: [ServerAccessEvent], now: Date) -> String {
        guard let newest = events.first else { return String(localized: "No access yet", bundle: VisualizerLocalization.bundle) }
        let noun = events.count == 1 ? "event" : String(localized: "events", bundle: VisualizerLocalization.bundle)
        return "\(events.count) \(noun) · last \(relativeTime(newest.time, now: now))"
    }

    /// The row's headline: who was asked and what came of it.
    /// "Web dashboard · Allowed", "Other machines · Refused".
    ///
    /// With an access key (agent-cli) the headline also says which key or why
    /// it was refused: "Web dashboard · Allowed · phone", "Other Mac · Refused
    /// · revoked key (old-laptop)". A request sent to the sign-in page for
    /// lack of a key reads as refused too: the page was not shown.
    public static func headline(_ event: ServerAccessEvent) -> String {
        "\(listenerName(event.listener)) · \(verdict(event))"
    }

    /// The outcome in words, with the key's name or the refusal reason.
    public static func verdict(_ event: ServerAccessEvent) -> String {
        guard let auth = event.outcome else { return outcome(event.status) }
        if event.status == 429 { return outcome(429) }
        if auth == .keyless { return "\(outcome(event.status)) · Tailscale/keyless" }
        if auth.isGranted {
            guard auth != .sameMac, let key = event.key else { return outcome(event.status) }
            return "\(outcome(event.status)) · \(key)"
        }
        let reason = refusalReason(auth)
        guard let key = event.key else { return VisualizerLocalization.format("Refused · %@", VisualizerLocalization.argument(reason)) }
        return VisualizerLocalization.format("Refused · %@ (%@)", VisualizerLocalization.argument(reason), VisualizerLocalization.argument(key))
    }

    /// Why a credential was refused, in a few plain words.
    public static func refusalReason(_ outcome: AccessKeyOutcome) -> String {
        switch outcome {
        case .missing: return String(localized: "no key", bundle: VisualizerLocalization.bundle)
        case .wrong: return String(localized: "wrong key", bundle: VisualizerLocalization.bundle)
        case .expired: return String(localized: "expired key", bundle: VisualizerLocalization.bundle)
        case .revoked: return String(localized: "revoked key", bundle: VisualizerLocalization.bundle)
        case .wrongScope: return String(localized: "key not allowed here", bundle: VisualizerLocalization.bundle)
        case .sameMac: return String(localized: "this Mac", bundle: VisualizerLocalization.bundle)
        case .keyless: return "Tailscale/keyless"
        case .key: return String(localized: "key", bundle: VisualizerLocalization.bundle)
        case .session: return String(localized: "signed in", bundle: VisualizerLocalization.bundle)
        }
    }

    /// The row's second line: when, from where, what, how often.
    /// "2 min ago · Local network · 192.168.1.3 · data · 12 times".
    public static func detail(_ event: ServerAccessEvent, now: Date) -> String {
        var parts = [relativeTime(event.time, now: now), networkName(event.networkKind), event.client, routeName(event.route)]
        if event.count > 1 { parts.append(VisualizerLocalization.format("%@ times", VisualizerLocalization.argument(event.count))) }
        return parts.joined(separator: " · ")
    }

    public static func listenerName(_ listener: String) -> String {
        switch listener {
        case "dashboard": return String(localized: "Web dashboard", bundle: VisualizerLocalization.bundle)
        case "peer": return String(localized: "Other machines", bundle: VisualizerLocalization.bundle)
        default: return listener
        }
    }

    public static func networkName(_ kind: String) -> String {
        switch kind {
        case "loopback": return String(localized: "This Mac", bundle: VisualizerLocalization.bundle)
        case "lan": return String(localized: "Local network", bundle: VisualizerLocalization.bundle)
        case "tailscale": return "Tailscale"
        default: return kind
        }
    }

    public static func routeName(_ route: String) -> String {
        switch route {
        case "page": return String(localized: "page", bundle: VisualizerLocalization.bundle)
        case "state_or_report": return String(localized: "data", bundle: VisualizerLocalization.bundle)
        case "asset": return String(localized: "file", bundle: VisualizerLocalization.bundle)
        case "login": return String(localized: "sign-in", bundle: VisualizerLocalization.bundle)
        case "request": return String(localized: "request", bundle: VisualizerLocalization.bundle)
        case "refused": return String(localized: "refused request", bundle: VisualizerLocalization.bundle)
        default: return String(localized: "other", bundle: VisualizerLocalization.bundle)
        }
    }

    /// The HTTP status in words; the number stays for anything unusual.
    public static func outcome(_ status: Int) -> String {
        switch status {
        case 200..<400: return String(localized: "Allowed", bundle: VisualizerLocalization.bundle)
        case 401, 403: return String(localized: "Refused", bundle: VisualizerLocalization.bundle)
        case 404: return String(localized: "Not found", bundle: VisualizerLocalization.bundle)
        case 429: return String(localized: "Too many attempts", bundle: VisualizerLocalization.bundle)
        case 400..<500: return VisualizerLocalization.format("Rejected (%@)", VisualizerLocalization.argument(status))
        default: return VisualizerLocalization.format("Failed (%@)", VisualizerLocalization.argument(status))
        }
    }

    /// "just now", "2 min ago", "3 h ago", "yesterday", then a short date.
    public static func relativeTime(_ time: Date, now: Date) -> String {
        let seconds = max(0, now.timeIntervalSince(time))
        if seconds < 60 { return String(localized: "just now", bundle: VisualizerLocalization.bundle) }
        if seconds < 3_600 { return VisualizerLocalization.format("%@ min ago", VisualizerLocalization.argument(Int(seconds / 60))) }
        if seconds < 86_400 { return VisualizerLocalization.format("%@ h ago", VisualizerLocalization.argument(Int(seconds / 3_600))) }
        if seconds < 2 * 86_400 { return String(localized: "yesterday", bundle: VisualizerLocalization.bundle) }
        return time.formatted(.dateTime.day().month(.abbreviated))
    }
}
