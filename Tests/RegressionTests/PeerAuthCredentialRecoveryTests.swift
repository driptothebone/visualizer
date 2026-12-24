import Foundation
import ClaudeVisualizerCore

private final class FixtureSecret: SecretItemBackend, @unchecked Sendable {
    var reads = 0
    var present = true
    var denied = true
    var presenceFailure: Error?
    var writeFailure: Error?
    func itemExists() throws -> Bool {
        if let presenceFailure { throw presenceFailure }
        return present
    }
    func readSecret() throws -> String? {
        reads += 1
        if denied { throw SecretStoreError.notAllowed(keyName: SecretStoreError.peerKeyName) }
        return "synthetic-peer-key-only"
    }
    /// A save removes the old item, then adds the new one (#231): a failure
    /// can come before the removal (item kept) or after it (no item left).
    var writeFailsAfterRemoval = false
    func writeSecret(_ value: String) throws {
        if let writeFailure {
            if writeFailsAfterRemoval { present = false }
            throw writeFailure
        }
        present = true
        denied = false
    }
    func deleteSecret() throws { present = false }
}

func credentialRecoveryChecks(_ expect: (Bool, String) -> Void) {
    let backend = FixtureSecret()
    let recovery = PeerCredentialRecovery(store: CachedSecretStore(backend: backend))
    recovery.reload()
    expect(recovery.status == .approvalNeeded && recovery.stored && recovery.token == nil,
           "denied key stays stored but is not usable")
    expect(recovery.errorMessage?.contains("Keychain Access") == true && recovery.errorMessage?.contains("Retry saved key") == true,
           "denial gives manual approval and explicit retry instructions")
    expect(backend.reads == 1, "initial read occurs exactly once")
    recovery.reload()
    expect(recovery.status == .approvalNeeded && backend.reads == 2, "explicit denied retry is safe")
    backend.denied = false
    recovery.reload()
    expect(recovery.status == .ready && recovery.token == "synthetic-peer-key-only" && recovery.errorMessage == nil,
           "explicit retry succeeds after external approval without replacing key")
    expect(backend.reads == 3, "successful retry reads once")
    recovery.reload()
    expect(backend.reads == 3, "recovered key stays cached")
    expect(SecretStoreError.safe(NSError(domain: "synthetic-peer-key-only", code: 11)).localizedDescription.contains("synthetic-peer-key-only") == false,
           "untrusted backend error cannot leak a secret")
    expect(SecretStoreError.safe(SecretStoreError.status(-34018)) == .status(-34018), "other Keychain status remains typed")
    let missing = FixtureSecret()
    missing.present = false
    let absent = PeerCredentialRecovery(store: CachedSecretStore(backend: missing))
    absent.reload()
    expect(absent.status == .missing && !absent.stored && missing.reads == 0, "absent item differs from denial and never reads data")
    let unknown = FixtureSecret()
    unknown.presenceFailure = NSError(domain: "synthetic-peer-key-only", code: 11)
    let unavailable = PeerCredentialRecovery(store: CachedSecretStore(backend: unknown))
    unavailable.reload()
    expect(unavailable.status == .unavailable && unavailable.stored && unknown.reads == 0,
           "presence failure is unknown, not a missing item or a data read")
    expect(unavailable.errorMessage?.contains("synthetic-peer-key-only") == false,
           "credential recovery redacts untrusted backend errors")
    backend.writeFailure = SecretStoreError.status(-34018)
    do { try recovery.save("another-synthetic-key-only") }
    catch { expect(SecretStoreError.safe(error) == .status(-34018), "failed save retains typed numeric status") }
    expect(recovery.token == nil && recovery.status == .unavailable,
           "failed key save cannot retain an apparently usable old token")
    expect(recovery.stored, "a save that failed before the old item was removed still reports a stored key")

    // #231: the add failed after the old item was removed. No key is stored
    // any more, so the app must not go on reporting one it merely remembers.
    let replaced = FixtureSecret()
    replaced.denied = false
    let halfSaved = PeerCredentialRecovery(store: CachedSecretStore(backend: replaced))
    halfSaved.reload()
    expect(halfSaved.status == .ready && replaced.reads == 1, "the old key is in use before the save")
    replaced.writeFailure = SecretStoreError.status(-61)
    replaced.writeFailsAfterRemoval = true
    do {
        try halfSaved.save("another-synthetic-key-only")
        expect(false, "an add that fails after the removal is reported")
    } catch { expect(SecretStoreError.safe(error) == .status(-61), "the failed add keeps its typed status") }
    expect(halfSaved.status == .missing && !halfSaved.stored && halfSaved.token == nil,
           "a save that removed the old item and added nothing reads as missing, not stored")
    expect(replaced.reads == 1, "finding that out asks for presence only, never the key's data")
    replaced.writeFailure = nil
    do { try halfSaved.save("another-synthetic-key-only") } catch { expect(false, "saving again afterwards works") }
    halfSaved.reload()
    expect(halfSaved.status == .ready && halfSaved.stored && halfSaved.token == "another-synthetic-key-only",
           "the retried save is ready")
}
