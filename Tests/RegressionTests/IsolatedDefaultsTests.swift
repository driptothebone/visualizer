import Foundation
import VisualizerTestSupport

// #93 — test suites must never leave plists in the real Preferences folder.
// `removePersistentDomain(forName:)` empties a named suite's plist but leaves
// the file, so the runner used to leave one file per suite per run. Every
// suite now comes from `IsolatedDefaults`, which keeps the plist inside its
// own temporary folder and deletes that folder afterwards. These checks prove
// the plist really lands there on this Mac and is really gone afterwards;
// `scripts/tests/test_isolated_defaults.py` keeps raw suites out of the tests.

private func isolatedExpect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() { fputs("FAIL: isolated defaults: \(message)\n", stderr); exit(1) }
}

/// The path with any symbolic links in it resolved (the temporary folder has one).
private func resolvedPath(_ url: URL) -> String {
    url.resolvingSymlinksInPath().path
}

private func exists(_ url: URL) -> Bool {
    FileManager.default.fileExists(atPath: url.path)
}

/// Entries the helper created for `label` that are still in the temp folder.
private func leftovers(_ label: String) -> [String] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? []
    return names.filter { $0.hasPrefix(IsolatedDefaults.folderPrefix + label + "-") }
}

private struct ScopedFailure: Error {}

func runIsolatedDefaultsTests() {
    let temp = resolvedPath(FileManager.default.temporaryDirectory)
    let scratch = IsolatedDefaults("isolated-self-check")
    let folder = resolvedPath(scratch.folder)
    isolatedExpect((folder as NSString).deletingLastPathComponent == temp, "each suite gets a folder in the temporary directory")
    isolatedExpect(scratch.folder.lastPathComponent.hasPrefix("visualizer-defaults-isolated-self-check-")
                   && RegressionTempSweep.isSuiteEntry(scratch.folder.lastPathComponent),
                   "a folder left by a failed run is one the temp sweep collects")
    isolatedExpect(scratch.suiteName.hasPrefix("/") && scratch.suiteName.hasPrefix(scratch.folder.path),
                   "the suite name is an absolute path inside its own folder")
    isolatedExpect(!scratch.suiteName.contains("/Library/Preferences/"), "the suite is not in a Preferences folder")

    let key = "isolatedDefaultsCheck"
    isolatedExpect(scratch.defaults.object(forKey: key) == nil, "a new suite starts empty")
    scratch.defaults.set("kept", forKey: key)
    scratch.defaults.synchronize()
    isolatedExpect(scratch.defaults.string(forKey: key) == "kept", "values round-trip")
    // The preferences daemon may write the file a moment after `set`.
    let deadline = Date().addingTimeInterval(5)
    while !exists(scratch.plistURL) && Date() < deadline { usleep(20_000) }
    isolatedExpect(exists(scratch.plistURL), "the suite's plist is written inside its own temporary folder")

    scratch.reset()
    isolatedExpect(scratch.defaults.object(forKey: key) == nil, "reset empties the suite")
    scratch.defaults.set(true, forKey: key)
    scratch.remove()
    isolatedExpect(!exists(scratch.folder), "remove deletes the suite's folder and its plist")
    scratch.remove()
    isolatedExpect(!exists(scratch.folder), "a second remove is harmless")

    let other = IsolatedDefaults("isolated-self-check")
    isolatedExpect(other.suiteName != scratch.suiteName && other.defaults.object(forKey: key) == nil,
                   "two suites with one label never share values")
    other.remove()

    let named = IsolatedDefaults("a/b c\u{0}..")
    isolatedExpect(!named.folder.lastPathComponent.contains("/") && !named.folder.lastPathComponent.contains(" ")
                   && resolvedPath(named.folder.deletingLastPathComponent()) == temp,
                   "labels cannot leave the temporary folder")
    named.remove()

    let value: Bool = IsolatedDefaults.with("isolated-scoped") { defaults in
        defaults.set(true, forKey: key)
        return defaults.bool(forKey: key)
    }
    isolatedExpect(value && leftovers("isolated-scoped").isEmpty, "a scoped suite is removed when its body returns")
    do {
        try IsolatedDefaults.with("isolated-throws") { defaults in
            defaults.set(true, forKey: key)
            throw ScopedFailure()
        }
        isolatedExpect(false, "the scoped body's error reaches the caller")
    } catch {
        isolatedExpect(error is ScopedFailure && leftovers("isolated-throws").isEmpty,
                       "a scoped suite is removed when its body throws")
    }
    print("Isolated defaults checks passed")
}
