import Foundation

/// One parsed `visualizer` command line.
///
/// `requestArgs` is what the app's router receives, by one rule an agent can
/// predict: positional arguments by their `CLIArgumentSpec.name`, options by
/// their `CLIOptionSpec.requestName` (the table's spelling, `page-size`,
/// `accept-disclosure`; an option renamed later travels under its older
/// spelling, `other-mac`, #138), a bare flag as `true`, a valued option as its string,
/// a repeatable option as an array of strings, plus the spelling's `fixedArgs`.
/// Options that only the CLI acts on never reach the app; which ones those
/// are is decided per command (`backups create --to` is a file path the CLI
/// moves the backup to, but `usage --to` is the last period the app must see).
public struct VisualizerInvocation {
    public let spec: CLICommandSpec
    /// Positional arguments by name.
    public let arguments: [String: String]
    /// Options by name: `true`, a string, or an array of strings.
    public let options: [String: Any]
    public let json: Bool
    public let yes: Bool
    public let socket: String?

    /// The canonical words, for the JSON envelope's `command`.
    public var commandName: String { spec.displayName }

    /// `settings reset --page` resets a whole page, so it needs `--yes` like
    /// the table's destructive commands; `settings reset <id>` does not.
    public var isDestructive: Bool {
        spec.destructive || (spec.id == "settings.reset" && options["page"] != nil)
    }

    /// Hands out or accepts a secret, or grants access (#192): needs `--yes`,
    /// with no prompt, so the person is asked before the command runs.
    public var sharesSecretOrGrantsAccess: Bool {
        AppControlGate.sharesSecretOrGrantsAccess(command: spec.id, args: requestArgs)
    }

    /// The options each command acts on in the CLI alone, by command id. Any
    /// other option of any command travels to the app exactly as typed.
    public static let clientSideOptions: [String: Set<String>] = [
        "backups.create": ["to"],
        "peer.key.set": ["from-file"],
        "providers.key.set": ["from-file"],
        "app.launch": ["wait", "app"],
    ]

    public static func isClientSide(_ option: String, of spec: CLICommandSpec) -> Bool {
        clientSideOptions[spec.id]?.contains(option) == true
    }

    public var requestArgs: [String: Any] {
        var args: [String: Any] = [:]
        for (key, value) in spec.fixedArgs { args[key] = value }
        for (key, value) in arguments { args[key] = value }
        for (key, value) in options where !Self.isClientSide(key, of: spec) {
            args[spec.options.first { $0.name == key }?.requestName ?? key] = value
        }
        return args
    }

    public func string(_ option: String) -> String? { options[option] as? String }
    public func flag(_ option: String) -> Bool { options[option] as? Bool ?? false }

    /// Every value typed on the command line (arguments and option values),
    /// so an answer that repeats one can be re-quoted safely.
    public var typedValues: [String] {
        Array(arguments.values) + options.values.flatMap { value -> [String] in
            if let list = value as? [String] { return list }
            if let text = value as? String { return [text] }
            return []
        }
    }
}

/// What a help request asks for.
public enum VisualizerHelpTopic: Equatable {
    case overview
    /// Words that start longer spellings (`keys`, `network dashboard`, `peer key`).
    case group([String])
    case command(CLICommandSpec)
}

/// A refusal the CLI produces itself, before (or instead of) asking the app.
public struct VisualizerCLIError: Error {
    public let failure: ControlFailure
    /// Commands to suggest, as full spellings (`keys create`).
    public let suggestions: [String]

    public init(_ failure: ControlFailure, suggestions: [String] = []) {
        self.failure = failure
        self.suggestions = suggestions
    }
}

public enum VisualizerParseResult {
    case run(VisualizerInvocation)
    case help(VisualizerHelpTopic, json: Bool)
    /// `command` is the canonical words when they were recognised.
    case failure(VisualizerCLIError, json: Bool, command: String?)
}

