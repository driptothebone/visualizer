# visualizer 1.3.50

Changes since 1.3.49: Codex subscription-usage refresh and freshness repair.

- Reads the selected Hermes Codex account quota natively with a bounded HTTPS request. No Hermes checkout, Python environment, subprocess or running gateway is needed.
- Preserves account isolation, detects account switches and throttles retries. The reader does not refresh or write credentials.
- Stops presenting old Codex observations as current usage in native views, exports, the read-only API and the web dashboard. Missing or stale evidence is unavailable, not a guessed zero.
- The dashboard reports safe failure reasons rather than silently freezing the percentage. Source directories, credentials and raw provider responses are never exposed there.
- This repair does not introduce custom provider-directory settings or change session context-capacity behavior.

## Signing

Publisher builds use the existing self-signed certificate and are not notarized. First open still needs **Open Anyway**. If macOS asks about an existing saved Keychain item, enter your login password yourself and select **Always Allow**. Contributor builds default to ad-hoc signing; inspect the actual artifact rather than assuming its signer.
