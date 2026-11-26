import ClaudeVisualizerCore
import Dispatch
import Foundation
import Glibc
import VisualizerCollectorKit

// visualizer-collector — the headless Linux collector (docs/LINUX-COLLECTOR-PLAN.md,
// P2 shell; P7 runs the session readers and the usage ledger in it).
//
// Runs in the foreground (systemd --user runs it; docs/LINUX-COLLECTOR.md
// has the unit). SIGTERM or SIGINT stops it cleanly: the control socket is
// removed, the listener closed, the access log and key list flushed.

func say(_ line: String) {
    FileHandle.standardOutput.write(Data((line + "\n").utf8))
}

func fail(_ message: String, code: Int32 = 2) -> Never {
    FileHandle.standardError.write(Data("visualizer-collector: \(message)\n".utf8))
    exit(code)
}

let arguments: CollectorArguments
switch CollectorArguments.parse(Array(CommandLine.arguments.dropFirst())) {
case .failure(let error): fail(error.message, code: 64)
case .success(let value): arguments = value
}

switch arguments.action {
case .version:
    print("visualizer-collector \(CollectorDaemon.version) (contract schema \(CollectorState.schemaVersion))")
    exit(0)
case .help:
    print(CollectorArguments.usage)
    exit(0)
case .run:
    break
}

signal(SIGPIPE, SIG_IGN)
let dataDirectory = arguments.dataDirectory.map { URL(fileURLWithPath: $0, isDirectory: true) }
    ?? CollectorDataFolder.defaultURL()
let machineName = CollectorDaemon.hostName()
let daemon: CollectorDaemon
do {
    daemon = try CollectorDaemon(.init(dataDirectory: dataDirectory, peerPort: UInt16(arguments.peerPort),
                                       machineName: machineName, collectors: sessionCollectors(dataDirectory: dataDirectory),
                                       collectInterval: arguments.interval,
                                       usageLedger: usageLedgerConfiguration(dataDirectory: dataDirectory,
                                                                             machineName: machineName),
                                       log: { say($0) }))
    try daemon.start()
} catch let error as CollectorDaemon.StartError {
    fail(error.message)
} catch {
    fail("could not start")
}

let stopping = DispatchSemaphore(value: 0)
signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
let interruptSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
interruptSource.setEventHandler { stopping.signal() }
interruptSource.resume()
let terminateSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
terminateSource.setEventHandler { stopping.signal() }
terminateSource.resume()

say("visualizer-collector: ready; control socket \(daemon.socketURL.path)")
stopping.wait()
daemon.stop()
say("visualizer-collector: stopped")
exit(0)