/// The generic parser: everything it knows comes from `VisualizerCommands.all`
/// and `SettingsCatalog`, so a new command or setting needs no parser change.
public enum VisualizerCLIParser {
    /// Global flags, accepted anywhere on the line.
    public static let globalFlags: [(spelling: String, summary: String)] = [
        ("--json", "Print one JSON document on standard output (schema \(VisualizerCommands.jsonSchema))"),
        ("--yes", "Confirm a destructive command without a prompt; required for a command that shares a secret or grants access"),
        ("--socket PATH", "Talk to the visualizer listening on PATH (or set \(ControlChannel.socketEnvironmentKey))"),
        ("-h, --help", "Help for any command or group; works without the app"),
    ]

    /// Every option name that takes a value in ANY command. The table has no
    /// name that is a bare flag in one command and valued in another, so a
    /// value can be told from a word before the command is known.
    static let valuedOptionNames: Set<String> = {
        Set(VisualizerCommands.all.flatMap(\.options).filter { $0.valueName != nil }.flatMap { [$0.name] + $0.aliases })
    }()

    /// Every spelling (words and aliases).
    static var spellings: [[String]] {
        VisualizerCommands.all.flatMap { [$0.words] + $0.aliases }
    }

    /// Word sequences that start a LONGER spelling: `keys`, `network`,
    /// `network dashboard`, `peer key`, `history`.
    static let groupPrefixes: Set<[String]> = {
        var prefixes = Set<[String]>()
        for spelling in spellings where spelling.count > 1 {
            for length in 1..<spelling.count { prefixes.insert(Array(spelling.prefix(length))) }
        }
        return prefixes
    }()

    /// The commands under a group, in table order, each once.
    public static func commands(under words: [String]) -> [CLICommandSpec] {
        var seen = Set<String>()
        return VisualizerCommands.all.filter { spec in
            let matches = ([spec.words] + spec.aliases).contains { $0.count >= words.count && Array($0.prefix(words.count)) == words }
            return matches && seen.insert(spec.displayName).inserted
        }
    }

    public static func isGroup(_ words: [String]) -> Bool { groupPrefixes.contains(words) }

    private struct OptionToken {
        let name: String
        let value: String?
        let inline: Bool
    }

    // MARK: - Parse

