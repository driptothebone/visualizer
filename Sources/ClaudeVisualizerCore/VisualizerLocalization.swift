import Foundation

/// Native display copy only. Wire values, persisted identifiers, provider/model
/// names and command-line responses must never be passed through localization.
/// SwiftPM packages this bundle for both the Xcode app and headless checks.
public enum VisualizerLocalization {
    public static var bundle: Bundle { .module }

    /// Also accepts English display copy supplied by shared Core models. Unknown
    /// keys (for example a user's session name) remain verbatim.
    public static func text(_ key: String, bundle: Bundle? = nil) -> String {
        String(localized: String.LocalizationValue(key), bundle: bundle ?? self.bundle)
    }

    /// Explicit string arguments keep format placeholders stable even when a
    /// value's Swift type changes. Translations may reorder numbered arguments.
    public static func format(_ key: String, _ arguments: String...) -> String {
        String(format: text(key), locale: Locale.current, arguments: arguments)
    }

    /// Numbers in display sentences use the system locale; units and technical
    /// identifiers are supplied verbatim by the caller.
    public static func argument<T>(_ value: T) -> String {
        if let value = value as? Int { return value.formatted() }
        if let value = value as? Int64 { return value.formatted() }
        if let value = value as? Double { return value.formatted() }
        return String(describing: value)
    }
}
