# visualizer 1.3.54

## Hermes v0.22 compatibility

- Recognizes the isolated Python bootstrap used by Hermes v0.22 gateways, alongside the existing direct module launcher.
- A recognized running gateway remains idle after its reply finishes, instead of incorrectly going offline and disappearing from Blob World.
- Preserves kernel process-identity checks and rejects stderr wrappers, arbitrary Python commands and malformed gateway arguments. Actually stopped gateways still go offline.

No changes to Blob World's rendering, themes, settings or network access. No Hermes restart or configuration change is required by this fix. Distribution remains universal macOS 14+, self-signed and **not notarized**.

Publisher builds retain the existing signing identity. Earlier **Always Allow** Keychain approval can still be tied to an older executable; denied optional credential reads remain non-interactive and do not block startup. Installation requires separate approval of the exact candidate.
