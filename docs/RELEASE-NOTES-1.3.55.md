# visualizer 1.3.55

## Other Mac pairing recovery

- A rejected pairing key no longer silently falls back to the browser dashboard and reports Connected. Authentication failures clear previously shared live state.
- Missing, unreadable and refused outgoing keys have distinct status messages. Keychain approval failures retain a safe explanation instead of being labelled unreachable.
- After approving visualizer for the saved item in Keychain Access, click **Retry saved key** in Settings → Connections → Other Mac. This action is non-interactive: it does not change permissions, replace keys or trigger automatic prompts.
- A saved/retried key immediately rechecks the peer. Normal transient packet loss still tolerates recent snapshots, and genuine legacy-endpoint unavailability retains keyed fallback.
- Account matching remains strict. Browser-dashboard correlators are not treated as proof that two Claude accounts match.

The app remains publisher self-signed and **not notarized**. Updating does not guarantee existing Keychain access: older item permissions may remain tied to a previous build. Do not grant broad access or choose Always Allow for unrelated applications; approve only visualizer for the relevant item. Updating alone cannot restore a missing outgoing key or grant a denied Keychain permission.

See [two-Mac setup and recovery](OTHER-MAC.md) for the two independent sharing directions.
