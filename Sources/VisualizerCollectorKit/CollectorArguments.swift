import ClaudeVisualizerCore
import Foundation

/// `visualizer-collector [--data-dir DIR] [--peer-port N] [--interval SECONDS]`
///
/// Without `--data-dir` the folder is `$XDG_DATA_HOME/visualizer`
/// (`~/.local/share/visualizer`). The Other Mac port defaults to 8078, the
/// port the Mac dials; 0 asks the kernel (tests).
public struct CollectorArguments: Equatable {
    public enum Action: Equatable { case run, version, help }

    public var action: Action = .run
    public var dataDirectory: String?
    public var peerPort = PeerRules.appStatePort
    public var interval: TimeInterval = 15

    public static let usage = """
    visualizer-collector — the headless Linux collector for visualizer.

    Serves this machine's coding-tool sessions, read-only, to the Mac's Other machines
    view. Local network and Tailscale stay off until enabled with the visualizer
    command-line tool (visualizer network other-mac tailscale on), and then need
    a peer-scoped key (visualizer keys create NAME --scope peer).

    Usage: visualizer-collector [--data-dir DIR] [--peer-port N] [--interval SECONDS]
           visualizer-collector --version | --help
    """

    public static func parse(_ arguments: [String]) -> Result<CollectorArguments, CollectorDaemon.StartError> {
        var parsed = CollectorArguments()
        var index = 0
        func value(_ flag: String) -> Result<String, CollectorDaemon.StartError> {
            guard index + 1 < arguments.count, !arguments[index + 1].isEmpty else {
                return .failure(.init(message: "\(flag) needs a value"))
            }
            return .success(arguments[index + 1])
        }
        while index < arguments.count {
            let flag = arguments[index]
            switch flag {
            case "--version", "version":
                parsed.action = .version
                index += 1
                continue
            case "--help", "-h", "help":
                parsed.action = .help
                index += 1
                continue
            case "--data-dir":
                switch value(flag) {
                case .failure(let error): return .failure(error)
                case .success(let text):
                    guard text.hasPrefix("/") else { return .failure(.init(message: "--data-dir must be an absolute path")) }
                    parsed.dataDirectory = text
                }
            case "--peer-port":
                switch value(flag) {
                case .failure(let error): return .failure(error)
                case .success(let text):
                    guard let number = Int(text), (0...65_535).contains(number) else {
                        return .failure(.init(message: "--peer-port is not a valid port"))
                    }
                    parsed.peerPort = number
                }
            case "--interval":
                switch value(flag) {
                case .failure(let error): return .failure(error)
                case .success(let text):
                    guard let seconds = TimeInterval(text), seconds >= 1, seconds <= 3_600 else {
                        return .failure(.init(message: "--interval takes 1 to 3600 seconds"))
                    }
                    parsed.interval = seconds
                }
            default:
                return .failure(.init(message: "unknown option: \(flag.prefix(40))"))
            }
            index += 2
        }
        return .success(parsed)
    }
}
