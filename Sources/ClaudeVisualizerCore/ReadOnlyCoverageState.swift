import Foundation

public enum ReadOnlyCoverageState: String, Sendable, Equatable, CaseIterable, Codable {
    /// The origin states that this interval is complete.
    case complete
    /// Some of the interval is covered; the total is explicitly partial.
    case partial
    /// The origin can only state a floor.
    case lowerBound = "lower_bound"
    /// The origin cannot state coverage at all.
    case unavailable

    public var isComplete: Bool { self == .complete }

    /// its weakest member.
    public static func worst(_ lhs: ReadOnlyCoverageState, _ rhs: ReadOnlyCoverageState) -> ReadOnlyCoverageState {
        func rank(_ state: ReadOnlyCoverageState) -> Int {
            switch state {
            case .complete: return 0
            case .partial: return 1
            case .lowerBound: return 2
            case .unavailable: return 3
            }
        }
        return rank(lhs) >= rank(rhs) ? lhs : rhs
    }
}
