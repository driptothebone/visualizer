import Foundation

/// Classifies optional directory reads without relying on Swift's typed
/// `CocoaError` catch, because Foundation commonly bridges FileManager failures
/// as `NSError` values.
public enum OptionalDirectoryAuthority {
    public static func isVerifiedMissing(_ error: Error) -> Bool {
        let bridged = error as NSError
        return bridged.domain == NSCocoaErrorDomain
            && bridged.code == NSFileReadNoSuchFileError
    }
}
