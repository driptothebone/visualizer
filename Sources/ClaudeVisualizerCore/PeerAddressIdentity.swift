import Foundation

// MARK: - Which machine answered, and where (#222, PR #226 round 1)

/// One machine's usage identity as Settings' Save may use it: the wire
/// `installationID` of a usage document, the address that served it, and the
/// row's two addresses when it was read.
///
/// An identity is never attached to a row by connection id alone. It counts
/// for a row only while the address that answered is still one of that row's
/// addresses (`PeerAddressSave.counts`), and a remembered one is dropped as
/// soon as the row's addresses change (`remembered(lan:tailscale:)`).
/// Memory only; nothing is written.
public struct PeerAddressIdentity: Equatable, Sendable {
    /// What one usage-document request gave: the identity and the address
    /// that served it (as it was dialled).
    public struct Answer: Equatable, Sendable {
        public let installation: String
        public let address: String

        public init(installation: String, address: String) {
            self.installation = installation
            self.address = address
        }
    }

    public let installation: String
    /// The address that served the document, as it was dialled.
    public let answeredAddress: String
    /// The row's addresses when the document was read.
    public let lanAddress: String
    public let tailscaleAddress: String

    public init(_ answer: Answer, lanAddress: String, tailscaleAddress: String) {
        installation = answer.installation
        answeredAddress = answer.address
        self.lanAddress = lanAddress
        self.tailscaleAddress = tailscaleAddress
    }

    /// This identity while the row still has exactly the addresses it was
    /// read at; nil once either changed (or was cleared).
    public func remembered(lan: String, tailscale: String) -> PeerAddressIdentity? {
        lan == lanAddress && tailscale == tailscaleAddress ? self : nil
    }
}
