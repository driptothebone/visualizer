import ClaudeVisualizerCore
import CryptoKit
import Darwin
import Foundation

// agent-cli lane — the named access-key store (AccessKeys.swift), the settings
// catalogue (SettingsCatalog.swift) and the command table
// (VisualizerCommands.swift).
//
// The key store is the one place a network listener asks "may this device
// in?", so these checks pin what an upgrade or a careless refactor could
// quietly weaken: the secret never reaches the disk, a revoked or expired key
// is refused BY NAME, an unreadable or redirected key file fails CLOSED, and an
// old shared token is imported once and never comes back after a revoke. The
// on-disk format is pinned with a hand-built file, so a key a phone already
// holds keeps working after the next release.
//
// The catalogue and command-table checks keep the CLI parser, `--help`, the
// app's control router and the docs reading ONE table: a setting id or a
// command spelling cannot exist in one place and be missing in another.

func runAgentCLIKeyTests() {
    testAgentKeySecretFormatAndUniqueness()
    testAgentKeyCanonicalAndLegacySpellings()
    testAgentKeyFileHoldsOnlySaltedHashes()
    testAgentKeyFileFormatIsPinned()
    testAgentKeyVerdicts()
    testAgentKeySharedLegacyTokenResolvesPerScope()
    testAgentKeyRevokedNameCanBeReused()
    testAgentKeyRenameAndRevokeRules()
    testAgentKeyNameValidation()
    testAgentKeyActiveLimitAndRevokedPruning()
    testAgentKeyLegacyImportHappensOncePerKind()
    testAgentKeyLegacyMigrationOutcomes()
    testAgentKeyMixedVersionPairingSurvivesTheUpdate()
    testAgentKeyLegacyMarkerSurvivesALostKeyFile()
    testAgentKeyOneWriterHoldsTheList()
    testAgentKeyLockedOutStoreTakesOverWhenTheOwnerQuits()
    testAgentKeyLegacyMarkersStayInStepBothWays()
    testAgentKeyPersistenceAndPermissions()
    testAgentKeyUnreadableFileIsSetAside()
    testAgentKeyInterruptedRecoveryNeverReimportsLegacy()
    testAgentKeyRecoveryMarkersSurviveEvidenceLoss()
    testAgentKeyTakeoverAfterInterruptedRecovery()
    testAgentKeyUnreadableFileThatCannotBeSetAsideIsLeftAlone()
    testAgentKeyRedirectedOrSharedFileFailsClosed()
    testAgentKeyObservers()
    testAgentKeyConcurrentVerifyWhileChanging()
    testAgentKeyLastUseCoalescing()
    testAgentKeyValidityOfAKnownIdentity()
    testAgentKeyExpiryParsing()
    testAgentSettingsCatalogueMatchesTheSpec()
    testAgentSettingsCatalogueParsing()
    testAgentCommandTableResolvesEverySpelling()
    testAgentCommandTableLegacyRouting()
    testAgentCommandTableFlagsAndSettings()
}

// MARK: - Helpers

private func akExpect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

private func akFail(_ message: String) -> Never {
    fputs("FAIL: \(message)\n", stderr)
    exit(1)
}

/// Whole seconds: the key file stores ISO-8601 dates to the second, so a
/// reloaded store compares equal to the one that wrote it only when the clock
/// carries no fraction.
private let akEpoch = Date(timeIntervalSince1970: 1_790_000_000)

/// A settable clock. Expiry, last-use coalescing and the unreadable-file stamp
/// are all judged against the store's `now`, so a test moves it by hand
/// instead of waiting. Locked: concurrent verifies read it from many threads.
private final class AKClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date = akEpoch) { current = start }

    func now() -> Date {
        lock.lock(); defer { lock.unlock() }
        return current
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        current = current.addingTimeInterval(seconds)
    }
}

/// A thread-safe tally for the concurrency and observer checks.
private final class AKCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    private var notes: [String] = []

    func add(_ note: String? = nil) {
        lock.lock(); defer { lock.unlock() }
        value += 1
        if let note, notes.count < 5 { notes.append(note) }
    }

    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    var firstNotes: String {
        lock.lock(); defer { lock.unlock() }
        return notes.joined(separator: "; ")
    }
}

/// One private temp folder per check, named so `RegressionTempSweep` knows
/// it, removed when the check ends.
private func akWithTempRoot(_ body: (URL) -> Void) {
    let root = AgentCLITemporaryEntries.folder("keys")
    do {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    } catch {
        akFail("could not create the key-store temp folder: \(error)")
    }
    defer { try? FileManager.default.removeItem(at: root) }
    body(root)
}

private func akStore(_ directory: URL, _ clock: AKClock) -> AccessKeyStore {
    AccessKeyStore(directory: directory, now: clock.now)
}

@discardableResult
private func akCreate(_ store: AccessKeyStore, _ name: String, _ scopes: [AccessKeyScope],
                      expiresAt: Date? = nil) -> AccessKeyCreated {
    do {
        return try store.create(name: name, scopes: scopes, expiresAt: expiresAt)
    } catch {
        akFail("creating the key \(name) should succeed, got \(error)")
    }
}

/// The AccessKeyError a call throws, or nil when it succeeds.
private func akError(_ body: () throws -> Void) -> AccessKeyError? {
    do {
        try body()
        return nil
    } catch let error as AccessKeyError {
        return error
    } catch {
        akFail("expected an AccessKeyError, got \(error)")
    }
}

private func akKeyFile(_ directory: URL) -> URL {
    directory.appendingPathComponent(AccessKeyStore.fileName)
}

private func akKeyFileData(_ directory: URL) -> Data {
    guard let data = FileManager.default.contents(atPath: akKeyFile(directory).path) else {
        akFail("the key file should exist in \(directory.lastPathComponent)")
    }
    return data
}

private func akDocument(_ directory: URL) -> [String: Any] {
    guard let object = (try? JSONSerialization.jsonObject(with: akKeyFileData(directory))) as? [String: Any] else {
        akFail("the key file should be a JSON object")
    }
    return object
}

private func akDiskRecord(_ directory: URL, name: String, revoked: Bool = false) -> [String: Any]? {
    let keys = akDocument(directory)["keys"] as? [[String: Any]] ?? []
    return keys.first { ($0["name"] as? String) == name && (($0["revokedAt"] != nil) == revoked) }
}

private func akMode(_ path: String) -> Int? {
    var info = stat()
    guard lstat(path, &info) == 0 else { return nil }
    return Int(info.st_mode & 0o777)
}

private func akInode(_ path: String) -> UInt64? {
    var info = stat()
    guard lstat(path, &info) == 0 else { return nil }
    return UInt64(info.st_ino)
}

private func akISO(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.string(from: date)
}

private func akDate(_ iso: String) -> Date {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    guard let date = formatter.date(from: iso) else { akFail("bad test date \(iso)") }
    return date
}

/// Polls instead of sleeping a fixed time, so a slow machine is not a flake.
private func akWait(upTo seconds: TimeInterval, until condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if condition() { return true }
        usleep(50_000)
    }
    return condition()
}

private func akMakePrivateDirectory(_ url: URL, mode: Int = 0o700) {
    do {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    } catch {
        akFail("could not create \(url.lastPathComponent): \(error)")
    }
    akExpect(chmod(url.path, mode_t(mode)) == 0, "chmod \(url.lastPathComponent)")
}

/// A secret with a 1 and a 0 in it, so the i/l → 1 and o → 0 readings can be
/// exercised. Generated secrets are random, so this one is hand-built — which
/// also makes the file-format check below independent of the generator.
private let akPinnedSecret = "vz-10k7mq-2x9tdr-4ha3wn-8ep5v1"
private let akPinnedCanonical = "vz10k7mq2x9tdr4ha3wn8ep5v1"
private let akSecondSecret = "vz-ab0cde-fgh1jk-mnpqrs-tvwxyz"
private let akSecondCanonical = "vzab0cdefgh1jkmnpqrstvwxyz"

/// One record exactly as the store writes it: HMAC-SHA256 keyed by the
/// per-key salt over "visualizer-access-key-v1|" + the canonical secret (or
/// the trimmed legacy token). Built by hand so a change to the construction —
/// which would lock every existing phone and Mac out — fails here.
private func akPinnedRecord(id: String, name: String, scopes: [String], origin: String, input: String,
                            salt: Data, createdAt: String = "2026-10-01T08:00:00Z",
                            expiresAt: String? = nil, revokedAt: String? = nil) -> [String: Any] {
    let mac = HMAC<SHA256>.authenticationCode(for: Data(("visualizer-access-key-v1|" + input).utf8),
                                              using: SymmetricKey(data: salt))
    var record: [String: Any] = [
        "id": id, "name": name, "scopes": scopes, "createdAt": createdAt, "origin": origin,
        "salt": salt.base64EncodedString(), "hash": Data(mac).base64EncodedString(),
    ]
    if let expiresAt { record["expiresAt"] = expiresAt }
    if let revokedAt { record["revokedAt"] = revokedAt }
    return record
}

private func akWriteKeyFile(_ directory: URL, _ document: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: document, options: [.sortedKeys]) else {
        akFail("could not encode a test key file")
    }
    akWriteRawKeyFile(directory, data)
}

private func akWriteRawKeyFile(_ directory: URL, _ data: Data, mode: Int = 0o600) {
    let path = akKeyFile(directory).path
    try? FileManager.default.removeItem(atPath: path)
    akExpect(FileManager.default.createFile(atPath: path, contents: data), "could not write a test key file")
    akExpect(chmod(path, mode_t(mode)) == 0, "chmod the test key file")
}

// MARK: - Secrets

private func testAgentKeySecretFormatAndUniqueness() {
    akExpect(AccessKeySecret.prefix == "vz", "the secret prefix is vz")
    akExpect(AccessKeySecret.alphabet.count == 32 && Set(AccessKeySecret.alphabet).count == 32,
             "the secret alphabet has 32 distinct symbols")
    akExpect(!AccessKeySecret.alphabet.contains { "ilou".contains($0) },
             "Crockford base32 leaves out i, l, o and u, which read as other symbols")
    akExpect(AccessKeySecret.randomBytes >= 32, "new access keys carry at least 256 random bits")

    let shape = try! NSRegularExpression(pattern: "^[A-Za-z0-9_-]{43}$")
    var seen = Set<String>()
    var used = Set<Character>()
    for _ in 0..<2_000 {
        guard let secret = AccessKeySecret.generate() else { akFail("the system random source should produce a key") }
        akExpect(shape.firstMatch(in: secret, range: NSRange(secret.startIndex..., in: secret)) != nil,
                 "a new secret is unpadded URL-safe base64")
        let base64 = secret.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") + "="
        akExpect(Data(base64Encoded: base64)?.count == 32, "the secret decodes to 32 random bytes")
        akExpect(AccessKeySecret.canonical(secret) == secret, "base64 keys retain case and every URL-safe character")
        akExpect(AccessKeySecret.canonical(" \(secret)\r\n") == secret, "pasted outer whitespace is trimmed")
        akExpect(seen.insert(secret).inserted, "2,000 fresh secrets are all different")
        used.formUnion(secret)
    }
    akExpect(used == Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"),
             "across 2,000 secrets every base64url symbol appears")
}

private func testAgentKeyCanonicalAndLegacySpellings() {
    // Typing a key on a phone is forgiving: case, spaces, dashes, underscores
    // and line endings are ignored, and i/l read as 1 and o as 0.
    let sameKey = [
        akPinnedSecret,
        "VZ-10K7MQ-2X9TDR-4HA3WN-8EP5V1",
        "vz10k7mq2x9tdr4ha3wn8ep5v1",
        "vz 10k7mq 2x9tdr 4ha3wn 8ep5v1",
        "vz_10k7mq_2x9tdr_4ha3wn_8ep5v1",
        "vz--10k7mq--2x9tdr-4ha3wn-8ep5v1",
        "  vz-10k7mq-2x9tdr-4ha3wn-8ep5v1\n",
        "\tvz-10k7mq-2x9tdr-4ha3wn-8ep5v1\r\n",
        "vz-10k7mq-2x9tdr-4ha3wn-8ep5v1\u{00A0}",
        "vz-IOk7mq-2x9tdr-4ha3wn-8ep5vL",
        "vz-lok7mq-2x9tdr-4ha3wn-8ep5vi",
        "Vz-1Ok7Mq-2X9tDr-4hA3wN-8eP5v1",
    ]
    for spelling in sameKey {
        akExpect(AccessKeySecret.canonical(spelling) == akPinnedCanonical,
                 "\(spelling.debugDescription) reads as the same key")
    }
    let notAKey = [
        "", "vz", "vz-", "   ",
        "vz-10k7mq-2x9tdr-4ha3wn-8ep5v",       // 23 symbols
        "vz-10k7mq-2x9tdr-4ha3wn-8ep5v1x",     // 25 symbols
        "vz-10k7mq-2x9tdr-4ha3wn-8ep5vu",      // u is not in the alphabet
        "vz-10k7mq-2x9tdr-4ha3wn-8ep5v!",
        "vz-10k7mq-2x9tdr-4ha3wn-8ep5vé",
        "vz:10k7mq:2x9tdr:4ha3wn:8ep5v1",      // colons are not separators
        "xz-10k7mq-2x9tdr-4ha3wn-8ep5v1",      // wrong prefix
        "10k7mq-2x9tdr-4ha3wn-8ep5v1",         // no prefix
        "10k7mq-2x9tdr-4ha3wn-8ep5v1-vz",
        "vz-10k7mq-2x9tdr-4ha3wn-8ep5v1-10k7mq",
    ]
    for spelling in notAKey {
        akExpect(AccessKeySecret.canonical(spelling) == nil, "\(spelling.debugDescription) is not shaped like a key")
    }
    // The 512-byte bound applies to what was presented, before the
    // separators are dropped: a listener never hashes more than that.
    let padding = AccessKeySecret.maximumPresentedBytes - akPinnedSecret.utf8.count
    akExpect(AccessKeySecret.canonical(akPinnedSecret + String(repeating: " ", count: padding)) == akPinnedCanonical,
             "a key padded to exactly 512 bytes is still read")
    akExpect(AccessKeySecret.canonical(akPinnedSecret + String(repeating: " ", count: padding + 1)) == nil,
             "anything over 512 bytes is refused before it is read")

    // Legacy tokens: the old listeners trimmed surrounding whitespace and
    // compared the rest EXACTLY, so case and inner spaces must survive.
    akExpect(AccessKeySecret.legacy("  old token\n") == "old token", "a legacy token is trimmed")
    akExpect(AccessKeySecret.legacy("\r\nMiXeD-Token\t") == "MiXeD-Token", "a legacy token keeps its case")
    akExpect(AccessKeySecret.legacy("") == nil && AccessKeySecret.legacy(" \n\t ") == nil,
             "an empty or blank legacy token is no token")
    akExpect(AccessKeySecret.legacy(String(repeating: "a", count: 512)) != nil, "a 512-byte legacy token is accepted")
    akExpect(AccessKeySecret.legacy("  " + String(repeating: "a", count: 512) + "\n") != nil,
             "surrounding whitespace does not count toward the legacy 512-byte limit")
    akExpect(AccessKeySecret.legacy(String(repeating: "a", count: 513)) == nil, "a legacy token over 512 bytes is refused")

    // Constant-time comparison still compares correctly, whatever the lengths.
    let a = Data([1, 2, 3]), b = Data([1, 2, 3]), c = Data([1, 2, 4]), d = Data([1, 2])
    akExpect(AccessKeySecret.constantTimeEqual(a, b), "equal bytes compare equal")
    akExpect(!AccessKeySecret.constantTimeEqual(a, c) && !AccessKeySecret.constantTimeEqual(a, d)
             && !AccessKeySecret.constantTimeEqual(d, a) && !AccessKeySecret.constantTimeEqual(Data(), a),
             "different bytes or lengths never compare equal")
    akExpect(AccessKeySecret.constantTimeEqual(Data(), Data()), "two empty values compare equal")
}

// MARK: - At rest

private func testAgentKeyFileHoldsOnlySaltedHashes() {
    akWithTempRoot { root in
        let directory = root.appendingPathComponent("live")
        let store = akStore(directory, AKClock())
        let made = [
            akCreate(store, "phone", [.dashboard]),
            akCreate(store, "laptop", [.peer]),
            akCreate(store, "agent", [.peer, .dashboard]),
        ]
        let legacyToken = "correct horse battery staple"
        akExpect((try? store.importLegacy(token: legacyToken, kind: .peer)) == true, "a legacy token imports")

        let data = akKeyFileData(directory)
        let text = String(decoding: data, as: UTF8.self)
        for key in made {
            guard let canonical = AccessKeySecret.canonical(key.secret) else { akFail("a created secret is canonical") }
            for form in [key.secret, key.secret.uppercased(), canonical, canonical.uppercased(), String(canonical.dropFirst(2))] {
                akExpect(!text.contains(form), "the key file never holds a secret in any spelling (\(key.summary.name))")
            }
            let base64 = Data(key.secret.utf8).base64EncodedString()
            akExpect(!text.contains(base64), "the key file does not hold the secret base64-encoded either")
        }
        akExpect(!text.contains(legacyToken) && !text.contains("horse"), "an imported legacy token is hashed, never stored")

        guard let records = akDocument(directory)["keys"] as? [[String: Any]], records.count == 4 else {
            akFail("the key file lists the four keys")
        }
        let allowedFields: Set<String> = ["id", "name", "scopes", "createdAt", "expiresAt", "revokedAt", "lastUsedAt",
                                          "lastClientKind", "lastListener", "origin", "salt", "hash"]
        var salts = Set<Data>()
        var hashes = Set<Data>()
        for record in records {
            akExpect(Set(record.keys).isSubset(of: allowedFields), "a stored key has no field beyond the documented ones: \(record.keys.sorted())")
            guard let salt = Data(base64Encoded: record["salt"] as? String ?? ""),
                  let hash = Data(base64Encoded: record["hash"] as? String ?? "") else {
                akFail("every stored key has a base64 salt and hash")
            }
            akExpect(salt.count == 16, "every key has its own 16-byte salt")
            akExpect(hash.count == 32, "every stored hash is a 32-byte HMAC-SHA256")
            salts.insert(salt)
            hashes.insert(hash)
            if let name = record["name"] as? String, let key = made.first(where: { $0.summary.name == name }),
               let canonical = AccessKeySecret.canonical(key.secret) {
                let expected = HMAC<SHA256>.authenticationCode(for: Data(("visualizer-access-key-v1|" + canonical).utf8),
                                                               using: SymmetricKey(data: salt))
                akExpect(Data(expected) == hash, "the stored hash is HMAC-SHA256(salt, domain tag + canonical secret) for \(name)")
            }
        }
        akExpect(salts.count == 4, "salts differ per key")
        akExpect(hashes.count == 4, "hashes differ per key")
        akExpect(Set(records.compactMap { $0["id"] as? String }).count == 4
                 && records.allSatisfy { ($0["id"] as? String)?.range(of: "^[0-9a-f]{16}$", options: .regularExpression) != nil },
                 "every key has its own random 16-hex-digit id")
    }
}