    public static func parse(_ arguments: [String]) -> VisualizerParseResult {
        var json = false
        var yes = false
        var help = false
        var socket: String?
        var positional: [String] = []
        var optionTokens: [OptionToken] = []
        var tokenError: VisualizerCLIError?
        var endOfOptions = false

        var index = 0
        while index < arguments.count {
            let token = arguments[index]
            index += 1
            if endOfOptions || token == "-" || !token.hasPrefix("-") {
                positional.append(token)
                continue
            }
            if token == "--" {
                endOfOptions = true
                continue
            }
            switch token {
            case "-h", "--help": help = true; continue
            case "--json": json = true; continue
            case "--yes": yes = true; continue
            default: break
            }
            guard token.hasPrefix("--") else {
                if tokenError == nil {
                    tokenError = VisualizerCLIError(.usage("unknown_option", "Unknown option \(displayable(token)). Options start with --."))
                }
                continue
            }
            let body = token.dropFirst(2)
            var name = String(body)
            var inlineValue: String?
            if let equals = body.firstIndex(of: "=") {
                name = String(body[body.startIndex..<equals])
                inlineValue = String(body[body.index(after: equals)...])
            }
            if ["json", "yes", "help"].contains(name) {
                if tokenError == nil {
                    tokenError = VisualizerCLIError(.usage("invalid_value", "--\(name) takes no value."))
                }
                continue
            }
            if name == "socket" || valuedOptionNames.contains(name) {
                var value = inlineValue
                if value == nil, index < arguments.count {
                    value = arguments[index]
                    index += 1
                }
                guard let value else {
                    if tokenError == nil {
                        tokenError = VisualizerCLIError(.usage("missing_value", "--\(name) needs a value."))
                    }
                    continue
                }
                if name == "socket" {
                    socket = value
                } else {
                    optionTokens.append(OptionToken(name: name, value: value, inline: inlineValue != nil))
                }
            } else {
                optionTokens.append(OptionToken(name: name, value: inlineValue, inline: inlineValue != nil))
            }
        }

        // A lone `--version` is the `version` command, as in most tools.
        if positional.isEmpty, optionTokens.count == 1, optionTokens[0].name == "version", optionTokens[0].value == nil {
            positional = ["version"]
            optionTokens = []
        }
        // `help [words…]` is help for those words.
        if positional.first == "help" {
            let words = Array(positional.dropFirst())
            if words.isEmpty { return .help(.overview, json: json) }
            if let topic = helpTopic(for: words) { return .help(topic, json: json) }
            return .failure(unknownCommand(words), json: json, command: nil)
        }
        if positional.isEmpty {
            if let tokenError, !help { return .failure(tokenError, json: json, command: nil) }
            if help || optionTokens.isEmpty { return .help(.overview, json: json) }
            return .failure(VisualizerCLIError(.usage("missing_command", "Name a command first. See: visualizer --help")),
                            json: json, command: nil)
        }
        if help {
            if let topic = helpTopic(for: positional) { return .help(topic, json: json) }
            return .failure(unknownCommand(positional), json: json, command: nil)
        }

        guard let match = VisualizerCommands.match(positional) else {
            return .failure(unknownCommand(positional), json: json, command: nil)
        }
        let spec = match.spec
        let leftover = Array(positional[match.consumed...])
        let typed = Array(positional.prefix(match.consumed))

        // `peer key` with nothing after: the next word starts a longer
        // spelling that was not finished. Never fall through to `peer status`.
        if !leftover.isEmpty, isGroup(Array(positional.prefix(match.consumed + 1))) {
            var deepest = match.consumed + 1
            while deepest < positional.count, isGroup(Array(positional.prefix(deepest + 1))) { deepest += 1 }
            return .failure(incomplete(Array(positional.prefix(deepest))), json: json, command: nil)
        }
        if let tokenError {
            // Only an unknown option quotes what was typed.
            let echoes = tokenError.failure.code == "unknown_option"
            let refusal = spec.secretFromStdin && echoes ? withoutEcho(tokenError.failure.code, spec) : tokenError
            return .failure(refusal, json: json, command: spec.displayName)
        }

        if leftover.count > spec.arguments.count {
            if isGroup(typed) && spec.arguments.isEmpty {
                return .failure(unknownCommand(Array(positional.prefix(match.consumed + 1))), json: json, command: nil)
            }
            let message: String
            if spec.secretFromStdin {
                // Never echo: the extra word may be the secret itself.
                message = "\(spec.displayName) never takes a key on the command line. Pipe it on standard input, or use --from-file PATH."
            } else {
                message = "\(spec.displayName) does not take \"\(displayable(leftover[spec.arguments.count]))\". See: visualizer \(spec.displayName) --help"
            }
            return .failure(VisualizerCLIError(.usage("unexpected_argument", message)), json: json, command: spec.displayName)
        }

        var named: [String: String] = [:]
        for (position, argument) in spec.arguments.enumerated() {
            guard position < leftover.count else {
                if argument.required {
                    let expectation = argument.choices.map { $0.joined(separator: " or ") } ?? "<\(argument.name)>"
                    let suggestions = isGroup(typed) ? commands(under: typed).map(\.displayName) : []
                    return .failure(VisualizerCLIError(.usage("missing_argument", "\(spec.displayName) needs \(expectation)."),
                                                       suggestions: suggestions),
                                    json: json, command: spec.displayName)
                }
                continue
            }
            var value = leftover[position]
            if let choices = argument.choices {
                guard let choice = choices.first(where: { $0.lowercased() == value.lowercased() }) else {
                    // A command that reads a key never quotes a refused word:
                    // it may be the key, typed where the name belongs.
                    let message = spec.secretFromStdin
                        ? "\(spec.displayName) takes \(choices.joined(separator: " or ")); the key itself goes on standard input (or --from-file PATH), never on the command line."
                        : "\(spec.displayName) <\(argument.name)> takes \(choices.joined(separator: ", ")); got \"\(displayable(value))\"."
                    return .failure(VisualizerCLIError(.usage("invalid_value", message)), json: json, command: spec.displayName)
                }
                value = choice
            }
            named[argument.name] = value
        }

        var options: [String: Any] = [:]
        for token in optionTokens {
            // An older spelling (#138 `--other-mac`) is filed under the
            // option's current name, so the app only ever sees that one.
            guard let option = spec.options.first(where: { $0.answers(to: token.name) }) else {
                let refusal = spec.secretFromStdin ? withoutEcho("unknown_option", spec) : VisualizerCLIError(.usage("unknown_option",
                    "\(spec.displayName) has no option --\(displayable(token.name)). See: visualizer \(spec.displayName) --help"))
                return .failure(refusal, json: json, command: spec.displayName)
            }
            guard option.valueName != nil else {
                if token.inline {
                    return .failure(VisualizerCLIError(.usage("invalid_value", "--\(option.name) takes no value.")),
                                    json: json, command: spec.displayName)
                }
                options[option.name] = true
                continue
            }
            var value = token.value ?? ""
            if let choices = option.choices {
                guard let choice = choices.first(where: { $0.lowercased() == value.lowercased() }) else {
                    let refusal = spec.secretFromStdin ? withoutEcho("invalid_value", spec) : VisualizerCLIError(.usage("invalid_value",
                        "--\(option.name) takes \(choices.joined(separator: ", ")); got \"\(displayable(value))\"."))
                    return .failure(refusal, json: json, command: spec.displayName)
                }
                value = choice
            }
            if option.repeatable {
                var list = options[option.name] as? [String] ?? []
                list.append(value)
                options[option.name] = list
            } else {
                guard options[option.name] == nil else {
                    return .failure(VisualizerCLIError(.usage("repeated_option", "--\(option.name) may be given only once.")),
                                    json: json, command: spec.displayName)
                }
                options[option.name] = value
            }
        }

        let invocation = VisualizerInvocation(spec: spec, arguments: named, options: options, json: json, yes: yes, socket: socket)
        if let problem = validate(invocation) {
            return .failure(problem, json: json, command: spec.displayName)
        }
        return .run(invocation)
    }

