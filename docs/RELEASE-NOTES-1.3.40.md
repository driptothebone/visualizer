# visualizer 1.3.40

Changes since 1.3.39 (see the [1.3.39 notes](RELEASE-NOTES-1.3.39.md) for the parent, helper and worker names).

## Codex helpers are grouped again

- **Codex helpers show inside their parent session again.** Newer Codex versions repeat the parent's details inside each helper's log, which made every helper appear as its own Codex session. visualizer now reads each helper's own details, so the helpers and their checks fold back into one parent card.

## Signing

The release is signed by its publisher with a self-signed certificate and is not notarized, so the first open still needs **Open Anyway**. As after earlier updates, macOS may ask once whether visualizer may read a saved Keychain item: enter your login password and click **Always Allow**.
