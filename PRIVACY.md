# Visualizer — Privacy and Network Disclosure

This describes how Visualizer 1.5.38 handles data, based on its source code.
Visualizer has no telemetry sender, cloud relay, automatic update checker or
paid inference feature.

## What the app reads

Visualizer reads local activity and usage written by Claude Code, Codex,
Hermes, and OpenCode: session metadata, transcripts, task and goal state,
usage databases, model configuration, and selected existing account credentials
for the usage probes listed below. It reads process information to distinguish
running work from stale sessions. Reading a transcript locally does not send
its contents to a provider or peer.

Typical source locations include `~/.claude`, `~/.codex`, `~/.hermes`, and
`~/.local/share/opencode`. Source tools retain ownership of their transcripts
and credentials. Visualizer does not manage Hermes gateways. It can run bounded
helper processes for account usage and process discovery, including Hermes' account
client. The native Codex quota reader does not launch the Codex app-server.
Claude status-line setup preserves an existing custom status line. From each
status-line capture visualizer stores locally, it reads the rate limits, the
cost timing and the session's transcript path; the path is used only to tell
whether the session ran in the primary Claude folder, and is not kept or sent.

`SourceRegistry` honors an absolute `CLAUDE_CONFIG_DIR`, `CODEX_HOME`,
`HERMES_HOME` or `XDG_DATA_HOME` (with `opencode` appended). A user-selected
primary root takes precedence. Hermes profiles and their conventional embedded
tool homes are discovered beneath the resolved Hermes root. **Settings →
Diagnostics → Tool folders** shows the local paths and directory health, with
**Choose folder…** and **Reset** for primary roots; restart reconnects all readers.
This is bounded known-folder discovery, not a whole-disk crawl. Paths do not
enter network source diagnostics. See [source locations](docs/USER_GUIDE.md#where-visualizer-looks).

If a checkpointed Hermes WAL database cannot be opened read-only and has no
journal sidecars, visualizer may copy up to 256 MiB into an owner-only temporary
directory to read an integrity-checked snapshot. The copy can contain the same
private session data as the original database. It stays on this Mac, is removed
after the read, and is never an archive or network payload. Source changes or
appearing journals discard the result; the original database is not modified.

For Antigravity usage, visualizer reads generation and step metadata from
UUID-named conversation databases in the standalone CLI and T3 Code profiles.
It checks conversation identity and extracts call times, model names, token
counts and response identifiers for deduplication. The usage reader leaves
step payloads, sign-in settings, credentials and prompt history alone.
For T3 Code conversations it matches the conversation ID to a single
provider thread and reads the session's working directory to identify a
Git repository. The directory stays local. Sharing its project name follows
the same opt-in setting as other tools.
Shared usage includes the origin, model, time, counts and any list-price
equivalent. Session and event identifiers are pseudonymized on the wire.

For T3 Code V2 session labels, visualizer reads only matching metadata and thread
titles from the same user's local T3 database: which tool session each run of a
thread used, which thread started which, and whether a thread is settled,
archived or deleted. It does not read T3 messages or
prompts or write to the database or its sidecars. A title that contains a
private path is cut before the path wherever it leaves the app. For a session T3
does not know in a folder with no usable name, visualizer uses the title Claude
Code or Codex recorded itself; it never makes one from a prompt. The project and
Git branch in a live row's popover stay on the machine that read them. If T3 has cleanly closed its
WAL, visualizer reads in place without copying the database and discards the
result if the source changes or a WAL appears. A failed refresh keeps the last
successful result in memory. Visualizer stores only bounded private digests of
known OpenCode bindings, not threads or titles, to hide their provider copies
when no exact title is available. Unrelated OpenCode labels are unchanged.
The web dashboard applies its safe-label rules, and peers receive T3 titles
only when the source machine opts in to **Share session names**.

To read the Claude Code and Codex folders T3 Code runs those tools with,
visualizer lists folder names under `~/.t3/userdata/providers` and reads T3
Code's settings file, `~/.t3/userdata/settings.json`, only as a regular file
of at most 4 MiB, never through a link, and only when it has changed. From it,
only each provider instance's driver and home folder are decoded, plus the
value of the instance's own `CLAUDE_CONFIG_DIR` (Claude) or `CODEX_HOME`
(Codex) environment entry. Every other environment entry is matched by name
only, and its value is never decoded, kept or logged; an entry marked
sensitive or redacted, or kept as a secret, is skipped whatever its name.
Sign-ins and every other setting are dropped unread. Whether each named folder
still exists is checked again every few seconds. Those folders'
transcripts are read like the primary folder's; their sign-in files are not
read, and nothing in them is written. Outside this Mac such a folder is named
only by its T3 Code instance name, never by its path; `visualizer doctor`
gives only a count.

To file usage from a deleted T3 Code worktree under its repository, visualizer
reads, from the same database and in the same read-only way, only each thread's
id, worktree folder and project, and that project's folder. To check that the
folder belonged to that project's repository, it also reads, for each of those
threads, the id, ordinal and request time of each of its runs (through T3
Code's index of runs by thread and ordinal), its checkpoint scopes (scope id,
kind, run id, and the working folder `cwd` and repository path in their record)
and, for a scope whose working folder is that folder, its finished checkpoints
(run id, ordinal, run ordinal, status and capture time). From files in the
repository's Git folder (never by running Git, and writing nothing) it reads
the refs of those checkpoints (`refs/t3/orchestration-v2/checkpoints/…` as
loose refs or in `packed-refs`), the commit each names and, of that commit,
only its committer time (from loose objects or pack files, including object
folders listed in `objects/info/alternates`), and, when the project's folder
is a linked worktree, its `commondir`. Thread ids, scope ids, run ids, ref
names, commit ids and times stay in memory. It reads this at most
once every ten minutes, and only while a Claude Code or Codex session's folder
is missing. The one-time catch-up of older usage also reads it, at most once
every ten minutes while it runs, even when no session is being read. The
repository name that project's folder resolves to through Git is kept, along
with the same opaque Git identity kept for any folder visualizer resolves;
folders, projects, thread ids and titles are not stored, logged or shared.

When a Claude Code or Codex session's transcript is gone too, the one-time
repair also reads, in the same read-only way, T3 Code's link from each session
id to its thread (the provider thread's driver, owner node and native session
reference), that thread's id and its worktree folder. For a sub-agent session, it uses
the parent session id the usage ledger already holds to find the parent's link. It reads this at most once every
ten minutes while the repair needs it. Only the resulting repository name is
kept; session ids, thread ids, branches, folders and titles are not stored,
logged or shared.

A worktree folder can belong to one repository and later to another. So that
usage moves to a repository only for what ran there after the folder became
part of it, visualizer also reads the modification times of a linked
worktree's `.git` file and of Git's `commondir` and `gitdir` files for it
(never their contents beyond what it already reads), the time on the
Claude Code or Codex transcript lines it already reads, and a Hermes session's
start time. With each opaque Git identity it keeps, it stores only whether the
folder is in the repository's own checkout, when a linked worktree became that
repository's, when visualizer last found it there, and whether it ever found
another repository at the same folder: times and flags, under the same opaque
key, never a path.

## Local storage and the usage ledger

Visualizer-owned data lives in `~/Library/Application Support/visualizer`.
Older installations may still use `~/.claude/visualizer` until migration
completes. Private directories use mode 0700 and app-written files use 0600.

Local files include:

- `state.json`: local operational state, including private session identifiers,
  goal text, working directories and the local machine name. This file is **not
  a network response**; listeners project it before serving it. Because an older
  separately installed dashboard service may still serve it as-is, background
  tasks in it already have the network shape: an opaque id, kind, fixed label,
  process state and meters, with no raw task id, task PID or start time. Blob
  World's own local snapshot keeps the full task rows.
- `usage-ledger.db` and SQLite WAL/SHM sidecars: facts, source cursors, timestamps,
  raw local installation/profile/session identifiers, project labels, token/call/time counts,
  (profiles are Hermes-only; projects resolve using local Git, including common
  repositories for worktrees; non-Git folders are not projects; no GitHub lookup),
  provider/model labels, measurement quality and separately typed money amounts.
  The ledger has no prompt or transcript-body column. Local group attribution
  reads only session identity/ancestry and `messages.tool_calls` JSON from Hermes
  in read-only mode. It retains repository basenames and opaque Git identities,
  not paths, tool arguments or message text. Source-home sub-agent provenance,
  project groups/assignments and archived-profile preferences remain local;
  no peer split is inferred without its attribution metadata.
- To group clones, visualizer checks the origin entry in a verified repository’s
  local Git config. It can revisit a previously verified checkout using T3 Code’s
  project directory list. It never contacts a Git host, runs Git, follows config
  includes or invokes a credential helper. URLs with credentials are ignored.
  The ledger stores a repository basename and an opaque local identifier.
  Origin URLs, hosts, owners and paths are never saved or sent. The basename
  is subject to the same optional name-sharing rules as the checkout name.
- Weekly accumulators and `*-weekly-reports`, `usage-history.json`,
  `usage-summary.json`, and sealed reports under `usage-reports`.
- `peer-usage.bin`: the versioned, pseudonymized usage-sharing document described
  below. It contains only this installation's own facts, never re-exported imports.
- Settings including `api-provider-budgets.json`, local notification and report
  catalogue caches, and dated usage backups.
- `access-keys.json`: the named access keys other devices use. Each entry holds
  the key's name, scopes, creation, expiry and revocation times, when it was last
  used and over which network kind and listener, whether it was imported from an
  older version, a per-key random salt and an HMAC-SHA256 of the secret. The
  secret itself is shown once, at creation, and is never stored or logged; it
  cannot be recovered from this file. Revoked keys keep their hash so a later
  attempt is reported as revoked (the 64 most recently revoked keys are kept).
  An unreadable key file is set aside (renamed, never overwritten) and no key
  is accepted until a new one is created. A key file, or its folder, that is
  not private to your user is refused and left in place: no key is accepted,
  and none can be created, until it is fixed and visualizer restarts. Only one
  running copy of visualizer can change keys; a second copy started beside it
  changes nothing in this file.
- `control.sock`: the local control socket the `visualizer` command-line tool
  uses (see below). It is a socket, not a data file.
- Access logs: time, fixed listener/route/network labels, numeric client IP,
  status, count, the access key's **name** when one was presented, and the reason
  a request was refused (no key, wrong, expired, revoked, or a key for another
  listener). They retain at most 500 entries and do not record key secrets, URL
  queries, request bodies, cookies or arbitrary headers.

Atomic file writes use a private temporary file, fsync and rename through a
pinned directory handle. Backup, restore and clear reject symbolic links,
nonregular files, hard-linked targets and unsafe parent directories. SQLite
opens use no-follow protection; snapshots and live restores use SQLite's backup
API so committed WAL content is preserved. These controls do not encrypt data
at rest or isolate it from other programs running as the same user.

## Credentials

Keys entered for DeepSeek and OpenRouter, and the **key from the other machine**
(the key another Mac created for this one, which this Mac sends when it reads
that Mac), use this Mac's login Keychain and are not synced by Visualizer. The
key from the other machine uses the same Keychain item as the older "shared access
token". Existing provider credentials remain in the source tools' stores. They
are not included in reports, network state, command-line output, or
usage-sharing facts. The command-line tool reads a provider key or a key from
the other machine only from standard input or a file, never from its arguments, and
never prints it.

Automatic reads of visualizer-owned saved keys are non-interactive and fail
closed when access is denied, even if a prior build was allowed. They do not
change item permissions or recreate an unreadable key. Only a person can approve
the installed app for that item in Keychain Access. Explicit key writes/deletes
may require macOS authorization. Claude's separate bounded helper can access
Claude Code's own login Keychain item when no file credential is usable, so its
macOS request is distinct from this backend's non-interactive reads.

Access keys that other devices present are not Keychain items: only their salted
hashes are stored, in `access-keys.json`. A key's name is listed and logged, so
a name shaped like a secret (an access key, or a provider key such as a
DeepSeek or OpenAI key) is refused. `keys create` is the only command
that prints a secret, once; an agent should let the person run it, or send its
output straight to a private file (see [Agent setup](docs/AGENT-SETUP.md)). A
dashboard or Other machines token saved by 1.3.26 or earlier is imported once as a
key (`legacy-dashboard-token`, `legacy-shared-token`). The old dashboard token's
Keychain item is left in place and no longer read, so an app rolled back to
1.3.26 still finds it; remove it with Keychain Access if you no longer want it.

**Nous exception:** the optional Portal sign-in uses a dedicated Hermes home at
`~/Library/Application Support/visualizer/nous-login`. Hermes stores its OAuth
credentials in that directory, rather than Visualizer's Keychain. Hermes' own
account client owns refresh, file locking and credential write-back. Visualizer
invokes it in an isolated process and consumes amounts and bounded status
fields. It does not sign an agent profile into Nous or change that profile's
provider. Remove this dedicated sign-in separately when retiring the account.
See [account setup and removal](docs/API-KEYS.md).

## Money semantics

Actual API charges, estimated API spend, subscription API-price equivalents and
source-reported amounts with unknown billing semantics remain distinct. An
API-price equivalent is not a charge. Unknown and unavailable values are
labelled; absent provider data is not a measured zero. Account subscription fees
are separate from session facts.

## Pseudonyms and network data

**Other machines state (`8078/api/state`) and Blob World (`7777/state`,
`7777/api/state`):** an explicit allowlist retains operational counts, generic
session names, provider/model labels, timestamps, state, context usage, token
and cost totals, quota windows, supported provider balances/capacity, a domain-separated account pseudonym for
same-subscription reconciliation, and bounded
background-work telemetry. Session and background-task identifiers are opaque;
background command/description/name/PID fields are omitted. Machine labels are
`This Mac` or `Other Mac`, not OS hostnames. Goal-active is a boolean: goal text,
task prose, working directories, private paths, raw identifiers and unknown
fields are not forwarded. Blob World's `/healthz` is fixed `{"status":"ok"}`,
with no file path or live-state contents. An unreadable state returns unavailable.

**Usage facts (`8078/api/usage-facts`):** `visualizer-peer-usage-v2` exchanges
installation, machine, event, profile, project and parent/child-session **pseudonyms**,
measurement source, provider/model, harness, billing class, quality, day/week,
revision, token/call/time counts, typed amounts and observation timestamps,
plus the sender's accounting time zone (the zone its day/week labels use).
The optional `t3Sessions` list identifies Claude Code and Codex CLI sessions
whose own launch records name T3 Code. It contains only session pseudonyms
already present in the usage facts, even when name sharing is off. It adds
no titles, paths or message text. Older peers ignore both header fields.
By default profile and project names are absent. The owner may enable
`peer.share-names` in Other machines / Connections to include optional `profileName`
and `projectName` fields. These are labels only (at most 100 characters, no
control characters, slashes, backslashes or home-path markers). Both Mac and
Linux publishers share project names only for repositories verified on disk
and profile names only for Hermes. They withhold account and home folder
names, key-shaped labels and hashes.

With that setting on, a Hermes session without a starting repository can
also include the names of confirmed repositories its tools used. The
optional `hermesProjects` field pairs the existing profile and session
pseudonyms with those names. A withheld profile or repository suppresses
that session's list. No local assignments, tool arguments, paths or message
text are sent. Switching sharing off removes the lists on the next
successful import. Event, session, installation and machine identities
remain pseudonymized. The receiver uses
validated names, otherwise `Other Mac profile` / `Other Mac project`; it never
labels a non-Hermes tool as a profile. Older peers ignore the optional fields.
This option does not enable sharing, add a route/port or change key policy.
The machine name is fixed `Other Mac`; local pricing-snapshot identifiers are
omitted. Pseudonyms use domain-separated SHA-256 with a `pu2-` prefix. They are
stable and correlatable across peers so copied-session detection and import
replacement work. They are not encryption: someone who already knows a candidate
identifier can test its hash. No raw ID is required on this wire.

Both Macs must run the new usage format. A different format is refused, with an
update-both-Macs message in the new client. Imports replace the previous import
from that machine, and known older imported identities are retained locally to
avoid double counting. Imported usage is never echoed to another peer.

**Legacy Other machines fallback (`8077/api/state`):** the sending machine's
**Share session names** switch applies to both peer state routes. With sharing
off, peers see generic session names for every provider, including standalone
and T3-linked OpenCode sessions. Turning it on shares approved display names,
including exact T3 titles when available. This switch does not change network
access or key requirements. A separately installed Python dashboard from an
older release shows generic session names regardless of the switch until you
rerun `setup-peer-dashboard.sh` from the updated dashboard package. The updated
Python service follows the switch on all its state routes; it has no signed-in
dashboard mode.

**Built-in Web dashboard (`8077`):** `/api/dashboard-state` and `/state` show
local session names to anyone allowed by the dashboard's own network and key
settings, even with **Share session names** off. On any enabled LAN or Tailscale
network, turn on **Require approved device/key** if you do not want people
without a dashboard key to see those names. The dashboard-state, reports and
usage-history routes use the reviewed dashboard projections. This user-facing dashboard can retain bounded
human-readable display/profile/product labels; it is a different, less strict
label policy than the command-line tool's query answers. It removes goal/task prose, private paths and
credentials, uses opaque session IDs, and keys account correlation locally.
Do not treat a dashboard response as an anonymous aggregate.

**Command-line tool:** query answers (`usage`, `series`, `pricing`, `reports`)
and rendered reports have bounded results, pseudonyms, redaction and explicit
unavailable/partial states. The command-line tool does not open the ledger,
report archive, preferences or Keychain: every command, under any name, is a
request to the running app over the control socket. The read-only HTTP agent
API on port 8079 that older versions offered is retired; a stored "on" for it
is ignored and removed. Session rows use the same privacy-safe project labels as the
web dashboard. `status` also lists the dashboard Overview's alerts and recent
events with the same project labels; an alert's message passes the same privacy
check as other values, so one that could name a private file or command (an
absolute or home path, a tool's own folder, a key prefix) reads "Details hidden:
they may name a private file or command." The app
links the bundled `Contents/Resources/visualizer-api` as `~/.local/bin/visualizer`
at launch, only where that name is free or already a link to visualizer; another
program's file is never replaced or followed. Removing the link in Settings (or
`visualizer cli remove --yes`) is remembered. Commands that hand out or accept a
secret or open access (`keys create`, `peer key set`, `providers key set`,
turning a network on, dropping a key requirement) run only with `--yes`, never
after a prompt, and the app refuses them without that confirmation.

**Control socket:** `~/Library/Application Support/visualizer/control.sock` is a
Unix domain socket, mode 0600 inside the 0700 data folder. The app accepts a
connection only from a process running as the same user (peer user-ID check),
refuses anything shaped like an HTTP or browser request, reads one bounded JSON
request and answers once. It is never a TCP port, so no device on a network and
no web page can reach it, whatever keys exist. Settings, key management and
backups are reachable only here, never over HTTP. Any program running as you can
use it, as it could use the app's settings window.

## Outbound provider contacts

These are the hosts directly selected by this repository. Requests read quota,
balance or catalogue data, not completions, prompts or transcript uploads.
Provider authentication is sent only to its corresponding provider.

| Destination | Purpose and boundary |
|---|---|
| `api.anthropic.com/api/oauth/usage` | Claude OAuth usage; bounded read, redirects/proxies refused |
| `chatgpt.com/backend-api/wham/usage` | Codex OAuth usage; bounded native read-only account request, redirects/proxies refused; credentials can come from standalone Codex, Hermes global/profile stores and rotation pools, profile-local Codex, or OpenCode OAuth |
| `api.z.ai/api/monitor/usage/quota/limit` | Optional experimental GLM usage; reads OpenCode's stored GLM key without copying it; at most once per 15 minutes |
| `api.kimi.com/coding/v1/usages` | Optional experimental Kimi usage; existing provider key, at most once per 15 minutes |
| `api.deepseek.com/user/balance` | Optional DeepSeek balance; Keychain bearer key, 64 KiB response cap, redirects refused |
| `openrouter.ai/api/v1/key` | Per-key spend using each relevant Hermes profile's existing key |
| `openrouter.ai/api/v1/credits` | Optional balance using the separately entered Keychain management key; bounded read, redirects refused |
| `models.dev/api.json` | Optional pricing catalogue download, no app credentials/session payload; streamed 32 MiB cap, no redirects or proxies, 20 s request / 60 s resource timeout |
| User-configured private IP literals | Enabled Other machines reads on 8078, with a legacy 8077 state fallback; sends the key from the other machine; no redirects/proxies |

Catalogue source defaults to OpenCode's existing local copy, not a download.
Successful downloads are due every 14 days. Attempts are tracked independently
of the cache's modification time and persisted: failures retry after 10 minutes,
then double to a maximum 24-hour delay. Completion refreshes cannot immediately
start another download.

**Delegated contacts:** Nous Portal uses an externally installed Hermes client.
The expected service is `portal.nousresearch.com`, but this repository does not
pin or enumerate all hosts used by the installed Hermes version, including
its authentication or refresh hosts. Hermes' code and documentation are the
authority for those contacts.

GLM and Kimi connectors default off and require disclosure acknowledgement;
disabled means no credential read or request for that connector. A one-way
key-derived correlator is stored locally for same-account reconciliation and
is not included in the peer-state projection. Configured balance refreshes are
attempt-throttled by the app-owned collection clock, independent of open windows,
visible provider cards and live sessions. Claude/Codex quota collection is likewise
independent of session scans; hiding display sections does not stop reads. No automatic app-update or
telemetry destination is present in the reviewed source.

## Listeners and network switches

Every network surface defaults off on a fresh install. Existing explicitly
enabled settings persist. LAN and Tailscale exposure are separate opt-ins.

| Port | Process and access |
|---|---|
| 7777 | In-app Blob World, restricted to the loopback interface; Host accepts localhost, 127.0.0.1 and canonical `[::1]`, with the listener port; serves its scene and the session state above (`/state`, `/api/state`) to any program on this Mac with no key, even with "Require a key from this Mac too" on, and is not in the access log |
| 8077 | **In-app web dashboard**, explicit loopback binds plus independently enabled LAN/Tailscale literal interface addresses; both networks permit keyless reads on new setups with optional **Require approved device/key** per network (existing protected setups stay protected); source/Host scope checks; keyed access uses `/login` and a per-key cookie, or an `Authorization` header |
| 8078 | In-app Other machines server, explicit loopback and opted-in LAN/Tailscale interface binds; optional peer-scoped key per network, required before bind/on both state and usage routes in protected mode; existing protected setups stay protected; source/Host scope checks always apply |
| none | The control socket for the command-line tool: a Unix socket, never a network port |

An older external Python dashboard may still exist separately on an owner's
machine; Visualizer's shipping dashboard is not that process. The app cannot
replace a port already occupied by another service.

Canonical private peer addresses include RFC1918 LAN addresses, IPv6 ULA and
Tailscale (`100.64.0.0/10` and its supported IPv6 range). Public IPs and DNS
names are refused for peer polling. Source admission does not prove a client's
identity. The dashboard additionally constrains Tailscale sockets to the tunnel
interface and requires both the actual listener and peer addresses in
`100.64.0.0/10` or `fd7a:115c:a1e0::/48`; forwarding headers grant nothing.
It trusts devices allowed by the tailnet without a key by default. Enable
**Require a key on Tailscale too** for shared tailnets. All requests are logged;
keyless reads carry `networkKind: tailscale`, `auth: keyless`, and no key name.
Revoking keys does not remove keyless access; disable Tailscale access or require a key.
New dashboard and Other machines sharing setups default to optional keys off per
network, while all exposure switches remain off on a fresh installation.
Existing enabled protected networks retain authentication on upgrade; keys are
never deleted or regenerated. Keyless reads log the actual LAN/Tailscale scope
and `auth: keyless`. A denied saved outbound key does not prevent a keyless
peer read and is not sent. A peer HTTP 401/403 never downgrades to dashboard
access or publishes prior peer state. Settings stay private.
For dashboard or Other machines networks with **Require approved device/key** on,
a valid access key with the listener's scope is required before a remote bind; with none (or when the last one is
revoked or expires, or an unreadable key file was set aside) the listener stays
on loopback and reports "create a key first". When the key list cannot be used
at all (it is not private, or another running copy of visualizer owns it), the
listener stays on loopback and reports `key_store_unavailable`. Each request
on those key-required paths must present a valid key: a wrong, expired or revoked key,
or one for another listener, is refused and logged by key name. Repeated wrong
keys are slowed down on the web dashboard's network addresses. Each address is
counted on its own: after 5 wrong keys it must wait 30 seconds before its
next key is judged, twice as long after each further wrong key, up to 15
minutes. IPv4 and Tailscale addresses are counted only this way. Other IPv6 addresses (on the
local network) are also counted together by their /64 network: once the
addresses in one /64 add up to 20 wrong keys (at most 5 counted per address),
every address in it must wait too (30 seconds, then twice as long each time it
trips again, up to 15 minutes) before a new sign-in or `Authorization` header
key is judged. A browser that is already signed in is not affected, and a key
that works clears only its own address. The Other machines listener has no such
throttle: it relies on keys that cannot be guessed (a generated key has 120
random bits), so replacing an imported `legacy-shared-token`, which may be a
token chosen by hand, with generated keys is recommended. Revoking a key ends
that device's dashboard sign-in at its next request. Requests to this Mac's
loopback address, from any program on this Mac under any user account, need no
key unless "Require a key from this Mac too" is on; on a Mac shared with other
user accounts, turn it on. That option is not a barrier against software
running as the same user, which can also use the command-line tool. Blob World
is exempt: while it is on, `127.0.0.1:7777` serves the same session state as
the Other machines listener to any program on this Mac, with no key, plus the other machine's sessions while Other machines' blobs is on. Turn Blob World
off if Require a key from this Mac too must keep that state closed.
Local-network HTTP remains unencrypted.

