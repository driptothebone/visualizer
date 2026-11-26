# visualizer 1.3.33

Changes since 1.3.32 (see the [1.3.32 notes](RELEASE-NOTES-1.3.32.md) for the smoother Blob World and the first redrawn menu-bar blob).

## Blob World

- **Blobs touch when they touch.** Each blob used to collide 15% outside its drawn body (a margin kept for the short pop when a blob appears or leaves), so neighbours pushed each other before they visibly met and a row of blobs at the top or bottom slowly shoved itself along. Collisions now use the drawn body; only the walls still keep room for the pop.

## Menu bar

- **The menu-bar blob looks like Blob World's blobs again.** Round body, square eyes with a white glint, set slightly above centre, in the suite's 14-point box.

## Signing

The release is signed by its publisher with a self-signed certificate and is not notarized, so the first open still needs **Open Anyway**. As after earlier updates, macOS may ask once whether visualizer may read a saved Keychain item: enter your login password and click **Always Allow**.
