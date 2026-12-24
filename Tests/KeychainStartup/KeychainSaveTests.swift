import Foundation
import Security
import ClaudeVisualizerCore

// #231 — saving a key over an item another build created looked fine until
// the next restart: the data was updated in place, the item kept the old
// build's access list, and only the in-memory copy answered.
//
// These same-module functions shadow the imported Security entrypoints for
// this fixture ONLY (like KeychainStartupTests.swift). They model the one
// login-keychain rule the bug depends on: an item's data is readable only by
// the build that created it, and an update never changes who that is. The
// unmodified production backend is compiled alongside this file: no live
// Keychain, passwords, permissions or SecurityAgent are touched.
private struct FixtureItem {
    var data: Data
    var createdBy: String
    var accessible: String?
}

private let oldBuild = "fixture-build-old"
private let runningBuild = "fixture-build-running"
private var items: [String: FixtureItem] = [:]
private var removeFailure: OSStatus?
private var addFailure: OSStatus?
private var updates = 0
private var adds = 0
private var removes = 0
private var promptAttempts = 0
private var interactionAllowed = true
private var writesWithoutInteraction = 0

private func itemKey(_ query: [String: Any]) -> String {
    "\(query[kSecAttrService as String] as? String ?? "")/\(query[kSecAttrAccount as String] as? String ?? "")"
}

func SecKeychainGetUserInteractionAllowed(_ state: UnsafeMutablePointer<DarwinBoolean>) -> OSStatus {
    state.pointee = DarwinBoolean(interactionAllowed)
    return errSecSuccess
}
func SecKeychainSetUserInteractionAllowed(_ allowed: Bool) -> OSStatus {
    interactionAllowed = allowed
    return errSecSuccess
}

func SecItemCopyMatching(_ query: CFDictionary, _ output: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
    let values = query as! [String: Any]
    guard !interactionAllowed,
          values[kSecUseAuthenticationUI as String] as? String == kSecUseAuthenticationUIFail as String else {
        promptAttempts += 1
        return errSecUserCanceled
    }
    guard let item = items[itemKey(values)] else { return errSecItemNotFound }
    if values[kSecReturnData as String] as? Bool == true {
        // The access list trusts the creating build only; with no UI allowed
        // the read is refused instead of prompting.
        guard item.createdBy == runningBuild else { return errSecInteractionNotAllowed }
        output?.pointee = item.data as CFData
    } else {
        // Attributes are not gated by the access list.
        output?.pointee = [kSecAttrService as String: values[kSecAttrService as String] ?? ""] as CFDictionary
    }
    return errSecSuccess
}

/// What the real Keychain does, and why #231 happened: the data changes, the
/// item (and so its access list) stays the one the old build created.
func SecItemUpdate(_ query: CFDictionary, _ update: CFDictionary) -> OSStatus {
    updates += 1
    if !interactionAllowed { writesWithoutInteraction += 1 }
    let key = itemKey(query as! [String: Any])
    guard var item = items[key] else { return errSecItemNotFound }
    item.data = (update as! [String: Any])[kSecValueData as String] as? Data ?? Data()
    items[key] = item
    return errSecSuccess
}

func SecItemAdd(_ query: CFDictionary, _ output: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
    adds += 1
    if !interactionAllowed { writesWithoutInteraction += 1 }
    if let addFailure { return addFailure }
    let values = query as! [String: Any]
    let key = itemKey(values)
    guard items[key] == nil else { return errSecDuplicateItem }
    items[key] = FixtureItem(data: values[kSecValueData as String] as? Data ?? Data(),
                             createdBy: runningBuild,
                             accessible: values[kSecAttrAccessible as String] as? String)
    return errSecSuccess
}

func SecItemDelete(_ query: CFDictionary) -> OSStatus {
    removes += 1
    if !interactionAllowed { writesWithoutInteraction += 1 }
    if let removeFailure { return removeFailure }
    return items.removeValue(forKey: itemKey(query as! [String: Any])) == nil ? errSecItemNotFound : errSecSuccess
}