LAN HTTP is plaintext, including the access key a device sends. Use trusted
networks. Tailscale provides its own encrypted network tunnel; it does not turn the app's HTTP
protocol into HTTPS. Dashboard cookies are HttpOnly and SameSite=Strict;
login requires same-origin form framing. Login backoff and bounded worker/header
limits apply. Peer sockets have one monotonic deadline from accept through
reads and writes (2 seconds), not a resettable idle timeout. Blob World uses a bounded header receive timer.

## Retention and deletion

Settings > Storage provides usage-history backup, clear and restore. Clear first
creates a dated backup, then clears ledger facts transactionally and removes
Visualizer-owned usage accumulator/archive files. Source cursors remain to
prevent immediate re-import. It does not remove provider transcripts, provider
credentials, sealed reports or all app settings. Restore preserves a backup of
the current state before restoring the selected saved history. Backups remain
on disk: clear is not secure erasure, and retained backups must be removed
separately when permanent deletion is intended.

Usage history and report archives are distinct stores; do not assume one clear
action purges every store. Peer state becomes stale after 180 seconds. External
state publishes live sessions only. Reports are saved/exported manually; there
is no automatic report generation or report notification service.

## Migrations, rollback and downgrade

Local-data migration copies and verifies files, snapshots the WAL ledger, writes
a completion marker, and leaves the old directory available for recovery.
Ledger schema migrations are transactional; a newer unsupported schema is
refused. The read-only query service does not migrate or create a ledger. Use the
release installation/rollback process in [release documentation](docs/RELEASE-PROCESS.md)
when changing versions. Synthetic migration/restore tests do not establish that
every user's existing data is recoverable; preserve backups before downgrading.

## App Transport Security

The app deliberately retains `NSAllowsArbitraryLoads` for HTTP to literal private
peer addresses, including Tailscale. ATS is not the access-control boundary:
explicit listener binding, address admission, Host checks and access keys
provide that boundary. This broad ATS setting does not itself authorize public
network listeners or arbitrary outbound hosts.

## Verification limits

This disclosure describes the app’s source behaviour. The [release verification
steps](docs/RELEASE-PROCESS.md#build-and-verify) cover signatures, the bundled CLI
and privacy scans. Source review alone does not establish what happens when an
app is first opened, when two machines connect or when a live provider responds.
