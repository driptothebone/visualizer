import ClaudeVisualizerCore
import Foundation
import Glibc

/// The collector's one data folder: the key list (`access-keys.json`), the
/// access log, `collector-settings.json`, `state.json` and `control.sock`.
///
/// `$XDG_DATA_HOME/visualizer` by default (`LinuxDataDirectory`); tests and
/// isolated runs pass their own with `--data-dir`. Owner-only (0700): it is
/// created that way, an existing folder is made 0700, and a folder (or an
/// ancestor) that another user could write is refused by `SecureDirectory`.
public enum CollectorDataFolder {
    public static let stateFileName = "state.json"
    public static let settingsFileName = "collector-settings.json"
    public static let accessLogPath = "access-log/events.json"

    /// Held with an exclusive `flock` by the running daemon, from the start of
    /// `start()` until `stop()` has made publication impossible. It is the
    /// daemon's own ownership of the folder, taken before anything is
    /// removed, written or bound (the key list has its own lock).
    public static let lockFileName = "collector.lock"

    public enum Ownership {
        case owned(Int32)
        case heldElsewhere
        case failed
    }

    /// One non-blocking try to own the folder. The descriptor is returned
    /// open; closing it (or exiting) releases the lock.
    public static func takeOwnership(of url: URL) -> Ownership {
        guard let folder = try? SecureDirectory(url.standardizedFileURL, create: false) else { return .failed }
        let descriptor = openat(folder.descriptor, lockFileName, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return .failed }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1 else {
            close(descriptor)
            return .failed
        }
        var result = flock(descriptor, LOCK_EX | LOCK_NB)
        while result != 0 && errno == EINTR { result = flock(descriptor, LOCK_EX | LOCK_NB) }
        if result == 0 { return .owned(descriptor) }
        let busy = errno == EWOULDBLOCK
        close(descriptor)
        return busy ? .heldElsewhere : .failed
    }

    public struct Unavailable: Error, Equatable {
        public let message: String
    }

    /// The default folder for this user.
    public static func defaultURL(environment: [String: String] = ProcessInfo.processInfo.environment,
                                  home: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)) -> URL {
        LinuxDataDirectory.url(environment: environment, home: home)
    }

    /// Creates the folder (and missing parents) owner-only, or makes an
    /// existing one 0700. Throws when it is not this user's private folder.
    public static func prepare(_ url: URL) throws {
        let directory: SecureDirectory
        do {
            // Creates each missing folder on the way 0700 (XDG's
            // `~/.local/share` may not exist yet on a fresh account).
            directory = try SecureDirectory(url.standardizedFileURL, create: true)
        } catch {
            throw Unavailable(message: "the data folder is missing or not private to this user (no folder on its path may be writable by others)")
        }
        var info = stat()
        guard fstat(directory.descriptor, &info) == 0, info.st_uid == geteuid() else {
            throw Unavailable(message: "the data folder belongs to another user")
        }
        guard fchmod(directory.descriptor, 0o700) == 0 else {
            throw Unavailable(message: "the data folder could not be made private (0700)")
        }
    }
}
