#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

// Everything the `visualizer` CLI does on this Mac by itself. This is the ONE
// CLI file allowed to read or move a file or to start a process (a regression
// test pins that): starting the app with /usr/bin/open, moving a backup the
// app staged, copying a backup in for import, reading a secret from a file,
// the doctor's own checks, and the version of the app this CLI belongs to.
// It never opens the app's data folder, its settings or the usage ledger:
// app state is only ever read or changed by asking the running app.

/// What a bundle's Info.plist says about itself.
public struct VisualizerBundleInfo: Equatable, Sendable {
    public var identifier: String?
    public var version: String?
    public var build: String?

    public init(identifier: String?, version: String?, build: String?) {
        self.identifier = identifier
        self.version = version
        self.build = build
    }
}

/// The CLI's view of this Mac, injectable so tests never start an app,
/// read the real temp folder or run a system tool.
public struct VisualizerCLILocal {
    /// The real path of the running executable (symlinks resolved).
    public var executablePath: () -> String?
    public var bundleInfo: (URL) -> VisualizerBundleInfo?
    /// Runs /usr/bin/open with these arguments; returns its exit status.
    public var openApplication: ([String]) -> Int32
    public var sleep: (TimeInterval) -> Void
    /// Numeric addresses of this Mac's interfaces.
    public var interfaceAddresses: () -> [String]
    /// The macOS firewall: true on, false off, nil unknown.
    public var firewallEnabled: () -> Bool?
    /// Whether a bundle still carries the download quarantine mark.
    public var isQuarantined: (URL) -> Bool?
    /// Where the app stages backups and the CLI stages imports.
    public var stagingRoot: URL
    public var currentDirectory: URL
    public var homeDirectory: URL

