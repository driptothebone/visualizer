import Foundation
import Observation
import ClaudeVisualizerCore

/// The `visualizer` command in `~/.local/bin` (#192: on by default).
///
/// At every launch the app links its bundled tool there by itself, unless the
/// person removed it (Settings › Connections › Agent access › Remove, or
/// `visualizer cli remove`). Every rule — free or ours only, never a foreign
/// file, the remembered removal — is `CommandLineToolLink` in Core; this type
/// only runs it for the app, its Settings page and `visualizer cli …`.
@Observable
@MainActor
final class CommandLineToolCoordinator {
    private(set) var state: CommandLineToolLink.State = .missing
    private(set) var removedByUser: Bool
    /// Whether `~/.local/bin` is on the login shell's PATH; nil when unknown.
    private(set) var onPath: Bool?
    /// The login shell's PATH was read (or could not be read) at least once.
    private(set) var pathChecked = false
    /// The last Reinstall or Remove result, in one sentence.
    private(set) var message: String?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var pathProbeRunning = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.removedByUser = CommandLineToolPreferences(defaults: defaults).removedByUser
    }

    /// The link this copy of the app owns: `<app>/Contents/Resources/visualizer-api`.
    nonisolated static var link: CommandLineToolLink {
        CommandLineToolLink(
            home: FileManager.default.homeDirectoryForCurrentUser,
            source: Bundle.main.resourceURL?.appendingPathComponent(VisualizerLaunchTarget.bundledExecutableName)
        )
    }

    private var preferences: CommandLineToolPreferences { CommandLineToolPreferences(defaults: defaults) }

    /// Called once at launch. Runs off the main thread and only ever reports
    /// an outcome: nothing here can stop the app from starting.
    func linkAtLaunch() {
        let removed = removedByUser
        Task.detached(priority: .utility) { [weak self] in
            _ = Self.link.ensureAtLaunch(removedByUser: removed)
            await self?.refreshState()
        }
    }

    /// Reads the link again, and the login shell's PATH when it is not known
    /// yet (the Settings page calls this when it opens).
    func refresh() {
        refreshState()
        probePath()
    }

    private func refreshState() {
        state = Self.link.state()
        removedByUser = preferences.removedByUser
    }

    func reinstall() { message = sentence(reply(to: "cli.install")) }

    func remove() { message = sentence(reply(to: "cli.remove")) }

    /// `cli status`, `cli install` and `cli remove`, with the same rules as the
    /// buttons. The CLI replaces `onPath` with its own shell's answer.
    func reply(to command: String) -> ControlReply {
        let reply = Self.link.reply(to: command, preferences: preferences, onPath: onPath)
        refreshState()
        return reply
    }

    private func sentence(_ reply: ControlReply) -> String? {
        switch reply {
        case .ok(let json, _): return CommandLineToolResult(json: json)?.message
        case .failure(let failure): return failure.message
        }
    }

    /// A login shell's PATH (`$SHELL -l -c`, never an interactive shell, so
    /// no prompt or terminal setup runs), read once in the background.
    private func probePath() {
        guard !pathChecked, !pathProbeRunning else { return }
        pathProbeRunning = true
        Task.detached(priority: .utility) { [weak self] in
            let path = LoginShellPath.read()
            let home = FileManager.default.homeDirectoryForCurrentUser
            let answer = CommandLineToolLink.isOnPath(path, home: home)
            await self?.finishPathProbe(answer)
        }
    }

    private func finishPathProbe(_ answer: Bool?) {
        onPath = answer
        pathChecked = true
        pathProbeRunning = false
    }
}

/// The PATH a login shell of this user starts with. Nil when it could not be
/// read within the timeout.
nonisolated enum LoginShellPath {
    static let marker = "__VISUALIZER_PATH__"

    static func read(timeout: TimeInterval = 3) -> String? {
        let environment = ProcessInfo.processInfo.environment
        let shell = environment["SHELL"].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? "/bin/zsh"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-l", "-c", "printf '\(marker)%s\(marker)' \"$PATH\""]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do {
            try process.run()
        } catch {
            return nil
        }
        guard finished.wait(timeout: .now() + timeout) == .success else {
            process.terminate()
            return nil
        }
        let data = (try? output.fileHandleForReading.readToEnd()) ?? Data()
        let text = String(decoding: data.prefix(65_536), as: UTF8.self)
        let parts = text.components(separatedBy: marker)
        return parts.count >= 3 ? parts[1] : nil
    }
}
