# Use visualizer with other machines

**Settings → Connections → Other machines** lets this Mac view other machines, each under its own name: another Mac running visualizer, or a Linux machine running the headless collector. Each machine is one row with its state; click it for its addresses and key. **Share this Mac**, in the same group, is where this Mac lets other machines view it. Each machine runs visualizer (or the collector) for its own local sessions. Either Mac can also serve the built-in browser dashboard. No particular Mac model is needed; these steps work for any two supported Macs. No Services Hub or Python dashboard installation is needed.

Earlier versions called this page **Other Mac**; the old `docs/OTHER-MAC.md` now points here. Only the names a person reads changed: the settings, keys, setting ids (`network.other-mac…`) and the network protocol are the same, and the old command spellings `other-mac` and `--other-mac` still work.

The machines this Mac views form one list: the **first machine** (the one connection every earlier version had), then each machine added with **Add machine**. Each is titled by its name and its platform (**macOS** or **Linux**) once it has answered.

## View one Mac on the other (one direction first)

1. Install visualizer on both Macs and keep both apps running.
2. On both, open **Settings → Connections → Other machines** and turn on **Other machines**. This master switch (`visualizer peer on --yes` in Terminal) enables both receiving and serving. Turning it on also restores any earlier **Allow LAN** / **Allow Tailscale** choice, and those switches stay hidden until the master is on. So on the reading Mac, unless you want it to share too, first run `visualizer network other-machines lan off` and `visualizer network other-machines tailscale off` in Terminal, or check right after turning the master on that both switches under **Let other machines view this Mac** are off.
3. On the Mac you want to view (for example Studio), open **Share this Mac** and enable **Allow LAN** for a trusted Wi-Fi/wired network, **Allow Tailscale** for your private tailnet, or both. New setups allow read-only access without a key. Optionally enable **Require approved device/key** separately on LAN or Tailscale; existing protected setups retain protection.
4. On the reading Mac (Laptop), click the first machine's row and use **Edit addresses…** to enter Studio's LAN IP, Tailscale IP, or both. Use IP addresses, not hostnames. Both addresses must belong to the **same** machine; to view more machines, add each one on its own (see [Read more than one other machine](#read-more-than-one-other-machine)). **Allow LAN** does not discover or fill in a destination IP. Type a name under **Name for this machine** (for example `Studio`): it is shown next to that machine's sessions, limits and usage, and becomes the group's title.
5. Only if Studio requires a key on that network: create a key there with the **Other machines** scope, then on Laptop expand **Key created on that machine**, paste it and click **Save key**. A key created on Laptop is not the key for reading Studio.
6. Check that the machine's row says **Connected** on Laptop and machine-tagged sessions. Connected means a fresh snapshot reached this display. **Share this Mac → Ready** on Studio means it accepts reads, not that Laptop is displaying them.

The reading Mac does not need incoming sharing enabled to read Studio. For the optional reverse direction, enable Laptop's sharing network and enter its address on Studio; create/save a key only if Laptop requires one. Each direction has its own key origin. The existing **Other machines** master switch stops both receiving and serving when off; this flow does not change that behavior.

When both addresses are set, visualizer tries local network first and falls back to Tailscale. Public IPs and hostnames are refused. A protected network with no valid **Other machines** scoped key keeps sharing closed and says **Create a key first**. A key does not encrypt ordinary LAN HTTP.

Usage sharing refreshes separately from live sessions, roughly every 15 minutes. On the machine's page, **Usage from this machine** shows the **Last sync** that succeeded and whether **Project names** and **Profile names** came with it: **Received**, **Partly received** or **None received**. A kind of name that machine's usage never refers to has no row. **Unreadable records** appears only when this Mac could not read some of them. A failed sync keeps these rows and adds a note; changing the machine's addresses or key, or switching it off, clears them until the next sync. The machine breakdown in reports shows the usage itself. Reimporting the same Mac replaces its previous imported facts rather than adding another copy. Matching account readings can be shared without adding the same subscription limit twice, and such a limit carries no machine badge. If the two Macs are signed in to different accounts of one provider, each keeps its own limits; see [two accounts of the same provider](USER_GUIDE.md#two-accounts-of-the-same-provider).

When both machines support it, a Claude Code or Codex CLI session can show **via T3 Code** in Usage reports. This comes from the tool’s launch record. The sender marks an existing session pseudonym and keeps the thread title private.

**Share profile and project names** (`peer.share-names`) is off by default. On a Mac or a [Linux collector](#a-linux-machine-as-the-other-machine), turning it on shares only Git repository names confirmed on disk and Hermes profile names. A worktree uses the main repository’s name. When its Git origin has a verified name, that basename identifies the project across machines. No remote address is sent. Ordinary folders, unverified paths, home and account names, hashes and key-shaped names stay private. Event, session, installation and machine identities stay pseudonymized. No listener, network switch or key requirement changes.

For a Hermes session outside a starting repository, name sharing also includes the confirmed repositories the session used. The viewing Mac uses them only for a profile assigned to a [project group](USAGE-REPORTS.md#projects). Profile assignments stay on each viewer.

The next successful usage refresh replaces the previous import, including its labels. When a name is withheld, the usage still counts under **Other machine project** or **Other machine · profile …**. **None received** or **Partly received** on the reading Mac says what arrived, not why: the setting may be off on the sending machine, or its privacy checks kept some names back. Partly received is normal when some work was outside a confirmed Git repository.

A name that arrives is a project on the reading Mac when the sending machine says it sends confirmed repositories only, or when the reading Mac has confirmed a repository of that name itself. A machine on visualizer 1.5.38 or earlier does not say so and sends the name of every folder: those names count under **No project**, tokens and cost included, until that machine is updated. The first usage refresh after the update lists its projects.

The port sits in collapsed **Connection details**. **Share session names** is off by default: off retains generic session names; on shares only existing approved safe display labels through the peer listener. It does not open a network or change keys. The local **Blob World** switch does not stop Other machines sharing. **Require a key from this Mac too** is local listener protection, not pairing.

## Read remote session details

Each tool section on the desktop dashboard selects up to 24 of that tool’s most recently active sessions from each remote machine. For example, even if a machine has 24 newer Claude sessions, its older Codex sessions still appear under Codex. Ended sessions, and threads settled or archived in T3 Code that are idle, are not listed for any tool.

Overview, the overall ready and working counts, and Blob World use the 24 most recently active live sessions across all tools on each remote machine. On a busy machine, the tool sections can therefore show more sessions in total than the overall counts suggest.

In the desktop dashboard, expand a machine-tagged session, then open **Agents** or **Tools** as needed. These independent sections start closed; opening the parent does not unfold both lists. Child rows show the model, tokens and tool-call counts only when the source Mac supplied them. Older payloads and detail not recorded by the tool stay absent, not invented as zero. Tools lists the available per-tool counts.

The Agents heading counts active agents and agents **shown**, not a lifetime total. The source Mac can limit inactive agent history; a retained inactive row is not proof that a process has terminated. This display does not increase the retention bound or share additional session names.

The desktop weekly detail is local to the viewing Mac. For recorded usage across linked Macs, use **Usage reports** and its machine breakdown; see [weekly scope and report coverage](USAGE-REPORTS.md#periods-and-coverage).

An expanded row from a Linux machine (below) also shows **Route** and **Provider** (the model's backend, for example the provider Hermes recorded) on their own lines, only when the source machine read them. A Mac peer's rows are unchanged. The tool is the section the row sits in and the model is on the row itself; none of these is filled in from another, so a row without a recorded backend shows no Provider line. Older visualizer versions on either side simply leave these lines out.

### A Linux machine as the other machine

**Reading sessions.** The Linux collector answers as soon as it starts scanning. Under **Connected**, the Mac names any tools it is still reading. Sessions from the other tools appear as they arrive. If a tool fails, its name moves to **Session data unavailable** until the next successful read. An older Mac may show a pending read as unavailable.

**Out of date** means the machine answers but has stopped publishing fresh observations. The collector withholds expired sessions and limits after two polling intervals (about 30 seconds by default, at most three minutes). It never reuses sessions from before a restart. Usage history syncs separately.

A Linux machine can be the first machine or an added one. The headless collector is built separately from the macOS app. On Linux, with Swift and the SQLite and zlib development headers installed (`libsqlite3-dev` and `zlib1g-dev` on Debian/Ubuntu), build both products from the repository root:

```sh
swift build -c release --product visualizer-collector
swift build -c release --product visualizer-api
```

Run `.build/release/visualizer-collector` in its own terminal. It keeps its data in `$XDG_DATA_HOME/visualizer` (default `~/.local/share/visualizer`) and shares with no other device until you enable a network. From another terminal, use `.build/release/visualizer-api` as the `visualizer` command in these examples. On the Linux host, create a key in your own Terminal, not through an agent, then enable the network you intend to use:

```sh
visualizer keys create laptop --scope peer --yes
visualizer network other-machines tailscale on --yes
visualizer network status
```

Use `visualizer network other-machines lan on --yes` instead for a trusted LAN. Unlike the Mac app, the Linux collector requires a key on newly enabled networks by default. It serves read-only sessions on port **8078** by default. On the Mac, enter the collector’s IP address and save the key under **Key created on that machine**. To view the collector and another Mac together, add one under **Another machine to view** (below).

On the Linux machine, `visualizer limits` and `visualizer status` show the collector’s latest Codex rollout readings and any existing Claude status-line captures. Compatible captures are `rate-limits*.json` files in the collector’s data directory or primary Claude folder. The collector reads these files without installing a status line. Limits are checked for freshness when you run the commands; see [Limits on a Linux collector](CLI.md#read). They read nothing new and need no sign-in.

**Project and profile names in usage.** By default the Mac counts a Linux machine's usage under **Other machine project** and **Other machine · profile …**. To show its repository and Hermes profile names instead, run this on the Linux machine:

```sh
visualizer settings set peer.share-names on
visualizer settings get peer.share-names
```

Folders Git has not confirmed stay under **No project** on both machines, whichever tool recorded them, even when names are shared. A collector that still runs an earlier build has its project names counted under **No project** on the reading Mac unless that Mac has the same repository; update the collector to list them. If the collector later confirms a repository, the next usage sync also updates its history.

The collector applies this setting at its next usage publication without a restart. Use `visualizer settings set peer.share-names off` to stop including names. **Share session names** (`network.other-mac.share-session-names`) controls live session labels separately.

You can restart the collector on the same port as soon as it stops, even if it just answered a request. If another program is listening on that address and port, the collector reports the port is in use.

- **Where it ran.** Every machine, the first included, is shown by one rule: the name you gave it on this Mac; without one, a Linux machine shows the hostname it reports, and a Mac shows **Other machine** until you name it, because a Mac never sends its own name. The native rows, the browser dashboard and Blob World served by this Mac all use that name.
- **Platform.** The Settings list shows **macOS** or **Linux** next to each machine's name once it has answered; before that, the platform is not shown.
- **Tool, model and backend** are separate values, as above. Unknown values stay unknown.
- **Claude Code background work.** The session row counts open shells and monitors, including those started by grouped subprocesses. Background work alone starts no turn timer and adds no session. Linux shares only the counts. Zero means no open tasks of that kind. If the root transcript is missing, both counts stay unknown.
- **Older Macs** reading a Linux machine ignore the additions: they show their own older label and no Provider line, and the rest of each row reads as before.

### Read more than one other machine

The first machine in the list is the one this Mac has always read. To read more (for example a laptop over Tailscale and a Linux collector), use **Add machine** under the list; the new machine's page opens. It appears once **Other machines** is on.

- **Each machine is set up on its own:** its own **View this machine** switch, **Name for this machine**, LAN and Tailscale addresses (LAN tried first, then Tailscale), and its own saved key, stored in its own Keychain item. A key saved for one machine is never sent to another. From the command line: `visualizer peer machines` lists them, `peer machines add` and `peer machines remove ID --yes` add and remove one, `peer machines set ID --name NAME --view on|off` names and switches it, and `peer address` and `peer key set|remove|retry` take `--machine ID`. The first machine's name is the setting `network.other-mac.name` (see the [command-line reference](CLI.md#other-machines)).
- **Each machine is listed once.** Saving addresses that belong to a machine already in the list is refused, nothing is saved, and the row says "*name* is already in the list". That covers the same address and the same machine under its other address (LAN instead of Tailscale): on **Save**, visualizer asks the new address which machine it is, using the identity in its shared usage. A machine whose **View this machine** switch is off is compared by its addresses only. A new address that can't be reached yet, or shares no usage, is saved, since nothing says it is the same machine. `peer address` and `settings set` refuse it the same way (`machine_already_listed`).
- **Each machine keeps its own name.** Sessions are grouped per machine under that name in the native rows, the Overview, the browser dashboard (one machine tab each) and Blob World. Without a name, a machine shows the hostname a Linux collector reports, else **Other machine**.
- **One machine down never hides another.** A machine that is off, unreachable, refused or stale shows its own status and is left out; the others keep their rows.
- **Any number of machines.** There is no fixed limit on how many you add. Each machine is read on its own, with its own limits: one request at a time, given up after 4 seconds without data or 8 seconds in total, a 4 MB response ceiling, and a poll every 15 seconds while the dashboard window is open (every minute while it is closed). A slow or unreachable machine uses only its own share and never delays the others.
- **Usage** from each added machine is imported into Usage reports as its own machine, under the name you gave it here. Each successful sync adds new records, corrects changed ones and removes records that the sender withdrew. Renaming a machine keeps its history together.
- **Limits and balances stay with the first machine.** This includes last-known limit history. The `peer address` and `peer key` commands target the first machine unless you select an added machine with `--machine ID`. This Mac’s incoming sharing switches are separate; adding a machine does not let it read this Mac.
- **One peer setups are unchanged.** The first machine keeps its existing settings and key; nothing is migrated or rewritten, so an older visualizer reads the same machine. Older versions simply do not see the added machines. **Remove machine…** forgets an added machine's addresses and key; usage already imported from it stays in reports. If the saved key cannot be deleted, the machine is kept, the reason is shown under it, and choosing **Remove machine…** again retries.

### Hermes conversation grouping

The state projection includes an optional `hermesConversation` block to root session state on the app-export, Other machines, web-dashboard and Blob World projection paths. It carries `profileID` (an opaque machine/profile display key), `profileLabel` (bounded safe display text) and `kind` (`conversation`, `unresolved` or `placeholder`), with an optional safe `title` only when sharing permits it. It carries no raw backend session ID, profile home or job command. It is presentation metadata, not an accounting key or authenticated original job-owner token.

Name sharing off replaces profile/root labels with generic aliases while preserving separate keys. Name sharing on still applies safe-label filtering. A malformed, oversized or unsupported optional block loses itself rather than the root; old peers lacking it remain ungrouped instead of being joined by matching labels. Root `timestamps.sourceObservedAt` preserves the producer's original observation time, independently of response/poll time; malformed optional source time is withheld rather than discarding the root.

Separate concurrent roots keep the sender-assigned profile name/number across native, peer, web and Blob World views. A reset replaces the previous root immediately; a proved continuation retains its root identity. Empty context-free Hermes conversations are excluded before counts and export. Details are scoped to that conversation’s proved ancestry, never all history for the profile.


## Pair with access keys

Keys are optional per network on new setups. Existing protected networks keep their requirements on upgrade, without deleting or replacing any key. Each Mac decides who may read it. A Mac that requires authentication creates a key with the **Other machines** scope for the Mac that reads it; the reading Mac saves that key under **Key created on that machine** and sends it with every request. Keys are stored as salted hashes on the Mac that created them; the key from the other machine is stored in the reading Mac's login Keychain. A key grants access, not feature enablement: enable the master switch and the wanted network separately. The create sheet always shows selected capabilities; **Key capabilities (advanced)** lets you change them.

**When protection is enabled: one key per protected direction.** Call them Studio and Laptop.

1. On Studio: **Settings → Connections → Share this Mac → Key for a machine that views this Mac → Create key…**, name `laptop`. **Other machines** is the default capability. Copy the secret.
2. On Laptop: **Settings → Connections**, click Studio's row: **Key created on that machine**, paste it and click **Save key**.
3. Only if you want the reverse direction: on Laptop create a key named `studio` with the **Other machines** scope, and save it on Studio the same way.

The same in Terminal (run each line yourself on the Mac named in the comment, and carry each secret over yourself; `keys create` prints the secret, so do not run it through an agent, which would see it in its output — see [Agent setup](AGENT-SETUP.md#the-other-machine)):

```sh
visualizer keys create laptop --scope peer --yes  # on Studio
pbpaste | visualizer peer key set --yes            # on Laptop, with Studio's key copied
visualizer keys create studio --scope peer --yes  # on Laptop
pbpaste | visualizer peer key set --yes            # on Studio, with Laptop's key copied
visualizer peer status                             # on either
```

<details>
<summary>Older-version compatibility (1.3.26 and shared tokens)</summary>

**With an older Mac running 1.3.26: one key both ways.** 1.3.26 knows only one **Shared access token** that it both accepts and sends.

1. On the new Mac, create a key with the **Other machines** scope, for example `old-mac` (`visualizer keys create old-mac --scope peer --yes`).
2. On the older Mac, save that same secret as its **Shared access token**.
3. On the new Mac, save the same secret under **Key from the other machine** (`pbpaste | visualizer peer key set`).

**When the older Mac updates, the pairing keeps working.** On its first launch of this version, the older Mac imports its Shared access token (the key from step 1) once, as the key `legacy-shared-token`, so it keeps accepting it, and it keeps sending it as its key from the other machine. The newer Mac still accepts it as `old-mac`. Afterwards, move to one key per direction:

1. On the Mac that was updated, create a key with the **Other machines** scope for the newer Mac and save it on the newer Mac under **Key from the other machine**.
2. Once the newer Mac shows **Connected** again, revoke `legacy-shared-token` on the Mac that was updated.

The key from step 1 above stays as the other direction's key: it is a generated key, so it needs no replacing. The current UI calls **Key from the other machine** **Key created on that machine**.

**Both Macs were already paired with a shared token?** Nothing to do. On update, the token is imported once as the key `legacy-shared-token` and is still sent as the key from the other machine, so the pairing keeps working. Once both Macs run this version, move to one generated key per direction (as above) and then revoke `legacy-shared-token` on each Mac. This is recommended: the Other machines listener does not slow down repeated wrong keys, so it relies on keys that cannot be guessed. A generated key (256 random bits) cannot be; a token someone chose by hand might be.

</details>

On a key-required network, revoking a key stops the other machine reading it at the next request; the access log there shows **Refused · revoked key** with the key's name. **Remove key** under **Key created on that machine** asks first, because a protected peer cannot be read until a valid key is saved. Keyless reads do not depend on Keychain availability.

## Choose a browser-dashboard host

1. On the Mac you want to keep running, enable **Settings → Connections → Web dashboard**.
2. Enable that page's Local network or Tailscale switch. Both networks allow keyless reads on new setups. Enable **Require approved device/key** on either network to require a **Web dashboard** key; **Create key…** here defaults to that scope only. Dashboard keys are separate from Other machines keys: a key opens only the listeners its scopes name.
3. Open the displayed `http://…:8077/` address on the other machine or phone. Sign in with the key on a key-required network.
4. Follow the [phone access guide](USER_GUIDE.md#open-the-dashboard-on-your-phone) for sign-in and the access log.

The app's **Open in browser** button opens its own local dashboard. To view the other machine's dashboard, use the other machine's displayed network address directly. Quitting the host app stops its dashboard.

If one Mac hosts the dashboard, leave the other Mac's Web dashboard off: that Mac is only a browser client. Neither Mac needs the Web dashboard for the native Other machines link.

## Restore access to a saved key

After an update, Keychain Access can still list visualizer while the running copy cannot read the saved key. There are two ways out: save the key again, or approve the running copy in Keychain Access.

**Save the key again.** Open **visualizer → Settings → Connections**. Under **Other machines**, click the **machine name**. Expand **Key created on that machine**, paste the key and click **Save key**. visualizer removes the old Keychain item and saves the key as a new item created by the running copy, which can read it now and after a restart. You need the key itself: a saved key cannot be shown again. If you no longer have it, create a new one on that machine with the **Other machines** scope, or use the Keychain Access steps below. If the old item cannot be removed, the key is not saved and the old item stays as it was. If the new item cannot be added after that, the page shows that no key is saved: save it again.

**Or approve the running copy in Keychain Access.** These steps keep the saved key:

1. Open **visualizer → Settings → Connections**. Under **Other machines**, click the **machine name**. Leave the switch on.
2. Choose **Keychain help → Copy account name**. This copies the item's search label, never the key. Click **Open Keychain Access**. If macOS offers Passwords, choose **Open Keychain Access**.
3. In the **login** keychain, paste the account name in Search. Open the matching `com.driptothebone.visualizer.peer` item and select **Access Control**. Keep **Confirm before allowing access** selected.
4. If visualizer is already listed, select only its row, click **−**, then **Save Changes**. Reopen the item. Keep the key and the machine pairing.
5. Click **+** and choose the running visualizer app. **Show visualizer in Finder** in Keychain help locates that copy. Click **Save Changes**. Enter your Mac password only in the macOS dialog if asked.
6. On the same machine page in visualizer, click **Retry saved key**. The result and time appear below the button. **Key read again** means the local read worked. **Connected via LAN** or **Connected via Tailscale** confirms the machine answered.

**On earlier builds without Keychain help**, the button is beside **Saved key**, below **Key created on that machine**. Open **Keychain Access** from Spotlight and search for `com.driptothebone.visualizer.peer`. If you see several items, `visualizer peer machines` lists the ID for each machine. Match the first machine to the account `shared-token` and each additional machine to `peer-token-` followed by its ID. Follow steps 4 and 5 in **Access Control**. Then click **Retry saved key** and check the connection status. These builds can leave the screen unchanged after a denial.

**Keychain still blocks access** means macOS denied the read. **Couldn’t read the saved key** indicates another read error. **No saved key found** means the item is missing. Retry never opens a password prompt, changes permissions or replaces a key. A failed retry leaves a working keyless connection alone.

## If it does not connect

| Status | Check |
| --- | --- |
| No address set / invalid IP | Enter the other machine's private-network IP, without a URL or port. |
| Create a key first | This protected network has no valid key with the Other machines scope, so its sharing stays closed. Create one for the other machine. |
| Key needed | Save a key created on the other machine with the Other machines (`peer`) scope. A key created here is for the reverse direction. |
| Keychain approval needed / Saved key unavailable | Open **Settings → Connections** and select the affected machine by name. Save the key again under **Key created on that machine**, or follow [Restore access to a saved key](#restore-access-to-a-saved-key) and click **Retry saved key** beneath the connection status. |
| Key refused | The other machine answered HTTP 401/403. Check its access log for **wrong key**, **revoked key**, **expired key** or missing scope, then save a valid key created there. This is not a reachability failure. |
| Connected via LAN / Connected via Tailscale | Working. The status names the path in use. A note such as "LAN: no answer, using Tailscale" only says why the preferred path was skipped; it is not an error. |
| Checking… | The first check after a change is still trying the addresses. |
| Can't reach | Every entered address failed; with both entered, the note says neither LAN nor Tailscale answered. Check both apps are running, the matching sharing switch is on, and the address and network route are right. |
| Out of date | The other app answers but its exported data stopped updating. |
| No usage yet | Allow the usage refresh to run; check the status instead of treating it as zero. |
| Dashboard couldn't start | Another service may occupy port 8077. Stop an old dashboard through its own controls. |

macOS may ask once whether visualizer may find devices on your local network, and, with the firewall on, whether it may accept incoming connections. Click **Allow** on the Mac that shares. `visualizer doctor` lists both.

Each check tries the machine's paths in one go: the LAN address, then the Tailscale address, and the legacy dashboard port (8077) only after both. It stops at the first that answers, so a closed LAN path never shows the machine as unreachable while Tailscale answers, and the machine's sessions stay on screen when it switches path. While Tailscale is in use, the LAN path is tried again every 12 checks, inside the same check, so the machine returns to LAN without a gap. A Linux collector's `visualizer doctor` says why one of its networks is closed and how to open it (for example: create a key first, or turn off **Require approved device/key on LAN** with `visualizer network other-machines lan-require-key off --yes`).

Saving or successfully retrying the outgoing key rechecks the peer immediately; no restart is needed for this key. A previous authentication refusal remains in effect until that endpoint accepts the key; clicking retry alone cannot turn it into a legacy-dashboard connection. Automatic polling never retries a denied Keychain read. A refusal on one network does not stop the check: the other network may still answer (for example a keyless Tailscale path while LAN requires a key). When no path answers and one refused, the HTTP 401/403 clears the last successful snapshot and does **not** fall back from the peer listener (8078) to the dashboard (8077), even when the dashboard trusts Tailscale without a key. Transient packet loss retains the recent snapshot until it ages out. Legacy dashboard fallback remains available when the peer endpoint is genuinely unavailable (transport failure or HTTP 404/410/503), with or without an outgoing key. A denied saved key does not block keyless reads and is never sent; only a remote refusal surfaces it as an authentication problem. Native quota sync uses the Other machines listener. It uses the latest reading for each window across connected machines. A reading without an account identity joins the only known account. When several identities are known, each has its own rows, and readings without an identity cannot update them.

An older enabled Other machines installation may preserve its existing Tailscale access during migration; Local network stays off unless enabled. Fresh installs start with both off.

Other machines serves state and usage on port **8078**, independently of the web dashboard
on **8077**. New installs start off; existing enabled protected networks retain
authentication on migration. The receiving Mac keeps accepted keys as salted
hashes, and the sending Mac keeps its outgoing key in its login Keychain. No
signed Hub/Node protocol or shared multi-Mac listener is involved. See the
[network/runtime map](current-runtime-map.md) for implementation details.
