import Foundation

/// Explicit, non-interactive recovery for the outbound Other Mac key. No timer,
/// automatic retries, permission changes or replacement credentials live here.
/// The backend must forbid authentication UI, including on user-requested retry.
public final class PeerCredentialRecovery {
    public enum Status: String, Equatable, Sendable {
        case missing
        case ready
        case approvalNeeded = "approval_needed"
        case unavailable
    }

    private let store: CachedSecretStore
    private var presence: Result<Bool, SecretStoreError> = .success(false)
    private var failure: SecretStoreError?
    public private(set) var status: Status = .missing
    public private(set) var token: String?
    /// Unknown presence is not absence. This is deliberately separate from ready.
    public var stored: Bool { (try? presence.get()) ?? true }
    public var errorMessage: String? { failure?.localizedDescription }

    public init(store: CachedSecretStore) { self.store = store }

    public func reload() {
        token = nil
        failure = nil
        presence = .failure(.unavailable)
        do {
            let exists = try store.isStored()
            presence = .success(exists)
            guard exists else { status = .missing; return }
            guard let value = try store.secret() else { throw SecretStoreError.unavailable }
            token = value
            status = .ready
        } catch {
            let safe = SecretStoreError.safe(error)
            failure = safe
            // A presence failure remains unknown, never a claim of no key.
            if case .failure = presence { presence = .failure(safe) }
            if case .notAllowed = safe { status = .approvalNeeded }
            else { status = .unavailable }
        }
    }

    /// Memory-only results for the existing one-time legacy migration. A denied
    /// read throws: it must never be imported as a missing token.
    public func isStored() throws -> Bool { try presence.get() }
    public func secret() throws -> String? {
        if let failure { throw failure }
        return token
    }

    /// A save removes the old item before it adds the new one (#231), so a
    /// failed save can leave no item at all. The old token is never kept;
    /// presence is asked again (attributes only, never the data), so a key
    /// that is gone reads as missing instead of stored-but-unavailable.
    public func save(_ value: String) throws {
        do { try store.save(value) }
        catch {
            invalidate(error)
            if (try? store.isStored()) == false {
                presence = .success(false)
                status = .missing
            }
            throw SecretStoreError.safe(error)
        }
    }

    public func delete() throws {
        do { try store.delete() }
        catch { invalidate(error); throw SecretStoreError.safe(error) }
    }

    private func invalidate(_ error: Error) {
        token = nil
        let safe = SecretStoreError.safe(error)
        presence = .failure(safe)
        failure = safe
        if case .notAllowed = safe { status = .approvalNeeded }
        else { status = .unavailable }
    }
}