// Every failure is listed, so one run against an older backend shows each
// broken case rather than only the first.
private var assertions = 0
private var failures = 0
private func expect(_ value: @autoclosure () -> Bool, _ message: String) {
    assertions += 1
    if !value() {
        failures += 1
        fputs("FAIL: \(message)\n", stderr)
    }
}

private let service = "fixture.save"
private func backend(_ account: String, keyName: String = SecretStoreError.peerKeyName) -> LoginKeychainSecretItem {
    LoginKeychainSecretItem(service: service, account: account, keyName: keyName)
}
/// A store as a newly started app has it: nothing in memory.
private func freshStore(_ account: String, keyName: String = SecretStoreError.peerKeyName) -> CachedSecretStore {
    CachedSecretStore(backend: backend(account, keyName: keyName))
}
private func freshRecovery(_ account: String) -> PeerCredentialRecovery {
    let recovery = PeerCredentialRecovery(store: freshStore(account))
    recovery.reload()
    return recovery
}
private func seed(_ account: String, _ value: String, createdBy: String) {
    items["\(service)/\(account)"] = FixtureItem(data: Data(value.utf8), createdBy: createdBy,
                                                 accessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
}
private func item(_ account: String) -> FixtureItem? { items["\(service)/\(account)"] }
private func text(_ account: String) -> String? { item(account).flatMap { String(data: $0.data, encoding: .utf8) } }

@main
struct KeychainSaveTests {
    static func main() {
        savingOverABlockedItemIsReadableAfterARestart()
        aFailedRemovalKeepsTheOldItemAndReportsNotSaved()
        aFailedAddAfterRemovalLeavesNoKeyAndSaysSo()
        expect(updates == 0, "a save never updates an item in place")
        expect(promptAttempts == 0, "every read stayed non-interactive")
        expect(writesWithoutInteraction == 0 && interactionAllowed,
               "a save the person asked for runs with the normal interaction setting, and reads restore it")
        guard failures == 0 else {
            fputs("FAILED: \(failures) of \(assertions) Keychain save assertions\n", stderr)
            exit(1)
        }
        print("PASS: \(assertions) production Keychain save assertions; no real Keychain accessed")
    }

    /// Other machines (first and added) go through `PeerCredentialRecovery`,
    /// the DeepSeek and OpenRouter keys through `CachedSecretStore` directly.
    private static func savingOverABlockedItemIsReadableAfterARestart() {
        seed("blocked-peer", "synthetic-old-peer-key", createdBy: oldBuild)
        let running = freshRecovery("blocked-peer")
        expect(running.status == .approvalNeeded && running.stored && running.token == nil,
               "an item another build created is stored but blocked for this one")

        do { try running.save("synthetic-new-peer-key") } catch { expect(false, "saving over a blocked item succeeds") }
        running.reload()
        expect(running.status == .ready && running.token == "synthetic-new-peer-key", "the running app reads ready after the save")
        // The next launch has no in-memory copy: the Keychain item itself must answer.
        let restarted = freshRecovery("blocked-peer")
        expect(restarted.status == .ready && restarted.token == "synthetic-new-peer-key",
               "after a restart the key saved over a blocked item is read from the Keychain, not approval_needed")
        expect(item("blocked-peer")?.createdBy == runningBuild, "the saved item is one the running build created")
        expect(item("blocked-peer")?.accessible == kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String,
               "the new item keeps the this-device-only, when-unlocked accessibility")

        for keyName in SecretStoreError.providerBalanceKeyNames.sorted() {
            let account = "blocked-\(keyName)"
            seed(account, "synthetic-old-balance-key", createdBy: oldBuild)
            let store = freshStore(account, keyName: keyName)
            expect((try? store.secret()) == nil && (try? store.isStored()) == true, "\(keyName): blocked before the save")
            do { try store.save("synthetic-new-balance-key") } catch { expect(false, "\(keyName): saving over a blocked item succeeds") }
            expect((try? freshStore(account, keyName: keyName).secret()) == "synthetic-new-balance-key",
                   "\(keyName): readable after a restart, with no in-memory copy")
        }

        // No item yet, and an item this build already owns: both end as one new item.
        do { try freshStore("first-save").save("synthetic-first-key") } catch { expect(false, "a first save adds the item") }
        expect((try? freshStore("first-save").secret()) == "synthetic-first-key" && item("first-save")?.createdBy == runningBuild,
               "a first save is readable after a restart")
        do { try freshStore("first-save").save("synthetic-second-key") } catch { expect(false, "saving again replaces the item") }
        expect((try? freshStore("first-save").secret()) == "synthetic-second-key" && items.keys.filter { $0.hasSuffix("/first-save") }.count == 1,
               "saving again leaves exactly one item with the new key")
    }

    private static func aFailedRemovalKeepsTheOldItemAndReportsNotSaved() {
        seed("stuck", "synthetic-old-peer-key", createdBy: oldBuild)
        let recovery = freshRecovery("stuck")
        let addsBefore = adds
        removeFailure = errSecWrPerm
        do {
            try recovery.save("synthetic-new-peer-key")
            expect(false, "a removal that fails stops the save with an error")
        } catch {
            expect(SecretStoreError.safe(error) == .status(errSecWrPerm), "the failed removal's status is the not-saved error")
        }
        expect(adds == addsBefore, "nothing is added after a failed removal")
        expect(text("stuck") == "synthetic-old-peer-key" && item("stuck")?.createdBy == oldBuild,
               "the old item is left exactly as it was")
        expect(recovery.stored && recovery.token == nil && recovery.status == .unavailable,
               "the app still reports a stored key it cannot use, never the new one")
        removeFailure = nil
        expect(freshRecovery("stuck").status == .approvalNeeded, "after a restart the old item is blocked as before")

        // A removal the Keychain refuses reads as approval needed, with the item kept.
        removeFailure = errSecAuthFailed
        do {
            try recovery.save("synthetic-new-peer-key")
            expect(false, "a refused removal stops the save with an error")
        } catch {
            expect(SecretStoreError.safe(error) == .notAllowed(keyName: SecretStoreError.peerKeyName), "a refused removal is a permission error")
        }
        removeFailure = nil
        expect(recovery.status == .approvalNeeded && recovery.stored && text("stuck") == "synthetic-old-peer-key",
               "a refused removal keeps the old item and reports approval needed")
    }

    private static func aFailedAddAfterRemovalLeavesNoKeyAndSaysSo() {
        // A readable old key, held in memory: the copy that must not answer afterwards.
        seed("half-saved", "synthetic-old-balance-key", createdBy: runningBuild)
        let store = freshStore("half-saved", keyName: "DeepSeek key")
        expect((try? store.secret()) == "synthetic-old-balance-key", "the old key is read and cached")
        addFailure = errSecWrPerm
        do {
            try store.save("synthetic-new-balance-key")
            expect(false, "an add that fails after the removal is reported")
        } catch {
            expect(SecretStoreError.safe(error) == .status(errSecWrPerm), "the failed add's status is reported")
        }
        expect(item("half-saved") == nil, "the removal already happened: no item is left")
        expect((try? store.isStored()) == false, "the store says no key is stored")
        do {
            let served = try store.secret()
            expect(served == nil, "the old key is not served from memory")
        } catch { expect(false, "reading a key that is gone answers no key, not an error") }

        seed("half-saved-peer", "synthetic-old-peer-key", createdBy: runningBuild)
        let recovery = freshRecovery("half-saved-peer")
        expect(recovery.status == .ready, "the old peer key is in use")
        do {
            try recovery.save("synthetic-new-peer-key")
            expect(false, "an add that fails after the removal is reported for a machine's key")
        } catch {
            expect(SecretStoreError.safe(error) == .status(errSecWrPerm), "the failed add's status is reported for a machine's key")
        }
        expect(recovery.status == .missing && !recovery.stored && recovery.token == nil,
               "the machine's key reads as missing, not stored")
        expect(freshRecovery("half-saved-peer").status == .missing, "and as missing after a restart")

        addFailure = nil
        do { try recovery.save("synthetic-new-peer-key") } catch { expect(false, "saving again afterwards works") }
        expect(freshRecovery("half-saved-peer").token == "synthetic-new-peer-key", "the retried save is readable after a restart")
    }
}
