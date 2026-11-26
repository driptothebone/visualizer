# Third-party notices

Visualizer's own source code is licensed under the MIT License in `LICENSE`
(`Copyright (c) 2026 driptothebone`). That project license does **not** replace
the licenses of the components inventoried below. This file is shipped in the
source tree, inside the application bundle
(`Contents/Resources/THIRD-PARTY-NOTICES.md`), and in the release DMG.

`scripts/verify-release.sh` checks every hash and the presence of every notice
in the source tree, the built `.app` and the DMG, so an unnoticed change cannot
reach a candidate.

## Bundled browser assets (Blob World)

Blob World is served by the app on loopback `:7777` when it is enabled. Its
runtime scripts and font are vendored in this repository so the browser never
fetches a third-party origin.

### Phaser 3.80.1 — MIT License

- Vendored file: `visualizer/visualizer/BlobWorldWeb/vendor/phaser-3.80.1.min.js`
- SHA-256: `62081f6a1b51d040473f919ffedef9009953c20833518e146da5a8d1c9405ea8`
- Upstream source: `https://cdn.jsdelivr.net/npm/phaser@3.80.1/dist/phaser.min.js`
- Copyright: `Copyright (c) 2024 Richard Davey, Phaser Studio Inc.`
- License text: `visualizer/visualizer/BlobWorldWeb/vendor/phaser-LICENSE.md`
  (SHA-256 `080f3d5539e766bb556df5b8e86c4f5d581ece35c692b80956ca352b84d29134`)
- Obligation: the MIT copyright notice and permission notice are retained
  verbatim in this repository, in the app bundle, and in the DMG.

### Press Start 2P — SIL Open Font License 1.1

- Vendored file: `visualizer/visualizer/BlobWorldWeb/vendor/PressStart2P-Regular.ttf`
- SHA-256: `7b939b816f8ce185dd8c2c59e85fb05d3dcd5cde0c0b0de4a1651cb5af9c2c2b`
- Upstream source: `https://fonts.gstatic.com/s/pressstart2p/v16/e3t4euO8T-267oIAQAu6jDQyK0nS.ttf`
- Copyright: `Copyright 2012 The Press Start 2P Project Authors (cody@zone38.net), with Reserved Font Name "Press Start 2P".`
- License text: `visualizer/visualizer/BlobWorldWeb/vendor/PressStart2P-OFL.txt`
  (SHA-256 `42f069b690469d0a2e534649f435e92371f5ff179e733f0812dec87c737a0e8f`)
- Obligation: the font is redistributed **unmodified** and is never sold by
  itself. The Reserved Font Name `Press Start 2P` is therefore not used for any
  modified version, because no modified version exists in this product. The OFL
  text travels with every copy.

## Application icon

- Artwork: owner-approved Retro CRT blob-in-CRT icon (the Blob World pixel
  blob inside a CRT set); source record `assets/identity/PROVENANCE.md`.
- Shipping asset: `visualizer/visualizer/Assets.xcassets/AppIcon.appiconset/`
- 1024 px shipping master SHA-256: `79d21b1b9cc3199019c0904bacef55307b326061e4b795f23174036ce4eda13d`
- Provenance and per-file SHA-256: `assets/app-icon/PROVENANCE.md`
- Obligation: none beyond keeping the provenance record with the source. The
  artwork is project-owned and contains no Apple SF Symbol or system-font
  derived asset.

## Apple frameworks and system libraries

Visualizer links only system-provided Apple frameworks and libraries
(AppKit, SwiftUI, WidgetKit for the parked widget target, WebKit,
Network, Security, CryptoKit, UserNotifications, SQLite3 via `libsqlite3`,
Foundation/Darwin). They are part of macOS and are not redistributed by
Visualizer, so they carry no notice obligation for this product. The release
verification asserts that the shipped executable links no non-system dynamic
library.

## Development-only dependencies

- On macOS, `Package.swift` declares **no remote Swift package
  dependencies**; the only package reference is the local path reference to
  this repository. The app, its widget and the DMG link none of the Linux
  dependency below.
- On Linux only (the headless `visualizer-collector` and its tests),
  `Package.swift` adds [swift-crypto](https://github.com/apple/swift-crypto)
  5.1.1, Apache License 2.0, as CryptoKit's API for SHA-256 and HMAC. It
  vendors BoringSSL and fiat-crypto and depends on
  [swift-asn1](https://github.com/apple/swift-asn1) (Apache License 2.0); see
  swift-crypto's `LICENSE.txt` and `NOTICE.txt`. The Linux build also links the
  system libsqlite3 and zlib. No Linux binary is distributed; if one ever is,
  these notices must travel with it.
- The optional Python web dashboard (`dashboard/`) uses the Python standard
  library only.
- JavaScript tests under `Tests/BlobWorldWeb/` and
  `dashboard/test_index_formatting.mjs` use Node's built-in test runner.

## No unresolved obligations

There is no bundled model, voice, dataset, font, image or binary in this
product other than the two components above and the project icon. If a future
change adds a redistributed component, it must be added here with its hash,
license text and obligation before a candidate is sealed.
