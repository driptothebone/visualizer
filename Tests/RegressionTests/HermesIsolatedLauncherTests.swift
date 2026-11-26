import Foundation
import ClaudeVisualizerCore

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

// Exact v0.22 isolated-launcher grammar, with a synthetic install root. Never
// execute this string: process discovery reads kernel argv, not Python output.
private let isolatedGatewayBootstrap = "import os, sys, runpy; os.environ.pop('PYTHONHOME', None); os.environ.pop('PYTHONPATH', None); os.environ.pop('VIRTUAL_ENV', None); sys.path.insert(0, '/opt/hermes/releases/v0.22/source'); sys._hermes_pin_default_home = True; import hermes_bootstrap; os.environ.get('HERMES_HOME') or os.environ.__setitem__('HERMES_HOME', str(__import__('hermes_constants').get_default_hermes_root())); runpy.run_module('hermes_cli.main', run_name='__main__', alter_sys=True)"

func runHermesIsolatedLauncherTests() {
    let arguments = ["-I", "-c", isolatedGatewayBootstrap, "--profile", "p01", "gateway", "run", "--external-supervisor"]
    expect(HermesSessionRules.mayBeGatewayModuleInvocation(arguments),
           "v0.22 isolated gateway must reach the existing kernel identity checks")
    let process = HermesSessionRules.GatewayProcessObservation(
        pid: 123, executablePath: "/opt/python/bin/python3.11", arguments: arguments
    )
    let running = HermesSessionRules.runningGatewayProfiles(from: [process], knownProfiles: ["p01"])
    expect(running == ["p01"], "v0.22 isolated gateway must identify its exact profile")

    let now = Date(timeIntervalSince1970: 1_000)
    func row(activity: String?, gatewayRunning: Bool) -> HermesSessionRules.ProfileStatus? {
        let record = HermesSessionRules.SessionRecord(
            id: "session-1", profileName: "p01", title: nil, source: "telegram",
            startedAt: now.addingTimeInterval(-120), endedAt: nil,
            lastActivityAt: now.addingTimeInterval(-10), activityDescription: activity,
            parentSessionID: nil, model: nil, effort: nil, billingProvider: nil,
            billingBaseURL: nil, billingMode: nil, fallbackActive: nil,
            apiCallCount: 1, toolCallCount: 1, compactionCount: 0,
            inputTokens: 1, outputTokens: 1, cacheReadTokens: 0, cacheWriteTokens: 0,
            estimatedCostUSD: 0, contextWindowUsed: 17_300
        )
        return HermesSessionRules.profileRows(
            profileName: "p01", gatewayRunning: gatewayRunning, sessions: [record],
            now: now, trackedProfiles: ["p01"]
        ).first?.status
    }
    expect(row(activity: "Thinking", gatewayRunning: running.contains("p01")) == .working,
           "recognized isolated gateway remains working during a turn")
    expect(row(activity: nil, gatewayRunning: running.contains("p01")) == .idle,
           "finishing a reply must leave an isolated gateway idle, not offline")
    expect(row(activity: nil, gatewayRunning: false) == .idle,
           "recent open CLI/session activity remains live without a gateway")
    // The wrapper embeds a full child command: matching a substring would
    // falsely keep a profile alive after its actual child exits.
    let wrapper = isolatedGatewayBootstrap.replacingOccurrences(of: "'hermes_cli.main'", with: "'hermes_cli.stderr_timestamp'")
    let invalidArguments: [[String]] = [
        ["-I", "-c", wrapper, "--error-log", "/tmp/fixture.log", "--", "python"] + arguments,
        ["-I", "-c", "print(\"hermes_cli.main\")"] + Array(arguments.dropFirst(3)),
        ["-I", "-c", isolatedGatewayBootstrap + "; print('extra')"] + Array(arguments.dropFirst(3)),
        ["-I", "-c", "print('prefix'); " + isolatedGatewayBootstrap] + Array(arguments.dropFirst(3)),
        ["-c", isolatedGatewayBootstrap] + Array(arguments.dropFirst(3)),
        ["-I", "-c", isolatedGatewayBootstrap, "--profile", "p01", "dashboard"],
        arguments + ["unexpected"],
        ["-I", "-c", isolatedGatewayBootstrap, "--profile"],
        ["-I", "-c", isolatedGatewayBootstrap, "--profile", "not-discovered", "gateway", "run"]
    ] + ["relative/source", "/opt/../source", "/opt//source", "/opt/./source", "/opt/escape\\n/source", "/opt/injected'); print('x/source", "/opt/\n/source"].map {
        ["-I", "-c", isolatedGatewayBootstrap.replacingOccurrences(of: "/opt/hermes/releases/v0.22/source", with: $0)] + Array(arguments.dropFirst(3))
    }
    for invalid in invalidArguments {
        let observation = HermesSessionRules.GatewayProcessObservation(
            pid: 124, executablePath: "/opt/python/bin/python3.11", arguments: invalid
        )
        expect(HermesSessionRules.runningGatewayProfiles(from: [observation], knownProfiles: ["p01"]).isEmpty,
               "wrapper, malformed bootstrap or non-gateway argv must not invent a live profile")
    }
    for profileFlags in [["--profile", "p01"], ["-p", "p01"], ["--profile=p01"]] {
        let observation = HermesSessionRules.GatewayProcessObservation(
            pid: 125, executablePath: "/opt/python/bin/python3.11",
            arguments: ["-I", "-c", isolatedGatewayBootstrap] + profileFlags + ["gateway", "run"]
        )
        expect(HermesSessionRules.runningGatewayProfiles(from: [observation], knownProfiles: ["p01"]) == ["p01"],
               "isolated launcher must preserve all supported profile flag forms")
    }
    let defaultGateway = HermesSessionRules.GatewayProcessObservation(
        pid: 126, executablePath: "/opt/python/bin/python3.11",
        arguments: ["-I", "-c", isolatedGatewayBootstrap, "gateway", "run", "--replace"]
    )
    expect(HermesSessionRules.runningGatewayProfiles(from: [defaultGateway], knownProfiles: ["default"]) == ["default"],
           "isolated default gateway and existing replace flag remain supported")
    let wrongExecutable = HermesSessionRules.GatewayProcessObservation(pid: 127, executablePath: "/bin/sh", arguments: arguments)
    expect(HermesSessionRules.runningGatewayProfiles(from: [wrongExecutable], knownProfiles: ["p01"]).isEmpty,
           "isolated launch syntax cannot bypass the executable predicate")
    print("Hermes isolated launcher presence tests passed")
}