    public init(executablePath: @escaping () -> String?, bundleInfo: @escaping (URL) -> VisualizerBundleInfo?,
                openApplication: @escaping ([String]) -> Int32, sleep: @escaping (TimeInterval) -> Void,
                interfaceAddresses: @escaping () -> [String], firewallEnabled: @escaping () -> Bool?,
                isQuarantined: @escaping (URL) -> Bool?, stagingRoot: URL, currentDirectory: URL,
                homeDirectory: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)) {
        self.executablePath = executablePath
        self.bundleInfo = bundleInfo
        self.openApplication = openApplication
        self.sleep = sleep
        self.interfaceAddresses = interfaceAddresses
        self.firewallEnabled = firewallEnabled
        self.isQuarantined = isQuarantined
        self.stagingRoot = stagingRoot
        self.currentDirectory = currentDirectory
        self.homeDirectory = homeDirectory
    }

    public static var live: VisualizerCLILocal {
        VisualizerCLILocal(
            executablePath: liveExecutablePath,
            bundleInfo: readBundleInfo,
            openApplication: runOpen,
            sleep: { Thread.sleep(forTimeInterval: $0) },
            interfaceAddresses: liveInterfaceAddresses,
            firewallEnabled: liveFirewallEnabled,
            isQuarantined: liveQuarantine,
            stagingRoot: userTemporaryDirectory(),
            currentDirectory: URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        )
    }

    // MARK: Live probes

    static func liveExecutablePath() -> String? {
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        guard size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(size) + 1)
        guard _NSGetExecutablePath(&buffer, &size) == 0 else { return nil }
        guard let resolved = realpath(buffer, nil) else { return String(cString: buffer) }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    public static func readBundleInfo(_ app: URL) -> VisualizerBundleInfo? {
        let plist = app.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist), data.count < 1_048_576,
              let object = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let dictionary = object as? [String: Any] else { return nil }
        return VisualizerBundleInfo(identifier: dictionary["CFBundleIdentifier"] as? String,
                                    version: dictionary["CFBundleShortVersionString"] as? String,
                                    build: dictionary["CFBundleVersion"] as? String)
    }

    static func runOpen(_ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return 127
        }
        process.waitUntilExit()
        return process.terminationStatus
    }

    static func liveInterfaceAddresses() -> [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var addresses: [String] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let address = entry.pointee.ifa_addr else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            // getnameinfo reads the family and length from the address itself
            // and fails for entries that are not IP addresses.
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            addresses.append(String(cString: host))
        }
        return addresses
    }

    static func liveFirewallEnabled() -> Bool? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/libexec/ApplicationFirewall/socketfilterfw")
        process.arguments = ["--getglobalstate"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do {
            try process.run()
        } catch {
            return nil
        }
        guard finished.wait(timeout: .now() + 3) == .success else {
            process.terminate()
            return nil
        }
        let data = (try? output.fileHandleForReading.readToEnd()) ?? Data()
        let text = String(decoding: data.prefix(4096), as: UTF8.self).lowercased()
        if text.contains("disabled") { return false }
        if text.contains("enabled") { return true }
        return nil
    }

    static func liveQuarantine(_ app: URL) -> Bool? {
        #if canImport(Darwin)
        let size = getxattr(app.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW)
        if size >= 0 { return true }
        return errno == ENOATTR ? false : nil
        #else
        // Gatekeeper quarantine is a macOS concept: unknown elsewhere.
        return nil
        #endif
    }

    /// The per-user temp folder macOS gives every process of this user (the
    /// app's own temp folder), not `$TMPDIR` — an agent harness may point that
    /// somewhere the app would never stage a backup.
    public static func userTemporaryDirectory() -> URL {
        #if canImport(Darwin)
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        if confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count) > 0 {
            return URL(fileURLWithPath: String(cString: buffer), isDirectory: true)
        }
        #endif
        return URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
    }

    /// The physical path of `url`: the deepest part that exists resolved with
    /// `realpath` (links followed), the rest appended as written. Nil for a
    /// relative path.
    public static func physicalPath(_ url: URL) -> String? {
        let standard = url.standardizedFileURL.path
        guard standard.hasPrefix("/") else { return nil }
        var existing = standard
        var rest: [String] = []
        while true {
            if let resolved = realpath(existing, nil) {
                let base = String(cString: resolved)
                free(resolved)
                guard !rest.isEmpty else { return base }
                return (base == "/" ? "" : base) + "/" + rest.reversed().joined(separator: "/")
            }
            guard existing != "/", !existing.isEmpty else { return nil }
            let component = (existing as NSString).lastPathComponent
            guard component != ".", component != ".." else { return nil }
            rest.append(component)
            existing = (existing as NSString).deletingLastPathComponent
        }
    }

    /// Whether `url` lies strictly INSIDE one of `roots` (this user's
    /// temporary folders) and nowhere under `home`, comparing physical paths:
    /// a link inside the temporary folder that leads into the home folder
    /// does not count, and neither does a root that itself lies in the home
    /// folder. The isolated test host keeps its data only in such a folder.
    public static func isInsideTemporaryFolder(_ url: URL, roots: [URL], home: URL) -> Bool {
        guard let candidate = physicalPath(url) else { return false }
        let homePath = physicalPath(home).flatMap { $0 == "/" ? nil : $0 }
        func underHome(_ path: String) -> Bool {
            guard let homePath else { return false }
            return path == homePath || path.hasPrefix(homePath + "/")
        }
        guard !underHome(candidate) else { return false }
        for root in roots {
            guard let rootPath = physicalPath(root), rootPath != "/", !underHome(rootPath) else { continue }
            if candidate.hasPrefix(rootPath + "/") { return true }
        }
        return false
    }
}

// MARK: - Version

extension VisualizerCLI {
    /// What a CLI built from a source checkout reports. A CLI inside
    /// visualizer.app reports that bundle's own version instead, so a release
    /// never depends on bumping a constant here.
    public static let sourceCheckoutVersion = "dev (source checkout)"

    /// The CLI's version: the enclosing visualizer.app's
    /// CFBundleShortVersionString when it runs from inside one.
    public static var version: String { version(using: .live) }

    public static func version(using local: VisualizerCLILocal) -> String {
        guard let path = local.executablePath(),
              let app = VisualizerLaunchTarget.enclosingApp(ofExecutable: path),
              let info = local.bundleInfo(app), info.identifier == VisualizerLaunchTarget.bundleIdentifier,
              let version = info.version, !version.isEmpty else {
            return sourceCheckoutVersion
        }
        return version
    }
}

// MARK: - Launch

/// Which copy of visualizer `launch` starts. Pure, so it is tested with
/// fixture bundles and never with the real `open`.
public enum VisualizerLaunchTarget: Equatable {
    /// Open this `.app`. `method` is `bundle` (the app this CLI ships in) or
    /// `app` (named with `--app`).
    case bundle(URL, method: String)
    /// Ask LaunchServices for the bundle id (a source-checkout CLI).
    case launchServices

