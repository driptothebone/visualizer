#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// What one `visualizer` run printed and how it exited.
public struct VisualizerCLIOutcome: Equatable {
    public let exit: VisualizerExit
    public let stdout: String
    public let stderr: String

    public init(exit: VisualizerExit, stdout: String, stderr: String) {
        self.exit = exit
        self.stdout = stdout
        self.stderr = stderr
    }
}

/// Everything a run needs from the outside world, injectable so the whole CLI
/// runs in the regression suite without a terminal, a real app or a process.
public struct VisualizerCLIContext {
    public var environment: [String: String]
    public var stdinIsTerminal: Bool
    public var stdoutIsTerminal: Bool
    /// One line typed at the confirmation prompt.
    public var readConfirmation: () -> String?
    /// A secret typed at a hidden prompt (no echo).
    public var readHiddenSecret: (String) -> String?
    /// Standard input, bounded; nil when longer than the limit.
    public var readStandardInput: (Int) -> Data?
    /// Shows a prompt at once (standard error), before input is read.
    public var writePrompt: (String) -> Void
    /// The control-socket transport for a socket, with a response timeout.
    public var transport: (URL, TimeInterval) -> ControlTransport
    public var local: VisualizerCLILocal
    public var now: () -> Date
    public var timeZone: TimeZone

    public init(environment: [String: String], stdinIsTerminal: Bool, stdoutIsTerminal: Bool,
                readConfirmation: @escaping () -> String?, readHiddenSecret: @escaping (String) -> String?,
                readStandardInput: @escaping (Int) -> Data?, writePrompt: @escaping (String) -> Void,
                transport: @escaping (URL, TimeInterval) -> ControlTransport, local: VisualizerCLILocal,
                now: @escaping () -> Date = Date.init, timeZone: TimeZone = .current) {
        self.environment = environment
        self.stdinIsTerminal = stdinIsTerminal
        self.stdoutIsTerminal = stdoutIsTerminal
        self.readConfirmation = readConfirmation
        self.readHiddenSecret = readHiddenSecret
        self.readStandardInput = readStandardInput
        self.writePrompt = writePrompt
        self.transport = transport
        self.local = local
        self.now = now
        self.timeZone = timeZone
    }

    public static var live: VisualizerCLIContext {
        VisualizerCLIContext(
            environment: ProcessInfo.processInfo.environment,
            stdinIsTerminal: isatty(STDIN_FILENO) == 1,
            stdoutIsTerminal: isatty(STDOUT_FILENO) == 1,
            readConfirmation: { Swift.readLine(strippingNewline: true) },
            readHiddenSecret: { VisualizerCLISecrets.readHidden(prompt: $0) },
            readStandardInput: { VisualizerCLISecrets.readStandardInput(limit: $0) },
            writePrompt: { VisualizerCLI.writeAll($0, to: STDERR_FILENO) },
            transport: { ControlClient(socketURL: $0, responseTimeout: $1) },
            local: .live
        )
    }
}

/// The full `visualizer` command-line tool (agent-cli lane).
///
/// It changes nothing on its own: every command that reads or changes app
/// state is one request to the running app over the private control socket,
/// and a command that needs the app exits 3 when it is not running. Only
/// `launch`, `commands`, `help` and the CLI halves of `doctor` and `version`
/// work without it. The CLI never opens the app's files, settings or ledger.
public enum VisualizerCLI {
    /// How long a normal command waits for the app (backups take a while).
    public static let responseTimeout = TimeInterval(ControlChannel.responseTimeoutSeconds)
    /// How long a liveness check (`launch`) waits.
    public static let pingTimeout: TimeInterval = 5
    /// How long `launch --wait` waits for the app to answer, in all.
    public static let launchWaitSeconds: TimeInterval = 30
    /// The pause between two of `launch --wait`'s tries.
    static let launchRetryInterval: TimeInterval = 0.25

