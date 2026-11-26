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
    func writeSecret(_ value: String) throws {
        if let writeFailure { throw writeFailure }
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
}