private func testAgentKeyFileFormatIsPinned() {
    // A key file written by this version — built here by hand — must keep
    // verifying: every phone and Mac that holds a key depends on it.
    akWithTempRoot { root in
        let directory = root.appendingPathComponent("live")
        akMakePrivateDirectory(directory)
        let saltA = Data((0..<16).map { UInt8($0) })
        let saltB = Data((16..<32).map { UInt8($0) })
        let saltC = Data((32..<48).map { UInt8($0) })
        akWriteKeyFile(directory, [
            "format": "visualizer-access-keys",
            "version": 1,
            "legacyImported": ["peer": true],
            "keys": [
                akPinnedRecord(id: "0011223344556677", name: "pinned-phone", scopes: ["dashboard"], origin: "generated",
                               input: akPinnedCanonical, salt: saltA),
                akPinnedRecord(id: "8899aabbccddeeff", name: AccessKeyStore.legacyPeerKeyName, scopes: ["peer"], origin: "legacy",
                               input: "old shared token", salt: saltB),
                akPinnedRecord(id: "0123456789abcdef", name: "pinned-agent", scopes: ["peer", "api-read"], origin: "generated",
                               input: akSecondCanonical, salt: saltC, expiresAt: "2027-01-01T05:00:00Z"),
                // Damaged records are dropped one by one; the file still loads.
                akPinnedRecord(id: "1111111111111111", name: "short-salt", scopes: ["dashboard"], origin: "generated",
                               input: akSecondCanonical, salt: Data(count: 8)),
                akPinnedRecord(id: "2222222222222222", name: "Bad Name", scopes: ["dashboard"], origin: "generated",
                               input: akSecondCanonical, salt: saltC),
                akPinnedRecord(id: "3333333333333333", name: "no-scope", scopes: [], origin: "generated",
                               input: akSecondCanonical, salt: saltC),
                // #192: a key that only opened the retired agent API has no
                // scope left and is dropped like "no-scope"; the record above
                // keeps its other scope and loads.
                akPinnedRecord(id: "4444444444444444", name: "api-only", scopes: ["api-read"], origin: "generated",
                               input: akSecondCanonical, salt: saltC),
            ],
        ])
        let clock = AKClock()
        let store = akStore(directory, clock)
        akExpect(store.recoveryNote == nil, "a well-formed key file loads without a recovery note")
        akExpect(store.list().map(\.name) == [AccessKeyStore.legacyPeerKeyName, "pinned-agent", "pinned-phone"],
                 "the three good records load (same creation time → by name); damaged ones are dropped: \(store.list().map(\.name))")
        akExpect(store.list().first { $0.name == "pinned-agent" }?.expiresAt == akDate("2027-01-01T05:00:00Z"),
                 "the stored expiry is read back")
        akExpect(store.list().first { $0.name == "pinned-phone" }?.createdAt == akDate("2026-10-01T08:00:00Z"),
                 "the stored creation time is read back")
        akExpect(store.list().first { $0.name == AccessKeyStore.legacyPeerKeyName }?.origin == .legacy,
                 "the stored origin is read back")
        akExpect(store.isLegacyImported(.peer) && !store.isLegacyImported(.dashboard), "the legacy markers are read back")

        for spelling in [akPinnedSecret, "VZ 10K7MQ 2X9TDR 4HA3WN 8EP5V1", "vz-IOk7mq-2x9tdr-4ha3wn-8ep5vL\r\n"] {
            akExpect(store.verify(spelling, scope: .dashboard).identity == AccessKeyIdentity(id: "0011223344556677", name: "pinned-phone"),
                     "a hand-built generated record verifies as \(spelling.debugDescription)")
        }
        akExpect(store.verify(akSecondSecret, scope: .peer).keyName == "pinned-agent", "the second pinned key verifies")
        akExpect(store.list().first { $0.name == "pinned-agent" }?.scopes == [.peer],
                 "the retired api-read scope is dropped when the list is read (#192)")
        akExpect(store.verify("old shared token", scope: .peer).keyName == AccessKeyStore.legacyPeerKeyName,
                 "a hand-built legacy record verifies")
        akExpect(store.verify("  old shared token\n", scope: .peer).identity != nil, "a legacy token is trimmed like the old listener did")
        akExpect(store.verify("OLD SHARED TOKEN", scope: .peer) == .refused(.wrong, name: nil),
                 "a legacy token is compared exactly: case matters")
        akExpect(store.verify("old  shared token", scope: .peer) == .refused(.wrong, name: nil),
                 "a legacy token is compared exactly: inner spaces matter")
        akExpect(store.verify("old shared token", scope: .peer, allowLegacy: false) == .refused(.wrong, name: nil),
                 "allowLegacy: false ignores imported legacy tokens (the dashboard's Authorization-header path)")
        akExpect(store.verify(akPinnedSecret, scope: .dashboard, allowLegacy: false).identity != nil,
                 "allowLegacy: false still accepts generated keys")

        // The next write keeps the good records and drops the damaged ones.
        akCreate(store, "fresh", [.peer])
        let names = (akDocument(directory)["keys"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }.sorted()
        akExpect(names == ["fresh", AccessKeyStore.legacyPeerKeyName, "pinned-agent", "pinned-phone"],
                 "a write keeps the good records: \(names)")
        akExpect(akDocument(directory)["format"] as? String == AccessKeyStore.format
                 && akDocument(directory)["version"] as? Int == 1, "the store writes format visualizer-access-keys, version 1")
    }
}

// MARK: - Verdicts

private func testAgentKeyVerdicts() {
    // The access log stores these labels, so they are part of the contract.
    akExpect(AccessKeyOutcome.allCases.map(\.rawValue) == ["same_mac", "keyless", "key", "session", "missing", "wrong", "expired", "revoked", "wrong_scope"],
             "access-log outcome labels are pinned")
    akExpect(AccessKeyOutcome.allCases.filter(\.isGranted) == [.sameMac, .keyless, .key, .session],
             "same-Mac, keyless Tailscale, a key and a sign-in session grant access")
    akExpect(AccessKeyScope.allCases.map(\.rawValue) == ["dashboard", "peer"], "scope wire names are pinned (api-read retired, #192)")
    akExpect(AccessKeyScope.dashboard < .peer, "scopes sort in listener order")
    for (spelling, scope) in [("dashboard", AccessKeyScope.dashboard), ("web", .dashboard), ("Web-Dashboard", .dashboard),
                              ("peer", .peer), ("other-mac", .peer), ("othermac", .peer), ("mac", .peer)] {
        akExpect(AccessKeyScope.parse(spelling) == scope, "\(spelling) names the \(scope.rawValue) scope")
    }
    for spelling in ["", "admin", "settings", "all", "api-write", "api-read", "API", "agent-api"] {
        akExpect(AccessKeyScope.parse(spelling) == nil, "\(spelling.debugDescription) is not a scope; no scope grants admin power")
    }

    akWithTempRoot { root in
        let clock = AKClock()
        let store = akStore(root.appendingPathComponent("live"), clock)
        let phone = akCreate(store, "phone", [.dashboard, .dashboard])
        akExpect(phone.summary.scopes == [.dashboard], "repeated scopes are stored once")
        akExpect(phone.summary.origin == .generated && phone.summary.createdAt == akEpoch && phone.summary.expiresAt == nil
                 && phone.summary.lastUsedAt == nil && phone.summary.revokedAt == nil, "a new key's summary is fresh")
        akExpect(phone.summary.state(at: clock.now()) == .active, "a new key is active")
        akExpect(akCreate(store, "multi", [.peer, .dashboard, .peer]).summary.scopes == [.dashboard, .peer],
                 "scopes are de-duplicated and listed in listener order")

        // missing
        for blank in [nil, "", "   ", "\n\t", "\r\n"] as [String?] {
            akExpect(store.verify(blank, scope: .dashboard) == .refused(.missing, name: nil),
                     "\(String(describing: blank).debugDescription) is a missing credential, not a wrong one")
        }
        // wrong
        guard let stranger = AccessKeySecret.generate() else { akFail("random source") }
        akExpect(store.verify(stranger, scope: .dashboard) == .refused(.wrong, name: nil), "an unknown key is wrong, with no name")
        akExpect(store.verify("not a key at all", scope: .dashboard) == .refused(.wrong, name: nil), "free text is wrong")
        akExpect(store.verify(String(repeating: "a", count: 513), scope: .dashboard) == .refused(.wrong, name: nil),
                 "an oversized credential is refused as wrong without being hashed")
        akExpect(store.verify(phone.secret + "x", scope: .dashboard) == .refused(.wrong, name: nil), "one extra symbol is wrong")
        akExpect(store.verify(String(phone.secret.dropLast()), scope: .dashboard) == .refused(.wrong, name: nil),
                 "one missing symbol is wrong")
        // granted
        let verdict = store.verify(phone.secret, scope: .dashboard)
        guard case .granted(let identity) = verdict else { akFail("the right key for the right listener is granted") }
        akExpect(identity.name == "phone" && identity.id.count == 16, "a grant names the key and carries its id")
        akExpect(verdict.outcome == .key && verdict.keyName == "phone" && verdict.identity == identity,
                 "a grant's outcome is 'key'")
        akExpect(store.verify(" \(phone.secret)\r\n", scope: .dashboard) == verdict,
                 "a copied key accepts surrounding whitespace")
        akExpect(store.verify(phone.secret.uppercased(), scope: .dashboard).identity == nil,
                 "base64 secrets are case-sensitive")
        // wrong_scope
        akExpect(store.verify(phone.secret, scope: .peer) == .refused(.wrongScope, name: "phone"),
                 "a real key for another listener is wrong_scope, and the log can name it")
        // expired: judged at the instant of expiry, not a second later
        let laptop = akCreate(store, "laptop", [.peer], expiresAt: akEpoch.addingTimeInterval(3_600))
        akExpect(store.verify(laptop.secret, scope: .peer).identity != nil, "a key before its expiry is granted")
        akExpect(store.hasValidKey(for: .peer) && store.validKeyCount(for: .peer) == 2, "two keys carry the peer scope")
        clock.advance(3_599)
        akExpect(store.verify(laptop.secret, scope: .peer).identity != nil, "a key one second before its expiry is granted")
        clock.advance(1)
        akExpect(store.verify(laptop.secret, scope: .peer) == .refused(.expired, name: "laptop"),
                 "a key at its expiry instant is expired, by name")
        akExpect(store.verify(laptop.secret, scope: .dashboard) == .refused(.expired, name: "laptop"),
                 "expiry is reported before scope: it says more")
        akExpect(store.validKeyCount(for: .peer) == 1, "an expired key no longer counts")
        akExpect(store.list().first { $0.name == "laptop" }?.state(at: clock.now()) == .expired, "the listing says expired")
        // revoked
        do { try store.revoke(name: "multi") } catch { akFail("revoke multi: \(error)") }
        akExpect(!store.hasValidKey(for: .peer) && store.validKeyCount(for: .peer) == 0,
                 "with the multi key revoked and the laptop key expired, no peer key is valid")
        akExpect(store.hasValidKey(for: .dashboard), "the phone key is still valid")
        do {
            let summary = try store.revoke(name: "phone")
            akExpect(summary.revokedAt == clock.now() && summary.state(at: clock.now()) == .revoked, "revoke returns the revoked summary")
        } catch {
            akFail("revoke phone: \(error)")
        }
        akExpect(store.verify(phone.secret, scope: .dashboard) == .refused(.revoked, name: "phone"),
                 "a revoked key is refused as revoked and keeps its name for the log")
        akExpect(!store.hasValidKey(for: .dashboard), "no dashboard key is valid after the revoke")
        akExpect(!store.list().contains { $0.name == "phone" }, "a revoked key leaves the default listing")
        akExpect(store.list(includeRevoked: true).first { $0.name == "phone" }?.state(at: clock.now()) == .revoked,
                 "a revoked key stays in the full listing")

        // creation refusals
        akExpect(akError { _ = try store.create(name: "none", scopes: [], expiresAt: nil) } == .noScopes, "a key needs a scope")
        akExpect(akError { _ = try store.create(name: "past", scopes: [.peer], expiresAt: clock.now().addingTimeInterval(-1)) } == .expiryInPast,
                 "an expiry in the past is refused")
        akExpect(akError { _ = try store.create(name: "now", scopes: [.peer], expiresAt: clock.now()) } == .expiryInPast,
                 "an expiry of exactly now is refused (it would be born expired)")
        akExpect(!store.list(includeRevoked: true).contains { ["none", "past", "now"].contains($0.name) }, "refused keys were not stored")
    }

    // Each store error maps onto the CLI's exit-code contract in one place.
    let mapping: [(AccessKeyError, String, VisualizerExit)] = [
        (.invalidName("X"), "invalid_name", .usage), (.noScopes, "scope_required", .usage), (.expiryInPast, "expiry_in_past", .usage),
        (.nameTaken("x"), "name_taken", .refused), (.tooManyKeys, "too_many_keys", .refused),
        (.notFound("x"), "key_not_found", .notFound),
        (.randomUnavailable, "random_unavailable", .failed), (.storeUnavailable, "key_store_unavailable", .failed),
    ]
    for (error, code, exit) in mapping {
        let failure = ControlFailure.from(error)
        akExpect(error.code == code && failure.code == code && failure.exit == exit && failure.message == error.message,
                 "\(error) maps to \(code) with exit \(exit.rawValue)")
        akExpect(!error.message.isEmpty && !error.message.contains("vz-"), "\(code) has a plain message and never a secret")
    }
}

private func testAgentKeySharedLegacyTokenResolvesPerScope() {
    // 1.3.26 let the owner use the SAME string as the dashboard token and the
    // Other Mac token. Both import; each listener must resolve its own key.
    akWithTempRoot { root in
        let store = akStore(root.appendingPathComponent("live"), AKClock())
        let token = "one-string-for-both"
        akExpect((try? store.importLegacy(token: token, kind: .peer)) == true, "the peer token imports")
        akExpect((try? store.importLegacy(token: token, kind: .dashboard)) == true, "the same string imports for the dashboard")
        akExpect(store.verify(token, scope: .peer).keyName == AccessKeyStore.legacyPeerKeyName
                 && store.verify(token, scope: .peer).identity != nil, "the Other Mac listener resolves legacy-shared-token")
        akExpect(store.verify(token, scope: .dashboard).keyName == AccessKeyStore.legacyDashboardKeyName
                 && store.verify(token, scope: .dashboard).identity != nil, "the dashboard resolves legacy-dashboard-token")
        akExpect(store.verify(token, scope: .dashboard, allowLegacy: false) == .refused(.wrong, name: nil),
                 "the dashboard's Authorization-header path ignores both legacy keys")

        do { try store.revoke(name: AccessKeyStore.legacyPeerKeyName) } catch { akFail("revoke the peer legacy key: \(error)") }
        akExpect(store.verify(token, scope: .peer) == .refused(.revoked, name: AccessKeyStore.legacyPeerKeyName),
                 "after revoking the peer copy, the Other Mac hears 'revoked' about ITS key, not 'wrong scope' about the dashboard's")
        akExpect(store.verify(token, scope: .dashboard).keyName == AccessKeyStore.legacyDashboardKeyName
                 && store.verify(token, scope: .dashboard).identity != nil, "revoking one copy leaves the other working")
        do { try store.revoke(name: AccessKeyStore.legacyDashboardKeyName) } catch { akFail("revoke the dashboard legacy key: \(error)") }
        akExpect(store.verify(token, scope: .dashboard) == .refused(.revoked, name: AccessKeyStore.legacyDashboardKeyName),
                 "after revoking both, the dashboard hears 'revoked' about its own key")
    }
}

private func testAgentKeyRevokedNameCanBeReused() {
    akWithTempRoot { root in
        let clock = AKClock()
        let store = akStore(root.appendingPathComponent("live"), clock)
        let first = akCreate(store, "phone", [.dashboard])
        clock.advance(10)
        do { try store.revoke(name: "phone") } catch { akFail("revoke: \(error)") }
        clock.advance(10)
        let second = akCreate(store, "phone", [.dashboard])
        akExpect(first.secret != second.secret, "the new key has a new secret")
        akExpect(store.verify(first.secret, scope: .dashboard) == .refused(.revoked, name: "phone"),
                 "the old secret stays revoked after its name is reused")
        akExpect(store.verify(second.secret, scope: .dashboard).keyName == "phone"
                 && store.verify(second.secret, scope: .dashboard).identity != nil, "the new key with the old name works")
        akExpect(store.verify(first.secret, scope: .dashboard).identity == nil, "the old secret never reaches the new key")
        let all = store.list(includeRevoked: true).filter { $0.name == "phone" }
        akExpect(all.count == 2 && all.filter { $0.revokedAt != nil }.count == 1, "both keys named phone are listed; one revoked")
        do { try store.revoke(name: "phone") } catch { akFail("revoke the second phone: \(error)") }
        akExpect(store.verify(second.secret, scope: .dashboard) == .refused(.revoked, name: "phone"),
                 "revoking by name revokes the active key")
        akExpect(akError { try store.revoke(name: "phone") } == .notFound("phone"), "with both revoked, there is no phone key to revoke")

        // `keys revoke` is safe to repeat (an agent that timed out asks
        // again): a name whose keys are all revoked answers "already
        // revoked" with its newest key, and changes nothing.
        let fileURL = akKeyFile(root.appendingPathComponent("live"))
        let bytesBefore = try? Data(contentsOf: fileURL)
        let notified = AKCounter()
        let token = store.addObserver { notified.add() }
        clock.advance(10)
        do {
            let again = try store.revokeIfNeeded(name: "phone")
            akExpect(!again.changed, "revoking an already revoked name reports no change")
            guard case .alreadyRevoked(let summary) = again else { akFail("already revoked") }
            akExpect(summary.name == "phone" && summary.revokedAt != nil, "it names the revoked key")
            akExpect(summary.revokedAt == store.list(includeRevoked: true).filter { $0.name == "phone" }
                        .compactMap(\.revokedAt).max(), "the newest revoked key of that name")
            akExpect(KeyChangeResult(again).json["changed"] as? Bool == false
                     && KeyChangeResult(again).json["note"] as? String == "already revoked",
                     "the answer says changed false, already revoked")
        } catch {
            akFail("revoking an already revoked key again is not an error: \(error)")
        }
        akExpect(notified.count == 0, "nothing changed, so nobody is notified")
        akExpect((try? Data(contentsOf: fileURL)) == bytesBefore, "and the key file is not rewritten")
        store.removeObserver(token)
        akExpect(akError { _ = try store.revokeIfNeeded(name: "never-existed") } == .notFound("never-existed"),
                 "a name no key ever had is still not found")
        akCreate(store, "phone", [.dashboard])
        do {
            let fresh = try store.revokeIfNeeded(name: "phone")
            akExpect(fresh.changed && fresh.summary.revokedAt != nil, "an active key is revoked and reports the change")
            akExpect(KeyChangeResult(fresh).json["changed"] as? Bool == true && KeyChangeResult(fresh).json["note"] is NSNull,
                     "the answer says changed true")
        } catch {
            akFail("revokeIfNeeded of an active key: \(error)")
        }
    }
}

private func testAgentKeyRenameAndRevokeRules() {
    akWithTempRoot { root in
        let clock = AKClock()
        let store = akStore(root.appendingPathComponent("live"), clock)
        let phone = akCreate(store, "phone", [.dashboard])
        akCreate(store, "tablet", [.dashboard])
        guard let before = store.verify(phone.secret, scope: .dashboard).identity else { akFail("phone verifies") }

        akExpect(akError { try store.rename(from: "phone", to: "tablet") } == .nameTaken("tablet"),
                 "renaming onto another active key's name is refused")
        akExpect(akError { try store.rename(from: "phone", to: "Bad Name") } == .invalidName("Bad Name"),
                 "renaming to an invalid name is refused")
        akExpect(akError { try store.rename(from: "ghost", to: "spirit") } == .notFound("ghost"), "renaming a missing key is refused")
        akExpect(store.list().map(\.name).sorted() == ["phone", "tablet"], "refused renames change nothing")

        do {
            let renamed = try store.rename(from: "phone", to: "phone-2")
            akExpect(renamed.name == "phone-2" && renamed.createdAt == phone.summary.createdAt, "rename returns the renamed summary")
        } catch {
            akFail("rename phone: \(error)")
        }
        akExpect(store.verify(phone.secret, scope: .dashboard).keyName == "phone-2", "the same secret now answers to the new name")
        akExpect(store.verify(phone.secret, scope: .dashboard).identity?.id == before.id, "a rename keeps the key's id")
        akExpect(store.validity(of: before, scope: .dashboard).identity?.name == "phone-2",
                 "a sign-in session bound to the key survives the rename and reads the new name")
        do { try store.rename(from: "phone-2", to: "phone-2") } catch { akFail("renaming to the same name is harmless: \(error)") }

        // A name held only by a revoked key is free again.
        do { try store.revoke(name: "tablet") } catch { akFail("revoke tablet: \(error)") }
        do { try store.rename(from: "phone-2", to: "tablet") } catch { akFail("a revoked key's name can be taken: \(error)") }
        akExpect(store.verify(phone.secret, scope: .dashboard).keyName == "tablet", "the phone key is now called tablet")
        // Only an active (unrevoked) key can be renamed or revoked.
        akExpect(store.list(includeRevoked: true).filter { $0.name == "tablet" }.count == 2, "the revoked tablet keeps its name")
        do { try store.revoke(name: "tablet") } catch { akFail("revoke the renamed key: \(error)") }
        akExpect(akError { try store.rename(from: "tablet", to: "other") } == .notFound("tablet"), "a revoked key cannot be renamed")
        akExpect(akError { try store.revoke(name: "tablet") } == .notFound("tablet"), "a key cannot be revoked twice")
        akExpect(akError { try store.revoke(name: "never-existed") } == .notFound("never-existed"), "revoking a missing key is refused")

        // An expired key is not revoked: it still holds its name until revoked.
        akCreate(store, "short", [.peer], expiresAt: clock.now().addingTimeInterval(60))
        clock.advance(120)
        akExpect(akError { _ = try store.create(name: "short", scopes: [.peer], expiresAt: nil) } == .nameTaken("short"),
                 "an expired key still holds its name")
        akExpect(AccessKeyError.nameTaken("short").message.contains("revoke"), "the refusal says how to free the name")
        do { try store.revoke(name: "short") } catch { akFail("an expired key can be revoked: \(error)") }
        akCreate(store, "short", [.peer])
    }
}

private func testAgentKeyNameValidation() {
    let valid = ["a", "0", "phone", "my-phone", "my_phone", "my.phone", "1phone", "phone-", "a..b", "x9",
                 String(repeating: "a", count: 40), AccessKeyStore.legacyPeerKeyName, AccessKeyStore.legacyDashboardKeyName]
    for name in valid {
        akExpect(AccessKeyStore.isValidName(name), "\(name.debugDescription) is a valid key name")
    }
    let invalid = ["", String(repeating: "a", count: 41), "Phone", "PHONE", "-phone", "_phone", ".phone", "my phone",
                   "phoné", "e\u{301}", "émile", "名前", "phone/x", "../x", "phone\n", "phone\u{0}", "ph+one", "a\u{200B}",
                   "ph:one", "ph\"one", "ph\\one", "\u{FF41}"]
    for name in invalid {
        akExpect(!AccessKeyStore.isValidName(name), "\(name.debugDescription) is not a valid key name")
    }
    akExpect(AccessKeyError.invalidName("X").message.contains("1–40"), "the invalid-name message states the rule")
    akExpect(AccessKeyError.invalidName("X").message.contains("a–z"), "the invalid-name message says plain ASCII letters")

    akWithTempRoot { root in
        let store = akStore(root.appendingPathComponent("live"), AKClock())
        for name in ["Phone", "", "phoné", String(repeating: "b", count: 41)] {
            akExpect(akError { _ = try store.create(name: name, scopes: [.dashboard], expiresAt: nil) } == .invalidName(name),
                     "creating \(name.debugDescription) is refused")
        }
        akExpect(store.list(includeRevoked: true).isEmpty, "no refused name was stored")
    }

    // A secret can never become a name: a name is stored in plain text,
    // listed, shown in Settings and written to the access log on every
    // request. Every spelling `AccessKeySecret.canonical` accepts is refused.
    guard let secret = AccessKeySecret.generate() else { akFail("a secret for the name check") }
    let body = String(akPinnedSecret.dropFirst(3))
    let keyShaped = [secret, "vz" + body.replacingOccurrences(of: "-", with: ""),
                     "vz_" + body.replacingOccurrences(of: "-", with: "_"),
                     "vz-abcdef-ghjkmn-pqrstv-wxyz01", "vz-1i0oab-cdefgh-jkmnpq-rstvwx"]
    for name in keyShaped {
        akExpect(AccessKeySecret.canonical(name) != nil, "\(name.prefix(6))… is shaped like a key")
        akExpect(!AccessKeyStore.isValidName(name), "a key-shaped word is not a valid key name (\(name.prefix(6))…)")
        let message = AccessKeyError.invalidName(name).message
        akExpect(!message.contains(name) && !message.contains(String(name.dropFirst(3).prefix(10))),
                 "the refusal never repeats a key-shaped name: \(message)")
        akExpect(message.contains("cannot be an access key"), "and says why: \(message)")
    }
    for name in ["vz-phone", "vz", "vz-abcdef", "vz-abcdefghjkmnpqrstvwxyz0", "phone-vz-1"] {
        akExpect(AccessKeySecret.canonical(name) == nil, "\(name) is not an access key")
        akExpect(AccessKeyStore.isValidName(name), "\(name) is not key-shaped and stays a valid name")
    }

    // R4 (wave 4): nor a provider key or token. A name with a long run of
    // letters and digits mixing both is refused (24 or more, longer than the
    // CLI's 16 for a typed word), so ordinary device names stay valid.
    // The provider prefix is assembled here so no file spells a key shape.
    let prefix = "s" + "k-"
    let hex = "9b2e4f6a8c0d1e3f" + "5a7b9c0d2e4f6a8b"
    let providerShaped = [prefix + hex, prefix + "0f3a9c1e5b7d2a4c" + "6e8f0a1b3c5d7e9f", prefix + "or-v1-" + hex,
                          "vzabcdefghjkmnpqrstvwxyz0", "token-a1b2c3d4e5f6a7b8c9d0e1f2",
                          String(repeating: "a1", count: 12)]
    for name in providerShaped {
        akExpect(AccessKeySecret.canonical(name) == nil || name.hasPrefix("vz"), "\(name.prefix(6))… is not an access key")
        akExpect(!AccessKeyStore.isValidName(name), "a name shaped like a provider key or token is refused (\(name.prefix(6))…)")
        akExpect(AccessKeyStore.nameLooksLikeSecret(name), "and reads as secret-shaped (\(name.prefix(6))…)")
        let message = AccessKeyError.invalidName(name).message
        akExpect(!message.contains(name) && !message.contains(String(name.dropFirst(3).prefix(10))),
                 "the refusal never repeats it: \(message)")
        akExpect(message.contains("cannot look like a key or token"), "and says why: \(message)")
    }
    for name in ["iphone15promax2024", "kitchen-pi", "mac-b", "laptop-2026", "pixel8pro-2025-work", "studio",
                 "ipad-air-13-m2-2024", "a1b2c3d4e5f6a7b8c9d0e1f", "phone.2026-10-03", "lab-node_lab_node_7"] {
        akExpect(AccessKeyStore.isValidName(name) && !AccessKeyStore.nameLooksLikeSecret(name),
                 "\(name) is an ordinary name and stays valid")
    }
    akWithTempRoot { root in
        let store = akStore(root.appendingPathComponent("live"), AKClock())
        let phone = akCreate(store, "phone", [.dashboard])
        for name in keyShaped {
            akExpect(akError { _ = try store.create(name: name, scopes: [.dashboard], expiresAt: nil) } == .invalidName(name),
                     "creating a key named like a key is refused")
            akExpect(akError { try store.rename(from: "phone", to: name) } == .invalidName(name),
                     "renaming a key to a key-shaped name is refused")
        }
        akExpect(akError { try store.rename(from: "phone", to: phone.secret) } == .invalidName(phone.secret),
                 "a key cannot be renamed to its own secret")
        akExpect(store.list(includeRevoked: true).map(\.name) == ["phone"], "nothing key-shaped was stored")
        let file = (try? sourceText(contentsOf: akKeyFile(root.appendingPathComponent("live")), encoding: .utf8)) ?? ""
        akExpect(!file.contains(phone.secret) && !keyShaped.contains(where: { file.contains($0) }),
                 "and the key file holds no secret")
        // The access log drops a key name it would not accept from the store.
        let logURL = root.appendingPathComponent("access-log/events.json")
        let log = ServerAccessLog(url: logURL)
        log.record(listener: "dashboard", client: "192.168.1.4", route: "page", status: 403, key: phone.secret, auth: .wrong)
        log.record(listener: "dashboard", client: "192.168.1.4", route: "page", status: 200, key: "phone", auth: .key)
        let events = log.recent()
        akExpect(events.count == 2 && events.contains(where: { $0.key == nil && $0.auth == "wrong" })
                 && events.contains(where: { $0.key == "phone" }),
                 "a secret passed as a key name never reaches the access log (got \(events.map { $0.key ?? "-" }))")
        log.clear()
    }
}

private func testAgentKeyActiveLimitAndRevokedPruning() {
    akWithTempRoot { root in
        let clock = AKClock()
        let store = akStore(root.appendingPathComponent("limit"), clock)
        for index in 0..<AccessKeyStore.maximumActiveKeys {
            akCreate(store, "k\(index)", [.peer])
        }
        akExpect(store.validKeyCount(for: .peer) == 32, "32 keys can be active")
        akExpect(akError { _ = try store.create(name: "one-more", scopes: [.peer], expiresAt: nil) } == .tooManyKeys,
                 "the 33rd key is refused")
        akExpect(AccessKeyError.tooManyKeys.message.contains("\(AccessKeyStore.maximumActiveKeys)"), "the message names the limit")
        do { try store.revoke(name: "k0") } catch { akFail("revoke k0: \(error)") }
        akCreate(store, "one-more", [.peer])
        akExpect(store.validKeyCount(for: .peer) == 32, "revoking one frees a slot")
    }

    akWithTempRoot { root in
        let clock = AKClock()
        let directory = root.appendingPathComponent("prune")
        let store = akStore(directory, clock)
        let keeper = akCreate(store, "keeper", [.dashboard])
        var gone: [(AccessKeyCreated, AccessKeyIdentity)] = []
        for index in 0..<70 {
            clock.advance(1)
            let made = akCreate(store, "gone-\(index)", [.dashboard])
            guard let identity = store.verify(made.secret, scope: .dashboard).identity else { akFail("gone-\(index) verifies") }
            clock.advance(1)
            do { try store.revoke(name: "gone-\(index)") } catch { akFail("revoke gone-\(index): \(error)") }
            gone.append((made, identity))
        }
        let revoked = store.list(includeRevoked: true).filter { $0.revokedAt != nil }
        akExpect(revoked.count == AccessKeyStore.maximumRevokedKeys, "at most 64 revoked keys are kept: \(revoked.count)")
        akExpect(Set(revoked.map(\.name)) == Set((6..<70).map { "gone-\($0)" }), "the oldest revoked keys are the ones forgotten")
        akExpect(store.list().map(\.name) == ["keeper"], "pruning never touches an active key")
        akExpect(store.verify(keeper.secret, scope: .dashboard).identity != nil, "the active key still works")
        akExpect(store.verify(gone[0].0.secret, scope: .dashboard) == .refused(.wrong, name: nil),
                 "a forgotten revoked key is simply wrong: its hash is gone")
        akExpect(store.validity(of: gone[0].1, scope: .dashboard) == .refused(.revoked, name: "gone-0"),
                 "a session of a forgotten key is still refused as revoked, by the name it carried")
        akExpect(store.verify(gone[6].0.secret, scope: .dashboard) == .refused(.revoked, name: "gone-6"),
                 "the oldest kept revoked key is still named in the log")
        akExpect(store.verify(gone[69].0.secret, scope: .dashboard) == .refused(.revoked, name: "gone-69"),
                 "the newest revoked key is named in the log")
        // One writer: the next launch opens the list once this one lets go.
        store.close()
        let reloaded = akStore(directory, clock)
        akExpect(reloaded.list(includeRevoked: true).filter { $0.revokedAt != nil }.count == 64
                 && reloaded.list().map(\.name) == ["keeper"], "the pruned list is what reaches the disk")
    }
}

// MARK: - Legacy import

private func testAgentKeyLegacyImportHappensOncePerKind() {
    akWithTempRoot { root in
        let directory = root.appendingPathComponent("live")
        let store = akStore(directory, AKClock())
        akExpect(!store.isLegacyImported(.peer) && !store.isLegacyImported(.dashboard), "a new store has imported nothing")

        akExpect((try? store.importLegacy(token: "  old-peer-token \n", kind: .peer)) == true, "the first peer import adds a key")
        let legacy = store.list().first { $0.name == AccessKeyStore.legacyPeerKeyName }
        akExpect(legacy?.origin == .legacy && legacy?.scopes == [.peer] && legacy?.expiresAt == nil,
                 "the imported key is legacy-shared-token, peer scope, no expiry")
        akExpect(store.isLegacyImported(.peer) && !store.isLegacyImported(.dashboard), "only the peer kind is marked")
        akExpect(store.verify("old-peer-token", scope: .peer).keyName == AccessKeyStore.legacyPeerKeyName, "the old token works")

        akExpect((try? store.importLegacy(token: "a-different-token", kind: .peer)) == false, "a second peer import is refused")
        akExpect((try? store.importLegacy(token: "old-peer-token", kind: .peer)) == false, "the same token is not imported twice")
        akExpect(store.list().filter { $0.origin == .legacy }.count == 1, "still one legacy key")
        akExpect(store.verify("a-different-token", scope: .peer) == .refused(.wrong, name: nil), "the refused token does not work")

        do { try store.revoke(name: AccessKeyStore.legacyPeerKeyName) } catch { akFail("revoke legacy: \(error)") }
        akExpect((try? store.importLegacy(token: "old-peer-token", kind: .peer)) == false,
                 "a revoked legacy key is never re-imported, even from the same token")
        akExpect(store.verify("old-peer-token", scope: .peer) == .refused(.revoked, name: AccessKeyStore.legacyPeerKeyName),
                 "the old token stays revoked")

        // Rename does not reopen the import either.
        akExpect((try? store.importLegacy(token: "old-dash-token", kind: .dashboard)) == true, "the dashboard token imports")
        do { try store.rename(from: AccessKeyStore.legacyDashboardKeyName, to: "old-phone") } catch { akFail("rename: \(error)") }
        akExpect((try? store.importLegacy(token: "old-dash-token", kind: .dashboard)) == false,
                 "a renamed legacy key is not imported again under its old name")
        akExpect(store.list().filter { $0.origin == .legacy }.map(\.name) == ["old-phone"], "only the renamed legacy key remains active")

        // The markers persist.
        store.close()
        let reloaded = akStore(directory, AKClock())
        akExpect(reloaded.isLegacyImported(.peer) && reloaded.isLegacyImported(.dashboard), "import markers survive a relaunch")
        akExpect((try? reloaded.importLegacy(token: "old-peer-token", kind: .peer)) == false, "a relaunch does not re-import")
    }

    akWithTempRoot { root in
        let store = akStore(root.appendingPathComponent("live"), AKClock())
        akExpect(store.markLegacyChecked(.dashboard), "marking a kind as checked succeeds")
        akExpect(store.isLegacyImported(.dashboard) && !store.isLegacyImported(.peer), "markLegacyChecked marks only its kind")
        akExpect((try? store.importLegacy(token: "late-token", kind: .dashboard)) == false, "a checked kind never imports")
        akExpect(store.list(includeRevoked: true).isEmpty, "nothing was added")

        // A blank token is not a token: nothing imports and nothing is marked
        // (migrateLegacy decides whether "blank" means "nothing to import").
        akExpect((try? store.importLegacy(token: "  \n", kind: .peer)) == false, "a blank token imports nothing")
        akExpect(!store.isLegacyImported(.peer), "a blank token does not mark the kind")

        // F6-1: a generated-shape (vz-) token IS imported. A 1.3.26 Mac paired
        // with a newer one holds the newer Mac's key as its shared token (the
        // documented mixed-version pairing) and must keep accepting it.
        guard let issued = AccessKeySecret.generate() else { akFail("random source") }
        akExpect((try? store.importLegacy(token: issued, kind: .peer)) == true, "a generated-shape shared token imports")
        akExpect(store.verify(issued, scope: .peer).keyName == AccessKeyStore.legacyPeerKeyName
                 && store.list().first { $0.name == AccessKeyStore.legacyPeerKeyName }?.origin == .legacy,
                 "as legacy-shared-token, and the exact token the old client sends opens it")
        akExpect((try? store.importLegacy(token: issued, kind: .peer)) == false, "and once only")
    }

    akWithTempRoot { root in
        // What `savePeerToken` does before it writes the Other Mac item: the
        // import is closed first, so this Mac's OWN outbound key (the key the
        // other Mac created for it) is never taken for an old shared token.
        let store = akStore(root.appendingPathComponent("live"), AKClock())
        guard let outbound = AccessKeySecret.generate() else { akFail("random source") }
        akExpect(store.markLegacyChecked(.peer), "the import is closed before the item is written")
        akExpect((try? store.importLegacy(token: outbound, kind: .peer)) == false
                 && store.migrateLegacy(.peer, isStored: { true }, read: { outbound }) == .alreadyDone,
                 "the key saved from the other Mac is then never imported")
        akExpect(store.verify(outbound, scope: .peer) == .refused(.wrong, name: nil)
                 && store.list(includeRevoked: true).isEmpty, "and it opens nothing here")
    }

    akWithTempRoot { root in
        // An owner-made key already called legacy-shared-token is never doubled.
        let store = akStore(root.appendingPathComponent("live"), AKClock())
        let own = akCreate(store, AccessKeyStore.legacyPeerKeyName, [.peer])
        akExpect((try? store.importLegacy(token: "old-token", kind: .peer)) == false, "no second key with the same name")
        akExpect(store.isLegacyImported(.peer), "the kind is still marked handled")
        akExpect(store.verify(own.secret, scope: .peer).identity != nil, "the owner's own key is untouched")
    }
}

private enum AKKeychainFailure: Error { case denied }

private func testAgentKeyLegacyMigrationOutcomes() {
    akWithTempRoot { root in
        let directory = root.appendingPathComponent("live")
        let store = akStore(directory, AKClock())

        // A Keychain that cannot answer is never mistaken for "no token".
        akExpect(store.migrateLegacy(.peer, isStored: { throw AKKeychainFailure.denied }, read: { "x" }) == .retryLater,
                 "a failed presence probe retries later")
        akExpect(!store.isLegacyImported(.peer), "a retry marks nothing")
        akExpect(store.migrateLegacy(.peer, isStored: { true }, read: { throw AKKeychainFailure.denied }) == .retryLater,
                 "a denied read retries later")
        akExpect(!store.isLegacyImported(.peer), "a denied read marks nothing")

        akExpect(store.migrateLegacy(.dashboard, isStored: { false }, read: { akFail("read must not run when nothing is stored") }) == .nothingToImport,
                 "no stored item: nothing to import")
        akExpect(store.isLegacyImported(.dashboard), "nothing-to-import is remembered")
        akExpect(store.migrateLegacy(.dashboard, isStored: { akFail("a handled kind is not probed again") }, read: { nil }) == .alreadyDone,
                 "a handled kind is done without touching the Keychain")

        akExpect(store.migrateLegacy(.peer, isStored: { true }, read: { "   " }) == .nothingToImport,
                 "a stored but blank token is nothing to import")
        akExpect(store.isLegacyImported(.peer), "and is remembered")
    }

    akWithTempRoot { root in
        let directory = root.appendingPathComponent("live")
        let store = akStore(directory, AKClock())
        akExpect(store.migrateLegacy(.peer, isStored: { true }, read: { nil }) == .nothingToImport, "a nil read is nothing to import")
        akExpect(store.migrateLegacy(.dashboard, isStored: { true }, read: { "real-old-token" }) == .imported, "a real token imports")
        akExpect(store.verify("real-old-token", scope: .dashboard).keyName == AccessKeyStore.legacyDashboardKeyName, "and works")
        akExpect(store.migrateLegacy(.dashboard, isStored: { true }, read: { "real-old-token" }) == .alreadyDone, "the next launch is done")

        // A key list that cannot be saved retries later and marks nothing in
        // memory, so the next launch tries again.
        let fresh = root.appendingPathComponent("readonly")
        let blocked = akStore(fresh, AKClock())
        akExpect(chmod(fresh.path, 0o500) == 0, "make the key folder read-only")
        // Permissions are restored before the scratch folder is removed.
        defer { _ = chmod(fresh.path, 0o700) }
        akExpect(blocked.migrateLegacy(.peer, isStored: { true }, read: { "blocked-token" }) == .retryLater,
                 "an unsaved import retries later")
        akExpect(!blocked.isLegacyImported(.peer), "an unsaved import is not marked in memory")
        akExpect(blocked.migrateLegacy(.dashboard, isStored: { false }, read: { nil }) == .retryLater,
                 "an unsaved nothing-to-import marker retries later")
        akExpect(!blocked.markLegacyChecked(.dashboard) && !blocked.isLegacyImported(.dashboard),
                 "markLegacyChecked reports an unsaved marker and leaves memory unmarked")
        akExpect(akError { _ = try blocked.create(name: "phone", scopes: [.dashboard], expiresAt: nil) } == .storeUnavailable,
                 "a key that cannot be saved is not created")
        akExpect(blocked.list(includeRevoked: true).isEmpty && !blocked.hasValidKey(for: .dashboard),
                 "memory never claims a key the file does not hold")
        akExpect(chmod(fresh.path, 0o700) == 0, "make the key folder writable again")
        akExpect(blocked.migrateLegacy(.peer, isStored: { true }, read: { "blocked-token" }) == .imported,
                 "once the file can be saved, the retry imports")
    }
}

/// The second "old token handled" record, in memory for the tests (the app
/// keeps it in its defaults).
private final class AKMarkers: AccessKeyLegacyMarkers {
    private let lock = NSLock()
    private var handled: Set<String> = []

    func isHandled(_ kind: AccessKeyStore.LegacyKind) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return handled.contains(kind.rawValue)
    }

    func setHandled(_ kind: AccessKeyStore.LegacyKind) {
        lock.lock(); defer { lock.unlock() }
        handled.insert(kind.rawValue)
    }
}