    static func helpTopic(for words: [String]) -> VisualizerHelpTopic? {
        if isGroup(words) { return .group(words) }
        guard let match = VisualizerCommands.match(words) else { return nil }
        let leftover = words.count - match.consumed
        if leftover > match.spec.arguments.count { return nil }
        return .command(match.spec)
    }

    static func unknownCommand(_ words: [String]) -> VisualizerCLIError {
        // Suggest the deepest group the words start, or the top level.
        var group: [String] = []
        for length in stride(from: words.count, through: 1, by: -1) where isGroup(Array(words.prefix(length))) {
            group = Array(words.prefix(length))
            break
        }
        let typed = words.prefix(4).map { displayable($0) }.joined(separator: " ")
        if group.isEmpty {
            return VisualizerCLIError(.usage("unknown_command", "Unknown command \"\(typed)\". See: visualizer --help"),
                                      suggestions: VisualizerCommands.topLevelWords)
        }
        let groupName = group.joined(separator: " ")
        return VisualizerCLIError(.usage("unknown_command", "Unknown command \"\(typed)\". \"\(groupName)\" has these commands:"),
                                  suggestions: commands(under: group).map(\.displayName))
    }

    /// A typed word as an error may quote it: shortened, and never a word
    /// shaped like a secret (someone pasted a key in the wrong place).
    static func displayable(_ word: String, limit: Int = 40) -> String {
        if AccessKeySecret.canonical(word) != nil { return "(an access key)" }
        if looksLikeSecret(word) { return "(a value that looks like a key)" }
        return String(word.prefix(limit))
    }