    public static let bundleIdentifier = "com.driptothebone.visualizer"
    public static let bundledExecutableName = "visualizer-api"

    public var method: String {
        switch self {
        case .bundle(_, let method): return method
        case .launchServices: return "bundle-id"
        }
    }

    public var openArguments: [String] {
        switch self {
        case .bundle(let app, _): return [app.path]
        case .launchServices: return ["-b", Self.bundleIdentifier]
        }
    }

    /// `<X>.app/Contents/Resources/visualizer-api` → `<X>.app`.
    public static func enclosingApp(ofExecutable path: String) -> URL? {
        let parts = URL(fileURLWithPath: path).standardizedFileURL.pathComponents
        guard parts.count >= 4, parts[parts.count - 1] == bundledExecutableName,
              parts[parts.count - 2] == "Resources", parts[parts.count - 3] == "Contents",
              parts[parts.count - 4].hasSuffix(".app") else { return nil }
        return URL(fileURLWithPath: NSString.path(withComponents: Array(parts.dropLast(3))), isDirectory: true)
    }

    /// The design-review order: `--app` wins (validated); a socket override
    /// without `--app` is refused, so a test pointed at an isolated copy can
    /// never start the owner's installed app; then the app this CLI ships in;
    /// then LaunchServices by bundle id.
    public static func resolve(executablePath: String?, appFlag: String?, socketOverridden: Bool,
                               bundleInfo: (URL) -> VisualizerBundleInfo?) -> Result<VisualizerLaunchTarget, ControlFailure> {
        if let appFlag {
            let app = URL(fileURLWithPath: (appFlag as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
            guard app.pathExtension == "app", bundleInfo(app)?.identifier == bundleIdentifier else {
                // Quoted the way the CLI quotes any typed word: never a value
                // that looks like a key.
                let shown = VisualizerCLIParser.displayable(appFlag, limit: 200)
                return .failure(.usage("launch_app_invalid",
                                       "\"\(shown)\" is not a visualizer app (its bundle id is not \(bundleIdentifier))."))
            }
            return .success(.bundle(app, method: "app"))
        }
        if socketOverridden {
            return .failure(.usage("launch_socket_override",
                                   "--socket or \(ControlChannel.socketEnvironmentKey) points at another visualizer. Name the copy to start with --app PATH."))
        }
        if let executablePath, let app = enclosingApp(ofExecutable: executablePath),
           bundleInfo(app)?.identifier == bundleIdentifier {
            return .success(.bundle(app, method: "bundle"))
        }
        return .success(.launchServices)
    }
}

// MARK: - Secrets

/// Reads a secret for `peer key set` / `providers key set` from standard
/// input or a file. Never from argv, never echoed, never logged.
public enum VisualizerCLISecrets {
    public static let maximumBytes = 4096

    /// UTF-8, surrounding whitespace removed, exactly one line, not empty.
    public static func clean(_ data: Data) -> Result<String, ControlFailure> {
        guard data.count <= maximumBytes else {
            return .failure(.usage("secret_too_large", "The key is longer than \(maximumBytes) bytes."))
        }
        guard let text = String(data: data, encoding: .utf8) else {
            return .failure(.usage("secret_invalid", "The key is not UTF-8 text."))
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(.usage("secret_required",
                                   "No key arrived on standard input. Pipe it in (for example: pbpaste | visualizer …), or use --from-file PATH."))
        }
        guard !trimmed.contains(where: { $0.isNewline }) else {
            return .failure(.usage("secret_invalid", "The key must be one line."))
        }
        return .success(trimmed)
    }

    /// `--from-file PATH`: a regular file of at most `maximumBytes`.
    ///
    /// A refusal never quotes the path: someone who pastes the key itself
    /// after `--from-file` would otherwise see it printed back (and logged by
    /// whatever captures the output).
    public static func read(file path: String, relativeTo directory: URL) -> Result<String, ControlFailure> {
        let url = resolve(path, relativeTo: directory)
        var info = stat()
        guard stat(url.path, &info) == 0 else {
            return .failure(.notFound("file_not_found", "The file given to --from-file does not exist."))
        }
        guard info.st_mode & S_IFMT == S_IFREG else {
            return .failure(.usage("secret_invalid", "The file given to --from-file is not a regular file."))
        }
        guard info.st_size <= off_t(maximumBytes) else {
            return .failure(.usage("secret_too_large", "The key file is larger than \(maximumBytes) bytes."))
        }
        guard let handle = FileHandle(forReadingAtPath: url.path) else {
            return .failure(.failed("file_unreadable", "The file given to --from-file could not be read."))
        }
        defer { try? handle.close() }
        let data = ((try? handle.read(upToCount: maximumBytes + 1)) ?? nil) ?? Data()
        return clean(data)
    }

    /// Standard input, bounded: nil when it is longer than `limit`.
    public static func readStandardInput(limit: Int) -> Data? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while data.count <= limit {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(STDIN_FILENO, $0.baseAddress, $0.count) }
            if count > 0 {
                data.append(contentsOf: buffer[0..<count])
                continue
            }
            if count < 0 && errno == EINTR { continue }
            break
        }
        return data.count <= limit ? data : nil
    }

