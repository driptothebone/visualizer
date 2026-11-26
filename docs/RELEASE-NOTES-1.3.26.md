# visualizer 1.3.26

macOS 14 or later · Apple silicon and Intel. This release covers everything since 1.2.21, the last public release.

## Blob World fix

- Blobs no longer drift down and pile up along the bottom of the window. Name labels were absorbing upward bumps more than downward ones; collisions are now even, and a test keeps them that way.
- Resizing or detaching the window keeps blobs where they were instead of packing them into a corner; blobs no longer spawn or get dragged behind the fleet strip.

## Signing, and one question after updating

1.3.26 is the first release **signed by its publisher, driptothebone, with a self-signed certificate**. It is still **not notarized** and has no Apple Developer ID, so the first open still needs your approval: **System Settings → Privacy & Security → Open Anyway**. See [first open](USER_GUIDE.md#install-and-open).

Earlier versions were ad-hoc signed, so macOS sees a new signer. The first time 1.3.26 reads a key you saved in your Keychain — a DeepSeek or OpenRouter key, or a dashboard or Other Mac access token — macOS may ask whether visualizer may use it. Enter your Mac login password and click **Always Allow**. Later updates signed the same way should not ask again.

## New

- **One Sections list.** **Settings → Display → Sections** lists every dashboard section, including the Overview. Drag each one into place and set it to **Show**, **Auto** or **Hide**.
- **Download and Import backup.** **Settings → Storage** saves your usage history to a `.visualizerbackup` file and imports one on another Mac. Importing checks the file, adds only missing usage, and saves a backup of your current history first.
- **Richer web dashboard.** Sessions show context used out of the model's maximum, a session opens to its details, and there are new **Usage** and **Fleet** sections. Fleet says plainly when it has no summary to show.
- **Every model in Analytics is priced or named.** A model with a verified price gets an estimate; one without is listed as unpriced with the reason, never hidden or given an invented amount.
- **Retro look.** Every heading uses the pixel font, and the title has a soft edge fade.

## Security

- **Other Mac and Blob World share less.** What they send leaves out file paths and goal text.
- **Connection deadlines.** Other Mac and agent API connections each get a fixed time limit, so a slow or stalled connection cannot hold them open.
- **Safer restore.** Restoring or importing usage history checks the backup first and keeps a copy of what it replaces.
- **Command-line tool included.** The read-only `visualizer-api` tool now ships inside the app. See [Command-line reference](CLI.md) (the HTTP API it used was retired later).

## Documentation

The README and the [User Guide](USER_GUIDE.md) were rewritten in plain English, with step-by-step phone access over Wi-Fi or Tailscale and a clearer split between what the app does and what scripts can read.

## Unchanged

Network features — the web dashboard, phone access, Other Mac, Blob World and the agent API — still start **off**. Nothing is sent anywhere until you turn it on. See [Privacy](../PRIVACY.md).