    /// The shape of a provider key or token: an unbroken run of at least 16
    /// ASCII letters and digits that mixes both. Words, numbers, dates,
    /// setting ids, routes, session ids and addresses have no such run.
    ///
    /// - Parameter minimumRun: the run that counts as a key. A key NAME is
    ///   judged with a longer run (`AccessKeyStore.isValidName`), so ordinary
    ///   names such as `iphone15promax2024` stay valid while a provider key
    ///   (a two-letter prefix, a dash and 32 hex characters) is refused.
    static func looksLikeSecret(_ word: String, minimumRun: Int = 16) -> Bool {
        var run = 0
        var letters = false
        var digits = false
        for byte in word.utf8 {
            let letter = (0x41...0x5a).contains(byte) || (0x61...0x7a).contains(byte)
            let digit = (0x30...0x39).contains(byte)
            guard letter || digit else {
                run = 0; letters = false; digits = false
                continue
            }
            run += 1
            letters = letters || letter
            digits = digits || digit
            if run >= minimumRun && letters && digits { return true }
        }
        return false
    }

    /// The refusal for a command that reads a key: it never quotes the word
    /// it refuses, which may be the key itself.
    static func withoutEcho(_ code: String, _ spec: CLICommandSpec) -> VisualizerCLIError {
        VisualizerCLIError(.usage(code,
            "\(spec.displayName) refused a word on its command line, and never repeats it: it may be the key. The key itself goes on standard input (or --from-file PATH). See: visualizer \(spec.displayName) --help"))
    }

    /// A Core refusal that quotes what was typed (`got "…"`), with the value
    /// shown the way this CLI shows any typed value.
    static func requoted(_ failure: ControlFailure, typed: String) -> ControlFailure {
        let raw = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        let quoted = "\"\(raw.prefix(80))\""
        let safe = "\"\(displayable(raw, limit: 80))\""
        guard quoted != safe, failure.message.contains(quoted) else { return failure }
        return ControlFailure(code: failure.code, message: failure.message.replacingOccurrences(of: quoted, with: safe),
                              exit: failure.exit, detail: failure.detail)
    }

    /// An answer that repeats something typed on the command line (the app's
    /// "No active key is named …"), with each typed value shown the way this
    /// CLI shows it, and each secret read from standard input never shown.
    public static func scrubbed(_ failure: ControlFailure, typed: [String], secrets: [String] = []) -> ControlFailure {
        var replacements: [(String, String)] = secrets.filter { !$0.isEmpty }.map { ($0, "(the key)") }
        for value in typed where !value.isEmpty {
            let safe = displayable(value, limit: Int.max)
            guard safe != value else { continue }
            for form in [value, String(value.prefix(80)), String(value.prefix(64)), String(value.prefix(40))] {
                replacements.append((form, safe))
            }
        }
        guard !replacements.isEmpty else { return failure }
        func clean(_ text: String) -> String {
            replacements.reduce(text) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
        }
        return ControlFailure(code: failure.code, message: clean(failure.message), exit: failure.exit,
                              detail: failure.detail.mapValues(clean))
    }

    static func incomplete(_ group: [String]) -> VisualizerCLIError {
        let groupName = group.joined(separator: " ")
        return VisualizerCLIError(.usage("unknown_command", "\"\(groupName)\" needs a command:"),
                                  suggestions: commands(under: group).map(\.displayName))
    }

    // MARK: - Checks that need no app