    /// A hidden prompt on the terminal (no echo).
    public static func readHidden(prompt: String) -> String? {
        var buffer = [CChar](repeating: 0, count: maximumBytes + 2)
        guard let line = readpassphrase(prompt, &buffer, buffer.count, RPP_REQUIRE_TTY) else { return nil }
        let text = String(cString: line)
        buffer.withUnsafeMutableBufferPointer { pointer in
            for index in pointer.indices { pointer[index] = 0 }
        }
        return text
    }

    static func resolve(_ path: String, relativeTo directory: URL) -> URL {
        let expanded = (path as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") { return URL(fileURLWithPath: expanded).standardizedFileURL }
        return directory.appendingPathComponent(expanded).standardizedFileURL
    }
}

// MARK: - Backups

/// Moves a backup the app staged to where the person asked, and stages a
/// backup for import, without the app ever touching ~/Downloads or ~/Documents.
public enum VisualizerBackupTransfer {
    static let stagingNamePattern = #"^visualizer-(export|import)-[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$"#

    static func realPath(_ url: URL) -> String? {
        guard let resolved = realpath(url.path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// A staging folder the CLI may delete: named like one, directly inside
    /// the staging root, a real folder (not a symlink), this user's, 0700.
    static func isStagingFolder(_ folder: URL, prefix: String, stagingRoot: URL) -> Bool {
        let name = folder.lastPathComponent
        guard name.hasPrefix(prefix), name.range(of: stagingNamePattern, options: .regularExpression) != nil,
              let parent = realPath(folder.deletingLastPathComponent()), let root = realPath(stagingRoot),
              parent == root else { return false }
        var info = stat()
        guard lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(),
              info.st_mode & 0o777 == 0o700 else { return false }
        return true
    }

    public static func removeStaging(_ folder: URL) {
        try? FileManager.default.removeItem(at: folder)
    }

    /// Checks the app's staged file and moves it. The staging folder is
    /// deleted whatever happens, once it has been confirmed to BE a staging
    /// folder — a forged path is refused and never touched.
    public static func collect(_ staged: BackupStagedResult, destination: String?, stagingRoot: URL,
                               currentDirectory: URL, homeDirectory: URL = URL(fileURLWithPath: NSHomeDirectory())) -> Result<BackupSavedResult, ControlFailure> {
        let refused = ControlFailure.refused("staged_file_refused",
                                             "The app's backup file was not where the CLI expected it; nothing was moved.")
        let stagedURL = URL(fileURLWithPath: staged.stagedPath).standardizedFileURL
        let folder = stagedURL.deletingLastPathComponent()
        guard staged.stagedPath.hasPrefix("/"),
              isStagingFolder(folder, prefix: BackupStagedResult.stagingPrefix, stagingRoot: stagingRoot) else {
            return .failure(refused)
        }
        defer { removeStaging(folder) }
        var info = stat()
        guard lstat(stagedURL.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_nlink == 1 else { return .failure(refused) }
        let fileName = staged.fileName
        guard !fileName.isEmpty, !fileName.contains("/"), !fileName.hasPrefix("."),
              fileName.hasSuffix("." + UsageLedgerBackup.fileExtension) else { return .failure(refused) }

        var target = currentDirectory.appendingPathComponent(fileName)
        if let destination, !destination.isEmpty {
            let resolved = VisualizerCLISecrets.resolve(destination, relativeTo: currentDirectory)
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDirectory), isDirectory.boolValue {
                target = resolved.appendingPathComponent(fileName)
            } else if destination.hasSuffix("/") {
                return .failure(.notFound("destination_not_found", "The destination folder does not exist."))
            } else {
                target = resolved
            }
        }
        var parentIsDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: target.deletingLastPathComponent().path, isDirectory: &parentIsDirectory),
              parentIsDirectory.boolValue else {
            return .failure(.notFound("destination_not_found", "The destination folder does not exist."))
        }
        guard !FileManager.default.fileExists(atPath: target.path) else {
            return .failure(.refused("destination_exists", "The destination file already exists. Nothing was overwritten."))
        }
        do {
            try FileManager.default.moveItem(at: stagedURL, to: target)
        } catch {
            return .failure(.failed("move_failed", "The backup could not be saved to the destination. Check the folder permissions and available space."))
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: target.path)[.size] as? NSNumber)?.intValue
        return .success(BackupSavedResult(path: VisualizerCLIPathLabel.display(target, home: homeDirectory, relativeTo: currentDirectory),
                                          sizeBytes: size ?? staged.sizeBytes))
    }

