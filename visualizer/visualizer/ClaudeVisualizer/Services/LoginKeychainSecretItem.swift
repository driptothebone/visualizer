import Foundation
import Security
import ClaudeVisualizerCore

/// One fixed login-keychain generic-password item — the raw backend only
/// (s129/F-124). The DeepSeek API key and the OpenRouter management key each
/// use one of these; the app reaches both through `CachedSecretStore` (Core),
/// which reads an item's data at most once per process and answers "is a key
/// stored?" with `itemExists`, which never touches the data.
///
/// This is the ONLY app file that reads keychain data. A new stored key is a
/// new `LoginKeychainSecretItem(service:account:keyName:)` wrapped in a
/// `CachedSecretStore`, never a second keychain implementation.
final class LoginKeychainSecretItem: SecretItemBackend, @unchecked Sendable {
    // File-based Keychain interaction policy is process-wide. Every operation
    // in this sole backend uses the same lock, so a user-requested write cannot
    // race a temporarily non-interactive read. This changes no item ACLs.
    private static let keychainLock = NSLock()
    let service: String
    let account: String
    /// Plain-language name for error messages ("DeepSeek key").
    let keyName: String

    init(service: String, account: String, keyName: String) {
        self.service = service
        self.account = account
        self.keyName = keyName
    }

    typealias StoreError = SecretStoreError

    private func failure(_ status: OSStatus) -> StoreError {
        status == errSecUserCanceled || status == errSecAuthFailed || status == errSecInteractionNotAllowed
            ? .notAllowed(keyName: keyName)
            : .status(status)
    }

    /// Presence only: asks for the item's ATTRIBUTES, never its data. On the
    /// login keychain an attribute read is not gated by the item's access
    /// control, so this never shows the keychain password prompt (s129).
    func itemExists() throws -> Bool {
        var query = baseQuery()
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        var item: CFTypeRef?
        let status = copyMatchingWithoutInteraction(query, result: &item)
        switch status {
        case errSecSuccess: return true
        case errSecItemNotFound: return false
        default: throw failure(status)
        }
    }

    /// The ONE call that reads a key's data. Automatic reads never present an
    /// authentication dialog: a saved item's build-specific access restriction
    /// must fail closed, not suspend app startup or the main actor. The store
    /// keeps permission-required distinct from missing and never replaces it.
    /// Only `CachedSecretStore.secret()` calls this method.
    func readSecret() throws -> String? {
        var query = baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        var item: CFTypeRef?
        let status = copyMatchingWithoutInteraction(query, result: &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw failure(status) }
        return String(data: data, encoding: .utf8)
    }

    /// A save always leaves an item the RUNNING build created (#231): the
    /// existing item is removed and a new one added, never updated in place.
    /// An update keeps the old item's access list, so a key saved over an
    /// item another build created would be written but stay unreadable, and
    /// only the in-memory copy would hide that until the next restart.
    ///
    /// A removal that fails for any reason but "not found" stops the save
    /// and leaves the old item as it was. An add that fails after the removal
    /// leaves NO item: the error is thrown, and `CachedSecretStore` drops its
    /// copy, so presence is answered by the Keychain again. Access lists and
    /// partition lists are never touched: the new item gets the default
    /// access of the build that adds it.
    func writeSecret(_ value: String) throws {
        Self.keychainLock.lock()
        defer { Self.keychainLock.unlock() }
        let query = baseQuery()
        let removeStatus = SecItemDelete(query as CFDictionary)
        guard removeStatus == errSecSuccess || removeStatus == errSecItemNotFound else {
            throw failure(removeStatus)
        }

        var add = query
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        guard addStatus == errSecSuccess else { throw failure(addStatus) }
    }

    func deleteSecret() throws {
        Self.keychainLock.lock()
        defer { Self.keychainLock.unlock() }
        let status = SecItemDelete(baseQuery() as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw failure(status)
        }
    }

    /// Per-query authentication UI flags alone do not suppress every legacy
    /// file-keychain ACL prompt. Disable interaction for this process only for
    /// the serialized query, then restore its prior setting on every result.
    private func copyMatchingWithoutInteraction(_ query: [String: Any], result: UnsafeMutablePointer<CFTypeRef?>) -> OSStatus {
        Self.keychainLock.lock()
        defer { Self.keychainLock.unlock() }
        var allowed: DarwinBoolean = false
        let getStatus = SecKeychainGetUserInteractionAllowed(&allowed)
        guard getStatus == errSecSuccess else { return getStatus }
        let setStatus = SecKeychainSetUserInteractionAllowed(false)
        guard setStatus == errSecSuccess else { return setStatus }
        let readStatus = SecItemCopyMatching(query as CFDictionary, result)
        let restoreStatus = SecKeychainSetUserInteractionAllowed(allowed.boolValue)
        return restoreStatus == errSecSuccess ? readStatus : restoreStatus
    }

    /// The login (file-based) keychain, NOT the Data Protection keychain: the
    /// latter answers `errSecMissingEntitlement` (-34018) to any build that is
    /// not signed by an Apple team with a keychain-access-groups entitlement,
    /// which the ad-hoc-signed Visualizer never is — so "Save key" could never
    /// succeed. The login keychain still keeps the key on this Mac only
    /// (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`, never synchronizable),
    /// encrypted at rest and gated by the item's access control. An ad-hoc
    /// rebuild changes the code identity (its cdhash). Existing items may pin
    /// that hash even with a stable self-signed publisher certificate. Reads
    /// therefore request no authentication UI and report approval-required;
    /// they never modify access controls or silently recreate a denied item.
    /// Only a save the person asks for replaces an item (`writeSecret`).
    private func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }
}

/// Refuses every HTTP redirect, so a fixed balance endpoint can never be
/// bounced — with the bearer key — somewhere else.
final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let shared = NoRedirectDelegate()

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