    /// Values the CLI can judge from Core alone, so a typo is a usage error
    /// even while the app is not running. The app checks again.
    static func validate(_ invocation: VisualizerInvocation) -> VisualizerCLIError? {
        let spec = invocation.spec
        func usage(_ code: String, _ message: String) -> VisualizerCLIError { VisualizerCLIError(.usage(code, message)) }

        for name in ["weeks", "limit", "page-size", "last"] {
            if spec.id != "usage", spec.id != "series", let text = invocation.string(name) {
                guard let number = Int(text), number > 0 else {
                    return usage("invalid_value", "--\(name) takes a whole number above zero; got \"\(displayable(text))\".")
                }
            }
        }

        switch spec.id {
        case "settings.get", "settings.set":
            let id = invocation.arguments["id"] ?? spec.fixedArgs["id"] ?? ""
            guard let setting = SettingsCatalog.spec(id) else { return unknownSetting(id) }
            if spec.id == "settings.set", let value = invocation.arguments["value"] ?? spec.fixedArgs["value"],
               case .failure(let failure) = SettingsCatalog.parse(value, for: setting) {
                return VisualizerCLIError(requoted(failure, typed: value))
            }
        case "settings.reset":
            let id = invocation.arguments["id"]
            let page = invocation.string("page")
            if id != nil && page != nil { return usage("invalid_value", "Give a setting id or --page, not both.") }
            if id == nil && page == nil { return usage("missing_argument", "settings reset needs a setting id, or --page PAGE --yes.") }
            if let id, SettingsCatalog.spec(id) == nil { return unknownSetting(id) }
        case "keys.create":
            let name = invocation.arguments["name"] ?? ""
            guard AccessKeyStore.isValidName(name) else { return invalidKeyName(name) }
            guard let scopes = invocation.options["scope"] as? [String], !scopes.isEmpty else {
                return usage("missing_option", "keys create needs --scope dashboard or peer (repeatable).")
            }
            if let expires = invocation.string("expires"), case .failure = AccessKeyExpiry.parse(expires) {
                return usage("invalid_value", "--expires takes never, 30d, 12h, 2w, YYYY-MM-DD or an ISO time; got \"\(displayable(expires))\".")
            }
        case "keys.rename":
            let new = invocation.arguments["new"] ?? ""
            guard AccessKeyStore.isValidName(new) else { return invalidKeyName(new) }
        case "peer.address":
            let lan = invocation.string("lan")
            let tailscale = invocation.string("tailscale")
            if lan == nil && tailscale == nil { return usage("missing_option", "peer address needs --lan IP, --tailscale IP, or both.") }
            for (value, id) in [(lan, "network.other-mac.lan-address"), (tailscale, "network.other-mac.tailscale-address")] {
                guard let value, let setting = SettingsCatalog.spec(id) else { continue }
                if case .failure(let failure) = SettingsCatalog.parse(value, for: setting) {
                    return VisualizerCLIError(requoted(failure, typed: value))
                }
            }
        case "budgets.set":
            let text = invocation.arguments["usd"] ?? ""
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            guard trimmed.range(of: #"^[0-9]+(\.[0-9]{1,2})?$"#, options: .regularExpression) != nil else {
                return usage("invalid_value", "budgets set takes an amount in US dollars such as 25 or 12.50; got \"\(displayable(text))\".")
            }
        default:
            break
        }
        return nil
    }

    static func unknownSetting(_ id: String) -> VisualizerCLIError {
        VisualizerCLIError(.notFound("unknown_setting", "There is no setting \"\(displayable(id, limit: 80))\". See: visualizer settings list"))
    }

    /// A refused key name. The store's message never quotes a name shaped
    /// like a key or token (it says a name cannot be one); any other name is
    /// quoted the way the CLI quotes every typed word.
    static func invalidKeyName(_ name: String) -> VisualizerCLIError {
        let shown = AccessKeyStore.nameLooksLikeSecret(name) ? name : displayable(name)
        return VisualizerCLIError(.from(AccessKeyError.invalidName(shown)))
    }
}
