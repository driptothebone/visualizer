#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// The `visualizer` command in `~/.local/bin` (#192: on by default).
///
/// The app links its bundled tool there by itself at launch, so an agent or a
/// person can use `visualizer` without a Settings click. Every rule about that
/// one link lives here, in Core, so the app, `visualizer cli …` and the tests
/// (with a temporary home folder) all follow the same rules:
///
/// * the link is made only where the path is free or already this app's own
///   link; a file or link that belongs to another program is never replaced,
///   removed or followed;
/// * a link counts as visualizer's own only when it points at this app's
///   bundled tool, or into an app bundle whose Info.plist names visualizer's
///   bundle identifier (`VisualizerLaunchTarget.bundleIdentifier`). The
///   `*.app/Contents/Resources/visualizer-api` path shape alone proves
///   nothing, so a link into an unrelated app, or into a bundle that is gone
///   and cannot be checked, is another program's and is left alone;
/// * a link into another copy of visualizer (an older download, a build in
///   another folder) is replaced at launch only when that copy's tool is gone;
///   Reinstall (`visualizer cli install`) replaces it on request;
/// * a person who removed the link (Settings › Remove, `visualizer cli remove`)
///   is remembered, and launch does not bring it back until they reinstall;
/// * nothing here can fail the launch: every outcome is a value.
///
/// Before #192 the tool was also linked as `visualizer-api`, the read-only
/// HTTP API's name. That API is retired; launch removes such a link when it
/// points into a visualizer.app (and leaves any other file alone).
public struct CommandLineToolLink {
    /// The command's name in `~/.local/bin`.
    public static let name = "visualizer"
    /// The name the retired read-only API's tool was linked under.
    public static let retiredName = "visualizer-api"
    /// Where the link lives, relative to the home folder.
    public static let folderRelativePath = ".local/bin"
    /// The defaults key that remembers a deliberate removal.
    public static let removedByUserDefaultsKey = "commandLineToolRemovedByUser"

    /// What is at `~/.local/bin/visualizer` now.
    public enum State: Equatable, Sendable {
        /// This app's own link.
        case linked
        /// A link into another copy of visualizer.app, proven by that bundle's
        /// Info.plist. `present` is false when that copy's tool no longer
        /// exists while its bundle still names visualizer. (A dangling link
        /// into a bundle that is gone cannot be proven ours: it is `foreign`.)
        case otherCopy(app: URL, present: Bool)
        /// Nothing there.
        case missing
        /// A file, folder or link that is not visualizer's. Never touched.
        case foreign

        /// The stable word `visualizer cli status --json` prints.
        public var code: String {
            switch self {
            case .linked: return "linked"
            case .otherCopy: return "other_copy"
            case .missing: return "missing"
            case .foreign: return "foreign"
            }
        }
    }

    /// What an install or a launch did.
    public enum Change: String, Equatable, Sendable {
        case linked
        case alreadyLinked = "already_linked"
        case replacedOtherCopy = "replaced_other_copy"
        /// Launch only: another copy's working link was left in place.
        case keptOtherCopy = "kept_other_copy"
        case leftForeign = "left_foreign"
        /// Launch only: the person removed the link; it stays removed.
        case skippedRemovedByUser = "skipped_removed_by_user"
        case sourceUnavailable = "source_unavailable"
        case failed
    }

    /// What a removal did.
    public enum Removal: String, Equatable, Sendable {
        case removed
        case notLinked = "not_linked"
        case leftForeign = "left_foreign"
        case failed
    }

    public let home: URL
    /// The bundled tool (`<app>/Contents/Resources/visualizer-api`), or nil
    /// when this build has none (a plain Xcode or `swift build` run).
    public let source: URL?
    /// The `CFBundleIdentifier` of an `.app` folder, or nil when it cannot be
    /// read. Injectable so tests need no real bundle reader.
    public let bundleIdentifier: @Sendable (URL) -> String?

    public init(home: URL, source: URL?,
                bundleIdentifier: @escaping @Sendable (URL) -> String? = CommandLineToolLink.readBundleIdentifier) {
        self.home = home
        self.source = source
        self.bundleIdentifier = bundleIdentifier
    }