    /// How long an import copy may stay behind. An import takes at most the
    /// CLI's three-minute wait; one older than this was left by a CLI that was
    /// stopped (Ctrl-C) before it could delete its copy.
    public static let staleImportAge: TimeInterval = 3600

    /// Removes the import copies earlier runs left behind: `visualizer-import-`
    /// folders older than an hour that pass the staging-folder check (named
    /// like one, directly in the staging root, a real 0700 folder of this
    /// user's). Anything else there is never touched. Returns the names removed.
    @discardableResult
    public static func removeStaleImports(stagingRoot: URL, now: Date = Date()) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: stagingRoot.path)) ?? []
        var removed: [String] = []
        for name in names where name.hasPrefix(BackupImportResult.stagingPrefix) {
            let folder = stagingRoot.appendingPathComponent(name, isDirectory: true)
            guard isStagingFolder(folder, prefix: BackupImportResult.stagingPrefix, stagingRoot: stagingRoot) else { continue }
            var info = stat()
            guard lstat(folder.path, &info) == 0 else { continue }
            let changed = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
            guard now.timeIntervalSince(changed) > staleImportAge else { continue }
            removeStaging(folder)
            removed.append(name)
        }
        return removed
    }

    /// Copies the chosen backup into a private `visualizer-import-<UUID>`
    /// folder the app can read. The caller deletes the folder afterwards.
    ///
    /// The COPY is of bytes read from the file itself: the path is resolved
    /// once (`realpath`, so a `latest.visualizerbackup` link to a dated file
    /// works, relative or absolute), opened without following a link, checked
    /// on the open descriptor to be a regular file within the import limit,
    /// and written into a new 0600 file the staging folder never had before.
    /// The app is never handed a link, or a path the CLI only looked at.
    public static func stageImport(_ path: String, stagingRoot: URL, currentDirectory: URL,
                                   now: Date = Date()) -> Result<(folder: URL, file: URL), ControlFailure> {
        removeStaleImports(stagingRoot: stagingRoot, now: now)
        let typed = VisualizerCLISecrets.resolve(path, relativeTo: currentDirectory)
        guard let real = realPath(typed) else {
            return .failure(.notFound("backup_not_found", "The selected backup file does not exist."))
        }
        let source = open(real, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard source >= 0 else {
            if errno == ENOENT { return .failure(.notFound("backup_not_found", "The selected backup file does not exist.")) }
            return .failure(.failed("staging_failed", "The selected backup file could not be read."))
        }
        defer { close(source) }
        var info = stat()
        guard fstat(source, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            return .failure(.usage("invalid_value", "The selected file is not a backup file."))
        }
        guard info.st_size <= off_t(UsageLedgerBackup.maximumBytes) else {
            return .failure(.usage("invalid_value", "The selected backup file is larger than the 256 MB limit."))
        }
        _ = fcntl(source, F_SETFL, fcntl(source, F_GETFL) & ~O_NONBLOCK)

        let folder = stagingRoot.appendingPathComponent(BackupImportResult.stagingPrefix + UUID().uuidString, isDirectory: true)
        guard mkdir(folder.path, 0o700) == 0 else {
            return .failure(.failed("staging_failed", "Could not prepare a private folder for the import."))
        }
        guard chmod(folder.path, 0o700) == 0,
              isStagingFolder(folder, prefix: BackupImportResult.stagingPrefix, stagingRoot: stagingRoot) else {
            removeStaging(folder)
            return .failure(.failed("staging_failed", "Could not prepare a private folder for the import."))
        }
        var name = typed.lastPathComponent
        if name.isEmpty || name.hasPrefix(".") || name.contains("/") { name = "import." + UsageLedgerBackup.fileExtension }
        let staged = folder.appendingPathComponent(name)
        guard copyBytes(from: source, toNew: name, in: folder) else {
            removeStaging(folder)
            return .failure(.failed("staging_failed", "The selected backup file could not be read."))
        }
        return .success((folder, staged))
    }

    /// Writes everything `source` holds (at most the import limit) into a
    /// new file `name` inside `folder`, opened with O_EXCL and O_NOFOLLOW so
    /// nothing already there — a planted link included — is ever written through.
    static func copyBytes(from source: Int32, toNew name: String, in folder: URL) -> Bool {
        let directory = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { return false }
        defer { close(directory) }
        let target = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard target >= 0 else { return false }
        defer { close(target) }
        let limit = Int(UsageLedgerBackup.maximumBytes)
        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        var total = 0
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(source, $0.baseAddress, $0.count) }
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { return false }
            if count == 0 { break }
            total += count
            // A file that grows past the limit while it is copied is refused.
            guard total <= limit else { return false }
            var offset = 0
            while offset < count {
                let written = buffer[offset..<count].withUnsafeBytes { Darwin.write(target, $0.baseAddress, $0.count) }
                if written < 0 && errno == EINTR { continue }
                guard written > 0 else { return false }
                offset += written
            }
        }
        return fsync(target) == 0
    }
}