    /// Failures the CLI's own side of the socket produces: the app was not
    /// reached, or its answer never arrived whole. Anything else is the app's
    /// own answer.
    static let clientSideFailureCodes: Set<String> = [
        ControlClientError.notRunning, ControlClientError.socketDenied, ControlClientError.socketPathInvalid,
        ControlClientError.timeout, ControlClientError.connectionClosed, ControlClientError.malformedReply,
    ]

    /// The process entry: runs, writes both streams, returns the exit code.
    public static func main(_ arguments: [String]) -> Int32 {
        // A write to a closed socket or pipe must be an error the CLI reports,
        // never a signal that kills it with status 141.
        signal(SIGPIPE, SIG_IGN)
        let outcome = run(arguments, context: .live)
        writeAll(outcome.stdout, to: STDOUT_FILENO)
        writeAll(outcome.stderr, to: STDERR_FILENO)
        return outcome.exit.rawValue
    }

    static func writeAll(_ text: String, to descriptor: Int32) {
        guard !text.isEmpty else { return }
        let bytes = Array(text.utf8)
        var offset = 0
        while offset < bytes.count {
            let written = bytes[offset...].withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
            if written > 0 {
                offset += written
            } else if written < 0 && errno == EINTR {
                continue
            } else {
                return
            }
        }
    }

    public static func run(_ arguments: [String], context: VisualizerCLIContext) -> VisualizerCLIOutcome {
        switch VisualizerCLIParser.parse(arguments) {
        case .help(let topic, let json):
            return help(topic, json: json)
        case .failure(let error, let json, let command):
            return Output(json: json, command: command, style: style(context)).failure(error)
        case .run(let invocation):
            return execute(invocation, context: context)
        }
    }

    static func style(_ context: VisualizerCLIContext) -> VisualizerCLIRender.Style {
        VisualizerCLIRender.Style(now: context.now(), timeZone: context.timeZone)
    }

    // MARK: - Output

    /// Builds the stdout/stderr pair for one run. JSON mode prints exactly one
    /// envelope on stdout and nothing on stderr; human mode prints readable
    /// text on stdout and one error line on stderr.
    struct Output {
        let json: Bool
        let command: String?
        let style: VisualizerCLIRender.Style

