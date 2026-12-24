import Foundation
import Security
import ClaudeVisualizerCore

// These same-module functions shadow the imported Security entrypoints for
// this fixture ONLY. Compile the unmodified production backend alongside this
// file: no live Keychain, passwords, permissions or SecurityAgent are touched.
private var calls = 0
private var promptAttempts = 0
private var writes = 0
private var updates = 0
private var reply: OSStatus = errSecSuccess
private var payload: CFTypeRef? = Data("synthetic-fixture-only".utf8) as CFData
private var queries: [[String: Any]] = []
private var interactionAllowed = true
private var interactionChanges: [Bool] = []
private var getInteractionStatus: OSStatus = errSecSuccess
private var disableInteractionStatus: OSStatus = errSecSuccess
private var holdRead = false
private let readEntered = DispatchSemaphore(value: 0)
private let releaseRead = DispatchSemaphore(value: 0)
private let writeEntered = DispatchSemaphore(value: 0)
private var writeSawInteractionAllowed = false

func SecKeychainGetUserInteractionAllowed(_ state: UnsafeMutablePointer<DarwinBoolean>) -> OSStatus {
    guard getInteractionStatus == errSecSuccess else { return getInteractionStatus }
    state.pointee = DarwinBoolean(interactionAllowed)
    return errSecSuccess
}
func SecKeychainSetUserInteractionAllowed(_ allowed: Bool) -> OSStatus {
    if !allowed && disableInteractionStatus != errSecSuccess { return disableInteractionStatus }
    interactionAllowed = allowed
    interactionChanges.append(allowed)
    return errSecSuccess
}

func SecItemCopyMatching(_ query: CFDictionary, _ output: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
    calls += 1
    let values = query as! [String: Any]
    queries.append(values)
    // Legacy login-keychain ACL prompts can ignore the per-query UI flag.
    guard !interactionAllowed,
          values[kSecUseAuthenticationUI as String] as? String == kSecUseAuthenticationUIFail as String else {
        promptAttempts += 1
        return errSecUserCanceled
    }
    if holdRead {
        readEntered.signal()
        _ = releaseRead.wait(timeout: .now() + 5)
    }
    if reply == errSecSuccess { output?.pointee = payload }
    return reply
}
// A save removes the old item, then adds the new one (#231); it never updates
// in place. The removal is therefore the first OS call a write makes.
func SecItemUpdate(_ query: CFDictionary, _ update: CFDictionary) -> OSStatus { writes += 1; updates += 1; return errSecAuthFailed }
func SecItemAdd(_ query: CFDictionary, _ output: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus { writes += 1; return errSecAuthFailed }
func SecItemDelete(_ query: CFDictionary) -> OSStatus {
    writes += 1
    writeSawInteractionAllowed = interactionAllowed
    writeEntered.signal()
    return errSecAuthFailed
}

private var assertions = 0
private func expect(_ value: @autoclosure () -> Bool, _ message: String) {
    assertions += 1
    guard value() else { fputs("FAIL: \(message)\n", stderr); exit(1) }
}

@main
struct KeychainStartupTests {
    static func main() throws {
        let item = LoginKeychainSecretItem(service: "fixture.service", account: "fixture.account", keyName: SecretStoreError.peerKeyName)
        let store = CachedSecretStore(backend: item)
        // A stored item is not permission to show a password prompt at launch.
        let exists = try? store.isStored()
        expect(promptAttempts == 0, "startup presence query must forbid authentication UI")
        expect(exists == true, "presence survives without requesting secret data")
        expect(queries.last?[kSecReturnData as String] == nil, "presence never requests the secret")

        // An unreadable item must not masquerade as absent or trigger migration.
        reply = errSecInteractionNotAllowed
        do {
            _ = try store.secret()
            expect(false, "approval-required reads must throw, not return nil")
        } catch {
            expect(error.localizedDescription.contains("Keychain"), "denial names the approval boundary")
            expect(error.localizedDescription.contains("Keychain Access"), "denial gives an actionable manual recovery step")
            expect(error.localizedDescription.contains("Retry saved key"), "peer denial supports explicit retry without app restart")
        }
        expect(promptAttempts == 0, "startup secret read must forbid authentication UI")
        expect(writes == 0, "a denied read must not overwrite, delete or recreate the password")
        expect(queries.last?[kSecReturnData as String] as? Bool == true, "the actual backend queried secret data")

        // After approval outside the automatic startup path, retry still works.
        reply = errSecSuccess
        let recovered = try store.secret()
        expect(recovered == "synthetic-fixture-only", "later approved read succeeds without replacing the password")
        let readsBeforeCache = calls
        _ = try store.secret()
        expect(calls == readsBeforeCache, "successful values retain once-per-process caching")

        let missing = LoginKeychainSecretItem(service: "fixture.missing", account: "fixture.account", keyName: "missing")
        reply = errSecItemNotFound
        let absent = try missing.itemExists()
        let absentValue = try missing.readSecret()
        expect(!absent && absentValue == nil, "genuinely missing items stay distinct from denied ones")
        expect(writes == 0 && promptAttempts == 0, "all automatic reads are non-mutating and non-interactive")
        expect(calls >= 5, "the fixture intercepted real production query construction")
        expect(interactionAllowed, "success, denial and absence restore the prior interactive state")
        expect(interactionChanges.count == calls * 2, "every query disables and restores interaction exactly once")

        interactionAllowed = false
        _ = try missing.itemExists()
        expect(!interactionAllowed, "an already non-interactive process stays non-interactive")
        interactionAllowed = true
        let beforeFailure = calls
        getInteractionStatus = errSecParam
        do { _ = try item.readSecret(); expect(false, "failed policy query must stop the read") } catch {}
        getInteractionStatus = errSecSuccess
        disableInteractionStatus = errSecParam
        do { _ = try item.readSecret(); expect(false, "failed UI suppression must stop the read") } catch {}
        disableInteractionStatus = errSecSuccess
        expect(calls == beforeFailure, "no OS secret read when non-interactive policy cannot be established")
        expect(interactionAllowed, "failed preflight leaves prior interaction policy intact")

        // The policy is process-wide: a different backend instance's explicit
        // write must not run until the read has restored the original setting.
        reply = errSecSuccess
        holdRead = true
        let readFinished = DispatchSemaphore(value: 0)
        let writeStarted = DispatchSemaphore(value: 0)
        let writeFinished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            _ = try? item.readSecret()
            readFinished.signal()
        }
        expect(readEntered.wait(timeout: .now() + 5) == .success, "background fixture read reached the OS boundary")
        DispatchQueue.global().async {
            writeStarted.signal()
            try? missing.writeSecret("synthetic-replacement")
            writeFinished.signal()
        }
        expect(writeStarted.wait(timeout: .now() + 5) == .success, "concurrent fixture write started")
        expect(writeEntered.wait(timeout: .now() + 0.1) == .timedOut, "other stores cannot write during the process-wide no-UI interval")
        releaseRead.signal()
        expect(readFinished.wait(timeout: .now() + 5) == .success, "read completes")
        expect(writeFinished.wait(timeout: .now() + 5) == .success, "write resumes after the read")
        expect(writeSawInteractionAllowed && interactionAllowed, "write sees the restored policy, not another operation's override")
        expect(writes == 1 && updates == 0, "a refused removal stops the save: no update in place, nothing added")
        print("PASS: \(assertions) production Keychain startup assertions; no real Keychain accessed")
    }
}
