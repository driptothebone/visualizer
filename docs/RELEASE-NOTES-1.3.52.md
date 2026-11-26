# visualizer 1.3.52

## Startup remains available when a saved password needs approval

Automatic reads of saved Keychain passwords no longer present an authentication dialog that can block the main thread before the dashboard starts. An unavailable Other Mac password or provider key is reported as needing approval, not mistaken for a missing password. The stored item is neither deleted nor replaced, and listener authentication rules are unchanged.

The login-keychain reader serializes all its operations, suppresses authentication UI only during each automatic read, and restores its previous process-local interaction setting on success, absence or refusal. This uses the legacy file-keychain interaction control as well as the query flag; query flags alone cannot be relied on for legacy ACL prompts.

A stable self-signed publisher certificate does not guarantee existing Keychain permissions survive every update. Some items still trust a particular build fingerprint, even after an earlier **Always Allow**. If a connection reports approval needed, the person at the Mac must approve only the installed visualizer for that item in **Keychain Access**, then restart. The app does not broaden permissions, change passwords or bypass authentication.

This version also contains 1.3.51's conversation-fullness corrections and labelled model-capacity estimates. Weekly quota behavior is unchanged.

## Distribution

Signed with the publisher's self-signed certificate; **not notarized**, with no Apple Developer ID. First-open approval remains required. This release changes no network settings and creates no new access keys.

## Regression coverage

The production Keychain backend is compiled directly against intercepted OS calls, without reading live credentials. Tests cover prompt suppression, permission refusal versus absence, retry after approval, cached values, prior-policy restoration, failed suppression, and serialization against a simultaneous write from another backend instance. The backend is also typechecked against the actual macOS SDK.
