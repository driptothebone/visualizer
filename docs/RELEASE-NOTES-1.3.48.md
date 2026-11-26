# visualizer 1.3.48

Changes since 1.3.47 (see the [1.3.47 notes](RELEASE-NOTES-1.3.47.md)).

## Hermes sessions

- Fixed: every Hermes agent could show as "Status unknown" (grey blobs in Blob World, missing when idle rows are hidden). A Hermes-owned helper process whose launcher link no longer resolved made the gateway check give up for the whole fleet; helpers that are not gateways are now skipped.

## Signing

The release is signed by its publisher with a self-signed certificate and is not notarized, so the first open still needs **Open Anyway**. As after earlier updates, macOS may ask once whether visualizer may read a saved Keychain item: enter your login password and click **Always Allow**.
