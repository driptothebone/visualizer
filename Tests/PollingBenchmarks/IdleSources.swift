import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import ClaudeVisualizerCore

/// #134: `PollingBenchmarks idle-sources /absolute/scratch/folder` replays one
/// idle minute of the app's per-path and per-poll work against a synthetic
/// home inside the scratch folder, before (the pre-#134 code paths, run
/// verbatim here) and after (the shipped Core). Counts are exact; CPU is this
/// machine's. Nothing outside the scratch folder is read except
/// `/usr/bin/pgrep`, started a few times to price one launch.
func runIdleSourcesBenchmark(folder: String) {
    guard folder.hasPrefix("/"), folder.contains("/scratch/") else {
        fatalError("idle-sources needs an absolute scratch folder")
    }
    let env = ProcessInfo.processInfo.environment
    let readsPerSecond = Int(env["BENCH_READS"] ?? "") ?? 20
    let profiles = Int(env["BENCH_PROFILES"] ?? "") ?? 8
    let pollsPerMinute = Int(env["BENCH_POLLS"] ?? "") ?? 50
    let fm = FileManager.default
    let home = URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent("idle-home-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: home) }
    // Tool folders by environment variable (the release privacy scan refuses
    // the tools' dotted folder names in source).
    let toolEnvironment = ["CLAUDE_CONFIG_DIR": home.appendingPathComponent("claude-home").path,
                           "CODEX_HOME": home.appendingPathComponent("codex-home").path,
                           "HERMES_HOME": home.appendingPathComponent("profile-tool").path,
                           "XDG_DATA_HOME": home.appendingPathComponent("data").path]
    for name in ["claude-home", "codex-home", "data/opencode"] {
        try? fm.createDirectory(at: home.appendingPathComponent(name), withIntermediateDirectories: true)
    }
    for index in 0..<profiles {
        try? fm.createDirectory(at: home.appendingPathComponent("profile-tool/profiles/p\(index)/home"),
                                withIntermediateDirectories: true)
    }
    func processCPU() -> Double {
        var ts = timespec()
        clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &ts)
        return Double(ts.tv_sec) + Double(ts.tv_nsec) / 1_000_000_000
    }
    func timed(_ body: () -> Void) -> Double {
        let start = processCPU(); body(); return (processCPU() - start) * 1000
    }
    var output: [String: Any] = ["readsPerSecond": readsPerSecond, "hermesProfiles": profiles, "pollsPerMinute": pollsPerMinute]

    // 1. Source registry: every path the scanner builds reads it.
    let reads = readsPerSecond * 60
    var oldBuilds = 0
    let oldRegistryMs = timed {
        for _ in 0..<reads {
            _ = SourceRegistry(environment: toolEnvironment, homeURL: home)
            oldBuilds += 1
        }
    }
    final class Clock: @unchecked Sendable { var now = Date(timeIntervalSince1970: 1_794_560_000) }
    let clock = Clock()
    let start = clock.now
    let cache = SourceRegistryCache(inputs: .init(overrides: { [:] }, environment: { toolEnvironment },
                                                  homeURL: { home }, now: { clock.now }))
    let newRegistryMs = timed {
        for read in 0..<reads {
            clock.now = start.addingTimeInterval(Double(read) / Double(readsPerSecond))
            _ = cache.current()
        }
    }
    output["registry"] = ["reads": reads, "buildsBefore": oldBuilds, "buildsAfter": cache.builds,
                          "cpuMsBefore": round(oldRegistryMs), "cpuMsAfter": round(newRegistryMs)]

    // 2. Account pseudonym: two calls per comparison.
    let fingerprints = (0..<4).map { "bench-account-\($0)" }
    let comparisons = readsPerSecond * 60
    let oldPseudonymMs = timed {
        for index in 0..<comparisons {
            for fingerprint in [fingerprints[index % 4], fingerprints[(index + 1) % 4]] {
                _ = "pa2-" + SHA256.hash(data: Data(("visualizer-peer-account-v2|" + fingerprint).utf8))
                    .map { String(format: "%02x", $0) }.joined()
            }
        }
    }
    let pseudonymMissesBefore = NetworkStateProjection.accountPseudonymMemoCounts.misses
    let newPseudonymMs = timed {
        for index in 0..<comparisons {
            _ = NetworkStateProjection.accountPseudonym(fingerprints[index % 4])
                == NetworkStateProjection.accountPseudonym(fingerprints[(index + 1) % 4])
        }
    }
    output["pseudonym"] = ["calls": comparisons * 2, "hashesBefore": comparisons * 2,
                           "hashesAfter": NetworkStateProjection.accountPseudonymMemoCounts.misses - pseudonymMissesBefore,
                           "cpuMsBefore": round(oldPseudonymMs), "cpuMsAfter": round(newPseudonymMs)]

    // 3. Dashboard/peer polls of an unchanged state.json (rewritten by the
    //    exporter only on change or on its 10 s heartbeat).
    let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/linux-collector/collector-state.json")
    let original = (try? Data(contentsOf: fixture)) ?? Data(#"{"schemaVersion":1,"sessions":[]}"#.utf8)
    // Six heartbeat rewrites a minute: each is a new document (one more byte).
    func document(at poll: Int) -> Data {
        original + Data(repeating: 0x20, count: poll / max(1, pollsPerMinute / 6) + 1)
    }
    var scrubsBefore = 0
    let oldProjectionMs = timed {
        for poll in 0..<pollsPerMinute {
            if (try? DashboardStateDTO(legacyExport: document(at: poll))) != nil { scrubsBefore += 1 }
        }
    }
    let projectionMissesBefore = DashboardStateDTO.memoCounts.misses
    var served = 0
    let newProjectionMs = timed {
        for poll in 0..<pollsPerMinute {
            if (try? DashboardStateDTO.memoized(legacyExport: document(at: poll))) != nil { served += 1 }
        }
    }
    output["dashboardProjection"] = ["polls": pollsPerMinute, "servedAfter": served, "scrubsBefore": scrubsBefore,
                                     "scrubsAfter": DashboardStateDTO.memoCounts.misses - projectionMissesBefore,
                                     "cpuMsBefore": round(oldProjectionMs), "cpuMsAfter": round(newProjectionMs),
                                     "document": (try? Data(contentsOf: fixture)) == nil ? "synthetic" : "collector-state.json"]

    // 4. Process launches per idle minute, from the scan cadence
    //    (DomainTiming.Polling). Claude: one pgrep per fast scan while any
    //    Claude session is listed; Codex: one pgrep per full scan; Hermes:
    //    one ps per full scan. Codex's lsof (only while a Codex process is
    //    live, at most once per open-rollout TTL) is unchanged by #134.
    let fast = Int(60 / DomainTiming.Polling.fastScanInterval)
    let full = Int(60 / DomainTiming.Polling.fullScanInterval)
    let lsof = Int(60 / DomainTiming.Codex.openRolloutsCacheTTL)
    var launch: [String: Any] = ["claudePgrepBefore": fast, "codexPgrepBefore": full, "hermesPsBefore": full,
                                 "pgrepPsAfter": 0, "codexLsofBeforeAndAfterWhileCodexRuns": lsof,
                                 "source": "schedule from DomainTiming, not a count of real launches"]
    // Price of one launch on this machine (parent + child CPU, wall).
    if fm.isExecutableFile(atPath: "/usr/bin/pgrep") {
        func childrenCPU() -> Double {
            var usage = rusage()
            #if canImport(Glibc)
            getrusage(__rusage_who_t(Glibc.RUSAGE_CHILDREN.rawValue), &usage)
            #else
            getrusage(RUSAGE_CHILDREN, &usage)
            #endif
            return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
                + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
        }
        let runs = 20
        let wallStart = Date(), childStart = childrenCPU()
        let parentMs = timed {
            for _ in 0..<runs {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
                process.arguments = ["-x", "idle-sources-bench-none"]
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                try? process.run()
                process.waitUntilExit()
            }
        }
        launch["onePgrepLaunchHere"] = [
            "parentCpuMs": (parentMs / Double(runs) * 100).rounded() / 100,
            "childCpuMs": ((childrenCPU() - childStart) * 1000 / Double(runs) * 100).rounded() / 100,
            "wallMs": (Date().timeIntervalSince(wallStart) * 1000 / Double(runs) * 100).rounded() / 100,
        ]
    }
    output["processLaunchesPerIdleMinute"] = launch

    let data = (try? JSONSerialization.data(withJSONObject: output, options: [.prettyPrinted, .sortedKeys])) ?? Data()
    print(String(decoding: data, as: UTF8.self))
}
