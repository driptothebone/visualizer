# Vendored browser assets

Blob World is a loopback service that displays local session/project state. Runtime
scripts and fonts are therefore served from this repository rather than fetched by
the browser from third-party origins.

## Phaser 3.80.1

- Source: `https://cdn.jsdelivr.net/npm/phaser@3.80.1/dist/phaser.min.js`
- SHA-256: `62081f6a1b51d040473f919ffedef9009953c20833518e146da5a8d1c9405ea8`
- License: MIT, preserved in `phaser-LICENSE.md`

## Press Start 2P

- Source: `https://fonts.gstatic.com/s/pressstart2p/v16/e3t4euO8T-267oIAQAu6jDQyK0nS.ttf`
- SHA-256: `7b939b816f8ce185dd8c2c59e85fb05d3dcd5cde0c0b0de4a1651cb5af9c2c2b`
- License: SIL Open Font License 1.1, preserved in `PressStart2P-OFL.txt`

The browser security regression test seals the Phaser digest and rejects remote
script, stylesheet, or font URLs in `index.html`.
