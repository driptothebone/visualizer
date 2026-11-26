# visualizer 1.3.34

Changes since 1.3.33 (see the [1.3.33 notes](RELEASE-NOTES-1.3.33.md) for body-size collisions and the square-eyed menu-bar blob).

## Blob World

- **Names are labels, not obstacles.** With names shown, a blob's name used to act like part of its body: other blobs bumped into it, and long names made blobs collide with empty space while you dragged them. Names now float on their own layer above the blobs and never push anything; only the blobs' bodies collide.

## Signing

The release is signed by its publisher with a self-signed certificate and is not notarized, so the first open still needs **Open Anyway**. As after earlier updates, macOS may ask once whether visualizer may read a saved Keychain item: enter your login password and click **Always Allow**.
