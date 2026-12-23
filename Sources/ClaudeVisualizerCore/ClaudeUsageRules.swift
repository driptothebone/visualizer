import Foundation

/// Strict, credential-free decoding for Claude's read-only OAuth usage response.
/// Network and credential handling live outside this type so fixtures can prove
/// the provider schema without launching a process or touching auth state.
public enum ClaudeUsageRules {
    private struct Response: Decodable {
        let fiveHour: Limit?
        let sevenDay: Limit?
        let limits: [ScopedLimit]?

        enum CodingKeys: String, CodingKey {
            case fiveHour = "five_hour"
            case sevenDay = "seven_day"
            case limits
        }
    }

    private struct Limit: Decodable {
        let utilization: Double?
        let resetsAt: String?

        enum CodingKeys: String, CodingKey {
            case utilization
            case resetsAt = "resets_at"
        }
    }

    private struct ScopedLimit: Decodable {
        let kind: String?
        let group: String?
        let percent: Double?
        let resetsAt: String?
        let isActive: Bool?
        let scope: Scope?

        enum CodingKeys: String, CodingKey {
            case kind, group, percent, scope
            case resetsAt = "resets_at"
            case isActive = "is_active"
        }

        struct Scope: Decodable {
            let model: Model?

            struct Model: Decodable {
                let id: String?
                let displayName: String?

                enum CodingKeys: String, CodingKey {
                    case id
                    case displayName = "display_name"
                }
            }
        }
    }

    public static func decodeRateLimits(_ data: Data, observedAt: Date) -> RateLimits? {
        guard let response = try? JSONDecoder().decode(Response.self, from: data) else {
            return nil
        }

        let fiveHour = rateWindow(
            percentage: response.fiveHour?.utilization,
            resetsAt: response.fiveHour?.resetsAt,
            type: .fiveHour,
            observedAt: observedAt
        )
        let sevenDay = rateWindow(
            percentage: response.sevenDay?.utilization,
            resetsAt: response.sevenDay?.resetsAt,
            type: .sevenDay,
            observedAt: observedAt
        )
        let fableResolution = response.limits?.reduce(
            into: (windows: [RateLimits.RateWindow](), invalid: false)
        ) { result, entry in
            switch fableIdentity(of: entry) {
            case .notFable:
                break
            case .conflicting:
                result.invalid = true
            case .fable:
                guard let window = rateWindow(
                    percentage: entry.percent,
                    resetsAt: entry.resetsAt,
                    type: .sevenDay,
                    observedAt: observedAt
                ) else {
                    result.invalid = true
                    return
                }
                result.windows.append(window)
            }
        } ?? (windows: [], invalid: false)
        let fableWeekly = !fableResolution.invalid && fableResolution.windows.count == 1
            ? fableResolution.windows[0]
            : nil

        guard fiveHour != nil || sevenDay != nil || fableWeekly != nil else { return nil }
        return RateLimits(
            fiveHour: fiveHour,
            sevenDay: sevenDay,
            fableWeekly: fableWeekly
        )
    }

    private enum FableIdentity {
        case notFable
        case fable
        case conflicting
    }

    private static func fableIdentity(of entry: ScopedLimit) -> FableIdentity {
        let model = entry.scope?.model
        let id = model?.id?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let displayName = model?.displayName?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let idMatches = id?.range(of: #"^claude-fable-[0-9]+(?:-[0-9]+)*$"#, options: .regularExpression) != nil
        let displayMatches = displayName?.range(of: #"^fable(?: [0-9]+(?:\.[0-9]+)*)?$"#, options: .regularExpression) != nil
        guard idMatches || displayMatches else { return .notFable }
        if (id != nil && !idMatches) || (displayName != nil && !displayMatches) {
            return .conflicting
        }
        guard entry.kind?.lowercased() == "weekly_scoped" else {
            return .conflicting
        }
        return .fable
    }

    private static func rateWindow(
        percentage: Double?,
        resetsAt: String?,
        type: RateLimits.RateWindow.WindowType,
        observedAt: Date
    ) -> RateLimits.RateWindow? {
        guard let percentage,
              percentage.isFinite,
              (0...100).contains(percentage),
              let resetsAt,
              let resetDate = parseDate(resetsAt) else { return nil }
        return RateLimits.RateWindow(
            usedPercentage: Int(percentage.rounded()),
            resetsAt: resetDate,
            windowType: type,
            canBeStaleImmediatelyAfterReset: false,
            observedAt: observedAt,
            maximumObservationAge: DomainTiming.Claude.quotaCacheTTL
        )
    }

    private static func parseDate(_ value: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: value) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: value)
    }
}