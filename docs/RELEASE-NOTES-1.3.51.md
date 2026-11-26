# visualizer 1.3.51

## Codex conversation fullness

- Use the session's reported context limit first, retaining it when updates for the same model omit that field.
- When only an exact registered model maximum is available, show **Est.** beside the percentage. Unknown models and missing current-input readings do not become made-up percentages.
- Clear stale context observations when the model changes or the session file is reset/replayed, without discarding lifetime tokens and costs or charging replayed counters again.
- Carry observed, estimated and unavailable context provenance through native rows, the web dashboard, Other Mac and Blob World. Estimates do not generate notifications claiming an exact capacity percentage.
- Preserve the weekly Codex subscription-quota fix from 1.3.50 and Hermes's configured context limits. Custom provider-path settings are not included.

## Install and trust

The app supports Apple silicon and Intel on macOS 14 or later. It is publisher **self-signed**, **not notarized**. The publisher identity is unchanged; existing Keychain **Always Allow** decisions should continue to apply. If macOS asks for approval, follow the [first-open instructions](USER_GUIDE.md#install-and-open); do not disable Gatekeeper.