/// A display label only; filesystem operations always retain the original URL.
public enum VisualizerCLIPathLabel {
    public static func display(_ url: URL, home: URL, relativeTo directory: URL? = nil) -> String {
        let path = url.standardizedFileURL.path
        let homePath = home.standardizedFileURL.path
        if path == homePath { return "~" }
        if path.hasPrefix(homePath + "/") { return "~" + path.dropFirst(homePath.count) }
        if let directory {
            let prefix = directory.standardizedFileURL.path + "/"
            if path.hasPrefix(prefix) { return String(path.dropFirst(prefix.count)) }
        }
        // A destination outside the home/cwd can still have private parents.
        return url.lastPathComponent
    }
}

// MARK: - Doctor

/// The checks the CLI makes by itself, and the merge with the app's own.
public enum VisualizerDoctor {
    /// Areas only the running app can judge.
    public static let appAreas = ["listeners", "keys", "notifications", "keychain", "sources"]

    /// What the CLI learned about the app while asking it for its checks.
    public enum AppState {
        /// It answered, and its checks were read. Its version and bundle
        /// when it said which copy it is.
        case running(AppInfo?)
        /// It answered, but this CLI could not read its checks (a CLI from
        /// another version, most likely).
        case unreadable(AppInfo?)
        case notRunning
        /// The CLI could not reach it, or its answer never arrived whole:
        /// the socket was refused (a sandbox), the wait ran out, the
        /// connection closed. Whether it runs is not known.
        case unreachable(ControlFailure)
        /// It is running and answered with an error instead of its checks.
        case failedToAnswer(ControlFailure)

        var appInfo: AppInfo? {
            switch self {
            case .running(let app), .unreadable(let app): return app
            default: return nil
            }
        }

        var answered: Bool {
            switch self {
            case .running, .unreadable, .failedToAnswer: return true
            case .notRunning, .unreachable: return false
            }
        }
    }

    public static func localChecks(appRunning: Bool, app: AppInfo?, local: VisualizerCLILocal,
                                   environment: [String: String]) -> [DoctorCheck] {
        localChecks(appRunning ? .running(app) : .notRunning, local: local, environment: environment)
    }

