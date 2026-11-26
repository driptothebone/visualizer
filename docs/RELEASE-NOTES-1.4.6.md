# visualizer 1.4.6 — candidate

Hermes rows now show live conversations only, with clearer names. No change to usage tracking, totals, pricing or privacy defaults.

## Live Hermes conversations only

- A Hermes conversation appears when it is the profile's current gateway conversation, was active in the last 15 minutes, or has a working child. Old conversations that were never closed no longer appear as available.
- A finished worker leaves after a two-minute grace instead of staying as an ended row.
- Profiles with no live conversation no longer appear on any session surface, and the native “show idle Hermes profiles” option is removed. Idle live conversations still appear.
- A gateway conversation shows offline when its gateway is not running.

## Same counts on both Macs

- The working and idle counts come from the same live list on the Mac that sends them and the Mac that receives them. Ended sessions are not counted.

## Names

- One live conversation shows the profile name, for example **Example**. Several show **Example 1**, **Example 2** and so on, numbered by when each conversation started. The other Mac, Blob World and the web dashboard show the same name.
- The conversation title moves to the hover tooltip. With session names hidden, rows show the anonymous profile label and number, and no title.

## Long names in Analytics

- Long machine, tool and profile names in the Analytics filters are shortened with an ellipsis in the middle, so a number at the end stays visible. Short names look exactly as before.

## Candidate and installation status

Same signing as 1.4.5: the publisher's self-signed certificate, **not notarized**. macOS 14 or later, universal. Version and build: **1.4.6**. Ledger schema stays 6.
