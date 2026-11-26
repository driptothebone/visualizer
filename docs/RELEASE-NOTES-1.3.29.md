# visualizer 1.3.29

Changes since 1.3.27.

## One look across the suite apps

- **The same Retro CRT as voice-hub, Snippet Bar and Services Hub.** visualizer now uses the shared suite theme. Retro CRT is still the default and still purple; the window background, scanlines, pixel headings and the visualizer title are the same as before, and the title keeps its chunky pixel look on Retina screens too.
- **Retro controls everywhere.** Switches, buttons, menus, Day / Week / Month selectors, text fields, section headers, the Settings sidebar and the "Blob World isn't running" message all have their Retro form. Switches show a small "I" when on and "O" when off. Status marks have their own shape as well as their colour.
- **Standard stays the normal Mac look.** In Standard every control is the real macOS control, tinted with visualizer's purple.

## New in Settings → Display → Appearance

- **Accent colour** (Standard only): **App colour** (the default) tints switches, buttons and menus purple; **System accent** follows the accent colour you chose in System Settings → Appearance. Retro CRT always uses visualizer's purple.
- **CRT refresh sweep** (Retro only): the slow scan band that drifts down the dashboard. It is on by default. It is always off while **Reduce Motion** is on in System Settings → Accessibility → Display, and the switch then shows Off.
- The command line can read and change both: `visualizer settings set display.accent-colour system` and `visualizer settings set display.crt-sweep off`.

## Web dashboard

- **The header matches the app.** The pixel blob is title-sized and the VISUALIZER title has the same teal and purple fade as the app. On a phone the header sits in two rows (title and LIVE / DISCONNECTED, then the theme picker and Blob World), so nothing overlaps.
- **Calmer page.** The Usage reports and Fleet blocks under the analytics are gone.
- **Sessions stay in place.** Rows are sorted A→Z (Agent 9 before Agent 10), so they no longer jump around while you watch on a phone. Finished sessions stay at the bottom.

## Usage analytics

- **Two new ranges, in the app and on the web:** **90 days** (rolling, back from today) and **Last 3 months** (this calendar month and the two before it).
- **The total is the same in Day, Week and Month.** Older usage that was only kept as weekly totals is now counted in the Day view's headline too; the Day view says how much of it is weekly-only.

## App icon

- The app icon is the shared suite CRT set with visualizer's blob, as before, with simpler and clearer artwork at the smallest sizes (16 and 32 pixels). The menu-bar icon is unchanged.

## Updating from 1.3.27

- Your theme choice is kept. A missing or unrecognised theme setting opens in Retro CRT.

## Signing

The release is signed by its publisher with a self-signed certificate and is not notarized, so the first open still needs **Open Anyway**. As after earlier updates, macOS may ask once whether visualizer may read a saved Keychain item: enter your login password and click **Always Allow**.
