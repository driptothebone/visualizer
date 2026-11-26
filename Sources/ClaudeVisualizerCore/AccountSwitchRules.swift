import Foundation

/// Keeps one Mac's limit readings to the account it is signed in to NOW
/// (issue #4).
///
/// Claude statusline files and Codex rollouts carry no account identity, and
/// `RateLimits.merged` lets the window with the LATER reset win, because for
/// one account a later reset means a newer window. After the owner signs this
/// Mac in to a second subscription, the first account's readings stay on disk
/// for days (statusline files are loaded for 14 days; rollouts for the week):
/// whenever its window resets later than the new account's, the old account's
/// percentage was shown — and exported to the other Mac — as the new one's,
/// for up to a week.
///
/// The login itself is the only account proof one Mac has, so the rule is a
/// cut-off: when the login's fingerprint CHANGES, readings observed before the
/// change was seen no longer count. The record is persisted so a relaunch does
/// not bring the previous account's files back. A first sighting (no record)
/// sets no cut-off, so a Mac that never switches loses nothing.
public enum AccountSwitchRules {
    /// The account a lane last saw and since when its readings count.
    public struct Record: Codable, Equatable, Sendable {
        public let fingerprint: String
        /// Readings observed before this date belong to an earlier account.
        /// `nil` means no switch was ever seen.
        public let readingsCountFrom: Date?

        public init(fingerprint: String, readingsCountFrom: Date?) {
            self.fingerprint = fingerprint
            self.readingsCountFrom = readingsCountFrom
        }
    }

    /// The record after reading the login at `now`. A missing fingerprint
    /// (signed out, unreadable) is no evidence of anything and keeps the
    /// previous record, so signing out and back in to the SAME account cuts
    /// nothing, while signing in to a different one does.
    public static func advance(_ previous: Record?, fingerprint: String?, now: Date) -> Record? {
        guard let fingerprint = fingerprint?.trimmingCharacters(in: .whitespacesAndNewlines),
              !fingerprint.isEmpty else { return previous }
        guard let previous else { return Record(fingerprint: fingerprint, readingsCountFrom: nil) }
        guard previous.fingerprint != fingerprint else { return previous }
        return Record(fingerprint: fingerprint, readingsCountFrom: now)
    }
}

public extension RateLimits {
    /// Only the windows observed at or after `date`; nil when none remain.
    /// A window with no observation date cannot prove it is newer than an
    /// account switch, so it is dropped too. `nil` keeps everything.
    func observed(since date: Date?) -> RateLimits? {
        guard let date else { return self }
        func keep(_ window: RateWindow?) -> RateWindow? {
            guard let window, let observedAt = window.observedAt, observedAt >= date else { return nil }
            return window
        }
        let result = RateLimits(fiveHour: keep(fiveHour), sevenDay: keep(sevenDay), fableWeekly: keep(fableWeekly))
        guard result.fiveHour != nil || result.sevenDay != nil || result.fableWeekly != nil else { return nil }
        return result
    }
}