        static func encode(_ object: [String: Any]) -> String {
            guard JSONSerialization.isValidJSONObject(object),
                  let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]),
                  let text = String(data: data, encoding: .utf8) else {
                return #"{"error":{"code":"unencodable_result","exit":1,"message":"The answer could not be encoded."},"ok":false,"schema":"visualizer-cli/1"}"#
            }
            return text
        }

        func envelope(ok: Bool) -> [String: Any] {
            ["schema": VisualizerCommands.jsonSchema, "command": command ?? NSNull(), "ok": ok]
        }

        func success(_ result: [String: Any], human: String, partial: Bool = false) -> VisualizerCLIOutcome {
            let exit: VisualizerExit = partial ? .partial : .ok
            if json {
                var object = envelope(ok: true)
                object["result"] = result
                if partial { object["partial"] = true }
                return VisualizerCLIOutcome(exit: exit, stdout: Self.encode(object) + "\n", stderr: "")
            }
            let note = partial ? "visualizer: some of this answer is unavailable (partial coverage).\n" : ""
            return VisualizerCLIOutcome(exit: exit, stdout: Self.terminated(human), stderr: note)
        }

        /// `result` rides along when the CLI could still answer part of the
        /// question (the settings catalogue, the doctor's own checks).
        func failure(_ error: VisualizerCLIError, result: [String: Any]? = nil, human: String? = nil) -> VisualizerCLIOutcome {
            let failure = error.failure
            if json {
                var object = envelope(ok: false)
                var detail: [String: Any] = ["code": failure.code, "message": failure.message, "exit": Int(failure.exit.rawValue)]
                if !failure.detail.isEmpty { detail["detail"] = failure.detail }
                if !error.suggestions.isEmpty { detail["commands"] = error.suggestions }
                object["error"] = detail
                if let result { object["result"] = result }
                return VisualizerCLIOutcome(exit: failure.exit, stdout: Self.encode(object) + "\n", stderr: "")
            }
            // The not-running sentence already starts with the program's name.
            var lines = [failure.message.hasPrefix("visualizer ") ? failure.message : "visualizer: \(failure.message)"]
            for key in failure.detail.keys.sorted() {
                lines.append("")
                lines.append(failure.detail[key] ?? "")
            }
            if !error.suggestions.isEmpty && error.suggestions.count <= 16 {
                lines += error.suggestions.map { "  visualizer \($0)" }
            }
            return VisualizerCLIOutcome(exit: failure.exit, stdout: human.map(Self.terminated) ?? "",
                                        stderr: lines.joined(separator: "\n") + "\n")
        }

        static func terminated(_ text: String) -> String {
            text.isEmpty || text.hasSuffix("\n") ? text : text + "\n"
        }
    }

    static func help(_ topic: VisualizerHelpTopic, json: Bool) -> VisualizerCLIOutcome {
        let text = VisualizerCLIRender.helpText(topic)
        guard json else { return VisualizerCLIOutcome(exit: .ok, stdout: Output.terminated(text), stderr: "") }
        let result = VisualizerCLIRender.helpDocument(topic)
        var object: [String: Any] = ["schema": VisualizerCommands.jsonSchema, "command": "help", "ok": true]
        object["result"] = result
        return VisualizerCLIOutcome(exit: .ok, stdout: Output.encode(object) + "\n", stderr: "")
    }

    // MARK: - Running one command

    static func execute(_ invocation: VisualizerInvocation, context: VisualizerCLIContext) -> VisualizerCLIOutcome {
        let output = Output(json: invocation.json, command: invocation.commandName, style: style(context))
        let socketURL = ControlChannel.socketURL(flag: invocation.socket, environment: context.environment)
        let overridden = !(invocation.socket ?? "").isEmpty
            || !(context.environment[ControlChannel.socketEnvironmentKey] ?? "").isEmpty

        switch invocation.spec.id {
        case "app.commands":
            return output.success(VisualizerCLIRender.commandsDocument(), human: VisualizerCLIRender.commandsText())
        case "app.launch":
            return launch(invocation, context: context, socketURL: socketURL, overridden: overridden, output: output)
        default:
            break
        }

        var args = invocation.requestArgs
        // #192: a command that shares a secret or grants access never asks
        // and never runs on a typed "yes": only --yes, given after the person
        // agreed. Checked before any secret is read from standard input.
        if invocation.sharesSecretOrGrantsAccess {
            guard invocation.yes else {
                return output.failure(VisualizerCLIError(AppControlGate.sharesSecretRefusal(
                    VisualizerCommands.displayName(of: invocation.spec.id, args: args))))
            }
            args["confirmed"] = true
        }
        if invocation.isDestructive {
            if !invocation.yes, let refusal = confirm(invocation, context: context) {
                return output.failure(refusal)
            }
            args["confirmed"] = true
        }
        var secrets: [String] = []
        if invocation.spec.secretFromStdin {
            switch readSecret(invocation, context: context) {
            case .failure(let failure):
                // The --from-file path may be the key itself, pasted in the
                // wrong place: no refusal ever repeats a typed value as given.
                return output.failure(VisualizerCLIError(VisualizerCLIParser.scrubbed(failure, typed: invocation.typedValues)))
            case .success(let secret):
                args["secret"] = secret
                secrets.append(secret)
            }
        }
        var importFolder: URL?
        defer { if let importFolder { VisualizerBackupTransfer.removeStaging(importFolder) } }
        if invocation.spec.id == "backups.import", let file = invocation.arguments["file"] {
            switch VisualizerBackupTransfer.stageImport(file, stagingRoot: context.local.stagingRoot,
                                                        currentDirectory: context.local.currentDirectory,
                                                        now: context.now()) {
            case .failure(let failure):
                return output.failure(VisualizerCLIError(VisualizerCLIParser.scrubbed(failure, typed: invocation.typedValues)))
            case .success(let staged):
                importFolder = staged.folder
                args["file"] = staged.file.path
            }
        }

        let reply = context.transport(socketURL, responseTimeout).send(command: invocation.spec.id, args: args)
        return finish(invocation, reply: reply, context: context, output: output, socketURL: socketURL, secrets: secrets)
    }

    static func finish(_ invocation: VisualizerInvocation, reply: ControlReply, context: VisualizerCLIContext,
                       output: Output, socketURL: URL, secrets: [String] = []) -> VisualizerCLIOutcome {
        let id = invocation.spec.id
        switch reply {
        case .failure(let unscrubbed):
            // The app may repeat what was typed ("No active key is named …").
            let failure = VisualizerCLIParser.scrubbed(unscrubbed, typed: invocation.typedValues, secrets: secrets)
            let clientSide = clientSideFailureCodes.contains(failure.code)
            switch id {
            case "settings.list" where failure.code == ControlClientError.notRunning:
                return catalogueWithoutApp(invocation, failure: failure, output: output)
            case "app.doctor":
                // Whatever kept the app from answering, the CLI's own checks
                // still run: that is the case `doctor` exists to diagnose.
                let state: VisualizerDoctor.AppState = failure.code == ControlClientError.notRunning
                    ? .notRunning : (clientSide ? .unreachable(failure) : .failedToAnswer(failure))
                let result = VisualizerDoctor.merge(
                    app: [], local: VisualizerDoctor.localChecks(state, local: context.local, environment: context.environment),
                    state: state)
                return output.failure(VisualizerCLIError(failure), result: result.json,
                                      human: VisualizerCLIRender.doctor(result, output.style))
            case "app.version" where failure.code == ControlClientError.notRunning:
                let result = VersionResult(cli: version(using: context.local), app: nil, appRunning: false)
                return output.success(result.json, human: VisualizerCLIRender.version(result, output.style))
            case "app.version" where clientSide:
                // The CLI's own version is still known; the app's is not.
                let result = VersionResult(cli: version(using: context.local), app: nil)
                return output.failure(VisualizerCLIError(failure), result: result.json,
                                      human: VisualizerCLIRender.version(result, output.style))
            default:
                return output.failure(VisualizerCLIError(failure))
            }

        case .ok(let result, let partial):
            var printed = result
            var partial = partial
            switch id {
            case "backups.create":
                guard let staged = BackupStagedResult(json: result) else {
                    return output.failure(VisualizerCLIError(.failed(ControlClientError.malformedReply,
                                                                     "visualizer's answer could not be read.")))
                }
                switch VisualizerBackupTransfer.collect(staged, destination: invocation.string("to"),
                                                        stagingRoot: context.local.stagingRoot,
                                                        currentDirectory: context.local.currentDirectory,
                                                        homeDirectory: context.local.homeDirectory) {
                case .failure(let failure):
                    return output.failure(VisualizerCLIError(VisualizerCLIParser.scrubbed(failure, typed: invocation.typedValues)))
                case .success(let saved): printed = saved.json
                }
            case "app.doctor":
                // The app's facts sharpen the CLI's own checks (which copy
                // is running, its version), so ask for them too.
                let app = runningAppInfo(socketURL: socketURL, context: context)
                let decoded = DoctorResult(json: result)
                let state: VisualizerDoctor.AppState = decoded == nil ? .unreadable(app) : .running(app)
                let merged = VisualizerDoctor.merge(
                    app: decoded?.checks ?? [],
                    local: VisualizerDoctor.localChecks(state, local: context.local, environment: context.environment),
                    state: state)
                printed = merged.json
                // An answer this CLI cannot read leaves the app's areas
                // unknown: partial coverage, exit 5, never a silent 0.
                if decoded == nil { partial = true }
            case "app.version":
                var version = VersionResult(json: result) ?? VersionResult(app: nil)
                version.cli = self.version(using: context.local)
                version.appRunning = true
                printed = version.json
            case "cli.status", "cli.install", "cli.remove":
                // The CLI runs in the person's own shell: its PATH is the one
                // that decides whether `visualizer` is found by name.
                if var tool = CommandLineToolResult(json: result) {
                    tool.onPath = CommandLineToolLink.isOnPath(context.environment["PATH"],
                                                               home: context.local.homeDirectory) ?? tool.onPath
                    printed = tool.json
                }
            default:
                break
            }
            let human = VisualizerCLIRender.human(commandID: id, result: printed, style: output.style)
                ?? "visualizer: this CLI could not read every field of the answer; here it is as JSON.\n"
                    + VisualizerCLIRender.prettyJSON(printed)
            return output.success(printed, human: human, partial: partial)
        }
    }

    /// The running app's version and bundle, or nil when it does not say.
    static func runningAppInfo(socketURL: URL, context: VisualizerCLIContext) -> AppInfo? {
        guard case .ok(let result, _) = context.transport(socketURL, pingTimeout).send(command: "app.version", args: [:]) else {
            return nil
        }
        return VersionResult(json: result)?.app
    }

    /// `settings list` while the app is not running: the compiled-in
    /// catalogue with every value null, so discovery still works; exit 3.
    static func catalogueWithoutApp(_ invocation: VisualizerInvocation, failure: ControlFailure,
                                    output: Output) -> VisualizerCLIOutcome {
        let page = invocation.string("page")
        let rows = SettingsCatalog.all.filter { page == nil || $0.page == page }.map { SettingRow(spec: $0, value: nil) }
        let result = SettingsListResult(settings: rows, appRunning: false)
        return output.failure(VisualizerCLIError(failure), result: result.json,
                              human: VisualizerCLIRender.settingsList(result, output.style))
    }

    // MARK: - Confirmation and secrets

    /// Returns nil when confirmed. JSON mode never prompts: an agent gets
    /// exit 4 `confirmation_required` and reruns with `--yes`.
    static func confirm(_ invocation: VisualizerInvocation, context: VisualizerCLIContext) -> VisualizerCLIError? {
        let name = invocation.commandName
        guard !invocation.json, context.stdinIsTerminal, context.stdoutIsTerminal else {
            return VisualizerCLIError(.refused(ControlClientError.confirmationRequired,
                                               "\(name) changes or deletes data. Run it again with --yes to confirm."))
        }
        let what: String
        if invocation.spec.id == "settings.reset", let page = invocation.string("page") {
            what = "Reset every setting on the \(page) page to its default."
        } else {
            what = invocation.spec.summary + "."
        }
        context.writePrompt("visualizer \(name): \(what)\nType yes to continue: ")
        let answer = context.readConfirmation()?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard answer == "yes" else {
            return VisualizerCLIError(.refused(ControlClientError.confirmationRequired, "Not confirmed. Nothing was changed."))
        }
        return nil
    }

    static func readSecret(_ invocation: VisualizerInvocation, context: VisualizerCLIContext) -> Result<String, ControlFailure> {
        if let path = invocation.string("from-file") {
            return VisualizerCLISecrets.read(file: path, relativeTo: context.local.currentDirectory)
        }
        if context.stdinIsTerminal {
            guard !invocation.json else {
                return .failure(.usage("secret_required",
                                       "Pipe the key on standard input, or use --from-file PATH (--json never prompts)."))
            }
            let prompt: String
            if invocation.spec.id == "peer.key.set" {
                prompt = "Key from the first machine (typing is hidden): "
            } else {
                prompt = "\(VisualizerCLIRender.providerName(invocation.arguments["provider"] ?? "")) key (typing is hidden): "
            }
            guard let typed = context.readHiddenSecret(prompt) else {
                return .failure(.usage("secret_required", "No key was typed."))
            }
            return VisualizerCLISecrets.clean(Data(typed.utf8))
        }
        guard let data = context.readStandardInput(VisualizerCLISecrets.maximumBytes) else {
            return .failure(.usage("secret_too_large", "The key is longer than \(VisualizerCLISecrets.maximumBytes) bytes."))
        }
        return VisualizerCLISecrets.clean(data)
    }

    // MARK: - launch

    /// Added to every failed `launch`: a copy macOS has not verified yet
    /// (newly downloaded or updated) does not start until a person clicks
    /// Open Anyway, and nothing else says so at that moment.
    public static let gatekeeperHint = "If macOS says it cannot verify visualizer, open System Settings › Privacy & Security and click Open Anyway."

    static func launch(_ invocation: VisualizerInvocation, context: VisualizerCLIContext, socketURL: URL,
                       overridden: Bool, output: Output) -> VisualizerCLIOutcome {
        func answeringApp(timeout: TimeInterval = pingTimeout) -> AppInfo?? {
            guard case .ok(let result, _) = context.transport(socketURL, timeout).send(command: "app.version", args: [:]) else {
                return nil
            }
            return .some(VersionResult(json: result)?.app)
        }

        let alreadyRunning = answeringApp()
        let target: VisualizerLaunchTarget
        switch VisualizerLaunchTarget.resolve(executablePath: context.local.executablePath(),
                                              appFlag: invocation.string("app"), socketOverridden: overridden,
                                              bundleInfo: context.local.bundleInfo) {
        case .failure(let failure):
            return output.failure(VisualizerCLIError(VisualizerCLIParser.scrubbed(failure, typed: invocation.typedValues)))
        case .success(let resolved): target = resolved
        }
        let status = context.local.openApplication(target.openArguments)
        var opened: String?
        if case .bundle(let app, _) = target {
            opened = VisualizerCLIPathLabel.display(app, home: context.local.homeDirectory)
        }
        guard status == 0 else {
            return output.failure(VisualizerCLIError(.failed("launch_failed",
                                                             "macOS could not start visualizer (open exited with \(status)). " + gatekeeperHint)))
        }
        // Even an answering app must receive macOS open: its reopen callback
        // brings back the dashboard when both icons and all windows are hidden.
        if let running = alreadyRunning {
            let result = LaunchResult(alreadyRunning: true, opened: opened, method: target.method,
                                      running: true, waited: false, app: running)
            return output.success(result.json, human: VisualizerCLIRender.launch(result, output.style))
        }
        var result = LaunchResult(alreadyRunning: false, opened: opened, method: target.method, running: false,
                                  waited: invocation.flag("wait"), app: nil)
        if invocation.flag("wait") {
            // ONE deadline for the whole wait. A starting app may accept a
            // connection and answer late, so each try gets only what is left
            // (at most the ping timeout): 30 seconds means 30 seconds, never
            // 120 tries of 5. The try count is a backstop for a clock that
            // does not move.
            let deadline = context.now().addingTimeInterval(launchWaitSeconds)
            var tries = Int(launchWaitSeconds / launchRetryInterval)
            while tries > 0 {
                tries -= 1
                let pause = min(launchRetryInterval, deadline.timeIntervalSince(context.now()))
                guard pause > 0 else { break }
                context.local.sleep(pause)
                let remaining = deadline.timeIntervalSince(context.now())
                guard remaining > 0 else { break }
                if let running = answeringApp(timeout: min(pingTimeout, remaining)) {
                    result.running = true
                    result.app = running
                    break
                }
            }
            guard result.running else {
                return output.failure(VisualizerCLIError(.unavailable(ControlClientError.timeout,
                    "visualizer was started but did not answer within \(Int(launchWaitSeconds)) seconds. " + gatekeeperHint)),
                                      result: result.json)
            }
        }
        return output.success(result.json, human: VisualizerCLIRender.launch(result, output.style))
    }
}
