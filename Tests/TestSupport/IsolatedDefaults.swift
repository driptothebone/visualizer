import Foundation

/// The one way the test suites open a `UserDefaults` suite (#93).
///
/// A plain `UserDefaults(suiteName: "name")` keeps its values in
/// `~/Library/Preferences/name.plist`, and `removePersistentDomain(forName:)`
/// only empties that file: the plist stays behind. Every test that opened a
/// `<prefix>-<UUID>` suite therefore left one file in the real Preferences
/// folder per run, even though each one already removed its domain.
///
/// When a suite name is an absolute path, the preferences system stores the
/// plist at that path instead (`<path>.plist`). Each suite here gets its own
/// private temporary folder, so nothing is ever written to — or deleted
/// from — the user's Preferences folder. `remove()` clears the domain and
/// deletes only that folder. A run that exits before `remove()` leaves the
/// folder in the temporary directory, where its `visualizer-defaults-<label>-<UUID>`
/// name lets the regression runner's temp sweep collect it.
///
/// Use `IsolatedDefaults.with(_:_:)` for a scoped suite, an instance with
/// `defer { scratch.remove() }`, or, in XCTest, `isolatedDefaults(_:)`, which
/// removes the suite in a teardown block. `scripts/tests/test_isolated_defaults.py`
/// fails if a test opens a raw suite anywhere else.
public final class IsolatedDefaults: @unchecked Sendable {
    /// Prefix of every suite folder (matches the regression temp sweep family).
    public static let folderPrefix = "visualizer-defaults-"

    public let defaults: UserDefaults
    /// The absolute-path suite name handed to `UserDefaults(suiteName:)`.
    public let suiteName: String
    /// This suite's own folder; `remove()` deletes it.
    public let folder: URL
    /// Where the preferences system keeps this suite's values.
    public var plistURL: URL { URL(fileURLWithPath: suiteName + ".plist") }

    private let lock = NSLock()
    private var removed = false

    /// - Parameters:
    ///   - label: a short name for the test, kept in the folder name.
    ///   - parent: the folder to create the suite folder in; tests use the default.
    public init(_ label: String, in parent: URL = FileManager.default.temporaryDirectory) {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        let safe = String(String(label.map { allowed.contains($0) ? $0 : "-" }).prefix(48))
        folder = parent.appendingPathComponent("\(Self.folderPrefix)\(safe.isEmpty ? "suite" : safe)-\(UUID().uuidString)",
                                               isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            preconditionFailure("isolated defaults: cannot create the suite folder: \(error)")
        }
        suiteName = folder.appendingPathComponent("defaults", isDirectory: false).path
        guard suiteName.hasPrefix("/"), let defaults = UserDefaults(suiteName: suiteName) else {
            preconditionFailure("isolated defaults: the suite did not open")
        }
        self.defaults = defaults
    }

    /// Empties the suite and keeps it open (a fresh install mid-test).
    public func reset() {
        defaults.removePersistentDomain(forName: suiteName)
    }

    /// Clears the domain and deletes this suite's folder. Safe to call twice.
    public func remove() {
        lock.lock()
        defer { lock.unlock() }
        guard !removed else { return }
        removed = true
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: folder)
    }

    /// Runs `body` with a fresh isolated suite, removed when `body` returns or throws.
    public static func with<T>(_ label: String, _ body: (UserDefaults) throws -> T) rethrows -> T {
        let scratch = IsolatedDefaults(label)
        defer { scratch.remove() }
        return try body(scratch.defaults)
    }
}