    /// Reads `<app>/Contents/Info.plist`.
    public static func readBundleIdentifier(_ app: URL) -> String? {
        VisualizerCLILocal.readBundleInfo(app)?.identifier
    }

    public var folder: URL { home.appendingPathComponent(Self.folderRelativePath, isDirectory: true) }
    public var link: URL { folder.appendingPathComponent(Self.name) }
    public var retiredLink: URL { folder.appendingPathComponent(Self.retiredName) }

    /// `~/.local/bin/visualizer`, as every message shows it.
    public static let displayPath = "~/.local/bin/visualizer"

    // MARK: Reading

    public func state() -> State { state(of: link) }

    func state(of url: URL) -> State {
        let fileManager = FileManager.default
        if let destination = try? fileManager.destinationOfSymbolicLink(atPath: url.path) {
            let target = Self.absolute(destination, relativeTo: url.deletingLastPathComponent())
            if let source, Self.samePath(target, source.path) { return .linked }
            // Affirmative ownership only: the bundle must say it is visualizer.
            // A path that merely looks like one, or a bundle that is gone, is
            // another program's.
            if let app = VisualizerLaunchTarget.enclosingApp(ofExecutable: target),
               bundleIdentifier(app) == VisualizerLaunchTarget.bundleIdentifier {
                return .otherCopy(app: app, present: fileManager.isExecutableFile(atPath: target))
            }
            return .foreign
        }
        // Not a link: anything at all there (a file, a folder, something this
        // user may not even read) is another program's.
        if (try? fileManager.attributesOfItem(atPath: url.path)) != nil { return .foreign }
        var info = stat()
        if lstat(url.path, &info) == 0 { return .foreign }
        // ENOTDIR: `~/.local/bin` itself is not a folder; nothing is linked,
        // and making the link will fail without touching that file.
        return errno == ENOENT || errno == ENOTDIR ? .missing : .foreign
    }

    // MARK: Changing

    /// Links `~/.local/bin/visualizer` to this app's tool. `replacingOtherCopy`
    /// is true for a request (Reinstall, `cli install`); launch passes false
    /// and replaces another copy's link only when it is dangling.
    public func install(replacingOtherCopy: Bool) -> Change {
        guard let source, FileManager.default.isExecutableFile(atPath: source.path) else { return .sourceUnavailable }
        switch state() {
        case .linked:
            return .alreadyLinked
        case .foreign:
            return .leftForeign
        case .otherCopy(_, let present):
            guard replacingOtherCopy || !present else { return .keptOtherCopy }
            guard unlinkIfStill(link, otherCopy: true) else { return .failed }
            return createLink(source) == .linked ? .replacedOtherCopy : .failed
        case .missing:
            return createLink(source)
        }
    }

    /// Removes the link when it is visualizer's (this copy's or another's).
    public func remove() -> Removal {
        switch state() {
        case .missing: return .notLinked
        case .foreign: return .leftForeign
        case .linked: return unlinkIfStill(link, otherCopy: false) ? .removed : .failed
        case .otherCopy: return unlinkIfStill(link, otherCopy: true) ? .removed : .failed
        }
    }

    /// Removes the retired `visualizer-api` link when it points at this app's
    /// tool or into a bundle that names visualizer. True when one was removed.
    @discardableResult
    public func removeRetiredLink() -> Bool {
        switch state(of: retiredLink) {
        case .linked: return unlinkIfStill(retiredLink, otherCopy: false)
        case .otherCopy: return unlinkIfStill(retiredLink, otherCopy: true)
        case .missing, .foreign: return false
        }
    }

