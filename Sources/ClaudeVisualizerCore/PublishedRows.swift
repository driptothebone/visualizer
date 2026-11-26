import Foundation

/// #177 D review pass 1 (finding 1): rows the views observe, published by a
/// decision about their MEANING, never by the rows' own `==`.
///
/// An `@Observable` setter skips a write whose new value is `==` to the old
/// one. A row type's `==` is allowed to be partial (`ClaudeSession` leaves out
/// token totals, cost and display-name overrides, among others), so an array
/// of such rows silently swallowed a real change: the scan gate
/// (`ScanPublicationGate`, a digest of every stored field) admitted it and the
/// array stored it, but no reader was told. That went unnoticed while a
/// repeating Recent Events write repainted every reader of both feeds.
///
/// The scanner therefore stores its observed rows in this wrapper and
/// forwards the old array property to it. Equality is the revision: every
/// publication moves it, so whatever the macro setter compares, a published
/// batch notifies exactly once. WHETHER to publish stays with the caller's
/// gate: an unchanged scan never reaches `publish`, so no unchanged-tick churn
/// returns. The one batch `publish` refuses on its own is an empty batch over
/// an empty one (a repeated clear), which has no meaning to repaint.
public struct PublishedRows<Row>: Equatable {
    public private(set) var rows: [Row]
    public private(set) var revision: UInt64

    public init(_ rows: [Row] = []) {
        self.rows = rows
        self.revision = 0
    }

    /// False only for an empty batch over an empty one. (A mutating call
    /// through an observed property notifies whether or not it changed
    /// anything, so a caller asks first: `ObservedAssignment.publish`.)
    public func accepts(_ batch: [Row]) -> Bool {
        !(batch.isEmpty && rows.isEmpty)
    }

    public mutating func publish(_ batch: [Row]) {
        guard accepts(batch) else { return }
        rows = batch
        revision &+= 1
    }

    public static func == (lhs: PublishedRows<Row>, rhs: PublishedRows<Row>) -> Bool {
        lhs.revision == rhs.revision
    }
}
