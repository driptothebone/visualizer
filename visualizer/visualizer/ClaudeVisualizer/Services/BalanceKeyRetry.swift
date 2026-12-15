import Foundation

/// #123: after an update, macOS can stop this build from reading a saved
/// balance key until the person approves it in Keychain Access. A retry only
/// repeats each reader's existing non-interactive read; it never asks for or
/// grants access, and never touches the stored key.
@MainActor
protocol BalanceKeyRereading: AnyObject {
    /// The key exists but the last data read was refused.
    var keyNeedsApproval: Bool { get }
    var isRefreshing: Bool { get }
    /// The reader's own refresh: reads the key without UI, then the balance.
    func refresh()
}

extension DeepSeekBalanceCoordinator: BalanceKeyRereading {
    var keyNeedsApproval: Bool {
        if case .unavailable = credentialState { return true }
        return false
    }
}

extension OpenRouterAccountCoordinator: BalanceKeyRereading {
    /// Only the management key. Hermes profile spend has its own keys and
    /// its own refresh, which a retry never starts.
    var keyNeedsApproval: Bool {
        if case .unavailable = credentialState { return true }
        return false
    }
}

enum BalanceKeyRetry {
    enum Outcome: Equatable {
        case checking, recovered, stillUnavailable, missing, readFailed
    }

    /// The optional balance keys that currently need approval and are not
    /// already being read, in overview order. Nothing else is ever a target.
    static func targets(_ accounts: [ProviderAccountPresentation]) -> [ProviderPage] {
        accounts.filter(\.canRetryKey).compactMap(\.page)
    }

    /// Re-checks each reader at the moment of the tap, so a stale overview or
    /// a double tap never starts a second read or retries a healthy reader.
    /// Returns the pages whose read actually started.
    @MainActor
    @discardableResult
    static func run(_ pages: [ProviderPage], deepSeek: BalanceKeyRereading,
                    openRouter: BalanceKeyRereading) -> [ProviderPage] {
        var started: [ProviderPage] = []
        for page in [ProviderPage.deepSeek, .openRouter] where pages.contains(page) {
            let reader = page == .deepSeek ? deepSeek : openRouter
            guard reader.keyNeedsApproval, !reader.isRefreshing else { continue }
            reader.refresh()
            started.append(page)
        }
        return started
    }
}
