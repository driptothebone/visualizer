import ClaudeVisualizerCore
import Foundation

// s129 — a Mac showed macOS's "visualizer wants to use your
// confidential information stored in the older DeepSeek service item"
// password prompt every time the dashboard opened. Every keychain DATA read of
// an item whose access list lacks the current ad-hoc build is one prompt, and
// "Allow" (unlike "Always Allow") covers only that one read. The app read the
// key's data on the coordinator's creation (just to learn whether a key was
// stored), again on the dashboard row's first appearance, every 15 minutes
// while the row was shown, on every reopen after 15 minutes, on every
// Settings Refresh, and right after every save.
//
// Fix: `CachedSecretStore` (Core) reads the data at most once per process,
// answers presence from an attributes-only probe, caches the value a save
// wrote, and forgets it on removal.

private func s129Expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

private func s129Source(_ relative: String) -> String {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    guard let text = try? sourceText(contentsOf: root.appendingPathComponent(relative), encoding: .utf8) else {
        fputs("FAIL: could not read source \(relative)\n", stderr)
        exit(1)
    }
    return text
}

private func s129Body(_ source: String, from start: String, to end: String) -> String {
    source.components(separatedBy: start).dropFirst().first?
        .components(separatedBy: end).first ?? ""
}

private struct S129BackendError: Error {}

/// Counts every call, like a keychain where each `readSecret` is a prompt.
private final class S129CountingBackend: SecretItemBackend, @unchecked Sendable {
    var stored: String?
    var failNextRead = false
    var failNextWrite = false
    private(set) var existsCalls = 0
    private(set) var readCalls = 0
    private(set) var writeCalls = 0
    private(set) var deleteCalls = 0

    init(stored: String?) { self.stored = stored }

    func itemExists() throws -> Bool {
        existsCalls += 1
        return stored != nil
    }

    func readSecret() throws -> String? {
        readCalls += 1
        if failNextRead {
            failNextRead = false
            throw S129BackendError()
        }
        return stored
    }

    func writeSecret(_ value: String) throws {
        writeCalls += 1
        if failNextWrite {
            failNextWrite = false
            throw S129BackendError()
        }
        stored = value
    }

    func deleteSecret() throws {
        deleteCalls += 1
        stored = nil
    }
}

func runS129KeychainPromptTests() {
    testS129SecretIsReadOncePerProcessAndPresenceNeverReadsIt()
    testS129SaveAndRemoveKeepTheCacheTruthful()
    testS129RefusedReadIsNotCachedAndCanBeRetried()
    testS129AppReadsTheKeyOnlyThroughTheCache()
    testS129LegacyKeychainServiceMigratesOnce()
}

private func testS129SecretIsReadOncePerProcessAndPresenceNeverReadsIt() {
    let backend = S129CountingBackend(stored: "sk-test")
    let store = CachedSecretStore(backend: backend)

    // Coordinator creation: presence only.
    s129Expect((try? store.isStored()) == true, "a stored key is reported present")
    s129Expect(backend.existsCalls == 1 && backend.readCalls == 0,
               "the presence check probes attributes and never reads the secret data")

    // Dashboard open, then a 15-minute refresh for two hours, then Settings
    // Refresh twice: one data read in total.
    for _ in 0..<11 {
        s129Expect((try? store.secret()) == "sk-test", "every read returns the stored key")
    }
    s129Expect(backend.readCalls == 1, "the secret data is read from the keychain once per process, not once per refresh")

    // Reopening the dashboard or Settings after the first read.
    s129Expect((try? store.isStored()) == true && backend.existsCalls == 1,
               "with the key cached, presence is answered from memory")
    s129Expect(backend.readCalls == 1, "presence checks never add a data read")
}

