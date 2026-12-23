# Blob World

Blob World is an optional animated view of your sessions in Visualizer. It is off by default. To turn it on, open **Settings → Connections → Blob World** and switch it on. Open the **Blob World** section of the dashboard to see the small view; choose **Open larger** for the full-size view. Use the same Settings switch to turn it off again.

<!-- Fixture-only screenshots can be captured with Tests/BlobWorldWeb/bottom_pile_visual.mjs without starting a listener or the app. -->

## Reading the scene

- A large **parent** character represents a session. Smaller **workers** are its sub-agents. A sub-agent that has its own children becomes a **helper**, larger than its workers. These names describe real session ancestry, not repository or worktree naming.
- Shape tells you the tool family: round for Claude Code and OpenCode, square for Codex CLI, triangle for Hermes Agent. A robot is a background shell or monitor task belonging to a session, **not** another agent.
- Bright body colours identify individual sessions; they are not a fixed colour key for providers or activity. A robot usually borrows its session's colour. A grey body means the session's status is unknown. A grey *name* means the session comes from the other machine, if you enabled **Other machines' blobs** in Connections. The browser dashboard's Blob World shows the same machines as the app's, and its title says how many (for example **live scene · 2 machines**); it follows the browser dashboard's own network and key settings.
- The coloured portion of an agent's body shows reported context use; the dark portion has not filled yet. Missing context stays unknown and is not drawn as a full body; a conversation with no messages or token/context evidence does not appear. A robot's fill reflects its measured CPU use instead. The little screen beside a working agent hints at its current tool: green for shell, blue for reading, amber for writing, purple for web, pink for agent tasks. A busy robot has a red shell light or blue monitor light.
- Awake/working characters move faster; a working agent has a little screen. Available/asleep characters drift slowly, dim a little and show **z-z-Z**. An idle robot is one measured below 2% CPU; a running task with no CPU reading stays awake. An unknown status is not treated as idle.

A visible scene keeps moving when you switch apps. Sleeping blobs breathe, drift and show rising z’s at 5 frames per second on the Mac and 8 in a browser. Working sessions animate at 30 frames per second. Dragging and short transitions use up to 60. With Reduce Motion on, the scene updates in still frames and the z’s stay visible. If macOS discards the page, visualizer reloads it when the view is visible again, keeping the same display settings.

Animation and polling pause when you hide or minimise the window, cover it completely, scroll the pane out of view, switch browser tabs, or when Energy saver pauses the display. A window you can see on a second screen stays active. The app sends changes as they happen and checks every ten seconds for missed updates. Browser tabs check every 1.5 seconds while visible.

## Hiding idle sessions

The view starts with every character shown, asleep ones included (z-z-Z), so a quiet night never looks empty. The desktop button reads **Hide idle** while they show, or **Show idle** once you hide them; it is shared between the dashboard section and larger view. The browser scene calls it **Hide sleepers**. Both use the same rule as the sleeping visual: hide **Available** only, including context-holding idle conversations and idle background robots. Working and unknown-status characters stay visible. A hidden parent/helper does not hide its working children. The web session-list **Hide idle** likewise hides Available rows only. None of these filters stops source collection, quota reads or usage accounting.

When an agent finishes or a background process exits, it leaves the scene; a newly appeared character stays visible for at least a brief moment before it can fade out. If no session groups remain visible, the scene shows one sleeping placeholder with a “no active sessions” caption. A disconnected other machine's blobs also age out rather than staying on screen indefinitely.

## The 100 milestone

Each session can show up to **100 live sub-agents and background robots combined**; the session itself is separate from that count. Sub-agents take the available places first. When a session reaches that combined count, Blob World plays a one-time **100 SUB-AGENTS** celebration for that session. You can find the recorded milestone under **Settings → Storage → Achievements**. The on-screen milestone name says “sub-agents,” but the count includes background robots too.