    /// The firewall's step covers both cases: the question macOS asks once,
    /// and a block left by an earlier "Deny", which macOS never asks about
    /// again.
    public static let firewallStep = "If macOS asks whether visualizer may accept incoming network connections, click Allow. "
        + "If it was blocked before, open System Settings › Network › Firewall › Options and set visualizer to Allow incoming connections."

    public static func localChecks(_ state: AppState, local: VisualizerCLILocal,
                                   environment: [String: String]) -> [DoctorCheck] {
        var checks: [DoctorCheck] = []
        switch state {
        case .running(let app), .unreadable(let app):
            let label = app.map { "visualizer \($0.version) is running and answering." } ?? "visualizer is running and answering."
            checks.append(DoctorCheck(id: "app.running", area: "app", status: "ok", summary: label))
        case .notRunning:
            checks.append(DoctorCheck(id: "app.running", area: "app", status: "not_running",
                                      summary: "visualizer is not running.", humanStep: "Start it with: visualizer launch"))
        case .failedToAnswer(let failure):
            checks.append(DoctorCheck(id: "app.running", area: "app", status: "warning",
                                      summary: "visualizer is running but could not run its checks: \(failure.message)",
                                      humanStep: "If this keeps happening, quit visualizer and start it again with: visualizer launch"))
        case .unreachable(let failure) where failure.code == ControlClientError.socketDenied:
            checks.append(DoctorCheck(id: "app.running", area: "app", status: "action_needed",
                                      summary: "This command may not reach visualizer: \(failure.message)",
                                      humanStep: "Run visualizer commands as the same macOS user that runs the app, outside any sandbox that blocks its control socket."))
        case .unreachable(let failure) where failure.code == ControlClientError.timeout:
            checks.append(DoctorCheck(id: "app.running", area: "app", status: "warning",
                                      summary: "visualizer did not answer in time; it may be busy or stuck.",
                                      humanStep: "Try again in a moment. If it stays stuck, quit visualizer and start it again with: visualizer launch"))
        case .unreachable(let failure):
            checks.append(DoctorCheck(id: "app.running", area: "app", status: "unknown",
                                      summary: "Whether visualizer is running is not known: \(failure.message)",
                                      humanStep: "Run visualizer status; if it is not running, start it with: visualizer launch"))
        }
        let executable = local.executablePath()
        let enclosing = executable.flatMap { VisualizerLaunchTarget.enclosingApp(ofExecutable: $0) }
        if let enclosing, let info = local.bundleInfo(enclosing), info.identifier == VisualizerLaunchTarget.bundleIdentifier {
            checks.append(DoctorCheck(id: "cli.location", area: "cli", status: "ok",
                                      summary: "This CLI belongs to visualizer (\(info.version ?? "unknown version"), \(VisualizerLaunchTarget.bundleIdentifier))."))
        } else {
            checks.append(DoctorCheck(id: "cli.location", area: "cli", status: "warning",
                                      summary: "This CLI is a source-checkout build; it may not match the installed app.",
                                      humanStep: "Install the CLI from visualizer: Settings › Connections › Agent access › Install."))
        }
        if let executable {
            let linkFolder = local.homeDirectory.appendingPathComponent(".local/bin").path
            let pathEntries = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
            if !pathEntries.contains(linkFolder) && !pathEntries.contains(URL(fileURLWithPath: executable).deletingLastPathComponent().path) {
                checks.append(DoctorCheck(id: "cli.path", area: "cli", status: "warning",
                                          summary: "~/.local/bin is not on PATH, so `visualizer` may not be found by name.",
                                          humanStep: "Add ~/.local/bin to PATH in your shell profile."))
            }
        }

        let tailscale = local.interfaceAddresses().filter { DashboardNetworkScope.classify($0) == .tailscale }
        if let address = tailscale.first {
            checks.append(DoctorCheck(id: "tailscale.address", area: "tailscale", status: "ok",
                                      summary: "This Mac has a Tailscale address (\(address))."))
        } else {
            checks.append(DoctorCheck(id: "tailscale.address", area: "tailscale", status: "warning",
                                      summary: "This Mac has no Tailscale address, so nothing can reach it over Tailscale.",
                                      humanStep: "If you use Tailscale, open it and sign in."))
        }

        switch local.firewallEnabled() {
        case true?:
            checks.append(DoctorCheck(id: "firewall.incoming", area: "firewall", status: "warning",
                                      summary: "The macOS firewall is on; other devices reach visualizer only if it is allowed.",
                                      humanStep: firewallStep))
        case false?:
            checks.append(DoctorCheck(id: "firewall.incoming", area: "firewall", status: "ok", summary: "The macOS firewall is off."))
        case nil:
            checks.append(DoctorCheck(id: "firewall.incoming", area: "firewall", status: "unknown",
                                      summary: "The firewall state could not be read.",
                                      humanStep: firewallStep))
        }

        let appBundle = enclosing
        if state.answered {
            checks.append(DoctorCheck(id: "gatekeeper.open", area: "gatekeeper", status: "ok",
                                      summary: "macOS lets visualizer open."))
        } else if let appBundle, local.isQuarantined(appBundle) == true {
            checks.append(DoctorCheck(id: "gatekeeper.open", area: "gatekeeper", status: "action_needed",
                                      summary: "visualizer was downloaded and macOS may refuse to open it the first time.",
                                      humanStep: "If macOS says visualizer cannot be opened, open System Settings › Privacy & Security and click Open Anyway."))
        } else {
            checks.append(DoctorCheck(id: "gatekeeper.open", area: "gatekeeper", status: "unknown",
                                      summary: "Whether macOS will open visualizer is known once it starts.",
                                      humanStep: "If macOS says visualizer cannot be opened, open System Settings › Privacy & Security and click Open Anyway."))
        }
        return checks
    }

