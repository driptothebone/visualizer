# Visualizer app icon — provenance

The shipping app icon is original Retro CRT blob-in-CRT artwork: a Blob World
pixel sprite inside a CRT set. The PNGs are rendered by the suite theme kit
1.2.1, with simplified variants at 16 and 32 px. They are byte-identical copies
of `assets/identity/visualizer-icon.iconset/`; see
`assets/identity/PROVENANCE.md` for the source design and rendering details.
The icon carries no separate license obligation; see `THIRD-PARTY-NOTICES.md`
for the redistribution statement and `LICENSE` for the project's MIT license.
An SF Symbol must never be used as an app icon or logo.

## Shipping asset (this repository)

The Xcode app icon set is `visualizer/visualizer/Assets.xcassets/AppIcon.appiconset/`.
The table pins every shipping PNG of the blob-in-CRT icon. The 1024 px
master is `icon_512x512@2x.png`; no separate `.icns` is shipped in source.

| Shipping file | SHA-256 |
|---|---|
| `icon_16x16.png` | `d6ae9c29b36b759f3df6c8b6cd8ebbb7d4f7bf5abf0e2a1a2772b2ff71d56544` |
| `icon_16x16@2x.png` | `ffefa6042ef58f80c31e7300099780f4c8896dee232d4cca30e08f8a1759e65b` |
| `icon_32x32.png` | `ffefa6042ef58f80c31e7300099780f4c8896dee232d4cca30e08f8a1759e65b` |
| `icon_32x32@2x.png` | `44aa8d0551ed683a484bf33b92c78e7f4a54603e7bb3527aba0ccd958214e3ab` |
| `icon_128x128.png` | `35f332a91d9f3eee1fae095a4a0b60c0c718d222efaff44e9bfefa851d6a6a5b` |
| `icon_128x128@2x.png` | `45132d4dcc9b7b2c365c81398eb9394203f650ec50d98bbb94485a60d4aa88eb` |
| `icon_256x256.png` | `45132d4dcc9b7b2c365c81398eb9394203f650ec50d98bbb94485a60d4aa88eb` |
| `icon_256x256@2x.png` | `0b1017107ad0853d052fb1e15f9fb34814624b9a1f67857c8d38c2d2bb4e203e` |
| `icon_512x512.png` | `0b1017107ad0853d052fb1e15f9fb34814624b9a1f67857c8d38c2d2bb4e203e` |
| `icon_512x512@2x.png` | `79d21b1b9cc3199019c0904bacef55307b326061e4b795f23174036ce4eda13d` |

`scripts/verify_app_icon.sh` pins that table and fails if any shipped icon file
differs, is missing, or was regenerated. The regression suite checks the same
files and verifies that no SF-Symbol-derived icon generator remains in the tree.

## Creation basis

- The source design, export method and full digest table for the blob-in-CRT
  artwork are in `assets/identity/PROVENANCE.md`.
- The pixel blob is an original Blob World sprite; no Apple SF Symbol.
- No typography or brand mark appears in the shipping artwork.
- This record pins the shipping bytes, not an unshipped source suite.
