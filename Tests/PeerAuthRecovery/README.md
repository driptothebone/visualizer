# Peer authentication and saved-key recovery fixture

Run from the repository root on macOS:

```sh
python3 scripts/test_peer_auth_recovery.py --scratch /path/to/approved-task-scratch
python3 -m unittest scripts.tests.test_peer_auth_recovery
```

On a guarded host, also pass `--storage-guard /path/to/storage_guard.py` (or run the host's required storage preflight before compiling). This is a small standalone `swiftc` fixture, not a SwiftPM or Xcode build. All generated modules, binaries and compiler cache go to the explicit scratch directory. It does not launch Visualizer or use remote machines.

The executable compiles the **actual production** peer client, bounded peer decoder, account-matching/merge rules, network account projection, dashboard DTO/account correlator and credential recovery/cache. `URLProtocol` supplies deterministic HTTP/transport results without making network connections. The same pure credential/account checks are registered in the normal regression runner. The existing Keychain startup fixture compiles the real backend with same-module Security function replacements: no live Keychain, prompts, item writes or permission changes.

`FixtureDependencies.swift` stubs only unrelated session presentation/budgeting, provider compatibility and label/privacy-policy dependencies. It is not a substitute for full-app compilation or the privacy suite; no claim of complete app, signing, ACL, provider or two-Mac acceptance follows from this fixture. The account boundary itself uses the real dashboard correlator, peer pseudonym, decoder and matching/merge code. A browser-dashboard correlator must never be treated as a raw peer fingerprint.

Covered cases: 401/403 without dashboard downgrade; prior-success revocation; transient-loss tolerance; unavailable legacy fallback; invalid HTTP/payload no-downgrade; no keyless startup/polls; explicit denied-key retry followed by success; safe numeric/unknown credential failure; same, different and unproven account boundaries. Python checks cover service/UI/CLI wiring and dashboard status preservation.
