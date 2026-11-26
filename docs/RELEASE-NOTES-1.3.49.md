# visualizer 1.3.49

Changes since 1.3.48 (see the [1.3.48 notes](RELEASE-NOTES-1.3.48.md)).

## Codex sessions

- Recognizes session-owning executables from Codex's self-managed app-server-daemon release package, alongside the existing standalone and configured launcher installations. Executable location and process-incarnation checks remain in place; a process name alone is not trusted.
- Keeps recognized open idle sessions available and selects the owned rollout when resumed files share a session identifier. Switching rollout files resets incremental parser state; unrelated sessions retain their incremental state.

## Connections

- Separates **View the other Mac here** from **Let the other Mac view this Mac**, with receiving freshness and sharing readiness shown separately.
- Other Mac key creation selects Other Mac access by default. A key grants access; it does not start a feature or enable a network.
- Adds optional **Share session names** for authenticated Other Mac reads, off by default. Private paths remain filtered. Enable it on the Mac whose names you want to share.
- Clarifies that the web dashboard, local-key requirement and Blob World are independent of directional pairing. Model-server entries are labels, not server connection setup.
- One outgoing peer is still supported; this update does not add a multi-computer peer list.

## Retro menus

- Opens dropdown menus in an anchored child panel rather than a clipped inline overlay. Menus can open upward near boundaries, select with the keyboard, close on Escape/outside click and clean up when their control disappears. Standard retains its native menu.

## Signing

The release is signed by its publisher with a self-signed certificate and is not notarized, so first open still needs **Open Anyway**. As after earlier updates, macOS may ask once whether visualizer may read a saved Keychain item: enter your login password and click **Always Allow**.
