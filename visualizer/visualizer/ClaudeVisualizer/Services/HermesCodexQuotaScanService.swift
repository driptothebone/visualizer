import Foundation
import ClaudeVisualizerCore
import Darwin

/// Active account quota is native; no Hermes checkout or interpreter is required.
actor HermesCodexQuotaScanService {
    typealias Observation = HermesCodexQuotaReader.Observation
    typealias ScanResult = HermesCodexQuotaReader.Result
    private let reader: HermesCodexQuotaReader

    init(
        fileManager: FileManager = .default,
        hermesRootURL: URL = SourceRegistry.current.primary(.hermes).root,
        transport: any HermesCodexQuotaTransport = HermesCodexURLSessionTransport()
    ) {
        reader = HermesCodexQuotaReader(hermesRootURL: hermesRootURL, transport: transport)
    }

    func scanIfNeeded(orderedProfileNames: [String], now: Date = Date()) async -> ScanResult {
        await reader.scanIfNeeded(orderedProfileNames: orderedProfileNames, now: now)
    }
}

enum QuotaProcessBridge {
    /// The byte ceiling a caller that declares none inherits: the historical
    /// `run(...)` bound, identical to the sibling runners (ProcessBridge 8 MiB,
    /// runBoundedProcess 256 KiB). Keeping it as the DEFAULT is what leaves every
    /// Plan 5 call site byte-for-byte unchanged; a lane that states a tighter
    /// bound in `DomainTiming` passes it explicitly, so the documented bound and
    /// the enforced bound cannot drift apart.
    nonisolated static let defaultMaximumOutputBytes = 256 * 1024

    nonisolated static func run(
        executable: String,
        arguments: [String],
        environment additions: [String: String],
        timeout: TimeInterval,
        maximumOutputBytes: Int = QuotaProcessBridge.defaultMaximumOutputBytes,
        isCancelled: (() -> Bool)? = nil
    ) -> Data? {
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("visualizer-provider-quota-\(UUID().uuidString).json")
        guard FileManager.default.createFile(
            atPath: outputURL.path,
            contents: nil,
            attributes: [.posixPermissions: 0o600]
        ), let outputHandle = try? FileHandle(forWritingTo: outputURL) else {
            return nil
        }
        var didClose = false
        defer {
            if !didClose { try? outputHandle.close() }
            try? FileManager.default.removeItem(at: outputURL)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        // Minimal environment: never inherit PYTHONPATH, proxy/base-URL
        // overrides, or unrelated launch secrets into a credential-reading child.
        process.environment = [
            "HERMES_HOME": additions["HERMES_HOME"] ?? "",
            "HERMES_GLOBAL_HOME": additions["HERMES_GLOBAL_HOME"] ?? "",
            "CLAUDE_HOME": additions["CLAUDE_HOME"] ?? "",
            "OPENCODE_DATA_HOME": additions["OPENCODE_DATA_HOME"] ?? "",
            "HERMES_RUNTIME": additions["HERMES_RUNTIME"] ?? "",
            "HOME": additions["HOME"] ?? "",
            "PATH": "/usr/bin:/bin",
            "LANG": "C.UTF-8",
            "LC_ALL": "C.UTF-8",
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outputHandle
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
            let deadline = Date().addingTimeInterval(max(0.05, timeout))
            while process.isRunning, Date() < deadline {
                if isCancelled?() == true { break }
                Thread.sleep(forTimeInterval: 0.01)
            }
            if process.isRunning {
                // Both the timeout path and the cancel path tear down the whole
                // process group and report no data, so a cancelled cycle can
                // never publish a partial read.
                _ = signalTree(process, signal: SIGTERM)
                let terminationDeadline = Date().addingTimeInterval(0.25)
                while process.isRunning, Date() < terminationDeadline {
                    Thread.sleep(forTimeInterval: 0.01)
                }
            }
            if process.isRunning {
                guard signalTree(process, signal: SIGKILL) else { return nil }
                let killDeadline = Date().addingTimeInterval(0.25)
                while process.isRunning, Date() < killDeadline {
                    Thread.sleep(forTimeInterval: 0.01)
                }
            }
            guard !process.isRunning else { return nil }
            try outputHandle.close()
            didClose = true
            guard process.terminationStatus == 0 else { return nil }
            // Bound the read like every sibling runner, at the ceiling the CALLER
            // declares: the probe's JSON is tiny, so an oversized file is a
            // malfunction, not data. The default is the historical 256 KiB.
            let maxOutputBytes = max(1, maximumOutputBytes)
            guard let size = (try? FileManager.default.attributesOfItem(atPath: outputURL.path))?[.size] as? Int,
                  size <= maxOutputBytes else { return nil }
            return try? Data(contentsOf: outputURL)
        } catch {
            return nil
        }
    }

    /// The probe calls `setsid()` before reading auth.json. Verify group
    /// ownership before signaling a negative PID; otherwise kill only the child.
    private nonisolated static func signalTree(_ process: Process, signal: Int32) -> Bool {
        let pid = process.processIdentifier
        let target = getpgid(pid) == pid ? -pid : pid
        return kill(target, signal) == 0 || errno == ESRCH
    }

    /// Plan 5: a bounded STDIO spec for a provider CLI that must be talked to
    /// (request/response) rather than dumped (one-shot output).
    ///
    /// Same policy as `run(...)`: absolute first-party executable only, a
    /// minimal explicitly-constructed environment with nothing inherited (no
    /// PYTHONPATH, no proxy/base-URL override, no launch secret), and the byte
    /// caps the caller declares. The connector never opens a listener and never
    /// resolves a binary through PATH.
    nonisolated static func boundedStdioSpec(
        executable: String,
        arguments: [String],
        homeDirectory: String,
        codexHome: String? = nil,
        maximumStdoutBytes: Int = CodexAppServerProtocol.maximumFrameBytes * 2,
        maximumStderrBytes: Int = CodexAppServerProtocol.maximumStderrBytes
    ) -> BoundedStdioChildSpec? {
        guard executable.hasPrefix("/") else { return nil }
        var environment = ["HOME": homeDirectory, "PATH": "/usr/bin:/bin", "LANG": "C.UTF-8", "LC_ALL": "C.UTF-8"]
        if let codexHome, codexHome.hasPrefix("/") { environment["CODEX_HOME"] = codexHome }
        return BoundedStdioChildSpec(
            executablePath: executable,
            arguments: arguments,
            environment: environment,
            maximumStdoutBytes: maximumStdoutBytes,
            maximumStderrBytes: maximumStderrBytes
        )
    }
}
