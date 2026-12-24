#!/usr/bin/env python3
"""Small production-source fixture; all generated outputs stay in explicit scratch.

Usage: python3 scripts/test_peer_auth_recovery.py --scratch /absolute/task/scratch
No SwiftPM/Xcode build, app launch, network connection or live Keychain access.
"""
import argparse

from pathlib import Path
import subprocess

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--scratch', type=Path, required=True)
parser.add_argument('--storage-guard', type=Path, help='Optional host storage preflight script')
args = parser.parse_args()
root = Path(__file__).resolve().parents[1]
out = args.scratch.resolve()
out.mkdir(parents=True, exist_ok=True)
if args.storage_guard:
    subprocess.run(['python3', str(args.storage_guard), '--check'], check=True)
core = root / 'Sources/ClaudeVisualizerCore'
app = root / 'visualizer/visualizer/ClaudeVisualizer/Services'
fixture = root / 'Tests/PeerAuthRecovery'
# The one shared UserDefaults suite helper (#93): fixtures never open a raw suite.
isolated_defaults = root / 'Tests/TestSupport/IsolatedDefaults.swift'
common = ['swiftc', '-module-cache-path', str(out / 'module-cache')]
subprocess.run(common + ['-emit-library', '-emit-module', '-module-name', 'ClaudeVisualizerCore',
    '-emit-module-path', str(out / 'ClaudeVisualizerCore.swiftmodule'),
    *map(str, [core / name for name in ['PeerState.swift', 'SessionFolderName.swift', 'PeerRules.swift', 'RateLimits.swift', 'HermesConversationMetadata.swift', 'ExternalStateRules.swift', 'ClaudeQuotaLoginRules.swift',
        'DomainTiming.swift', 'CachedSecretStore.swift', 'PeerCredentialRecovery.swift', 'DashboardNetworkScope.swift',
        'NetworkStateProjection.swift', 'DashboardStateDTO.swift', 'DashboardReportDTO.swift',
        'T3DashboardTitles.swift', 'T3ThreadTitles.swift', 'ReadOnlySQLiteQuery.swift',
        'SQLiteInPlaceRead.swift', 'SQLiteReadOnlySnapshot.swift', 'BoundedProcessOutput.swift',
        'SecureAtomicFileWriter.swift', 'SecureDirectory.swift', 'AccessKeys.swift', 'ListenerAccess.swift',
        'PeerNetworkSettings.swift', 'PeerServingRules.swift', 'DashboardAccessSessions.swift',
        'ServerAccessLog.swift', 'DashboardSnapshotFreshness.swift', 'DashboardLocalHTTP.swift',
        # Needed by the files above (#97); scripts/tests/test_peer_auth_recovery.py fails when this list goes stale.
        'NousUsageWindow.swift', 'RateLimitRowVisibility.swift', 'PeerToolSummary.swift', 'QuotaAccountProjection.swift',
        # The peer connection list (#94): PeerStateClient's keys and the dashboard's extra machines.
        'PeerConnectionList.swift',
        # The display names of the machines this Mac reads (#138): DashboardLocalHTTP names them.
        'PeerMachineNaming.swift',
        # One machine's LAN/Tailscale paths and rounds (#139): PeerStateClient's poll.
        'PeerPathRules.swift',
        # The usage identity a Save compares, with the address that served it (#222): PeerUsageSync remembers it.
        'PeerAddressIdentity.swift',
        # The projection and pseudonym memos (#134).
        'BoundedMemo.swift',
        # A session's own lifecycle beside its status (#11): peer rows decode and project it.
        'SessionLifecycle.swift',
        # Linux-only shims (#92): the whole file is `#if os(Linux)`, so it compiles to nothing here,
        # but it declares Darwin/CFTypeRef stand-ins that the stale-list guard sees.
        'LinuxCompat.swift']]), str(fixture / 'FixtureDependencies.swift'),
    '-lsqlite3', '-o', str(out / 'libClaudeVisualizerCore.dylib')], check=True)
subprocess.run(common + ['-I', str(out), '-L', str(out), '-lClaudeVisualizerCore',
    '-Xlinker', '-rpath', '-Xlinker', str(out), str(app / 'PeerStateClient.swift'), str(app / 'PeerUsageSync.swift'),
    str(fixture / 'PeerAuthRecoveryTests.swift'), str(root / 'Tests/RegressionTests/PeerAuthCredentialRecoveryTests.swift'),
    str(root / 'Tests/RegressionTests/PeerAuthAccountBoundaryTests.swift'), str(isolated_defaults),
    '-o', str(out / 'peer-auth-tests')], check=True)
subprocess.run([str(out / 'peer-auth-tests')], check=True)
subprocess.run(common + ['-I', str(out), '-L', str(out), '-lClaudeVisualizerCore',
    '-Xlinker', '-rpath', '-Xlinker', str(out), '-parse-as-library', str(fixture / 'NetworkReadAuthTests.swift'),
    '-o', str(out / 'network-read-auth-tests')], check=True)
subprocess.run([str(out / 'network-read-auth-tests'), str(out)], check=True)
subprocess.run(common + ['-I', str(out), '-L', str(out), '-lClaudeVisualizerCore',
    '-Xlinker', '-rpath', '-Xlinker', str(out), '-parse-as-library', str(fixture / 'NetworkPolicyTests.swift'), str(isolated_defaults),
    '-o', str(out / 'network-policy-tests')], check=True)
subprocess.run([str(out / 'network-policy-tests')], check=True)
# Startup reads, then what a save leaves in the Keychain (#231): one program per fixture.
for keychain_fixture in [root / 'Tests/KeychainStartup/KeychainStartupTests.swift',
                         root / 'Tests/KeychainStartup/KeychainSaveTests.swift']:
    subprocess.run(common + ['-I', str(out), '-L', str(out), '-lClaudeVisualizerCore',
        '-Xlinker', '-rpath', '-Xlinker', str(out), str(app / 'LoginKeychainSecretItem.swift'),
        str(keychain_fixture), '-o', str(out / keychain_fixture.stem)], check=True)
    subprocess.run([str(out / keychain_fixture.stem)], check=True)
