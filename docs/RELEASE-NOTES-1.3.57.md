# visualizer 1.3.57

## Provider limits that survive refresh gaps

- Keep last successful Claude, Codex, GLM and Kimi window readings locally across inactivity, refresh failure and restart. Missing model/window updates do not erase independent readings.
- The dashboard, compact menu-bar view and web dashboard label historical values **Last known**, with their original observation age and **Current unknown**. An elapsed reset never fabricates 0%; a genuinely refreshed zero remains current.
- Received Claude/Codex readings from Other Mac are retained separately when account proof permits it. Changing or disabling the pairing withholds its history; an authorization refusal revokes it. Different or ambiguous accounts are not blended. GLM/Kimi peer payloads without account proof are not persisted.
- History is bounded, owner-only local data, not new current quota, alert authority or session activity. It starts with successful observations seen by this version; readings already lost before the update cannot be recovered.

## Other Mac recovery

- After a temporary fallback to the dashboard port, retry the preferred peer port even when the address did not change. This restores the account-proved quota path without requiring a redundant Claude login. Existing network and account authorization checks remain unchanged.
- Profiles, sessions and Blob World behavior are unchanged by these fixes.

## Signing and updates

The app uses the existing stable **self-signed** publisher identity and is **not notarized** by Apple. Existing Keychain access may still ask for approval; **Always Allow** remains your choice. This update changes no credentials, permissions or network settings.

macOS 14 or later; universal Apple silicon and Intel app. Version and build: 1.3.57.
