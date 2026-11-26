import Foundation

/// A complete canonical fingerprint of any value, built by reflection (#127
/// review pass 1).
///
/// Equal values give equal bytes and a different stored field anywhere inside
/// gives different bytes. The walk covers EVERY stored property of every
/// struct, class, tuple, enum payload, optional, array, set and dictionary, so
/// a field added to a model later is covered without anyone remembering to
/// list it (a hand-written `==` that compares a subset cannot say that, which
/// is why `ClaudeSession ==` is not used to decide publication).
///
/// - `ignoring` names stored fields to leave out, at any depth. Use it only
///   for stamps that are not content (re-taken on every read) and values that
///   are derived elsewhere; say why at the call site.
/// - A `UUID` is identity minted per instance (`let id = UUID()`), never
///   content: it is not compared.
/// - Floating point compares by bit pattern, so NaN equals NaN and 0.0 differs
///   from -0.0, which can only publish too often, never too rarely.
/// - Anything that cannot be fingerprinted (a closure, a metatype, a value
///   nested deeper than `maximumDepth`) returns nil. Callers treat nil as
///   "changed": fail open, never fail silent.
public enum SemanticDigest {
    public static let maximumDepth = 48

    public static func canonical(_ value: Any, ignoring: Set<String> = []) -> [UInt8]? {
        var writer = Writer(ignoring: ignoring)
        guard writer.write(value, depth: 0) else { return nil }
        return writer.bytes
    }

    private struct Writer {
        let ignoring: Set<String>
        var bytes: [UInt8] = []
        var activeObjects: [ObjectIdentifier] = []

        init(ignoring: Set<String>) {
            self.ignoring = ignoring
            bytes.reserveCapacity(256)
        }

        // Tags keep different shapes from producing the same bytes.
        private enum Tag: UInt8 {
            case string = 1, bool, date, double, float, data, uuid, url, decimal, integer, character
            case none = 20, some, enumCase, enumPayload, aggregate, cycle, end
            case sequence = 30, set, dictionary, turns, strings, intMap
        }

        private mutating func tag(_ tag: Tag) { bytes.append(tag.rawValue) }

        private mutating func u64(_ value: UInt64) {
            var v = value.littleEndian
            withUnsafeBytes(of: &v) { bytes.append(contentsOf: $0) }
        }

        private mutating func string(_ value: String) {
            let utf8 = value.utf8
            u64(UInt64(utf8.count))
            bytes.append(contentsOf: utf8)
        }

        mutating func write(_ value: Any, depth: Int) -> Bool {
            guard depth < SemanticDigest.maximumDepth else { return false }

            // Leaves, most common first.
            if let v = value as? String { tag(.string); string(v); return true }
            if let v = value as? Int { tag(.integer); u64(UInt64(bitPattern: Int64(v))); return true }
            if let v = value as? Bool { tag(.bool); bytes.append(v ? 1 : 0); return true }
            if let v = value as? Double { tag(.double); u64(v.bitPattern); return true }
            if let v = value as? Date { tag(.date); u64(v.timeIntervalSinceReferenceDate.bitPattern); return true }
            if value is UUID { tag(.uuid); return true }
            if let v = value as? Float { tag(.float); u64(UInt64(v.bitPattern)); return true }
            if let v = value as? Data { tag(.data); u64(UInt64(v.count)); bytes.append(contentsOf: v); return true }
            if let v = value as? URL { tag(.url); string(v.absoluteString); return true }
            if let v = value as? Decimal { tag(.decimal); string("\(v)"); return true }
            if let v = value as? Character { tag(.character); string(String(v)); return true }
            if let v = value as? Substring { tag(.string); string(String(v)); return true }
            // Hot shapes of the session model, without reflecting each element.
            if let v = value as? [TurnInfo] {
                tag(.turns); u64(UInt64(v.count))
                for turn in v {
                    u64(turn.startDate.timeIntervalSinceReferenceDate.bitPattern)
                    u64(UInt64(bitPattern: Int64(turn.durationMs)))
                }
                return true
            }
            if let v = value as? [String] {
                tag(.strings); u64(UInt64(v.count))
                for item in v { string(item) }
                return true
            }
            if let v = value as? [String: Int] {
                tag(.intMap); u64(UInt64(v.count))
                for key in v.keys.sorted() { string(key); u64(UInt64(bitPattern: Int64(v[key] ?? 0))) }
                return true
            }
            if let v = value as? any BinaryInteger {
                tag(.integer); u64(UInt64(truncatingIfNeeded: v)); return true
            }
            if let v = value as? any BinaryFloatingPoint {
                tag(.double); u64(Double(v).bitPattern); return true
            }

            let mirror = Mirror(reflecting: value)
            switch mirror.displayStyle {
            case .optional:
                guard let wrapped = mirror.children.first else { tag(.none); return true }
                tag(.some)
                return write(wrapped.value, depth: depth + 1)

            case .enum:
                if mirror.children.isEmpty {
                    tag(.enumCase); string(String(describing: value))
                    return true
                }
                tag(.enumPayload)
                u64(UInt64(mirror.children.count))
                for child in mirror.children {
                    string(child.label ?? "")
                    guard write(child.value, depth: depth + 1) else { return false }
                }
                return true

            case .struct, .tuple:
                return writeFields(of: mirror, depth: depth)

            case .class:
                let object = value as AnyObject
                let identity = ObjectIdentifier(object)
                if activeObjects.contains(identity) { tag(.cycle); return true }
                activeObjects.append(identity)
                defer { activeObjects.removeLast() }
                tag(.aggregate)
                var level: Mirror? = mirror
                while let current = level {
                    guard writeChildren(of: current, depth: depth) else { return false }
                    level = current.superclassMirror
                }
                return true

            case .collection:
                tag(.sequence); u64(UInt64(mirror.children.count))
                for child in mirror.children {
                    guard write(child.value, depth: depth + 1) else { return false }
                }
                return true

            case .set:
                return writeUnordered(.set, mirror.children.map { $0.value }, depth: depth)

            case .dictionary:
                // Each child is a (key, value) pair; entry order is not content.
                return writeUnordered(.dictionary, mirror.children.map { $0.value }, depth: depth)

            default:
                // A closure, a metatype, anything the reflection cannot open.
                return false
            }
        }

        private mutating func writeFields(of mirror: Mirror, depth: Int) -> Bool {
            tag(.aggregate)
            return writeChildren(of: mirror, depth: depth)
        }

        private mutating func writeChildren(of mirror: Mirror, depth: Int) -> Bool {
            for child in mirror.children {
                if let label = child.label, ignoring.contains(label) { continue }
                string(child.label ?? "")
                guard write(child.value, depth: depth + 1) else { return false }
            }
            tag(.end)
            return true
        }

        private mutating func writeUnordered(_ kind: Tag, _ elements: [Any], depth: Int) -> Bool {
            var encoded: [[UInt8]] = []
            encoded.reserveCapacity(elements.count)
            for element in elements {
                var inner = Writer(ignoring: ignoring)
                inner.activeObjects = activeObjects
                guard inner.write(element, depth: depth + 1) else { return false }
                encoded.append(inner.bytes)
            }
            encoded.sort { $0.lexicographicallyPrecedes($1) }
            tag(kind); u64(UInt64(encoded.count))
            for item in encoded {
                u64(UInt64(item.count))
                bytes.append(contentsOf: item)
            }
            return true
        }
    }
}