/// F6-1 (wave 6): the documented pairing with a 1.3.26 Mac. The new Mac
/// creates a peer key K; K is saved as the OLD Mac's "Shared access token"
/// and as the new Mac's key from the other Mac. When the old Mac updates, its
/// first launch reads K from the same Keychain item and must import it, or the
/// new Mac (still sending K) can no longer read it. Wave 5 skipped a vz- token
/// there and marked the kind done, cutting that direction off for good.
private func testAgentKeyMixedVersionPairingSurvivesTheUpdate() {
    akWithTempRoot { root in
        let newMac = akStore(root.appendingPathComponent("new-mac"), AKClock())
        let issued = akCreate(newMac, "old-mac", [.peer])
        // The old Mac, at the first launch of this version: no key file yet,
        // and its Other Mac item holds K exactly as 1.3.26 saved it.
        let updated = AccessKeyStore(directory: root.appendingPathComponent("old-mac"), now: AKClock().now,
                                     legacyMarkers: AKMarkers())
        akExpect(updated.migrateLegacy(.peer, isStored: { true }, read: { issued.secret }) == .imported,
                 "the vz- shared token is imported at the first launch")
        let verdict = updated.verify(issued.secret, scope: .peer)
        akExpect(verdict.identity != nil && verdict.keyName == AccessKeyStore.legacyPeerKeyName,
                 "the exact string the new Mac sends is granted, as legacy-shared-token (got \(verdict))")
        akExpect(updated.list().first { $0.name == AccessKeyStore.legacyPeerKeyName }?.origin == .legacy,
                 "hashed as the old token it was, exactly as the old client sends it")
        akExpect(updated.hasValidKey(for: .peer), "so the updated Mac keeps sharing over the network")
        akExpect(updated.verify(issued.secret, scope: .dashboard).outcome == .wrongScope,
                 "the imported token opens the Other Mac listener only")
        akExpect(newMac.verify(issued.secret, scope: .peer).keyName == "old-mac",
                 "and the other direction still works with the same key")
        akExpect(updated.migrateLegacy(.peer, isStored: { akFail("a done import never reads again") }, read: { nil }) == .alreadyDone,
                 "the next launch is done")
    }
}

