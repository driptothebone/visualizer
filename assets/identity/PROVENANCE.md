# visualizer identity — round 3 / 3a

Source design (read-only): the owner's CRT Retro Cyberpunk identity design board (not part of this repository), section `03 — 2a STYLED`, option `3a` (`BLOB + MICROPHONE / STYLED`), with that board's own art and wordmark reference screenshots.

The exported visualizer artwork reuses the board's actual JavaScript canvas `icon(BLOB, BP, TH.vis, true)` and `word('VISUALIZER', TH.vis, true, false)`, including its 16×16 pixel sprite, LED cells, CRT glass, scanlines, phosphor bloom, cyan/magenta split, palette, and deterministic glitch streaks. The board's `BLOB` grid matches `SPRITE_GRIDS['blob-round-lieutenant']` in `visualizer/visualizer/BlobWorldWeb/scenes/BlobScene.js` (rows 126–143). **Original artwork (owner's Blob World sprite); no Apple SF Symbol.** The microphone is the *paired voice-hub design* in option 3a, not a visualizer icon element.

The original 512×512 canvas was scaled to an 824×824 rounded-square housing centered in a transparent 1024×1024 macOS icon grid (100 px margin). Standard 1×/2× iconset sizes derive from that master; `iconutil -c icns` built the `.icns`. The original 1924×398 word canvas was scaled into a 2400×600 banner on board dark `#07050d`. The transparent variant uses the board's unscanned word canvas as an alpha mask so the board's global black scanline overlay does not create a rectangular backdrop outside the lettering; this is a compositing adaptation, not a re-drawn wordmark. The preview is a contact sheet of the master at 1024/128/32/16 plus the wordmark.

The design HTML references Google Fonts **Silkscreen**, **VT323**, and **JetBrains Mono**; each is licensed under **SIL Open Font License 1.1** ([Silkscreen](https://github.com/googlefonts/silkscreen/blob/main/OFL.txt), [VT323](https://github.com/phoikoi/VT323), [JetBrains Mono](https://www.jetbrains.com/lp/mono/)). None is embedded in these exported images: the styled wordmark uses the board's own 5×7 `FONT` bitmap glyph definitions, and the preview adds no text.

**Icon refresh (theme kit 1.2.1):** the icon PNGs, the 1024 px master and the `.icns` are now the kit's render of the same artwork (`swift run TicToolsThemeRender icons` in the theme kit, `icons/visualizer.iconset`): the identical blob sprite and CRT housing from 128 px up (the board's own `icon()` drawing ported to Core Graphics), and the kit's simplified flat variants at 16 and 32 px. Nothing was hand-edited; `eXIf` chunks were stripped as below, and `iconutil -c icns` rebuilt the `.icns`. `preview.png` and the wordmark files are unchanged.

All PNGs have had `tEXt`, `iTXt`, `zTXt`, `eXIf`, and `tIME` chunks removed before hashing. SHA-256 of every binary output (bytes):

| File | Size | SHA-256 |
|---|---:|---|
| `preview.png` | 745544 | `6203abc3ad6ba137b94f01d4fb1058993b6acf81c1605a9c8b2d3e6264cd9d92` |
| `visualizer-icon-1024.png` | 545124 | `79d21b1b9cc3199019c0904bacef55307b326061e4b795f23174036ce4eda13d` |
| `visualizer-icon.iconset/icon_16x16.png` | 576 | `d6ae9c29b36b759f3df6c8b6cd8ebbb7d4f7bf5abf0e2a1a2772b2ff71d56544` |
| `visualizer-icon.iconset/icon_16x16@2x.png` | 1491 | `ffefa6042ef58f80c31e7300099780f4c8896dee232d4cca30e08f8a1759e65b` |
| `visualizer-icon.iconset/icon_32x32.png` | 1491 | `ffefa6042ef58f80c31e7300099780f4c8896dee232d4cca30e08f8a1759e65b` |
| `visualizer-icon.iconset/icon_32x32@2x.png` | 5207 | `44aa8d0551ed683a484bf33b92c78e7f4a54603e7bb3527aba0ccd958214e3ab` |
| `visualizer-icon.iconset/icon_128x128.png` | 16695 | `35f332a91d9f3eee1fae095a4a0b60c0c718d222efaff44e9bfefa851d6a6a5b` |
| `visualizer-icon.iconset/icon_128x128@2x.png` | 61747 | `45132d4dcc9b7b2c365c81398eb9394203f650ec50d98bbb94485a60d4aa88eb` |
| `visualizer-icon.iconset/icon_256x256.png` | 61747 | `45132d4dcc9b7b2c365c81398eb9394203f650ec50d98bbb94485a60d4aa88eb` |
| `visualizer-icon.iconset/icon_256x256@2x.png` | 196735 | `0b1017107ad0853d052fb1e15f9fb34814624b9a1f67857c8d38c2d2bb4e203e` |
| `visualizer-icon.iconset/icon_512x512.png` | 196735 | `0b1017107ad0853d052fb1e15f9fb34814624b9a1f67857c8d38c2d2bb4e203e` |
| `visualizer-icon.iconset/icon_512x512@2x.png` | 545124 | `79d21b1b9cc3199019c0904bacef55307b326061e4b795f23174036ce4eda13d` |
| `visualizer-identity.icns` | 1089525 | `a5f3f99d94d3eff166ace73b840eed18d36a9967b01f6c033757251a2a3249f0` |
| `visualizer-wordmark-transparent.png` | 500740 | `576d1674e2f1d398eaa9adf235e78847dc1dc3e5b2157243367d2a12b8dd3bf7` |
| `visualizer-wordmark.png` | 319191 | `0e11798e74a2d43a8690366426bd4301c1cbfecb7d33dd559a51fac3b59ecb07` |

`PROVENANCE.md` is excluded from its own hash table because including its digest in itself would be self-referential.