    public static func merge(app: [DoctorCheck], local: [DoctorCheck], appRunning: Bool) -> DoctorResult {
        merge(app: app, local: local, state: appRunning ? .running(nil) : .notRunning)
    }

    /// The app's checks win over the CLI's for the same id. Whenever the
    /// app's own checks are missing, each of its areas still gets a row that
    /// says why (`not_running`, or `unknown` with the reason), so an agent
    /// sees every area and what it is waiting for — never a silent gap.
    public static func merge(app: [DoctorCheck], local: [DoctorCheck], state: AppState) -> DoctorResult {
        var byID: [String: DoctorCheck] = [:]
        var order: [String] = []
        for check in local + app {
            if byID[check.id] == nil { order.append(check.id) }
            byID[check.id] = check
        }
        var checks = order.compactMap { byID[$0] }
        let covered = Set(checks.map(\.area))
        for area in appAreas where !covered.contains(area) {
            switch state {
            case .running:
                break
            case .notRunning:
                checks.append(DoctorCheck(id: "\(area).app-not-running", area: area, status: "not_running",
                                          summary: "Start visualizer to check this.", humanStep: "Start it with: visualizer launch"))
            case .unreadable:
                checks.append(DoctorCheck(id: "\(area).app-answer-unreadable", area: area, status: "unknown",
                                          summary: "visualizer answered, but this CLI could not read its \(area) check.",
                                          humanStep: "Use the visualizer command that came with the running app (Settings › Connections › Agent access › Install)."))
            case .unreachable(let failure):
                checks.append(DoctorCheck(id: "\(area).app-unreachable", area: area, status: "unknown",
                                          summary: "Not checked: visualizer could not be asked (\(failure.code))."))
            case .failedToAnswer(let failure):
                checks.append(DoctorCheck(id: "\(area).app-failed", area: area, status: "unknown",
                                          summary: "Not checked: visualizer answered with an error (\(failure.code))."))
            }
        }
        let appRunning: Bool?
        switch state {
        case .notRunning: appRunning = false
        case .unreachable: appRunning = nil
        default: appRunning = true
        }
        if !covered.contains("local_network") {
            checks.append(DoctorCheck(id: "local_network.approval", area: "local_network", status: "unknown",
                                      summary: "macOS asks once before visualizer may reach another machine on your local network.",
                                      humanStep: "If macOS asks whether visualizer may find devices on your local network, click Allow (System Settings › Privacy & Security › Local Network)."))
        }
        let rank = Dictionary(uniqueKeysWithValues: DoctorCheck.areas.enumerated().map { ($1, $0) })
        checks = checks.enumerated().sorted { left, right in
            let l = rank[left.element.area] ?? Int.max
            let r = rank[right.element.area] ?? Int.max
            return l == r ? left.offset < right.offset : l < r
        }.map(\.element)
        return DoctorResult(checks: checks, appRunning: appRunning)
    }
}