/// F6-2 (wave 6): the "handled" marker also lives outside the key file. The
/// owner imports the old dashboard token, revokes it, and later the key file
/// is lost (a reset, a deleted folder). The Keychain item is kept on purpose
/// (rollback), so with the marker only in the file the next start would read
/// it and import the revoked token again as an active key.
private func testAgentKeyLegacyMarkerSurvivesALostKeyFile() {
    akWithTempRoot { root in
        let directory = root.appendingPathComponent("live")
        let markers = AKMarkers()
        let first = AccessKeyStore(directory: directory, now: AKClock().now, legacyMarkers: markers)
        akExpect(first.migrateLegacy(.dashboard, isStored: { true }, read: { "old-dashboard-token" }) == .imported,
                 "the old dashboard token is imported")
        akExpect(markers.isHandled(.dashboard) && !markers.isHandled(.peer), "the import sets the second marker for its kind")
        do { try first.revoke(name: AccessKeyStore.legacyDashboardKeyName) } catch { akFail("revoke: \(error)") }
        first.close()
        akExpect(unlink(akKeyFile(directory).path) == 0, "the key file is lost")

        let second = AccessKeyStore(directory: directory, now: AKClock().now, legacyMarkers: markers)
        akExpect(second.isAvailable && second.list(includeRevoked: true).isEmpty, "the next start has an empty list")
        akExpect(second.isLegacyImported(.dashboard), "the second marker still says the token was handled")
        akExpect(second.migrateLegacy(.dashboard, isStored: { akFail("a handled token is not read again") },
                                      read: { "old-dashboard-token" }) == .alreadyDone,
                 "so the migration is done, without touching the Keychain")
        akExpect((try? second.importLegacy(token: "old-dashboard-token", kind: .dashboard)) == false,
                 "and a direct import is refused too")
        akExpect(second.verify("old-dashboard-token", scope: .dashboard) == .refused(.wrong, name: nil)
                 && !second.hasValidKey(for: .dashboard), "the revoked token stays refused, and no address opens for it")
        // A kind never handled is still imported once.
        akExpect(second.migrateLegacy(.peer, isStored: { true }, read: { "old-peer-token" }) == .imported,
                 "the other kind is untouched by the dashboard's marker")
        second.close()
    }

    // The markers already in a key file reach the second marker when the
    // owner loads it, so a list written before the second marker existed is
    // covered as well.
    akWithTempRoot { root in
        let directory = root.appendingPathComponent("live")
        akMakePrivateDirectory(directory)
        akWriteKeyFile(directory, ["format": AccessKeyStore.format, "version": 1,
                                   "legacyImported": ["peer": true], "keys": [Any]()])
        let markers = AKMarkers()
        let store = AccessKeyStore(directory: directory, now: AKClock().now, legacyMarkers: markers)
        akExpect(markers.isHandled(.peer) && !markers.isHandled(.dashboard), "the file's marker is copied out at load")
        // markLegacyChecked sets both, and a refused write still leaves the
        // second marker set.
        akExpect(store.markLegacyChecked(.dashboard) && markers.isHandled(.dashboard)
                 && (akDocument(directory)["legacyImported"] as? [String: Bool])?["dashboard"] == true,
                 "markLegacyChecked sets the file marker and the second marker")
        store.close()
    }

    // The app's defaults-backed marker uses the documented keys. (No
    // defaults domain is written here: a suite would leave a file in the
    // user's Preferences folder.)
    akExpect(UserDefaultsAccessKeyLegacyMarkers.defaultsKey(.dashboard) == "accessKeysLegacyHandled.dashboard"
             && UserDefaultsAccessKeyLegacyMarkers.defaultsKey(.peer) == "accessKeysLegacyHandled.peer",
             "the defaults keys are accessKeysLegacyHandled.dashboard and .peer")
}

/// F6-3 (wave 6): one writer. A second running copy of the app (a dev build,
/// the rollback copy) opened the same key list and wrote its own stale copy
/// over the first one's revokes. A store now holds an exclusive lock on the
/// list for its life; a second store on the same folder only reads.
private func testAgentKeyOneWriterHoldsTheList() {
    akWithTempRoot { root in
        let directory = root.appendingPathComponent("live")
        let clock = AKClock()
        let first = akStore(directory, clock)
        let phone = akCreate(first, "phone", [.dashboard, .peer])
        guard let phoneID = first.verify(phone.secret, scope: .dashboard).identity else { akFail("phone verifies") }
        akExpect(first.isAvailable && first.recoveryNote == nil, "the first store owns the list")
        let before = akKeyFileData(directory)

        let second = akStore(directory, clock)
        akExpect(!second.isAvailable, "a second store on the same folder does not own the list")
        akExpect(second.recoveryNote == AccessKeyStore.anotherOwnerNote
                 && second.recoveryNote == "Another copy of visualizer owns the key list; keys can only be changed there.",
                 "and says another copy owns it: \(second.recoveryNote ?? "nil")")
        akExpect(second.list().map(\.name) == ["phone"]
                 && second.verify(phone.secret, scope: .dashboard).identity == phoneID,
                 "verify still answers from what it read")
        akExpect(AccessKeyScope.allCases.allSatisfy { !second.hasValidKey(for: $0) },
                 "but no key opens a network address in the second copy")
        akExpect(akError { _ = try second.create(name: "laptop", scopes: [.peer], expiresAt: nil) } == .storeUnavailable,
                 "create persists nothing")
        akExpect(akError { try second.revoke(name: "phone") } == .storeUnavailable, "revoke persists nothing")
        akExpect(akError { _ = try second.revokeIfNeeded(name: "phone") } == .storeUnavailable, "a retried revoke neither")
        akExpect(akError { _ = try second.rename(from: "phone", to: "tablet") } == .storeUnavailable, "rename persists nothing")
        akExpect((try? second.importLegacy(token: "old-shared-token", kind: .peer)) != true
                 && second.migrateLegacy(.dashboard, isStored: { akFail("a reader never reads the Keychain") }, read: { nil }) == .alreadyDone,
                 "a reader imports no old token (the owner does)")
        clock.advance(120)
        second.recordUse(phoneID, clientKind: "lan", listener: "dashboard")
        second.flush()
        second.close()
        akExpect(akKeyFileData(directory) == before, "the key file is byte for byte what the first store wrote")
        akExpect(second.list().first?.lastUsedAt == nil, "and the reader keeps no stamps of its own")

        // The owner is undisturbed, and a revoke there holds.
        do { try first.revoke(name: "phone") } catch { akFail("the owner revokes: \(error)") }
        akExpect(first.verify(phone.secret, scope: .dashboard).outcome == .revoked, "the owner's revoke is in force")
        first.close()
        akExpect(!first.isAvailable && !first.hasValidKey(for: .peer), "a closed store owns nothing")

        // Once the owner lets go, the next store owns the list.
        let third = akStore(directory, clock)
        akExpect(third.isAvailable && third.recoveryNote == nil, "the next store owns the list once the first is closed")
        akExpect(third.verify(phone.secret, scope: .dashboard).outcome == .revoked, "and reads the revoke")
        akCreate(third, "laptop", [.peer])

        // A store that goes away releases the lock too (deinit).
        third.close()
        func openAndDrop() {
            let dropped = akStore(directory, clock)
            akExpect(dropped.isAvailable, "a store opened after a close owns the list")
        }
        openAndDrop()
        let fourth = akStore(directory, clock)
        akExpect(fourth.isAvailable && fourth.list().map(\.name) == ["laptop"], "a released store's lock is free again")

        // A reader never sets aside a list the owner is using, even one it
        // cannot read.
        let damaged = Data("not json {".utf8)
        akWriteRawKeyFile(directory, damaged)
        let reader = akStore(directory, clock)
        akExpect(!reader.isAvailable && reader.recoveryNote == AccessKeyStore.anotherOwnerNote,
                 "an unreadable list owned by another store is left to its owner")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        akExpect(akKeyFileData(directory) == damaged && !names.contains { $0.hasPrefix("access-keys.unreadable-") },
                 "the reader neither moves nor rewrites it: \(names)")
        reader.close()
        fourth.close()
    }
}