private func testS129SaveAndRemoveKeepTheCacheTruthful() {
    let backend = S129CountingBackend(stored: "sk-old")
    let store = CachedSecretStore(backend: backend)
    _ = try? store.secret()
    s129Expect(backend.readCalls == 1, "first read goes to the keychain")

    try? store.save("sk-new")
    s129Expect(backend.writeCalls == 1, "a save writes the keychain")
    s129Expect((try? store.secret()) == "sk-new", "the balance read after a save uses the NEW key")
    s129Expect(backend.readCalls == 1, "a save caches the value it wrote instead of reading it back (no prompt)")

    try? store.delete()
    s129Expect(backend.deleteCalls == 1, "removal deletes the keychain item")
    s129Expect((try? store.isStored()) == false, "after removal no key is reported, not the stale cached one")
    s129Expect((try? store.secret()) == nil, "after removal the old key is never served from memory")

    // A save that fails leaves the store's contents unknown: drop the cache.
    let flaky = S129CountingBackend(stored: "sk-a")
    let flakyStore = CachedSecretStore(backend: flaky)
    _ = try? flakyStore.secret()
    flaky.failNextWrite = true
    s129Expect((try? flakyStore.save("sk-b")) == nil, "a failed write is reported")
    s129Expect((try? flakyStore.secret()) == "sk-a" && flaky.readCalls == 2,
               "after a failed save the next read asks the keychain again rather than trusting memory")

    // An empty stored value is treated as no key and never cached.
    let empty = S129CountingBackend(stored: "")
    let emptyStore = CachedSecretStore(backend: empty)
    s129Expect((try? emptyStore.secret()) == nil, "an empty stored key reads as no key")
}

private func testS129RefusedReadIsNotCachedAndCanBeRetried() {
    let backend = S129CountingBackend(stored: "sk-test")
    let store = CachedSecretStore(backend: backend)
    backend.failNextRead = true
    s129Expect((try? store.secret()) == nil, "a refused keychain prompt surfaces as a failure")
    s129Expect((try? store.secret()) == "sk-test" && backend.readCalls == 2,
               "a refused read is not cached, so a later read can retry")
    _ = try? store.secret()
    s129Expect(backend.readCalls == 2, "once allowed, the key is cached")
}

private func testS129LegacyKeychainServiceMigratesOnce() {
    let primary = S129CountingBackend(stored: nil)
    let legacy = S129CountingBackend(stored: "old-key")
    let store = CachedSecretStore(backend: MigratingSecretItemBackend(primary: primary, legacy: legacy))
    s129Expect((try? store.isStored()) == true && primary.readCalls == 0 && legacy.readCalls == 0,
               "migration presence probes only attributes")
    s129Expect((try? store.secret()) == "old-key" && primary.stored == "old-key"
               && legacy.stored == nil && legacy.readCalls == 1,
               "first read copies the old item before removing it")
    s129Expect((try? store.secret()) == "old-key" && legacy.readCalls == 1,
               "subsequent reads use the process cache")
    let reopened = CachedSecretStore(backend: MigratingSecretItemBackend(primary: primary, legacy: legacy))
    s129Expect((try? reopened.secret()) == "old-key" && legacy.readCalls == 1,
               "subsequent launches use only the neutral service")

    let blockedPrimary = S129CountingBackend(stored: nil)
    let retainedLegacy = S129CountingBackend(stored: "recoverable")
    blockedPrimary.failNextWrite = true
    let retry = CachedSecretStore(backend: MigratingSecretItemBackend(primary: blockedPrimary, legacy: retainedLegacy))
    s129Expect((try? retry.secret()) == nil && retainedLegacy.stored == "recoverable",
               "a failed destination write never deletes the old key")
    s129Expect((try? retry.secret()) == "recoverable" && retainedLegacy.stored == nil,
               "a later read retries migration")
    try? retry.delete()
    s129Expect(blockedPrimary.stored == nil && retainedLegacy.stored == nil,
               "deletion cannot resurrect an old key")

    for (path, suffix) in [
        ("visualizer/visualizer/ClaudeVisualizer/Services/DeepSeekBalanceService.swift", "deepseek"),
        ("visualizer/visualizer/ClaudeVisualizer/Services/OpenRouterAccountService.swift", "openrouter")
    ] {
        let source = s129Source(path)
        s129Expect(source.contains("com.driptothebone.visualizer.\(suffix)")
                   && !source.contains("MigratingSecretItemBackend(")
                   && !source.contains("legacy:"),
                   "both account stores use only the neutral service (s133: no legacy name in the app)")
    }
}

