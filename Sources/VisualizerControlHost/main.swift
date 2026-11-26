import ClaudeVisualizerCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Dispatch
import Foundation

/// `VisualizerControlHost` — the isolated, test-only control host (agent-cli).
///
/// It runs the REAL Core pieces the app runs for keys and listeners — the key
/// list, the web dashboard listener, the Other Mac listener, the access log and
/// the private control socket — against ONE explicit data folder, so the real
/// `visualizer` command-line tool can be driven end to end
/// (`scripts/test_agent_cli.sh`) without the installed app, its settings, its
/// Keychain or its ports. It is a test fixture and never ships in the app
/// bundle.
///
/// Usage:
///
///   VisualizerControlHost --data-dir DIR [--dashboard-port N] [--peer-port N] [--page FILE]
///                         [--parent-pid PID]
///
/// Everything it reads or writes lives in DIR: `access-keys.json`,
/// `access-log/events.json`, `state.json` (written by the caller; both
/// listeners serve it) and `control.sock`. There is no default folder: without
/// `--data-dir` it refuses to start; DIR must lie inside this user's temporary
/// folder (never under the home folder), and the installed apps' live ports
/// are refused. Port 0 (the default) asks the kernel.
///
/// With `--parent-pid PID` it stops when that process ends, however it ends
/// (a harness killed with SIGKILL runs no trap): a host left behind would keep
/// listening on a network address with valid keys.
///
/// It answers the key, network, Other Mac, access-log, version, doctor and
/// quit commands; every other command fails with `unavailable_in_test_host`
/// (exit 3). One line, `READY <pid>`, says the control socket is listening.

struct HostArgumentError: Error { let message: String }

struct HostArguments {
    var dataDirectory: String?
    var dashboardPort = 0
    var peerPort = 0
    var page: String?
    var parentPID: pid_t?

    static func parse(_ arguments: [String]) -> Result<HostArguments, HostArgumentError> {
        var parsed = HostArguments()
        var index = 0
        func value(_ flag: String) -> Result<String, HostArgumentError> {
            guard index + 1 < arguments.count, !arguments[index + 1].isEmpty else {
                return .failure(HostArgumentError(message: "\(flag) needs a value"))
            }
            return .success(arguments[index + 1])
        }
        func port(_ flag: String) -> Result<Int, HostArgumentError> {
            switch value(flag) {
            case .failure(let error): return .failure(error)
            case .success(let text):
                guard let number = Int(text), (0...65_535).contains(number) else {
                    return .failure(HostArgumentError(message: "\(flag) is not a valid port"))
                }
                return .success(number)
            }
        }
        while index < arguments.count {
            let flag = arguments[index]
            switch flag {
            case "--data-dir":
                switch value(flag) {
                case .failure(let error): return .failure(error)
                case .success(let text): parsed.dataDirectory = text
                }
            case "--dashboard-port":
                switch port(flag) {
                case .failure(let error): return .failure(error)
                case .success(let number): parsed.dashboardPort = number
                }
            case "--peer-port":
                switch port(flag) {
                case .failure(let error): return .failure(error)
                case .success(let number): parsed.peerPort = number
                }
            case "--page":
                switch value(flag) {
                case .failure(let error): return .failure(error)
                case .success(let text): parsed.page = text
                }
            case "--parent-pid":
                switch value(flag) {
                case .failure(let error): return .failure(error)
                case .success(let text):
                    guard let number = Int32(text), number > 1 else {
                        return .failure(HostArgumentError(message: "\(flag) is not a process id"))
                    }
                    parsed.parentPID = number
                }
            default:
                return .failure(HostArgumentError(message: "unknown flag: \(flag)"))
            }
            index += 2
        }
        return .success(parsed)
    }
}

/// Unbuffered, so a harness reading a pipe sees each line at once.
func say(_ line: String) {
    FileHandle.standardOutput.write(Data((line + "\n").utf8))
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("visualizer-control-host: \(message)\n".utf8))
    exit(2)
}

let parsedArguments: HostArguments
switch HostArguments.parse(Array(CommandLine.arguments.dropFirst())) {
case .failure(let failure):
    fail(failure.message)
case .success(let value):
    parsedArguments = value
}

