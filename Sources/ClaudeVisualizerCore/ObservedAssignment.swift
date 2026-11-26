import Foundation

/// #177 D: an observed property is written only when its value changed.
///
/// An `@Observable` setter can skip an equal Equatable value on its own, but
/// only for a whole-value write, and only when the type is Equatable at all; a
/// mutating call or a subscript write through the property always notifies.
/// Every view that read the property is then invalidated and laid out again
/// although nothing it shows changed. The scanner's 1 s and 3 s passes route
/// their writes through this one function so an unchanged pass notifies no
/// view, with no dependence on how the macro of a given toolchain behaves.
public enum ObservedAssignment {
    /// Writes `value` through `keyPath` only when it differs from the current
    /// value. Returns whether it wrote.
    @discardableResult
    public static func assignIfChanged<Root: AnyObject, Value: Equatable>(
        _ root: Root,
        _ keyPath: ReferenceWritableKeyPath<Root, Value>,
        _ value: Value
    ) -> Bool {
        guard root[keyPath: keyPath] != value else { return false }
        root[keyPath: keyPath] = value
        return true
    }

    /// Publishes `rows` through an observed `PublishedRows` property (#177 D
    /// review pass 1). The caller has already decided, by the scan gate, that
    /// the rows changed in meaning; this notifies readers exactly once, and
    /// not at all for a repeated clear. Returns whether it published.
    @discardableResult
    public static func publish<Root: AnyObject, Row>(
        _ root: Root,
        _ keyPath: ReferenceWritableKeyPath<Root, PublishedRows<Row>>,
        _ rows: [Row]
    ) -> Bool {
        guard root[keyPath: keyPath].accepts(rows) else { return false }
        root[keyPath: keyPath].publish(rows)
        return true
    }
}