    private func createLink(_ source: URL) -> Change {
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            return .failed
        }
        // symlink(2) never replaces an existing name: if something appeared
        // since `state()`, this fails and that file is left alone.
        do {
            try fileManager.createSymbolicLink(atPath: link.path, withDestinationPath: source.path)
            return .linked
        } catch {
            return state() == .linked ? .alreadyLinked : (state() == .foreign ? .leftForeign : .failed)
        }
    }

    /// Unlinks `url` only if it is STILL a visualizer link of the same kind
    /// (checked again right before, so a file put there meanwhile is kept).
    /// `unlink(2)` removes the link itself, never what it points to, and
    /// never a folder.
    private func unlinkIfStill(_ url: URL, otherCopy: Bool) -> Bool {
        switch state(of: url) {
        case .linked where !otherCopy, .otherCopy where otherCopy: break
        default: return false
        }
        return unlink(url.path) == 0
    }

    // MARK: Launch

    /// What the app does at every launch: unless the person removed it, link
    /// the tool when the name is free (or holds a dangling link into another
    /// copy); remove a retired `visualizer-api` link. Never throws.
    ///
    /// A build without a bundled tool (Xcode runs, `swift test` hosting the
    /// app's sources) changes nothing at all, not even the retired link.
    public func ensureAtLaunch(removedByUser: Bool) -> Change {
        guard let source, FileManager.default.isExecutableFile(atPath: source.path) else { return .sourceUnavailable }
        removeRetiredLink()
        guard !removedByUser else { return .skippedRemovedByUser }
        return install(replacingOtherCopy: false)
    }

    // MARK: PATH

    /// Whether `~/.local/bin` is on this PATH. Nil when PATH is unknown.
    public static func isOnPath(_ pathVariable: String?, home: URL) -> Bool? {
        guard let pathVariable else { return nil }
        let folder = home.appendingPathComponent(folderRelativePath, isDirectory: true).standardizedFileURL.path
        let homePath = home.standardizedFileURL.path
        return pathVariable.split(separator: ":").contains { entry in
            var text = String(entry)
            if text == "~" || text.hasPrefix("~/") { text = homePath + text.dropFirst() }
            if text.hasPrefix("$HOME") { text = homePath + text.dropFirst(5) }
            guard text.hasPrefix("/") else { return false }
            return URL(fileURLWithPath: text, isDirectory: true).standardizedFileURL.path == folder
        }
    }

    // MARK: Words

    /// One plain sentence for what an install or a launch did.
    public static func message(_ change: Change) -> String {
        switch change {
        case .linked, .alreadyLinked, .replacedOtherCopy:
            return "\(displayPath) runs this copy of visualizer."
        case .keptOtherCopy:
            return "\(displayPath) runs another copy of visualizer. Reinstall to use this copy."
        case .leftForeign:
            return "\(displayPath) is another program's file, so it was left alone. Remove or rename it, then reinstall."
        case .skippedRemovedByUser:
            return "The command-line tool was removed on purpose. Reinstall to link it again."
        case .sourceUnavailable:
            return "This build of visualizer has no command-line tool to link."
        case .failed:
            return "Couldn't link \(displayPath). Check that ~/.local/bin is a folder you can write to."
        }
    }

    public static func message(_ removal: Removal) -> String {
        switch removal {
        case .removed: return "Removed \(displayPath). visualizer will not link it again until you reinstall it."
        case .notLinked: return "\(displayPath) was not linked. visualizer will not link it again until you reinstall it."
        case .leftForeign: return "\(displayPath) is another program's file, so it was left alone."
        case .failed: return "Couldn't remove \(displayPath). Check the permissions of ~/.local/bin."
        }
    }

    /// One plain sentence for the current state.
    public static func message(_ state: State, removedByUser: Bool, home: URL) -> String {
        switch state {
        case .linked:
            return "\(displayPath) runs this copy of visualizer."
        case .otherCopy(let app, let present):
            let label = VisualizerCLIPathLabel.display(app, home: home)
            return present ? "\(displayPath) runs another copy of visualizer (\(label)). Reinstall to use this copy."
                           : "\(displayPath) points to a copy of visualizer that no longer exists (\(label)). Reinstall to fix it."
        case .missing:
            return removedByUser ? "Not linked: it was removed on purpose. Reinstall to link it again."
                                 : "Not linked yet. visualizer links it the next time it starts, or Reinstall now."
        case .foreign:
            return "\(displayPath) is another program's file. visualizer leaves it alone."
        }
    }

    // MARK: The control commands

    /// `cli status`, `cli install` and `cli remove`, answered the same way by
    /// the app's router and the tests. `onPath` is what the answering process
    /// knows (the CLI replaces it with its own PATH's answer).
    public func reply(to command: String, preferences: CommandLineToolPreferences, onPath: Bool?) -> ControlReply {
        switch command {
        case "cli.status":
            return .ok(result(removedByUser: preferences.removedByUser, onPath: onPath).json)
        case "cli.install":
            // Asking for the link undoes an earlier removal, even when the
            // name is taken now: launch links it once the name is free.
            preferences.removedByUser = false
            let change = install(replacingOtherCopy: true)
            switch change {
            case .linked, .alreadyLinked, .replacedOtherCopy, .keptOtherCopy, .skippedRemovedByUser:
                return .ok(result(removedByUser: false, onPath: onPath, change: change.rawValue,
                                  message: Self.message(change)).json)
            case .leftForeign:
                return .failure(.refused("cli_path_taken", Self.message(change)))
            case .sourceUnavailable:
                return .failure(.unavailable("cli_unavailable", Self.message(change)))
            case .failed:
                return .failure(.failed("cli_link_failed", Self.message(change)))
            }
        case "cli.remove":
            let removal = remove()
            switch removal {
            case .removed, .notLinked, .leftForeign:
                preferences.removedByUser = true
                return .ok(result(removedByUser: true, onPath: onPath, change: removal.rawValue,
                                  message: Self.message(removal)).json)
            case .failed:
                return .failure(.failed("cli_remove_failed", Self.message(removal)))
            }
        default:
            return .failure(AppControlGate.unknownCommand(command))
        }
    }

    /// The current state as `visualizer cli status` prints it.
    public func result(removedByUser: Bool, onPath: Bool?, change: String? = nil,
                       message: String? = nil) -> CommandLineToolResult {
        let current = state()
        var otherCopy: String?
        if case .otherCopy(let app, _) = current { otherCopy = VisualizerCLIPathLabel.display(app, home: home) }
        return CommandLineToolResult(state: current.code, otherCopy: otherCopy, removedByUser: removedByUser,
                                     onPath: onPath, change: change,
                                     message: message ?? Self.message(current, removedByUser: removedByUser, home: home))
    }

    // MARK: Paths

    static func absolute(_ path: String, relativeTo folder: URL) -> String {
        path.hasPrefix("/") ? path : folder.appendingPathComponent(path).path
    }

    static func samePath(_ left: String, _ right: String) -> Bool {
        let a = URL(fileURLWithPath: left).standardizedFileURL.path
        let b = URL(fileURLWithPath: right).standardizedFileURL.path
        if a == b { return true }
        return (VisualizerCLILocal.physicalPath(URL(fileURLWithPath: a)) ?? a)
            == (VisualizerCLILocal.physicalPath(URL(fileURLWithPath: b)) ?? b)
    }
}

/// Remembers that the person removed the link, so launch leaves it removed.
public struct CommandLineToolPreferences {
    public let defaults: UserDefaults

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    public var removedByUser: Bool {
        get { defaults.bool(forKey: CommandLineToolLink.removedByUserDefaultsKey) }
        nonmutating set { defaults.set(newValue, forKey: CommandLineToolLink.removedByUserDefaultsKey) }
    }
}

/// Stored values of switches that no longer exist (#192): the read-only agent
/// API's own switch and the price-list switch that shared flags with it.
/// Removed at launch; nothing reads them, so a stored "on" starts nothing.
public enum RetiredSettings {
    public static let readOnlyAPIEnabledKey = "serviceReadOnlyAPIEnabled"
    public static let pricingShareWithAPIKey = "pricingShareWithAPI"
    public static let keys = [readOnlyAPIEnabledKey, pricingShareWithAPIKey]

    public static func clean(_ defaults: UserDefaults) {
        for key in keys { defaults.removeObject(forKey: key) }
    }
}