private func testS129AppReadsTheKeyOnlyThroughTheCache() {
    let service = s129Source("visualizer/visualizer/ClaudeVisualizer/Services/DeepSeekBalanceService.swift")
    // F-124 (s129): the raw keychain backend moved to one shared file so the
    // OpenRouter management key reuses it instead of a second implementation.
    let keychain = s129Source("visualizer/visualizer/ClaudeVisualizer/Services/LoginKeychainSecretItem.swift")

    let exists = s129Body(keychain, from: "func itemExists() throws -> Bool {", to: "func readSecret()")
    s129Expect(!exists.isEmpty && exists.contains("kSecReturnAttributes") && !exists.contains("kSecReturnData"),
               "the DeepSeek presence probe asks for attributes only, never the key's data")
    s129Expect(keychain.components(separatedBy: "kSecReturnData").count - 1 == 1
                && s129Body(keychain, from: "func readSecret() throws -> String? {", to: "func writeSecret(")
                    .contains("kSecReturnData"),
               "the only keychain data read is readSecret()")
    s129Expect(keychain.components(separatedBy: "readSecret(").count - 1 == 1
                && !service.contains("readSecret("),
               "readSecret() is only declared in the app — nothing calls it except CachedSecretStore")
    s129Expect(service.contains("private let credentials: CachedSecretStore")
                && service.contains("CachedSecretStore(backend: DeepSeekCredentialStore.item())"),
               "the coordinator holds the key through the once-per-process cache")

    let stateProbe = s129Body(service, from: "private func refreshCredentialState() {", to: "\n    }\n")
    s129Expect(stateProbe.contains("credentials.isStored()") && !stateProbe.contains("secret()"),
               "creating the coordinator checks presence without reading the key")
    let refresh = s129Body(service, from: "func refresh() {", to: "isRefreshing = true")
    s129Expect(refresh.contains("try credentials.secret()"), "a balance read takes the key from the cache")
    s129Expect(!service.contains("credentials.load()") && !service.contains("containsCredential"),
               "the old per-call data reads are gone")
    // The stale-read guards from s124 stay intact.
    s129Expect(service.contains("guard readGeneration == generation else { return }")
                && service.components(separatedBy: "invalidateInFlightRead()").count - 1 >= 3,
               "save/remove still invalidate an in-flight read of the old key")

    // No other app file touches the keychain's secret data.
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let appRoot = root.appendingPathComponent("visualizer/visualizer/ClaudeVisualizer")
    let files = (FileManager.default.enumerator(at: appRoot, includingPropertiesForKeys: nil)?
        .compactMap { $0 as? URL } ?? []).filter { $0.pathExtension == "swift" }
    s129Expect(files.count > 20, "the app sources were found")
    for file in files where file.lastPathComponent != "LoginKeychainSecretItem.swift" {
        let text = (try? sourceText(contentsOf: file, encoding: .utf8)) ?? ""
        s129Expect(!text.contains("SecItemCopyMatching") && !text.contains("kSecReturnData"),
                   "\(file.lastPathComponent) must not read keychain data outside the one cached keychain backend")
        s129Expect(!text.contains(": SecretItemBackend"),
                   "\(file.lastPathComponent) must not define a second keychain backend")
    }

    // #65: the DeepSeek key controls live in Settings › Providers.
    let settings = s129Source("visualizer/visualizer/ClaudeVisualizer/Views/ProviderSettingsView.swift")
    // #209: a saved key shows Refresh (disabled only while reading); a key
    // that can't be read after an update shows Retry on the same page.
    let keyGroup = settings.components(separatedBy: "private func keyGroups(").dropFirst().first?
        .components(separatedBy: "private func keyEntryRow(").first ?? ""
    s129Expect(settings.contains("saved: deepSeek.credentialState != .missing")
            && settings.contains("actions.refresh = { deepSeek.refresh() }")
            && keyGroup.contains("{ actions.refresh() }")
            && keyGroup.contains(".disabled(key.refreshing)")
            && keyGroup.contains("{ actions.retryKey() }")
            && !settings.contains("to be asked again"),
               "Settings keeps Refresh available for a non-interactive retry after access is restored")
}