// MARK: - Persistence

private func testAgentKeyPersistenceAndPermissions() {
    akWithTempRoot { root in
        let directory = root.appendingPathComponent("live")
        let clock = AKClock()
        let store = akStore(directory, clock)
        let phone = akCreate(store, "phone", [.dashboard], expiresAt: akEpoch.addingTimeInterval(86_400))
        clock.advance(5)
        let mini = akCreate(store, "desk", [.peer, .dashboard])
        clock.advance(5)
        let old = akCreate(store, "old", [.dashboard])
        clock.advance(5)
        do {
            try store.revoke(name: "old")
            try store.rename(from: "desk", to: "studio")
        } catch {
            akFail("revoke and rename: \(error)")
        }
        _ = try? store.importLegacy(token: "legacy-peer", kind: .peer)
        if let identity = store.verify(mini.secret, scope: .peer).identity {
            store.recordUse(identity, clientKind: "tailscale", listener: "peer")
        }
        store.flush()

        akExpect(akMode(directory.path) == 0o700, "the key folder is private (0700): \(String(akMode(directory.path) ?? -1, radix: 8))")
        akExpect(akMode(akKeyFile(directory).path) == 0o600, "the key file is owner-only (0600)")
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        akExpect(Set(leftovers) == [AccessKeyStore.fileName, AccessKeyStore.lockFileName],
                 "atomic writes leave no temporary files behind (the list and its lock only): \(leftovers)")

        store.close()
        let reloaded = akStore(directory, clock)
        akExpect(reloaded.recoveryNote == nil, "a store reloads its own file without a recovery note")
        akExpect(reloaded.list(includeRevoked: true) == store.list(includeRevoked: true),
                 "every key, with its scopes, times, last use and origin, survives a relaunch")
        akExpect(reloaded.verify(phone.secret, scope: .dashboard).keyName == "phone", "a key verifies after a relaunch")
        akExpect(reloaded.verify(mini.secret, scope: .dashboard).keyName == "studio", "a renamed key verifies under its new name")
        akExpect(reloaded.verify(old.secret, scope: .dashboard) == .refused(.revoked, name: "old"), "a revoked key stays revoked")
        akExpect(reloaded.verify("legacy-peer", scope: .peer).identity != nil && reloaded.isLegacyImported(.peer),
                 "an imported legacy key and its marker survive")
        let studio = reloaded.list().first { $0.name == "studio" }
        akExpect(studio?.lastUsedAt == clock.now() && studio?.lastClientKind == "tailscale" && studio?.lastListener == "peer",
                 "a flushed last use survives")

        // A key file someone loosened is read and tightened again.
        reloaded.close()
        akExpect(chmod(akKeyFile(directory).path, 0o644) == 0, "loosen the key file")
        let tightened = akStore(directory, clock)
        akExpect(tightened.list().count == 3 && tightened.recoveryNote == nil, "a 0644 key file still loads")
        akExpect(akMode(akKeyFile(directory).path) == 0o600, "loading puts the key file back to 0600")
    }
}