guard let dataPath = parsedArguments.dataDirectory else {
    fail("--data-dir is required: this host never falls back to the app's own folder")
}
let dataDirectory = URL(fileURLWithPath: dataPath, isDirectory: true).standardizedFileURL
if let refusal = HostSafety.refusal(dataDirectory: dataDirectory) { fail(refusal) }
for (flag, port) in [("--dashboard-port", parsedArguments.dashboardPort), ("--peer-port", parsedArguments.peerPort)] {
    if HostSafety.livePorts.contains(port) {
        fail("\(flag) \(port) is a live port of an installed app; use a test port")
    }
}
if parsedArguments.dashboardPort != 0, parsedArguments.dashboardPort == parsedArguments.peerPort {
    fail("--dashboard-port and --peer-port must differ")
}
do {
    _ = try SecureDirectory(dataDirectory, create: true)
} catch {
    fail("the data folder is missing or not private to this user")
}

// One serial queue owns both listeners' descriptor tables, their address
// timers, the Other Mac poller and every setting. Router calls run on it, so
// a key created over the control socket has rebound the listeners before the
// answer leaves.
let owner = DispatchQueue(label: "visualizer.control-host.owner")
let keyStore = AccessKeyStore(directory: dataDirectory)
let accessLog = ServerAccessLog(url: dataDirectory.appendingPathComponent("access-log/events.json"))
let pageURL = parsedArguments.page.map { URL(fileURLWithPath: $0).standardizedFileURL }
let host = owner.sync {
    HostState(dataDirectory: dataDirectory, dashboardPort: UInt16(parsedArguments.dashboardPort),
              peerPort: UInt16(parsedArguments.peerPort), page: pageURL, keyStore: keyStore,
              accessLog: accessLog, owner: owner)
}

let stopping = DispatchSemaphore(value: 0)
let router = HostRouter(host: host, owner: owner, onQuit: {
    // Leave time for the answer to be written before the socket closes.
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { stopping.signal() }
})
let control = ControlServer(socketURL: dataDirectory.appendingPathComponent(ControlChannel.socketFileName), router: router)
do {
    try control.start()
} catch let error as ControlSocketError {
    fail("the control socket could not start: \(error.message)")
} catch {
    fail("the control socket could not start")
}

// "Flush often": the access log and the key list (with its last-use stamps)
// reach disk within two seconds, so a harness can read the files while the
// host runs.
let flushTimer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
flushTimer.schedule(deadline: .now() + 2, repeating: 2)
flushTimer.setEventHandler {
    accessLog.flush()
    keyStore.flush()
}
flushTimer.resume()

// The harness that started this host: when it ends, so does the host.
#if canImport(Darwin)
var parentWatch: DispatchSourceProcess?
#else
// Linux Dispatch has no process sources: poll the parent once a second.
var parentWatch: DispatchSourceTimer?
#endif
if let parent = parsedArguments.parentPID {
    guard kill(parent, 0) == 0 || errno == EPERM else {
        fail("--parent-pid \(parent) is not a running process")
    }
    #if canImport(Darwin)
    let watch = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: .global())
    watch.setEventHandler {
        say("visualizer-control-host: the parent process \(parent) ended; stopping")
        stopping.signal()
    }
    #else
    let watch = DispatchSource.makeTimerSource(queue: .global())
    watch.schedule(deadline: .now() + 1, repeating: 1)
    watch.setEventHandler {
        guard kill(parent, 0) != 0 && errno == ESRCH else { return }
        say("visualizer-control-host: the parent process \(parent) ended; stopping")
        watch.cancel()
        stopping.signal()
    }
    #endif
    watch.resume()
    parentWatch = watch
    // It may have ended between the check above and the watch.
    if kill(parent, 0) != 0 && errno == ESRCH { stopping.signal() }
}

signal(SIGPIPE, SIG_IGN)
signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
let interruptSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
interruptSource.setEventHandler { stopping.signal() }
interruptSource.resume()
let terminateSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
terminateSource.setEventHandler { stopping.signal() }
terminateSource.resume()

say("visualizer-control-host: control socket ready; dashboard port \(parsedArguments.dashboardPort), Other machines port \(parsedArguments.peerPort)")
say("READY \(getpid())")

stopping.wait()
parentWatch?.cancel()
flushTimer.cancel()
control.stop()
owner.sync { host.shutdown() }
accessLog.flush()
keyStore.flush()
say("visualizer-control-host: stopped")
exit(0)