private func testAgentKeyUnreadableFileIsSetAside() {
    let damaged: [(String, Data)] = [
        ("garbage", Data("not json {".utf8)),
        ("another format", Data(#"{"format":"something-else","version":1,"legacyImported":{},"keys":[]}"#.utf8)),
        ("a future version", Data(#"{"format":"visualizer-access-keys","version":2,"legacyImported":{},"keys":[]}"#.utf8)),
        ("wrong types", Data(#"{"format":"visualizer-access-keys","version":1,"legacyImported":[],"keys":{}}"#.utf8)),
        ("an unknown scope", Data(#"{"format":"visualizer-access-keys","version":1,"legacyImported":{},"keys":[{"id":"00","name":"x","scopes":["admin"],"createdAt":"2026-10-01T08:00:00Z","origin":"generated","salt":"AAAAAAAAAAAAAAAAAAAAAA==","hash":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="}]}"#.utf8)),
        ("empty", Data()),
    ]
    for (label, bytes) in damaged {
        akWithTempRoot { root in
            let directory = root.appendingPathComponent("live")
            akMakePrivateDirectory(directory)
            akWriteRawKeyFile(directory, bytes)
            let clock = AKClock()
            let store = akStore(directory, clock)
            let aside = "access-keys.unreadable-\(Int(akEpoch.timeIntervalSince1970)).json"
            akExpect(store.list(includeRevoked: true).isEmpty, "\(label): an unreadable key file leaves the store empty")
            akExpect(AccessKeyScope.allCases.allSatisfy { !store.hasValidKey(for: $0) },
                     "\(label): no listener has a valid key, so every remote address stays closed")
            akExpect(store.recoveryNote?.contains(aside) == true, "\(label): the recovery note names the set-aside file: \(store.recoveryNote ?? "nil")")
            akExpect(store.isAvailable, "\(label): a list that was set aside leaves a usable, empty store")
            akExpect(FileManager.default.contents(atPath: directory.appendingPathComponent(aside).path) == bytes,
                     "\(label): the unreadable file is set aside byte for byte, never overwritten")
            // Fail closed: a lost list must not bring a revoked old token back.
            akExpect(store.isLegacyImported(.peer) && store.isLegacyImported(.dashboard),
                     "\(label): every legacy kind is treated as handled")
            akExpect((try? store.importLegacy(token: "old-token", kind: .dashboard)) == false, "\(label): no legacy token imports afterwards")
            let fresh = akDocument(directory)
            akExpect((fresh["keys"] as? [Any])?.isEmpty == true
                     && (fresh["legacyImported"] as? [String: Bool]) == ["peer": true, "dashboard": true],
                     "\(label): a fresh, empty key file with the legacy markers replaces it")
            akExpect(akMode(akKeyFile(directory).path) == 0o600, "\(label): the fresh file is 0600")

            let made = akCreate(store, "phone", [.dashboard])
            akExpect(store.verify(made.secret, scope: .dashboard).identity != nil, "\(label): the owner can create a new key at once")
            store.close()
            let reloaded = akStore(directory, clock)
            akExpect(reloaded.recoveryNote == nil && reloaded.list().map(\.name) == ["phone"]
                     && reloaded.isLegacyImported(.peer), "\(label): the next launch reads the new file normally")
        }
    }
}

/// Replays a crash after quarantine rename but before the empty replacement
/// (and its migration markers) reached disk. The Keychain still has a revoked
/// token; it must never even be queried on this or subsequent launches.
private func testAgentKeyInterruptedRecoveryNeverReimportsLegacy() {
    for writable in [true, false] {
        akWithTempRoot { root in
            let directory = root.appendingPathComponent("live")
            let clock = AKClock()
            let revoked = "synthetic-revoked-legacy-token"
            let original = akStore(directory, clock)
            akExpect((try? original.importLegacy(token: revoked, kind: .dashboard)) == true, "seed legacy token")
            akExpect(akError { try original.revoke(name: AccessKeyStore.legacyDashboardKeyName) } == nil, "revoke legacy token")
            original.close() // Release the one-writer lock before simulating a crash.
            let damaged = Data("interrupted recovery fixture".utf8)
            akWriteRawKeyFile(directory, damaged)
            let aside = directory.appendingPathComponent("access-keys.unreadable-1790000000.json")
            akExpect(rename(akKeyFile(directory).path, aside.path) == 0, "simulate the completed quarantine rename")
            if !writable { akExpect(chmod(directory.path, 0o500) == 0, "inject replacement-write failure") }
            defer { _ = chmod(directory.path, 0o700) }

            for _ in 0..<2 {
                let restarted = akStore(directory, clock)
                var credentialCalls = 0
                for kind in AccessKeyStore.LegacyKind.allCases {
                    let outcome = restarted.migrateLegacy(kind, isStored: { credentialCalls += 1; return true },
                                                         read: { credentialCalls += 1; return revoked })
                    akExpect(outcome == .alreadyDone, "interrupted recovery never retries legacy migration")
                }
                akExpect(credentialCalls == 0, "quarantined state never reads the legacy credential provider")
                akExpect(restarted.verify(revoked, scope: .dashboard).identity == nil, "a revoked legacy token cannot resurrect")
                akExpect(restarted.list(includeRevoked: true).isEmpty, "recovery imports no keys")
                akExpect(AccessKeyScope.allCases.allSatisfy { !restarted.hasValidKey(for: $0) }, "no scope can reopen a remote bind")
                let owner = DispatchQueue(label: "visualizer.agentcli.recovery-listeners")
                let log = ServerAccessLog(url: root.appendingPathComponent("access-log/events.json"))
                let state = root.appendingPathComponent("state.json")
                // Unassigned addresses: an attempted remote bind would fail.
                // With no keys, the real listeners must never attempt it.
                let interfaces: () -> Set<String> = { ["10.254.253.252", "100.100.254.253"] }
                let dashboard = DashboardLocalHTTPServer(port: 0, keyStore: restarted,
                    statePath: state, usagePath: state, historyPath: state,
                    accessLog: log, interfaceAddresses: interfaces, ownerQueue: owner)
                let peer = PeerStateHTTPServer(port: 0, statePath: state, keyStore: restarted,
                    accessLog: log, interfaceAddresses: interfaces, ownerQueue: owner)
                owner.sync {
                    akExpect(dashboard.start(network: DashboardNetworkSettings(lan: true, tailscale: true, requireKeyOnLAN: true, requireKeyOnTailscale: true)) == .ready,
                             "recovered dashboard starts only on loopback")
                    peer.start(network: PeerNetworkSettings(lan: true, tailscale: true, requireKeyOnLAN: true, requireKeyOnTailscale: true), onReady: {}, onFailure: { _ in })
                    akExpect(dashboard.addresses.isEmpty && peer.addresses.isEmpty
                             && dashboard.networkFailure == nil && peer.networkFailure == nil,
                             "interrupted recovery never attempts a remote bind")
                    dashboard.stop()
                    peer.stop()
                }
                akExpect(restarted.isAvailable == writable, "a failed recovery-state write makes the store unavailable")
                if !writable {
                    akExpect(restarted.recoveryNote == "The key-list recovery state could not be saved; no key is accepted. Fix the folder and restart visualizer.",
                             "failed recovery persistence is reported, not confused with lock contention")
                    akExpect(akError { _ = try restarted.create(name: "phone", scopes: [.dashboard], expiresAt: nil) } == .storeUnavailable,
                             "no mutation succeeds after a failed recovery-state write")
                }
                restarted.close()
            }
            akExpect((try? Data(contentsOf: aside)) == damaged, "quarantine evidence is never overwritten")
            akExpect(chmod(directory.path, 0o700) == 0, "restore write permission")
            let recovered = akStore(directory, clock)
            akExpect(recovered.isAvailable && recovered.isLegacyImported(.dashboard) && recovered.isLegacyImported(.peer),
                     "recovery can finish later without importing old tokens")
            let fresh = akDocument(directory)
            akExpect((fresh["legacyImported"] as? [String: Bool]) == ["peer": true, "dashboard": true],
                     "recovered migration markers are durable")
            recovered.close()
        }
    }
}

/// Recovery's fail-closed decision belongs in both marker stores, even when
/// the replacement write fails. Neither removing the evidence nor losing the
/// second marker after a successful write may resurrect an old credential.
private func testAgentKeyRecoveryMarkersSurviveEvidenceLoss() {
    for interrupted in [true, false] {
        for writable in [true, false] where interrupted || writable {
            akWithTempRoot { root in
                let directory = root.appendingPathComponent("live")
                let clock = AKClock()
                let seed = akStore(directory, clock)
                seed.close() // Leave a lock file that can be opened in a read-only folder.
                akWriteRawKeyFile(directory, Data("synthetic damaged key list".utf8))
                if interrupted {
                    let aside = directory.appendingPathComponent("access-keys.unreadable-fixture.json")
                    akExpect(rename(akKeyFile(directory).path, aside.path) == 0, "stage interrupted recovery")
                }
                if !writable { akExpect(chmod(directory.path, 0o500) == 0, "prevent recovery-state write") }
                defer { _ = chmod(directory.path, 0o700) }
                let markers = AKMarkers() // No inherited marker can hide a missing recovery write.
                let store = AccessKeyStore(directory: directory, now: clock.now, legacyMarkers: markers)
                akExpect(store.isAvailable == writable, "only a durable recovery reopens mutations")
                akExpect(AccessKeyStore.LegacyKind.allCases.allSatisfy { markers.isHandled($0) },
                         "the owner persists every recovery marker externally even when the file write fails")
                store.close()
                akExpect(chmod(directory.path, 0o700) == 0, "restore recovery folder permissions")
                if writable {
                    // Lose only the external marker: the replacement file still carries both.
                    let replacementMarkers = AKMarkers()
                    let reopened = AccessKeyStore(directory: directory, now: clock.now, legacyMarkers: replacementMarkers)
                    akExpect(AccessKeyStore.LegacyKind.allCases.allSatisfy { replacementMarkers.isHandled($0) },
                             "the recovery file restores lost external markers")
                    reopened.close()
                }
                do { try FileManager.default.removeItem(at: directory) } catch { akFail("remove synthetic recovery evidence") }
                let fresh = AccessKeyStore(directory: directory, now: clock.now, legacyMarkers: markers)
                for kind in AccessKeyStore.LegacyKind.allCases {
                    akExpect(fresh.migrateLegacy(kind, isStored: { akFail("lost evidence must not re-read old credentials") },
                                                 read: { nil }) == .alreadyDone,
                             "external recovery markers survive losing the whole key directory")
                    akExpect((try? fresh.importLegacy(token: "synthetic-revoked-token", kind: kind)) == false,
                             "direct import also respects the durable recovery decision")
                }
                fresh.close()
            }
        }
    }
}

/// A reader can hold pre-revocation keys when the owner crashes during
/// recovery. Taking the lock must discard that snapshot, check quarantine,
/// and persist the same fail-closed decision as an ordinary launch.
private func testAgentKeyTakeoverAfterInterruptedRecovery() {
    for quarantined in [true, false] {
        for writable in [true, false] {
            akWithTempRoot { root in
                let directory = root.appendingPathComponent("live")
                let clock = AKClock()
                let original = akStore(directory, clock)
                let made = akCreate(original, "phone", [.dashboard, .peer])
                let markers = AKMarkers()
                let reader = AccessKeyStore(directory: directory, now: clock.now, legacyMarkers: markers)
                akExpect(!reader.isAvailable && reader.verify(made.secret, scope: .dashboard).identity != nil,
                         "reader starts with a cached active key but cannot own any remote address")
                akExpect(akError { try original.revoke(name: "phone") } == nil, "owner revokes after reader's snapshot")
                original.close()
                let aside = directory.appendingPathComponent("access-keys.unreadable-takeover.json")
                if quarantined {
                    akExpect(rename(akKeyFile(directory).path, aside.path) == 0, "owner lost the file during recovery")
                } else {
                    akExpect(unlink(akKeyFile(directory).path) == 0, "owner's key file was lost")
                }
                // A second reader seeing a missing file must leave both stores
                // and quarantine untouched while this fixture holds the lock.
                let holder = open(directory.appendingPathComponent(AccessKeyStore.lockFileName).path, O_RDWR)
                akExpect(holder >= 0 && flock(holder, LOCK_EX | LOCK_NB) == 0, "hold the owner lock during reader probe")
                let probeMarkers = AKMarkers()
                let probe = AccessKeyStore(directory: directory, now: clock.now, legacyMarkers: probeMarkers)
                akExpect(!probe.isAvailable && probe.recoveryNote == AccessKeyStore.anotherOwnerNote,
                         "missing-file readers remain readers")
                probe.flush()
                probe.close()
                akExpect(!FileManager.default.fileExists(atPath: akKeyFile(directory).path)
                         && AccessKeyStore.LegacyKind.allCases.allSatisfy { !probeMarkers.isHandled($0) && !markers.isHandled($0) },
                         "readers neither replace the missing file nor mark external legacy state")
                _ = flock(holder, LOCK_UN)
                Darwin.close(holder)
                if !writable { akExpect(chmod(directory.path, 0o500) == 0, "fail the takeover replacement write") }
                defer { _ = chmod(directory.path, 0o700) }
                clock.advance(AccessKeyStore.ownershipRetryInterval)
                akExpect(reader.isAvailable == writable, "takeover availability requires persistent recovery")
                akExpect(reader.list(includeRevoked: true).isEmpty && reader.verify(made.secret, scope: .dashboard).identity == nil,
                         "missing-file takeover never resurrects a stale cached key")
                akExpect(AccessKeyScope.allCases.allSatisfy { !reader.hasValidKey(for: $0) }, "takeover keeps every remote scope closed")
                akExpect(AccessKeyStore.LegacyKind.allCases.allSatisfy { markers.isHandled($0) && reader.isLegacyImported($0) },
                         "takeover's legacy decision reaches both marker stores")
                if writable {
                    akExpect((akDocument(directory)["legacyImported"] as? [String: Bool]) == ["peer": true, "dashboard": true],
                             "takeover persists the legacy markers before any mutation")
                    if quarantined {
                        akExpect(reader.recoveryNote == "A previous key-list recovery was interrupted. Create new keys.",
                                 "takeover reports interrupted recovery")
                    }
                } else {
                    akExpect(reader.recoveryNote == "The key-list recovery state could not be saved; no key is accepted. Fix the folder and restart visualizer.",
                             "takeover reports failed persistence")
                    akExpect(chmod(directory.path, 0o700) == 0, "restore permissions after failure")
                    clock.advance(AccessKeyStore.ownershipRetryInterval)
                    akExpect(!reader.isAvailable && akError { _ = try reader.create(name: "new", scopes: [.peer], expiresAt: nil) } == .storeUnavailable,
                             "a failed recovery stays unavailable until restart, not merely until the retry tick")
                }
                reader.close()
            }
        }
    }
}

private func testAgentKeyUnreadableFileThatCannotBeSetAsideIsLeftAlone() {
    akWithTempRoot { root in
        let directory = root.appendingPathComponent("live")
        akMakePrivateDirectory(directory)
        let bytes = Data("not json {".utf8)
        akWriteRawKeyFile(directory, bytes)
        // The folder can be read but not changed, so the file cannot be moved.
        akExpect(chmod(directory.path, 0o500) == 0, "make the key folder read-only")
        defer { _ = chmod(directory.path, 0o700) }
        let store = akStore(directory, AKClock())
        akExpect(!store.isAvailable, "a list that can be neither read nor set aside makes the store unavailable")
        akExpect(store.recoveryNote?.contains("set aside") == true, "and says so: \(store.recoveryNote ?? "nil")")
        akExpect(store.isLegacyImported(.peer) && store.isLegacyImported(.dashboard), "legacy imports are treated as handled")
        akExpect(akError { _ = try store.create(name: "phone", scopes: [.dashboard], expiresAt: nil) } == .storeUnavailable,
                 "creating a key fails as unavailable")
        akExpect(AccessKeyScope.allCases.allSatisfy { !store.hasValidKey(for: $0) }, "no listener has a valid key")
        store.flush()
        akExpect(chmod(directory.path, 0o700) == 0, "make the key folder writable again")
        akExpect(FileManager.default.contents(atPath: akKeyFile(directory).path) == bytes,
                 "the unreadable file is left byte for byte for the owner")
        akExpect(akError { _ = try store.create(name: "phone", scopes: [.dashboard], expiresAt: nil) } == .storeUnavailable
                 && FileManager.default.contents(atPath: akKeyFile(directory).path) == bytes,
                 "even once the folder is writable, this store never overwrites it (the next launch reads it again)")
    }
}

private func testAgentKeyRedirectedOrSharedFileFailsClosed() {
    // A symlinked key file: fail closed and leave the target alone.
    akWithTempRoot { root in
        let elsewhere = root.appendingPathComponent("elsewhere")
        let source = akStore(elsewhere, AKClock())
        let made = akCreate(source, "phone", [.dashboard])
        let targetBytes = akKeyFileData(elsewhere)

        let directory = root.appendingPathComponent("live")
        akMakePrivateDirectory(directory)
        akExpect(symlink(akKeyFile(elsewhere).path, akKeyFile(directory).path) == 0, "plant a symlinked key file")
        let store = akStore(directory, AKClock())
        akExpect(store.recoveryNote != nil, "a symlinked key file is reported")
        akExpect(!store.isAvailable, "a symlinked key file makes the store unavailable")
        akExpect(store.list(includeRevoked: true).isEmpty && !store.hasValidKey(for: .dashboard),
                 "a symlinked key file is not followed: no key is valid")
        akExpect(store.verify(made.secret, scope: .dashboard) == .refused(.wrong, name: nil), "the target's key opens nothing")
        akExpect(store.isLegacyImported(.peer) && store.isLegacyImported(.dashboard), "legacy imports are treated as handled")
        akExpect(akError { _ = try store.create(name: "other", scopes: [.dashboard], expiresAt: nil) } == .storeUnavailable,
                 "nothing is written through the symlink")
        store.flush()
        akExpect(FileManager.default.contents(atPath: akKeyFile(elsewhere).path) == targetBytes, "the symlink's target is untouched")
        var info = stat()
        akExpect(lstat(akKeyFile(directory).path, &info) == 0 && info.st_mode & S_IFMT == S_IFLNK, "the symlink itself is left for the owner")
    }

    // A hard-linked key file is shared with another name: fail closed too.
    akWithTempRoot { root in
        let directory = root.appendingPathComponent("live")
        let source = akStore(directory, AKClock())
        let made = akCreate(source, "phone", [.dashboard])
        akExpect(link(akKeyFile(directory).path, root.appendingPathComponent("second-name.json").path) == 0, "hard-link the key file")
        source.close()
        let store = akStore(directory, AKClock())
        akExpect(store.recoveryNote != nil && store.list(includeRevoked: true).isEmpty
                 && store.verify(made.secret, scope: .dashboard).identity == nil, "a hard-linked key file is refused")
        akExpect(!store.isAvailable && akError { _ = try store.create(name: "other", scopes: [.peer], expiresAt: nil) } == .storeUnavailable,
                 "and the store is unavailable: no key can be created through the shared file")
    }

    // A key folder that is a symlink, or that others can write, is refused.
    akWithTempRoot { root in
        let real = root.appendingPathComponent("real")
        let source = akStore(real, AKClock())
        let made = akCreate(source, "phone", [.dashboard])
        let linked = root.appendingPathComponent("linked")
        akExpect(symlink(real.path, linked.path) == 0, "plant a symlinked key folder")
        let store = akStore(linked, AKClock())
        akExpect(store.recoveryNote != nil && store.list(includeRevoked: true).isEmpty
                 && store.verify(made.secret, scope: .dashboard).identity == nil, "a symlinked key folder is refused")
        akExpect(!store.isAvailable, "a symlinked key folder makes the store unavailable")
        akExpect(store.isLegacyImported(.peer) && store.isLegacyImported(.dashboard), "legacy imports are treated as handled")

        let open = root.appendingPathComponent("open")
        akMakePrivateDirectory(open, mode: 0o777)
        let shared = akStore(open, AKClock())
        akExpect(shared.recoveryNote != nil && !shared.hasValidKey(for: .dashboard), "a world-writable key folder is refused")
        akExpect(!shared.isAvailable, "a world-writable key folder makes the store unavailable")
        akExpect(akError { _ = try shared.create(name: "phone", scopes: [.dashboard], expiresAt: nil) } == .storeUnavailable,
                 "no key is written into a folder others can write")
        akExpect(!FileManager.default.fileExists(atPath: akKeyFile(open).path), "no key file appeared in the open folder")
    }
}

// MARK: - Observers and threads

private func testAgentKeyObservers() {
    akWithTempRoot { root in
        let store = akStore(root.appendingPathComponent("live"), AKClock())
        let calls = AKCounter()
        let token = store.addObserver { calls.add() }

        let phone = akCreate(store, "phone", [.dashboard])
        akExpect(calls.count == 1, "create notifies")
        guard let identity = store.verify(phone.secret, scope: .dashboard).identity else { akFail("verify") }
        _ = store.verify("wrong", scope: .dashboard)
        _ = store.validity(of: identity, scope: .dashboard)
        _ = store.list()
        _ = store.hasValidKey(for: .dashboard)
        store.recordUse(identity, clientKind: "lan", listener: "dashboard")
        store.flush()
        akExpect(calls.count == 1, "verify, validity, reads, last-use stamps and flush never notify")
        do { try store.rename(from: "phone", to: "phone-2") } catch { akFail("rename: \(error)") }
        akExpect(calls.count == 2, "rename notifies")
        do { try store.revoke(name: "phone-2") } catch { akFail("revoke: \(error)") }
        akExpect(calls.count == 3, "revoke notifies")
        _ = try? store.importLegacy(token: "old", kind: .peer)
        akExpect(calls.count == 4, "a legacy import notifies")
        _ = store.markLegacyChecked(.dashboard)
        akExpect(calls.count == 5, "a legacy marker notifies")
        _ = akError { _ = try store.create(name: AccessKeyStore.legacyPeerKeyName, scopes: [.peer], expiresAt: nil) }
        _ = akError { try store.revoke(name: "ghost") }
        akExpect(calls.count == 5, "a refused change does not notify")
        store.removeObserver(token)
        akCreate(store, "after", [.peer])
        akExpect(calls.count == 5, "a removed observer is not called")
    }

    // An observer runs after the store's lock is released, so it can read the
    // store — the listeners do exactly that to re-evaluate their binds.
    akWithTempRoot { root in
        let store = akStore(root.appendingPathComponent("live"), AKClock())
        let seen = AKCounter()
        let wrong = AKCounter()
        store.addObserver { [weak store] in
            guard let store else { return }
            _ = store.list(includeRevoked: true)
            _ = store.validKeyCount(for: .peer)
            if store.hasValidKey(for: .dashboard) { seen.add() } else { wrong.add() }
        }
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            _ = try? store.create(name: "phone", scopes: [.dashboard], expiresAt: nil)
            done.signal()
        }
        akExpect(done.wait(timeout: .now() + 10) == .success, "an observer that reads the store does not deadlock it")
        akExpect(seen.count == 1 && wrong.count == 0, "the observer already sees the new key")
    }
}

private func testAgentKeyConcurrentVerifyWhileChanging() {
    akWithTempRoot { root in
        let store = akStore(root.appendingPathComponent("live"), AKClock())
        let stable = akCreate(store, "stable", [.dashboard])
        guard let identity = store.verify(stable.secret, scope: .dashboard).identity,
              let stranger = AccessKeySecret.generate() else { akFail("setup") }
        let failures = AKCounter()
        let group = DispatchGroup()
        DispatchQueue.global().async(group: group) {
            for index in 0..<25 {
                do {
                    let made = try store.create(name: "churn-\(index)", scopes: [.dashboard, .peer], expiresAt: nil)
                    if store.verify(made.secret, scope: .peer).identity == nil { failures.add("fresh churn key") }
                    try store.revoke(name: "churn-\(index)")
                    if store.verify(made.secret, scope: .peer).outcome != .revoked { failures.add("revoked churn key") }
                } catch {
                    failures.add("churn \(index): \(error)")
                }
            }
        }
        DispatchQueue.global().async(group: group) {
            DispatchQueue.concurrentPerform(iterations: 8) { worker in
                for round in 0..<120 {
                    if store.verify(stable.secret, scope: .dashboard).identity != identity { failures.add("stable \(worker)/\(round)") }
                    if store.verify(stranger, scope: .dashboard) != .refused(.wrong, name: nil) { failures.add("stranger") }
                    if store.verify(stable.secret, scope: .peer) != .refused(.wrongScope, name: "stable") { failures.add("scope") }
                    if !store.hasValidKey(for: .dashboard) { failures.add("hasValidKey") }
                    store.recordUse(identity, clientKind: worker % 2 == 0 ? "lan" : "tailscale", listener: "dashboard")
                }
            }
        }
        akExpect(group.wait(timeout: .now() + 120) == .success, "concurrent verifies and changes finish")
        akExpect(failures.count == 0, "verify is consistent while keys are created and revoked: \(failures.firstNotes)")
        store.close()
        let reloaded = akStore(root.appendingPathComponent("live"), AKClock())
        akExpect(reloaded.list().map(\.name) == ["stable"] && reloaded.list(includeRevoked: true).count == 26,
                 "every create and revoke reached the disk, none lost to a concurrent stamp write")
    }
}

private func testAgentKeyLastUseCoalescing() {
    // A polling Mac must not rewrite the key file every 15 seconds, yet its
    // last use must reach the disk at least once a minute — and a delayed
    // stamp write must never undo a revoke. The stores below wait out their
    // ~2 s write delay together.
    akWithTempRoot { root in
        let miniID = "aaaaaaaaaaaaaaaa"
        let mini = AccessKeyIdentity(id: miniID, name: "desk")
        // A store whose "desk" key already has a stamp ON DISK (written at
        // akEpoch over Tailscale), so no write is pending when a check starts:
        // `flush()` does not cancel a write that `recordUse` already scheduled.
        func storeWithWrittenStamp(_ name: String) -> (URL, AKClock, AccessKeyStore) {
            let directory = root.appendingPathComponent(name)
            akMakePrivateDirectory(directory)
            var record = akPinnedRecord(id: miniID, name: "desk", scopes: ["peer"], origin: "generated",
                                        input: akPinnedCanonical, salt: Data(repeating: 1, count: 16))
            record["lastUsedAt"] = akISO(akEpoch)
            record["lastClientKind"] = "tailscale"
            record["lastListener"] = "peer"
            let spare = akPinnedRecord(id: "bbbbbbbbbbbbbbbb", name: "spare", scopes: ["peer"], origin: "generated",
                                       input: akSecondCanonical, salt: Data(repeating: 2, count: 16))
            akWriteKeyFile(directory, ["format": AccessKeyStore.format, "version": 1,
                                       "legacyImported": [String: Bool](), "keys": [record, spare]])
            let clock = AKClock()
            return (directory, clock, akStore(directory, clock))
        }
        func diskUse(_ directory: URL) -> (String?, String?) {
            let record = akDiskRecord(directory, name: "desk")
            return (record?["lastUsedAt"] as? String, record?["lastClientKind"] as? String)
        }

        // E: a use is in memory at once, on disk only later (or on flush).
        let dirE = root.appendingPathComponent("e")
        let storeE = akStore(dirE, AKClock())
        let made = akCreate(storeE, "desk", [.peer])
        guard let idE = storeE.verify(made.secret, scope: .peer).identity else { akFail("desk verifies") }
        storeE.recordUse(idE, clientKind: "tailscale", listener: "peer")
        let summaryE = storeE.list().first { $0.name == "desk" }
        akExpect(summaryE?.lastUsedAt == akEpoch && summaryE?.lastClientKind == "tailscale" && summaryE?.lastListener == "peer",
                 "a use is visible in memory at once")
        akExpect(diskUse(dirE).0 == nil, "a use is not written synchronously")
        storeE.flush()
        akExpect(diskUse(dirE) == (akISO(akEpoch), "tailscale"), "flush writes the pending stamp")

        // A: three polls inside the minute, same network: nothing is written.
        let (dirA, clockA, storeA) = storeWithWrittenStamp("a")
        for _ in 0..<3 {
            clockA.advance(15)
            storeA.recordUse(mini, clientKind: "tailscale", listener: "peer")
        }
        akExpect(storeA.list().first { $0.name == "desk" }?.lastUsedAt == akEpoch.addingTimeInterval(45), "memory follows every use")
        let inodeA = akInode(akKeyFile(dirA).path)
        let lastUseA = Date()

        // B: the poll a full minute after the last WRITTEN stamp is written
        // after the delay, with no other write to carry it.
        let (dirB, clockB, storeB) = storeWithWrittenStamp("b")
        for _ in 0..<4 {
            clockB.advance(15)
            storeB.recordUse(mini, clientKind: "tailscale", listener: "peer")
        }
        akExpect(diskUse(dirB).0 == akISO(akEpoch), "the minute's stamp is scheduled, not written at once")

        // C: a delayed stamp write that lands AFTER a revoke must keep it.
        let (dirC, _, storeC) = storeWithWrittenStamp("c")
        storeC.recordUse(mini, clientKind: "lan", listener: "peer")
        do { try storeC.revoke(name: "spare") } catch { akFail("revoke spare: \(error)") }
        let inodeC = akInode(akKeyFile(dirC).path)

        // D: a use from another network is written without waiting a minute.
        let (dirD, clockD, storeD) = storeWithWrittenStamp("d")
        clockD.advance(5)
        storeD.recordUse(mini, clientKind: "lan", listener: "peer")
        akExpect(diskUse(dirD) == (akISO(akEpoch), "tailscale"), "the network change is scheduled, not written at once")

        akExpect(akWait(upTo: 8) { diskUse(dirB).0 == akISO(akEpoch.addingTimeInterval(60)) },
                 "a use one minute after the last written stamp reaches the disk by itself")
        akExpect(akWait(upTo: 8) { akInode(akKeyFile(dirC).path) != inodeC }, "the delayed stamp write happened")
        akExpect(akDiskRecord(dirC, name: "spare", revoked: true) != nil && akDiskRecord(dirC, name: "spare") == nil,
                 "the delayed stamp write kept the revoke")
        akExpect(diskUse(dirC) == (akISO(akEpoch), "lan"), "and carried the stamp")
        akExpect(akWait(upTo: 8) { diskUse(dirD) == (akISO(akEpoch.addingTimeInterval(5)), "lan") },
                 "a use from another network is written within seconds")
        // A scheduled write lands 2 s after the use; give A's polls 2.6 s.
        let remaining = 2.6 - Date().timeIntervalSince(lastUseA)
        if remaining > 0 { usleep(useconds_t(remaining * 1_000_000)) }
        akExpect(akInode(akKeyFile(dirA).path) == inodeA && diskUse(dirA) == (akISO(akEpoch), "tailscale"),
                 "uses inside the minute, on the same network, are not written: no rewrite per poll")
        storeA.flush()
        akExpect(diskUse(dirA) == (akISO(akEpoch.addingTimeInterval(45)), "tailscale"), "an orderly flush still writes the latest use")

        // Unknown identities are ignored.
        storeA.recordUse(AccessKeyIdentity(id: "ffffffffffffffff", name: "ghost"), clientKind: "lan", listener: "peer")
        akExpect(storeA.list().count == 2 && storeA.list().allSatisfy { $0.lastClientKind != "lan" },
                 "a stamp for an unknown key changes nothing")
    }
}

private func testAgentKeyValidityOfAKnownIdentity() {
    // A dashboard sign-in session holds the key's identity, not its secret;
    // every request re-judges it.
    akWithTempRoot { root in
        let clock = AKClock()
        let store = akStore(root.appendingPathComponent("live"), clock)
        let phone = akCreate(store, "phone", [.dashboard], expiresAt: akEpoch.addingTimeInterval(600))
        let tablet = akCreate(store, "tablet", [.dashboard])
        guard let phoneID = store.verify(phone.secret, scope: .dashboard).identity,
              let tabletID = store.verify(tablet.secret, scope: .dashboard).identity else { akFail("setup") }
        akExpect(store.validity(of: phoneID, scope: .dashboard) == .granted(phoneID), "a valid key's session is granted")
        akExpect(store.validity(of: phoneID, scope: .peer) == .refused(.wrongScope, name: "phone"), "the session is for one listener")
        clock.advance(600)
        akExpect(store.validity(of: phoneID, scope: .dashboard) == .refused(.expired, name: "phone"),
                 "a session ends when its key expires")
        do { try store.revoke(name: "tablet") } catch { akFail("revoke: \(error)") }
        akExpect(store.validity(of: tabletID, scope: .dashboard) == .refused(.revoked, name: "tablet"),
                 "a session ends when its key is revoked")
        akExpect(store.validity(of: AccessKeyIdentity(id: "ffffffffffffffff", name: "ghost"), scope: .dashboard)
                 == .refused(.revoked, name: "ghost"), "a session of a key the store no longer knows is refused")
        let impostor = AccessKeyIdentity(id: phoneID.id, name: "renamed-by-a-client")
        clock.advance(-600)
        akExpect(store.validity(of: impostor, scope: .dashboard).keyName == "phone",
                 "validity reports the stored name, never the one the caller passed")
    }
}

// MARK: - Expiry

private func testAgentKeyExpiryParsing() {
    let now = akDate("2026-10-03T12:00:00Z")
    var newYork = Calendar(identifier: .gregorian)
    newYork.timeZone = TimeZone(identifier: "America/New_York")!
    var utc = Calendar(identifier: .gregorian)
    utc.timeZone = TimeZone(identifier: "UTC")!

    func parsed(_ text: String, _ calendar: Calendar = newYork) -> Result<Date?, AccessKeyExpiry.ParseError> {
        AccessKeyExpiry.parse(text, now: now, calendar: calendar)
    }

    for never in ["never", "NEVER", " never ", "none", ""] {
        akExpect(parsed(never) == .success(nil), "\(never.debugDescription) means no expiry")
    }
    let relative: [(String, TimeInterval)] = [
        ("30d", 30 * 86_400), ("12h", 12 * 3_600), ("2w", 14 * 86_400), ("1h", 3_600), ("30D", 30 * 86_400),
        (" 7d ", 7 * 86_400), ("3650d", 3_650 * 86_400),
    ]
    for (text, seconds) in relative {
        akExpect(parsed(text) == .success(now.addingTimeInterval(seconds)), "\(text) is \(Int(seconds)) seconds from now")
    }
    // A date is valid through the END of that day on this Mac: it expires at
    // the start of the next local day (DST-aware).
    let dates: [(String, Calendar, String)] = [
        ("2026-12-31", newYork, "2027-01-01T05:00:00Z"),
        ("2026-12-31", utc, "2027-01-01T00:00:00Z"),
        ("2026-02-28", newYork, "2026-03-01T05:00:00Z"),
        ("2026-03-07", newYork, "2026-03-08T05:00:00Z"),     // the next day starts in winter time
        ("2026-10-31", newYork, "2026-11-01T04:00:00Z"),     // the next day starts in summer time
        ("2028-02-29", newYork, "2028-03-01T05:00:00Z"),     // a real leap day
    ]
    for (text, calendar, expected) in dates {
        akExpect(parsed(text, calendar) == .success(akDate(expected)), "\(text) expires at \(expected) (\(calendar.timeZone.identifier))")
    }
    // Full ISO-8601 times, with and without fractional seconds.
    akExpect(parsed("2026-12-31T10:00:00Z") == .success(akDate("2026-12-31T10:00:00Z")), "an ISO time is taken as given")
    akExpect(parsed("2026-12-31T12:00:00+02:00") == .success(akDate("2026-12-31T10:00:00Z")), "an ISO time keeps its offset")
    if case .success(let date?) = parsed("2026-12-31T10:00:00.250Z") {
        akExpect(abs(date.timeIntervalSince(akDate("2026-12-31T10:00:00Z")) - 0.25) < 0.001, "fractional seconds are kept")
    } else {
        akFail("an ISO time with fractional seconds parses")
    }

    let malformed = [
        "0d", "0h", "-1d", "99999d", "3651d", "30x", "30", "d", "1.5d", "tomorrow", "next week", "never ever",
        "2026-13-01", "2026-00-10", "2026-01-00", "2026-02-29", "2026-02-31", "2026-04-31", "2026-1-01", "26-01-01",
        "2026-12-31T10:00:00", "2026/12/31", "31.12.2026",
    ]
    for text in malformed {
        akExpect(parsed(text) == .failure(.malformed(text)), "\(text.debugDescription) is refused, naming what was typed")
    }
}

// MARK: - Settings catalogue

private func testAgentSettingsCatalogueMatchesTheSpec() {
    let sections = DashboardSection.allCases.map(\.rawValue)
    var expected: [String: (SettingSpec.Kind, SettingValue)] = [
        "display.theme": (.enumeration(["standard", "retro"]), .string("retro")),
        "display.accent-colour": (.enumeration(["app", "system"]), .string("app")),
        "display.crt-sweep": (.bool, .bool(true)),
        "display.menu-bar-icon-colour": (.bool, .bool(true)),
        "display.show-in-dock": (.bool, .bool(false)),
        "display.show-in-menu-bar": (.bool, .bool(true)),
        "display.layout": (.enumeration(["byProvider", "limitsFirst"]), .string("byProvider")),
        "display.compact": (.bool, .bool(false)),
        "display.overview": (.enumeration(["follow", "alwaysLarge"]), .string("follow")),
        "display.blob-world-hide-idle": (.bool, .bool(true)),
        "display.blob-world-hide-names": (.bool, .bool(false)),
        "display.section-order": (.orderedList(sections), .list(sections)),
        "display.limit-bar-claude-five-hour": (.bool, .bool(true)),
        "display.limit-bar-claude-weekly": (.bool, .bool(true)),
        "display.limit-bar-claude-fable": (.bool, .bool(true)),
        "display.limit-bar-codex-five-hour": (.bool, .bool(false)),
        "display.limit-bar-codex-weekly": (.bool, .bool(true)),
        "display.limit-bar-nous": (.bool, .bool(true)),
        "energy.saver": (.bool, .bool(false)),
        "providers.glm-limits": (.bool, .bool(false)),
        "providers.kimi-limits": (.bool, .bool(false)),
        "projects.assignments": (.projectAssignments, .string("")),
        "network.dashboard": (.bool, .bool(false)),
        "network.dashboard.lan": (.bool, .bool(false)),
        "network.dashboard.tailscale": (.bool, .bool(false)),
        "network.dashboard.tailscale-require-key": (.bool, .bool(false)),
        "network.dashboard.lan-require-key": (.bool, .bool(false)),
        "network.other-mac.lan-require-key": (.bool, .bool(false)),
        "network.other-mac.tailscale-require-key": (.bool, .bool(false)),
        "network.other-mac": (.bool, .bool(false)),
        "network.other-mac.name": (.text, .string("")),
        "network.other-mac.lan-address": (.lanAddress, .string("")),
        "network.other-mac.tailscale-address": (.tailscaleAddress, .string("")),
        "network.other-mac.share-lan": (.bool, .bool(false)),
        "network.other-mac.share-tailscale": (.bool, .bool(false)),
        "peer.share-names": (.bool, .bool(false)),
        "network.other-mac.share-session-names": (.bool, .bool(false)),
        "network.blob-world": (.bool, .bool(false)),
        "network.blob-world.other-mac-blobs": (.bool, .bool(true)),
        "network.require-key-on-this-mac": (.bool, .bool(false)),
        "pricing.flag-unpriced": (.bool, .bool(true)),
        "pricing.catalog-source": (.enumeration(["off", "local", "download"]), .string("local")),
        "pricing.notify": (.bool, .bool(false)),
        "history.recheck": (.enumeration(["weekly", "daily", "off"]), .string("weekly")),
        "sources.folder-claude": (.folder, .string("")),
        "sources.folder-codex": (.folder, .string("")),
        "sources.folder-hermes": (.folder, .string("")),
        "sources.folder-opencode": (.folder, .string("")),
    ]
    for section in sections {
        expected["display.section-" + section] = (.enumeration(["auto", "show", "hide"]), .string("auto"))
    }
    for id in ["context-milestones", "cache-high", "cache-critical", "cache-velocity", "limit-five-hour", "limit-weekly",
               "limit-fable", "done-claude", "done-codex", "done-hermes", "accomplished",
               "hook-blocks", "session-closed"] {
        expected["notifications." + id] = (.bool, .bool(true))
    }

    let ids = SettingsCatalog.all.map(\.id)
    akExpect(Set(ids).count == ids.count, "every setting id is unique")
    akExpect(ids.count == expected.count && Set(ids) == Set(expected.keys),
             "the catalogue holds exactly the expected settings; extra: \(Set(ids).subtracting(expected.keys).sorted()), missing: \(Set(expected.keys).subtracting(ids).sorted())")
    for spec in SettingsCatalog.all {
        guard let entry = expected[spec.id] else { continue }
        akExpect(spec.kind == entry.0, "\(spec.id) has the spec's type and allowed values")
        akExpect(spec.defaultValue == entry.1, "\(spec.id) defaults to \(entry.1.text)")
        akExpect(SettingsCatalog.pages.contains(spec.page), "\(spec.id) is on a known page")
        akExpect(spec.id.hasPrefix(spec.page + ".") || (spec.id == "peer.share-names" && spec.page == "network")
                 || (spec.id == "energy.saver" && spec.page == "display")
                 || (spec.id == "history.recheck" && spec.page == "projects"),
                 "\(spec.id) starts with its page name or is an explicit exception (peer label sharing, the #194 energy saver, the #205 history re-check)")
        akExpect(SettingsCatalog.spec(spec.id) == spec, "spec(\(spec.id)) finds it")
        akExpect(!spec.title.isEmpty && !spec.description.isEmpty, "\(spec.id) has a title and a description")
        // Section ids keep the dashboard's own camelCase raw values
        // (`display.section-otherPlans`); nothing else in an id varies.
        akExpect(spec.id.range(of: "^[a-z][a-zA-Z0-9.-]*$", options: .regularExpression) != nil
                 && !spec.id.contains(" ") && !spec.id.hasSuffix(".") && !spec.id.contains(".."), "\(spec.id) is dotted words")
        // Ids, titles and descriptions are printed by `settings list` and
        // spelled in the public docs; none may trip the privacy scan.
        for text in [spec.id, spec.title, spec.description] {
            for fragment in ReadOnlyPrivacyRules.forbiddenValueFragments {
                akExpect(!text.lowercased().contains(fragment.lowercased()),
                         "\(spec.id) never spells the private fragment \(fragment.debugDescription)")
            }
        }
    }
    akExpect(SettingsCatalog.pages == ["display", "providers", "notifications", "network", "pricing", "projects", "sources"],
             "the Settings pages are pinned in window order")
    for page in SettingsCatalog.pages {
        akExpect(SettingsCatalog.all.contains { $0.page == page }, "the \(page) page has settings")
    }
    akExpect(SettingsCatalog.sections == sections, "section ids are the dashboard's own sections, in their default order")
    akExpect(Set(["auto", "show", "hide"]) == Set(ActivitySourceVisibilityMode.allCases.map(\.rawValue)),
             "section modes are the app's own Show / Auto / Hide values")
    akExpect(SettingsCatalog.spec("display.nothing") == nil && SettingsCatalog.spec("") == nil, "unknown ids find nothing")

    // Every default parses back to itself, so `settings reset` and
    // `settings set <id> <default>` agree.
    for spec in SettingsCatalog.all {
        akExpect(SettingsCatalog.parse(spec.defaultValue.text, for: spec) == .success(spec.defaultValue),
                 "\(spec.id)'s default \(spec.defaultValue.text.debugDescription) parses back to itself")
    }

    // describe() rows: the documented JSON shape, and always encodable.
    guard let theme = SettingsCatalog.spec("display.theme"),
          let order = SettingsCatalog.spec("display.section-order"), let compact = SettingsCatalog.spec("display.compact"),
          let lan = SettingsCatalog.spec("network.other-mac.lan-address") else { akFail("catalogue lookups") }
    let row = SettingsCatalog.describe(theme, value: .string("standard"))
    akExpect(Set(row.keys) == ["id", "page", "title", "description", "type", "default", "value", "live", "allowed"],
             "a row carries id, page, title, description, type, default, value, live and allowed: \(row.keys.sorted())")
    akExpect(row["id"] as? String == "display.theme" && row["page"] as? String == "display" && row["type"] as? String == "enum"
             && row["default"] as? String == "retro" && row["value"] as? String == "standard" && row["live"] as? Bool == true
             && row["allowed"] as? [String] == ["standard", "retro"], "an enum row reads as documented")
    let unknown = SettingsCatalog.describe(compact, value: nil)
    akExpect(unknown["value"] is NSNull && unknown["type"] as? String == "bool" && unknown["allowed"] as? [String] == ["on", "off"]
             && unknown["default"] as? Bool == false, "a value the app could not read is null, never a guess")
    akExpect(SettingsCatalog.describe(order, value: .list(sections))["type"] as? String == "list"
             && SettingsCatalog.describe(lan, value: .string(""))["type"] as? String == "ip-address", "list and address types")
    let everything = SettingsCatalog.all.map { SettingsCatalog.describe($0, value: $0.defaultValue) }
        + SettingsCatalog.all.map { SettingsCatalog.describe($0, value: nil) }
    akExpect(ControlWire.jsonData(["settings": everything]) != nil, "every row encodes as JSON for `settings list --json`")
}

private func testAgentSettingsCatalogueParsing() {
    func spec(_ id: String) -> SettingSpec {
        guard let spec = SettingsCatalog.spec(id) else { akFail("no setting \(id)") }
        return spec
    }
    func accepts(_ id: String, _ text: String, _ value: SettingValue) {
        akExpect(SettingsCatalog.parse(text, for: spec(id)) == .success(value), "\(id) reads \(text.debugDescription) as \(value.text)")
    }
    func refuses(_ id: String, _ text: String) {
        guard case .failure(let failure) = SettingsCatalog.parse(text, for: spec(id)) else {
            akFail("\(id) refuses \(text.debugDescription)")
        }
        akExpect(failure.code == "invalid_value" && failure.exit == .usage, "\(id): a bad value is a usage error (exit 2)")
        akExpect(failure.message.contains(id), "\(id): the refusal names the setting")
    }

    // Booleans
    for text in ["on", "ON", "true", "True", "yes", "YES", "1", " on ", "on\n"] { accepts("display.compact", text, .bool(true)) }
    for text in ["off", "OFF", "false", "no", "No", "0", "\toff"] { accepts("display.compact", text, .bool(false)) }
    for text in ["", "maybe", "2", "onn", "enabled", "y", "-1"] { refuses("display.compact", text) }

    // Enumerations: any case in, the canonical spelling out.
    accepts("display.theme", "RETRO", .string("retro"))
    accepts("display.theme", " Standard ", .string("standard"))
    accepts("display.layout", "limitsfirst", .string("limitsFirst"))
    accepts("display.layout", "BYPROVIDER", .string("byProvider"))
    accepts("display.section-claude", "Hide", .string("hide"))
    accepts("pricing.catalog-source", "DOWNLOAD", .string("download"))
    for text in ["neon", "", "retro,standard", "limits first"] { refuses("display.theme", text) }
    refuses("display.layout", "limits first")
    refuses("display.section-claude", "visible")

    // Ordered lists: listed values first, the rest after them in default
    // order; case-insensitive; no repeats; nothing unknown.
    let sections = SettingsCatalog.sections
    accepts("display.section-order", "claude,codex",
            .list(["claude", "codex"] + sections.filter { !["claude", "codex"].contains($0) }))
    accepts("display.section-order", " CODEX , overview ", .list(["codex", "overview"] + sections.filter { !["codex", "overview"].contains($0) }))
    accepts("display.section-order", sections.reversed().joined(separator: ","), .list(sections.reversed()))
    accepts("display.section-order", "usagereports,,claude", .list(["usageReports", "claude"] + sections.filter { !["usageReports", "claude"].contains($0) }))
    for text in ["claude,claude", "claude,Claude", "claude,weather", "", " , ,", "claude;codex"] {
        refuses("display.section-order", text)
    }
    if case .success(.list(let completed)) = SettingsCatalog.parse("hermes", for: spec("display.section-order")) {
        akExpect(completed.count == sections.count && Set(completed) == Set(sections), "a completed order holds every section once")
    } else {
        akFail("a one-section order completes")
    }

    // Addresses: literal IPs only, each on its own network; empty clears.
    for text in ["192.168.1.20", "10.0.0.5", "172.16.0.1", "172.31.255.254", "[fd12:3456::1]"] {
        accepts("network.other-mac.lan-address", text, .string(text))
    }
    accepts("network.other-mac.lan-address", " 192.168.1.20 ", .string("192.168.1.20"))
    for text in ["100.101.102.103", "[fd7a:115c:a1e0::1]", "8.8.8.8", "172.32.0.1", "127.0.0.1", "studio.local",
                 "peer-mac", "010.0.0.1", "2130706433", "https://192.168.1.20", "192.168.1.20/x"] {
        refuses("network.other-mac.lan-address", text)
    }
    for text in ["100.101.102.103", "100.64.0.1", "100.127.255.254", "[fd7a:115c:a1e0::1]"] {
        accepts("network.other-mac.tailscale-address", text, .string(text))
    }
    for text in ["192.168.1.20", "100.128.0.1", "100.63.255.255", "8.8.8.8", "studio.tailnet.ts.net", "[fd12:3456::1]"] {
        refuses("network.other-mac.tailscale-address", text)
    }
    // A bare IPv6 literal is stored in the brackets the peer client needs;
    // the refusal text names these very ranges, so they must be accepted.
    accepts("network.other-mac.tailscale-address", "fd7a:115c:a1e0::1", .string("[fd7a:115c:a1e0::1]"))
    accepts("network.other-mac.tailscale-address", " fd7a:115c:a1e0::42 ", .string("[fd7a:115c:a1e0::42]"))
    accepts("network.other-mac.lan-address", "fd12:3456::1", .string("[fd12:3456::1]"))
    refuses("network.other-mac.lan-address", "fd7a:115c:a1e0::1")
    refuses("network.other-mac.tailscale-address", "fd12:3456::1")
    refuses("network.other-mac.tailscale-address", "2001:4860:4860::8888")
    refuses("network.other-mac.tailscale-address", "fe80::1%en0")
    akExpect(PeerRules.stateURL(forPeerAddress: "[fd7a:115c:a1e0::1]") != nil,
             "the bracketed form the setting stores is one the Other Mac client connects to")
    for id in ["network.other-mac.lan-address", "network.other-mac.tailscale-address"] {
        accepts(id, "", .string(""))
        accepts(id, "   ", .string(""))
    }

    // A refusal never echoes more than a short prefix of what was typed.
    let long = String(repeating: "x", count: 500)
    if case .failure(let failure) = SettingsCatalog.parse(long, for: spec("display.theme")) {
        akExpect(!failure.message.contains(String(repeating: "x", count: 81)), "a refusal quotes at most 80 characters")
    } else {
        akFail("a long bad value is refused")
    }

    // SettingValue's two faces.
    akExpect(SettingValue.bool(true).text == "on" && SettingValue.bool(false).text == "off", "booleans read back as on/off")
    akExpect(SettingValue.list(["a", "b"]).text == "a,b" && SettingValue.string("x").text == "x", "lists read back comma-separated")
    akExpect(SettingValue.bool(true).json as? Bool == true && SettingValue.list(["a"]).json as? [String] == ["a"]
             && SettingValue.string("x").json as? String == "x", "JSON forms are plain JSON values")
}

// MARK: - Command table

/// Every routed command id SPEC §4 lists, plus `commands` (design review).
private let akSpecCommandIDs: Set<String> = [
    "status", "sessions.list", "usage", "series", "limits", "balances", "pricing", "reports.list", "reports.show",
    "history", "peer.status", "access-log.list", "access-log.clear", "blob-world.status",
    "settings.list", "settings.get", "settings.set", "settings.reset", "network.status",
    "peer.address", "peer.key.set", "peer.key.remove",
    "keys.list", "keys.create", "keys.revoke", "keys.rename",
    "providers.list", "providers.directory", "providers.key.set", "providers.key.remove", "providers.refresh",
    "budgets.list", "budgets.set", "budgets.remove", "names.list", "names.set", "names.remove",
    "profiles.list", "profiles.archive", "profiles.unarchive",
    "projects.list", "projects.assign", "projects.unassign", "projects.group.create", "projects.group.rename", "projects.group.add", "projects.group.remove", "projects.group.delete", "projects.group.list",
    "backups.list", "backups.create", "backups.import", "backups.restore", "history.clear",
    "app.launch", "app.quit", "app.doctor", "app.version", "app.commands",
    // #192 parity: everything the UI does has a command.
    "cli.status", "cli.install", "cli.remove", "display.reset", "names.models.list", "names.models.set", "names.models.remove",
    "peer.key.retry", "peer.machines.list", "peer.machines.add", "peer.machines.remove", "peer.machines.set",
    // #200: Settings › Web dashboard › Open in browser.
    "dashboard.open",
    // #205: the scheduled full re-check (`history.recheck`), now.
    "history.recheck",
]

private func testAgentCommandTableResolvesEverySpelling() {
    let all = VisualizerCommands.all
    akExpect(Set(all.map(\.id)) == akSpecCommandIDs,
             "the command table holds exactly the spec's commands; extra: \(Set(all.map(\.id)).subtracting(akSpecCommandIDs).sorted()), missing: \(akSpecCommandIDs.subtracting(all.map(\.id)).sorted())")

    // Every spelling belongs to one command only, and resolves back to it.
    var owners: [[String]: String] = [:]
    for spec in all {
        for spelling in [spec.words] + spec.aliases {
            akExpect(!spelling.isEmpty, "\(spec.id) has no empty spelling")
            akExpect(spelling.allSatisfy { $0 == $0.lowercased() && !$0.hasPrefix("-") && !$0.isEmpty && !$0.contains(" ") },
                     "\(spelling) is lowercase words, never a flag")
            akExpect(owners[spelling] == nil, "\(spelling.joined(separator: " ")) belongs to one command only (\(owners[spelling] ?? "") and \(spec.displayName))")
            owners[spelling] = spec.displayName
            guard let match = VisualizerCommands.match(spelling) else { akFail("\(spelling) resolves") }
            akExpect(match.spec == spec && match.consumed == spelling.count,
                     "\(spelling.joined(separator: " ")) resolves to \(spec.displayName), got \(match.spec.displayName)")
            // A trailing value or flag never pulls in another command, unless
            // the longer spelling is itself a command (`peer` + `on`).
            for extra in ["on", "off", "lan", "status", "--json", "phone", "list"] {
                guard let longer = VisualizerCommands.match(spelling + [extra]) else { akFail("\(spelling) + \(extra) resolves") }
                let exact = (longer.consumed == spelling.count + 1)
                    && ([longer.spec.words] + longer.spec.aliases).contains(spelling + [extra])
                akExpect((longer.spec == spec && longer.consumed == spelling.count) || exact,
                         "\((spelling + [extra]).joined(separator: " ")) is either \(spec.displayName) plus a value, or a command of its own")
            }
        }
    }
    akExpect(VisualizerCommands.match([]) == nil && VisualizerCommands.match(["bogus"]) == nil
             && VisualizerCommands.match(["--json"]) == nil, "nothing, an unknown word or a flag resolves to no command")

    // Aliases and the longest-spelling rule.
    let aliasCases: [([String], String, Int)] = [
        (["keys"], "keys.list", 1), (["providers"], "providers.list", 1), (["peers"], "peer.status", 1),
        (["peer"], "peer.status", 1), (["network"], "network.status", 1), (["settings"], "settings.list", 1),
        (["budgets"], "budgets.list", 1), (["names"], "names.list", 1), (["backups"], "backups.list", 1),
        (["access-log", "list"], "access-log.list", 2), (["access-log"], "access-log.list", 1),
        (["peer", "key", "set"], "peer.key.set", 3), (["peer", "key", "remove"], "peer.key.remove", 3),
        (["keys", "create", "phone", "--scope", "dashboard"], "keys.create", 2),
        (["keys", "bogus"], "keys.list", 1),
    ]
    for (words, id, consumed) in aliasCases {
        let match = VisualizerCommands.match(words)
        akExpect(match?.spec.id == id && match?.consumed == consumed,
                 "\(words.joined(separator: " ")) → \(id) consuming \(consumed) (a leftover word is the parser's to refuse)")
    }
    let switches: [([String], String, String?)] = [
        (["network", "dashboard", "on"], "network.dashboard", nil),
        (["network", "dashboard", "lan", "on"], "network.dashboard.lan", nil),
        (["network", "dashboard", "tailscale", "off"], "network.dashboard.tailscale", nil),
        (["network", "dashboard", "tailscale-require-key", "on"], "network.dashboard.tailscale-require-key", nil),
        (["network", "other-mac", "on"], "network.other-mac", nil),
        (["network", "other-mac", "lan", "on"], "network.other-mac.share-lan", nil),
        (["network", "other-mac", "tailscale", "on"], "network.other-mac.share-tailscale", nil),
        (["network", "blob-world", "off"], "network.blob-world", nil),
        (["network", "require-key", "on"], "network.require-key-on-this-mac", nil),
        (["peer", "on"], "network.other-mac", "on"),
        (["peer", "off"], "network.other-mac", "off"),
    ]
    for (words, setting, value) in switches {
        guard let match = VisualizerCommands.match(words) else { akFail("\(words) resolves") }
        akExpect(match.spec.id == "settings.set" && match.spec.fixedArgs["id"] == setting && match.spec.fixedArgs["value"] == value,
                 "\(words.joined(separator: " ")) sets \(setting) (longest spelling wins)")
    }

    // Each example resolves to its own command.
    for spec in all {
        guard let example = spec.example else { continue }
        guard let range = example.range(of: VisualizerCommands.programName + " ") else { akFail("\(spec.id)'s example runs visualizer") }
        let words = example[range.upperBound...].split(separator: " ").map(String.init)
        let match = VisualizerCommands.match(words)
        akExpect(match?.spec == spec, "the example \(example.debugDescription) resolves to \(spec.displayName)")
    }

    // Group help lists every top-level word once.
    let top = VisualizerCommands.topLevelWords
    akExpect(Set(top).count == top.count, "top-level words are listed once")
    akExpect(Set(top) == Set(all.flatMap { ([$0.words] + $0.aliases).map { $0[0] } }), "every first word is a top-level word")
    for group in CLICommandSpec.Group.allCases {
        akExpect(all.contains { $0.group == group }, "the \(group.rawValue) group has commands")
    }
    akExpect(VisualizerCommands.programName == "visualizer" && VisualizerCommands.jsonSchema == "visualizer-cli/1",
             "program name and JSON schema tag are pinned")
}

private func testAgentCommandTableLegacyRouting() {
    // #192: `visualizer-api` no longer has its own HTTP commands. The bundled
    // file keeps its name but runs the full CLI, so an old script that typed
    // `visualizer-api usage ...` gets the full CLI's `usage`.
    akExpect(VisualizerCommands.match(["usage"]) != nil && VisualizerCommands.match(["pricing"]) != nil
             && VisualizerCommands.match(["reports", "list"]) != nil, "the old questions are full-CLI commands")
    akExpect(VisualizerCommands.match(["overview"]) == nil, "the old visualizer-api-only overview is gone")
    akExpect(VisualizerCommands.all.contains { $0.id == "cli.status" } && VisualizerCommands.all.contains { $0.id == "cli.install" }
             && VisualizerCommands.all.contains { $0.id == "cli.remove" }, "visualizer cli status|install|remove exist")
}

private func testAgentCommandTableFlagsAndSettings() {
    let all = VisualizerCommands.all

    // Routing: `launch` and `commands` never reach the app; doctor and
    // version run without it but ask it for its own facts when it is up.
    akExpect(VisualizerCommands.clientOnlyIDs == ["app.launch", "app.commands"], "only launch and commands are client-only")
    var unique: [String] = []
    for spec in all where !unique.contains(spec.id) { unique.append(spec.id) }
    akExpect(VisualizerCommands.routedIDs == unique.filter { !VisualizerCommands.clientOnlyIDs.contains($0) },
             "routedIDs is every command id once, in table order, without the client-only ones")
    akExpect(VisualizerCommands.routedIDs.filter { $0 == "settings.set" }.count == 1, "settings.set is routed once for all its spellings")
    akExpect(["app.doctor", "app.version", "app.quit", "keys.create"].allSatisfy(VisualizerCommands.routedIDs.contains),
             "doctor, version, quit and key commands reach the app")
    akExpect(Set(all.filter(\.clientOnly).map(\.id)) == ["app.launch", "app.doctor", "app.version", "app.commands"],
             "the commands that work without the app are launch, doctor, version and commands")
    akExpect(VisualizerCommands.clientOnlyIDs.allSatisfy { id in all.first { $0.id == id }?.clientOnly == true },
             "a never-routed command is marked client-only")

    // Destructive commands need --yes; secrets come from stdin only.
    akExpect(Set(all.filter(\.destructive).map(\.id))
             == ["access-log.clear", "peer.key.remove", "keys.revoke", "providers.key.remove", "backups.restore", "history.clear",
                 "display.reset", "peer.machines.remove", "cli.remove"],
             "the destructive commands are pinned")
    let secretCommands = all.filter(\.secretFromStdin)
    akExpect(Set(secretCommands.map(\.id)) == ["peer.key.set", "providers.key.set"], "only the two key-saving commands read a secret")
    for spec in secretCommands {
        akExpect(spec.options.contains { $0.name == "from-file" }, "\(spec.id) can read its secret from a file")
        akExpect(!spec.arguments.contains { ["key", "secret", "token", "value"].contains($0.name) }, "\(spec.id) never takes the secret on argv")
    }
    for spec in all {
        for option in spec.options {
            akExpect(!["key", "secret", "token", "password", "api-key"].contains(option.name), "\(spec.id) has no --\(option.name) secret flag")
            akExpect(!option.name.hasPrefix("-") && !["json", "socket", "yes", "help"].contains(option.name),
                     "\(spec.id)'s --\(option.name) does not shadow a global flag")
        }
        akExpect(Set(spec.options.map(\.name)).count == spec.options.count, "\(spec.id) lists each option once")
        akExpect(!spec.summary.isEmpty, "\(spec.id) has a summary for --help")
    }
    guard let create = all.first(where: { $0.id == "keys.create" }),
          let scope = create.options.first(where: { $0.name == "scope" }) else { akFail("keys create --scope") }
    akExpect(scope.repeatable && scope.choices == AccessKeyScope.allCases.map(\.rawValue)
             && scope.choices?.allSatisfy { AccessKeyScope.parse($0) != nil } == true, "--scope offers exactly the key scopes")
    akExpect(create.options.contains { $0.name == "expires" }, "keys create takes --expires")
    akExpect(all.first { $0.id == "settings.list" }?.options.first { $0.name == "page" }?.choices == SettingsCatalog.pages,
             "settings list --page offers the catalogue's pages")
    akExpect(all.first { $0.id == "settings.reset" }?.options.first { $0.name == "page" }?.choices == SettingsCatalog.pages,
             "settings reset --page offers the catalogue's pages")

    // Every setting a command's words imply exists, is a switch, and the
    // implied value parses.
    for spec in all where !spec.fixedArgs.isEmpty {
        akExpect(spec.id == "settings.set", "only settings.set spellings carry implied arguments (\(spec.displayName))")
        guard let id = spec.fixedArgs["id"], let setting = SettingsCatalog.spec(id) else {
            akFail("\(spec.displayName) names a setting that exists: \(spec.fixedArgs)")
        }
        akExpect(setting.kind == .bool, "\(spec.displayName) switches a boolean setting")
        if let value = spec.fixedArgs["value"] {
            akExpect((try? SettingsCatalog.parse(value, for: setting).get()) != nil, "\(spec.displayName)'s implied value parses")
        } else {
            akExpect(spec.arguments.map(\.name) == ["value"] && spec.arguments.first?.choices == VisualizerCommands.onOff,
                     "\(spec.displayName) takes on or off")
            for value in VisualizerCommands.onOff {
                akExpect((try? SettingsCatalog.parse(value, for: setting).get()) != nil, "\(spec.displayName) \(value) parses")
            }
        }
        akExpect(Set(spec.fixedArgs.keys).isSubset(of: ["id", "value"]), "implied arguments are only id and value")
    }
    // The network shortcuts cover every network switch the spec names.
    let switched = Set(all.compactMap { $0.fixedArgs["id"] })
    akExpect(switched == ["network.dashboard", "network.dashboard.lan", "network.dashboard.tailscale", "network.dashboard.tailscale-require-key", "network.other-mac",
                          "network.other-mac.share-lan", "network.other-mac.share-tailscale", "network.blob-world",
                          "network.require-key-on-this-mac", "network.dashboard.lan-require-key",
                          "network.other-mac.lan-require-key", "network.other-mac.tailscale-require-key"],
             "the network shortcuts are pinned: \(switched.sorted())")

    // Exit codes: the read-only CLI's codes keep their meaning.
    akExpect(VisualizerExit.allCases.map(\.rawValue) == [0, 1, 2, 3, 4, 5, 6], "exit codes 0–6")
    akExpect(VisualizerExit.allCases.allSatisfy { !$0.explanation.isEmpty }, "every exit code is explained")
}

/// A copy opened while the previous one was still quitting found the list
/// locked. It must not stay locked out (every network address closed) until
/// the next restart: it keeps trying, and takes the list over within the
/// retry interval once the owner lets go, starting from the owner's last file.
private func testAgentKeyLockedOutStoreTakesOverWhenTheOwnerQuits() {
    akWithTempRoot { root in
        let directory = root.appendingPathComponent("live")
        let clock = AKClock()
        let first = akStore(directory, clock)
        akCreate(first, "phone", [.dashboard])
        let second = akStore(directory, clock)
        akExpect(!second.isAvailable && !second.hasValidKey(for: .dashboard), "locked out while the owner runs")
        let laptop = akCreate(first, "laptop", [.peer])
        first.close()
        akExpect(!second.isAvailable, "no retry before the interval has passed")
        clock.advance(AccessKeyStore.ownershipRetryInterval + 1)
        akExpect(second.hasValidKey(for: .dashboard) && second.isAvailable && second.recoveryNote == nil,
                 "after the owner quits, the locked-out store takes the list over")
        akExpect(second.verify(laptop.secret, scope: .peer).identity != nil,
                 "and reads the owner's last file, including the key made just before it quit")
        akExpect(second.migrateLegacy(.peer, isStored: { akFail("a store that took over never imports an old token") },
                                      read: { nil }) == .alreadyDone,
                 "a store that took over imports no old token")
        akCreate(second, "tablet", [.dashboard])
        let third = akStore(directory, clock)
        akExpect(!third.isAvailable, "the new owner now holds the lock in turn")
        second.close()
        third.close()
        let closedStore = akStore(directory, clock)
        closedStore.close()
        clock.advance(AccessKeyStore.ownershipRetryInterval + 1)
        akExpect(!closedStore.isAvailable, "a store closed on purpose never takes the list back")
    }
}

/// The two "legacy handled" markers are kept in step both ways: a key file
/// made again after a loss regains the marker the defaults kept, so losing
/// the defaults later cannot re-import this Mac's outbound Other Mac key.
private func testAgentKeyLegacyMarkersStayInStepBothWays() {
    akWithTempRoot { root in
        let directory = root.appendingPathComponent("live")
        let clock = AKClock()
        // A file written with no marker (as after a loss and a new key).
        let plain = akStore(directory, clock)
        akCreate(plain, "phone", [.dashboard])
        plain.close()
        akExpect((akDocument(directory)["legacyImported"] as? [String: Bool])?["peer"] != true, "the file starts without a peer marker")
        let markers = AKMarkers()
        markers.setHandled(.peer)
        let owner = AccessKeyStore(directory: directory, now: clock.now, legacyMarkers: markers)
        akExpect((akDocument(directory)["legacyImported"] as? [String: Bool])?["peer"] == true,
                 "loading with the defaults marker writes it back into the file")
        owner.close()
        // Defaults lost now: the file alone still says handled.
        let afterLoss = akStore(directory, clock)
        akExpect(afterLoss.migrateLegacy(.peer, isStored: { akFail("no Keychain read once handled") },
                                         read: { "vz-k7mq2x-9tdr4h-a3wn8e-p5vc6j" }) == .alreadyDone,
                 "with the defaults gone, the file's marker keeps the outbound key from being imported")
        afterLoss.close()
    }
}
