# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

The build loop (Simplify PRs, test set, scoreboard) and the Ponytail coding ruleset are in `AGENTS.md`; this file wins where they differ.

## What this is

A single self-contained Swift binary that is **both** an MCP server and the EventKit/Contacts/Notes/Voice-Memos/Messages engine behind it. `bridge_ping` reports the running version and `toolCount`. The server needs no Node and no Python runtime (deploy scripts use Python 3), and no library/executable split — that is a deliberate design constraint, not an accident: one binary means exactly one code-signing identity owns the macOS TCC grant, which is the whole reason this project exists (see `README.md` § "Why another Apple MCP server?").

## Commands

```bash
./build.sh release            # build + embed Info.plist + assemble .app + sign  (the ONLY supported build)
./build.sh debug              # same pipeline, debug config
swift test                    # unit tests (no TCC grant needed)
swift test --filter UntrustedTests/testEveryRegisteredToolIsClassified   # one test
./deploy/healthcheck.sh       # verify the whole deployment ON THIS HOST (run after a rebuild, reboot or OS update)
BRIDGE_ENDPOINT=https://<bridge-host>.<tailnet>.ts.net/mcp ./pipeline/selftest.sh   # end-to-end — RUN FROM ANOTHER TAILNET NODE (prints its own totals)
BRIDGE_ENDPOINT=... ./pipeline/selftest.sh --write   # also exercises create/update/delete
./deploy/install-bridge.sh    # (re)install the LaunchAgent pointing at bin/…/Homeport
./pipeline/add-device.sh <node> [read,write,message,screen,destroy]   # enroll a tailnet device (default: read)
./pipeline/messages-access.sh [mode full|heartbeat|off | allow <handle> | revoke <handle>]   # how much of Messages a model may read; no restart
bin/Homeport.app/Contents/MacOS/Homeport policy show|hide-folder|unhide-folder|messages|files-root|local ...   # every policy.json edit, validated; `policy help`
./scripts/privacy-sweep.sh    # the pre-publication sweep below; also the pre-push hook and a CI job
./scripts/change-notes add <topic> --fix|--feature "<what changed for the user>"   # every PR's change note
```

`selftest.sh` cannot test the host it runs on. `tailscale serve` stamps
`Tailscale-User-Login` only on requests from a *peer*, so a request the bridge host makes to its own
endpoint carries no identity and the bridge — correctly — 401s every one of them. The script detects
this and exits 78 with instructions rather than reporting a wall of phantom failures. Do not write a
check count into the docs: it changes as tools are added, and differs with `--write`. `deploy/healthcheck.sh`
is the on-host counterpart: it checks the installation rather than the tools.

**Never use plain `swift build` to produce a usable binary.** `build.sh` does three things `swift build` cannot: it links the `Info.plist` into `__TEXT,__info_plist` (without it TCC prompts never fire), it wraps the Mach-O in a real `.app` bundle (a bare Mach-O is keyed by absolute path, so `tccutil` cannot target it and moving the directory drops every grant), and it code-signs the bundle. `swift build` is fine for a compile check only.

`build.sh` also stops and restarts the `dev.homeport.bridge` LaunchAgent around the copy — overwriting a running hardened-runtime binary gets the process killed for a code-signing violation mid-request.

The bundle includes `Contents/Resources/AppIcon.icns`, referenced by `CFBundleIconFile` and copied before signing.

### Signing is the TCC identity

Hosts set up before this change have an identity named "Apple MCP Bridge"; set `CODESIGN_IDENTITY="Apple MCP Bridge"` there, or recreate the identity (which drops every grant: re-run `--grant` and re-add Full Disk Access).

Every grant the app holds — Calendar, Reminders, Contacts, Full Disk Access, Automation for Notes and
for Messages — is matched against its **designated requirement**, which for a self-signed identity is
`identifier "dev.homeport.bridge" and certificate root = H"<cert sha1>"`. Change the
certificate and all of them stop matching at once. Four consequences, all enforced in `build.sh`:

- **The DR is pinned** in `deploy/signing-identity.pin` and compared on every build. A mismatch aborts
  rather than shipping a bundle whose grants have silently evaporated. To accept a new identity
  deliberately, delete the pin and rebuild — then re-run `--grant` and re-add Full Disk Access by hand,
  because FDA has no prompt to re-fire.
- **Identities resolve by SHA-1, preferring the system keychain**, never by common name.
  `deploy/bootstrap-host.sh` puts a "Homeport" cert in a user keychain and
  `deploy/install-signing-identity.sh` puts one in the system keychain; a host that ran both has two
  certs with the same name, and `codesign -s "Homeport"` then fails outright with
  `ambiguous (matches … and …)`. `install-signing-identity.sh` now refuses to mint a duplicate
  without `--force`.
- **The build stages and swaps.** Signing happens on `bin/.stage-Homeport.app`, and the installed
  bundle is only replaced once the signature and the pin both check out. The old order stopped the
  agent and `rm -rf`'d the app *before* signing, so under `set -e` any signing failure left the host
  with no bundle and no service — and `KeepAlive` cannot restart a binary that does not exist.
- **Ad-hoc is a last resort.** It changes the code hash every rebuild, dropping every grant. An
  explicitly-set `CODESIGN_IDENTITY` that resolves to nothing is now a hard error rather than a silent
  fallback to ad-hoc.

## Architecture

### Startup (`main.swift`)

Three ordered steps, and the order is load-bearing: `--grant` bootstrap (must precede the re-exec — a disclaimed process has no GUI session and macOS will not prompt it) → `Disclaim.reexecIfNeeded()` (re-exec self via `responsibility_spawnattrs_setdisclaim` so the TCC grant attaches to *this* binary rather than to Claude Desktop/Code) → serve.

### The protocol layer is the MCP Swift SDK

`MCPProtocol.swift` is the only file that imports `MCP` (https://github.com/modelcontextprotocol/swift-sdk, pinned
exactly in `Package.swift`; it needs Swift 6.2.3+ and macOS 15). The SDK owns JSON-RPC framing, the handshake and
version negotiation (the `initialize` revisions and stateless 2026-07-28), `ping`, routing and the stdio and Streamable
HTTP wire formats. Its `tools/list` handler returns `MCPServer.advertisedTools`; its `tools/call` handler hands the
whole message to `MCPServer.dispatch`, so every guard below still applies and no tool result is built in that file.
stdio is `StdioSession` around the SDK's `StdioTransport` (it waits until every request read has been answered before
the process exits). HTTP is `HTTPEndpoint`, the SDK's stateless transport behind `HTTPTransport`, which keeps its own
screening, identity and scope checks and passes on only the message it authorized, re-serialized. Homeport and the SDK
both define `Tool`, `Version` and `HTTPRequest`: in a file that imports `MCP`, write the SDK's as `MCP.Tool` and so on.

### Transport selection

`HOMEPORT_HTTP_SOCKET` decides: unset → stdio (local MCP clients spawn it this way), set → `HTTPTransport` on that **Unix socket**, fronted by `tailscale serve --https=443 unix:<path>`. The socket *is* the security boundary: it sits in a `0700` directory owned by this user (checked at start, symlinks refused), is itself `0600`, and every connection's kernel-reported peer must be an allowed uid (`HOMEPORT_PEER_UIDS`, default `0`: tailscaled runs as root), so no other process, same user included, can forge the identity headers. Loopback TCP (`HOMEPORT_HTTP_PORT`) only starts with `HOMEPORT_ALLOW_INSECURE_TCP=1`, because 127.0.0.1 is open to every local user. Transport is an env var and not a flag because the disclaim re-exec propagates the environment explicitly. The listener must be created after the re-exec.

### Request lifecycle — the chokepoint

Everything funnels through `MCPServer.handleToolCall` → `respondTool`. That single exit is where every guard is applied: callers pass the *raw* outcome (a result, an idempotency replay, or an error message), and `respondTool` runs `NoteGuard.filter` on results and replays, `NoteGuard.scrubError` on errors, then the audit record and the `Untrusted` envelope on everything. Earlier versions built responses at five exits and the error paths bypassed `NoteGuard` — a real leak, since an untargeted `notes_query` error listed every folder name. **Add a new exit and it inherits the guards by construction — do not build a `content` block anywhere else.** A picture is no exception: the handler returns an `ImageResult`, and `respondTool` appends the image block after the fenced text and `Untrusted.imageNotice`. Batches and jobs carry text only and say the image was left out.

Order inside `handleToolCall`: strip `idempotencyKey` and `fields` → idempotency replay (cache slot per caller; same key with another tool or other arguments is an error) → unknown-argument rejection → handler → `respondTool`. Inside `respondTool`: `NoteGuard.filter` (results, replays) or `NoteGuard.scrubError` (errors) → record idempotency (fresh successes only) → `Projection.apply` (`fields`, after the guard so it can never widen it) → audit → envelope. A `ToolError` may carry a `hint`; it is rendered on a `Hint:` line only when the guard left the message intact. `MCPServer.init` injects `idempotencyKey` into every mutating schema, `fields` into every `Projection.tools` schema, and derives MCP annotations from `Auth` for every tool.

**`bridge_batch` and `bridge_job` are run by the server, not by a handler** (`MCPServer.batch` / `.job`, dispatched by
name just before the handler call), because a nested call needs the caller's identity and the chokepoint, and only the
server has both. `MCPServer.callTool` runs one nested call through `handleToolCall` and returns the content text plus
`isError`, so a nested call is a direct call in every respect: argument check, guards, audit line, idempotency slot.
`BridgeTools` holds only the schemas and the `JobStore`. Batches coordinate on background workers and dispatch
children onto their domain lanes, preserving order and inheriting the batch's remaining deadline. A batch with any
mutating child gets the write budget. Jobs use the same dispatcher with an independent 20-minute background budget (the watchdog ceiling), inherited
by their batch children, so long batches can finish. They can be cancelled until their lane admits them. Job status/result/list/cancel never wait behind application work.
Jobs are owned by the caller slot (`BridgeTools.owner`, same shape as `Idempotency`'s), kept an hour, in memory only.
A stored job result was filtered by `NoteGuard` when produced and is not re-filtered on read, unlike an idempotency
replay; the hour of retention is the window. Nesting is one level: a batch may not contain a batch or a job; a job
may run a batch. A job timeout, like a direct timeout, does not cancel running work; late write successes still enter
the guarded idempotency cache, while the job retains the timeout result and reconciliation guidance.

**Slow reads become jobs.** A direct read that has started and misses its deadline is adopted by `JobStore` (`CallDeadline.adoptLate`): the timeout reply names the `jobId` and the late result lands there. Nested calls, jobs and writes are never promoted (a write's reply already says to check and replay). `bridge_job cancel` on a running job sets a flag that `CallDeadline.check()` turns into `CANCELLED:` at the next bulk item or batch child; `Progress.report` from those loops feeds `bridge_job status` and, on stdio with a `progressToken`, `notifications/progress`. Finished jobs persist under `~/Library/Application Support/homeport/jobs/` when the bridge runs as a service (never on stdio, never in tests).

**MCP tasks are jobs.** `MCPProtocol.call` runs `slowTools` as SDK tasks for clients that take them, at both task revisions; everything else, and every other client, runs inline as before. A task's work is a `JobStore` job (budget, cancel, progress, stored result), and the SDK's `TaskManager` is only its wire form. Its principal is the job owner slot, so a foreign task id is an unknown one, and `Auth.authorize` asks for the original call's scopes again on every `tasks/*` request (`TaskScopes`). Like a job's, a stored task result is not re-filtered on read; both live an hour. Add a tool to `slowTools` only if it can outlast a direct deadline: at 2026-07-28 each task costs the client a poll interval.

**Outstanding work is observable.** `MCPServer.handle` wraps every `tools/call` except `bridge_ping` in
`BridgeLoad.track`. Each call owns a token until the underlying work returns, even after its reply times out.
`load.inFlight` reports the oldest outstanding call, so a faster lane cannot hide a stuck one from the watchdog.
Both transports use the shared dispatcher; handshake, discovery, ping and job controls bypass application queues.
`Watchdog` (HTTP only) logs outstanding work after 60 s and `exit(70)`s after 20 minutes, allowing launchd to restart
work that cannot be interrupted inside a framework. `KeepWarm` (automatic over HTTP, or requested by `warm:true`)
runs one pass at a time at startup and every ten minutes. Notes warm-up takes the Notes lane; its nonblocking read guard refreshes from database snapshots and fails closed while unavailable;
EventKit/Contacts warm independently on their own queue, only for already-granted capabilities. Warm-up work is
tracked by the same watchdog. Ping reports `warm` and `notesLane` without waiting for either framework.

### The security layers, and what each one actually is

| Layer | File | What it answers | Boundary? |
|---|---|---|---|
| `UnixSocketListener` | `UnixSocketListener.swift` | may this connection speak at all: socket `0600` in a `0700` dir, kernel peer uid must be allowed (root = tailscaled) | HTTP only; what makes the headers below trustworthy |
| `TailnetIdentity` | `TailnetIdentity.swift` | who is calling (headers `tailscale serve` overwrites; no tokens, no secrets on disk). `X-Forwarded-For` is required; `Tailscale-User-Login` is optional because serve sends none for **tagged** devices, whose only gate is enrollment by address | HTTP only |
| `Auth` | `Auth.swift` | what that node may do (`policy.json` scopes; **fails closed**) | HTTP only |
| `NoteGuard` | `NoteGuard.swift` | may this Notes folder be *seen at all* (`hiddenNoteFolders`: left out of listings, "not found" on every read and write, never named in an error; `requireVisible` runs before any id-targeted Apple Event and `NoteFolders` drops hidden folders from the tree). The former `readBlockedNoteFolders` (write-only) is folded in and read as hidden. | every transport; a guardrail, not a boundary |
| `Untrusted` | `Untrusted.swift` | is this payload attacker-authored (nonce-fenced envelope) | defense in depth |
| `Admin` | `Admin.swift`, `AdminPage.swift` | the settings page at `/admin`: same identity headers, plus the `admin` scope (`Auth.authorizeAdmin`); POSTs need a same-origin `Origin` and JSON. Not a tool, so no model has a route to it. Writes go through `PolicyFile`, like the `policy` subcommand; audited by shape only | HTTP only |
| `ScreenTools.hiddenApps` | `ScreenTools.swift` | which apps are left out of a screenshot, so it is no way around `messagesRead` or `hiddenNoteFolders`. The macOS Screen Recording grant is the on switch (never requested by `--grant`); over HTTP the `screen` scope comes on top | every transport; a guardrail, not a boundary |
| recipient allowlist | `Auth.Policy.allowedRecipients` | may `messages_send` deliver here | the real boundary for sending |
| `AuditLog` | `AuditLog.swift` | who did what to which record — **never content** | — |

`Auth` and `NoteGuard`/recipient-allowlist live at different places on purpose: `Auth` only runs for HTTP, so any rule that must also hold for stdio is enforced at the shared chokepoint or in the tool handler instead.

### Adding or renaming a tool

Three tables must stay in sync, and two of them fail closed (so forgetting is a security *default*, not a hole — but the tests still fail):

1. Register it in the `MCPServer.init` concatenation of `<Family>Tools.all` arrays.
2. `Auth.toolScopes` — unlisted ⇒ requires `write`. A row-returning tool also goes in `Projection.tools` (so it advertises `fields`) and a new family prefix in `BridgeQueue.lane(forTool:)`. Read-only tools **must** be listed or they are unreachable to read-only nodes. This also drives whether `idempotencyKey` is injected into the schema. A tool with an `action` argument that changes what it does (list vs delete) also needs an `Auth.actionScopes` row per action; `AuthScopeTests` checks it matches the schema's enum. `Auth.authorize` checks `Auth.requiredScopes`, which adds the scope of every call a `bridge_batch` or `bridge_job start` would make (via `BridgeTools.nestedCalls`, read leniently so a malformed entry costs `write` rather than being skipped); a new tool needs nothing extra for that.
3. `Untrusted.toolTrust` — unlisted ⇒ `.untrusted`. `UntrustedTests` asserts the table is exhaustive *and* has no stale entries, so both directions break the build.

Schemas use the `Schema.*` helpers and set `additionalProperties: false`; unknown arguments are actively rejected with the accepted list rather than ignored, because a silently dropped filter looks like success to a model.

**That check only sees top-level keys.** `MCPServer.unknownArguments` compares `args.keys` against the
schema's `properties` and cannot look inside an array or a nested object. A tool that accepts nested
objects must therefore validate them itself, or it silently reinstates exactly the failure the
top-level check exists to prevent. `reminders_bulk_create` is the worked example:
`ReminderTools.validateBulkItem` re-implements the check per `items[]` entry (reporting the index, so
"one of your 50 rows is wrong" is actionable), and `BulkCreateTests` asserts its accepted field set
equals `reminders_create`'s schema properties **exactly** — so adding a field to one and forgetting
the other turns into a red build rather than a field the bulk path rejects as unknown.

### Conventions that are not negotiable

- **stdout is the JSON-RPC stream.** All diagnostics go to stderr via `Log` (prefix `[homeport]`).
- **No shelling out.** Notes is driven by in-process `NSAppleScript`, never `osascript` — shelling out would attribute the Automation grant to `osascript` and fragment the single-identity TCC story. Nothing shells out to a JSON tool either; parsing is `JSONSerialization` throughout.
- **Domain lanes and deadlines.** Both transports enter `MCPServer.dispatch` / `CallDispatcher`: reads get 15 seconds and writes 45 seconds, including queue time. Every tool family has its own serial lane (`BridgeQueue.lane(forTool:)`, by name prefix); Calendar uses `EventKitStore.shared` and Reminders `EventKitStore.reminders`, one `EKEventStore` per lane, and no EventKit object may cross between them. Notes writes, attachments, HTML reads, warm-up and Apple Events use `BridgeQueue.notes`; database-backed reads skip it and acquire it at the AppleScript runner only if a fallback is needed, retaining their original deadline and caller. A second waiting call from the same caller is refused at once. `bridge_ping` bypasses application queues and never probes Notes synchronously. Shared mutable state must be locked. A transport timeout cannot cancel an Apple Event: retain its lane until it returns, suppress late replies (or hand them to the promoted job), and still cache guarded late successes for idempotency replay. Only fixed, content-free deadline/busy messages use `respondTool`'s unavailable outcome, which must never enumerate Notes for error scrubbing. MapKit and CoreLocation call back on the main queue, which both transports now run (`dispatchMain`); stdin is read on its own thread.
- **No version bumps; add a change note.** A pull request never edits `server.json`'s `version`, `Version.current` or `CHANGELOG.md`: it adds `changes/<topic>.md` with `./scripts/change-notes add <topic> --fix|--feature "<what changed for the user>"`, and the release step writes the version and the changelog when the maintainer publishes a release (a feature makes a minor release, fixes a patch). Work PRs target `next`, the default branch; `main` only moves when a release ships (fast-forwarded and tagged `vX.Y.Z`), so build a host from `main`, never from `next`. CI checks this on every pull request (`scripts/change-notes check`); a change users won't notice gets the `no-release-note` label instead. `Version.payload` is not the release version: raise it in the pull request that changes a response shape. `scripts/change-notes` is a copy of a shared tool: don't edit it here.
- **Read-only against Voice Memos.** `CloudRecordings.db` is copied (with `-wal`/`-shm`) to a temp dir and read there; never opened in place.
- Destructive tools require an explicit flag: `confirmDelete` for event, reminder and contact deletion, `confirm` for merges, `confirmReplace` for replacing or adding to a contact's phones/emails/URLs (refused with an error, not previewed, without it). Deleting a whole calendar (`calendar_calendars`) or reminder list (`reminders_lists`) with `action: delete` also needs `confirmDelete: true`, and previews how many events or reminders would go with it otherwise.

## Surviving reboots and macOS updates

`deploy/healthcheck.sh` checks every link in this chain; the reasoning behind each one:

- **The bridge is a LaunchAgent, not a LaunchDaemon, and it has to be.** EventKit, Contacts, Notes and
  Apple Events all require a user session — a daemon in the system domain can never reach them. The
  cost is that `gui/<uid>` only exists once somebody logs in, so on an unattended machine
  **automatic login is load-bearing**: without it a reboot leaves the endpoint dead until a human sits
  down. FileVault has the same effect, since the disk unlock happens before any auto-login.
- **`RunAtLoad` + `KeepAlive`** bring it back at login and after a crash. `build.sh` verifies the agent
  actually returned after the swap instead of assuming it.
- **`tailscaled` is a system LaunchDaemon**, so the tailnet is up before login, and `tailscale serve
  --bg` persists its config in tailscaled's state — the HTTPS endpoint reappears without anyone
  re-running it.
- **`pmset sleep 0`** (set by `deploy/bootstrap-host.sh`, along with `autorestart 1` for power loss):
  a sleeping Mac is an unreachable endpoint, and from a client it looks identical to a crashed daemon.
- **TCC grants survive an OS update** because the DR is keyed on bundle id + certificate, not on a path
  or a code hash. They do *not* survive a certificate change — see the signing section.
- **`bin/` is gitignored**, so the app bundle exists only on the host that built it. A `git clean -xfd`
  deletes the running service's binary. After any fresh clone: `./build.sh release` then
  `./deploy/install-bridge.sh`.

### Bulk tools and the filter gate

`BatchTarget` (`BatchTarget.swift`) is the shared targeting layer for `reminders_bulk_update` and
`reminders_bulk_delete`: `ids` XOR `filter`, resolved to concrete reminders **before** any mutation so
a preview is never assembled from half-changed state and a bad id surfaces while the batch is still
reversible. Reuse it for any bulk tool added later rather than re-deriving the rules.

The gate worth understanding: a `filter` requires `expectedCount`, and that number cannot be known
without first calling without it and reading the preview. That makes previewing **structural** rather
than a convention a caller can skip, and it doubles as a race check — an iCloud sync from another
device between preview and call changes the count, and the mismatch aborts. `confirmDelete` sits on
top of that for the irreversible tool; the two gates are independent and both must be cleared.

Filters speak the `reminders_query` vocabulary exactly (`BatchTargetTests` asserts the field set is a
subset of that schema), so reading and acting share one mental model.

## Runtime files (not in the repo)

| Path | What |
|---|---|
| `~/Library/Application Support/homeport/policy.json` | allowed users, enrolled nodes + scopes, `hiddenNoteFolders` (a list, or `{folders, local}`; `readBlockedNoteFolders` is read as an alias), `allowedRecipients`, `messagesRead` (`mode` heartbeat/full/off + `fullReadHandles` + `local`; text and pictures alike), `filesRoots`. Policy, not credentials. Missing/malformed ⇒ reject everything; no `messagesRead` ⇒ heartbeat; an unknown `messagesRead.mode` ⇒ off; no `filesRoots` ⇒ file tools off. The `local` flags are parsed and reported, never acted on: reserved for a future local model. Re-read within two seconds of a change (`Auth.policyRecheck`). |
| `~/Library/Application Support/homeport/jobs/` | finished `bridge_job` results, one JSON file each, kept an hour (HTTP service only) |
| login keychain, service `dev.homeport.bridge.local-model` | the local model's bearer token (`Keychain`). The only secret Homeport stores; never in policy.json, and nothing reads it yet |
| `~/Library/Logs/homeport-audit.log` | one JSON object per line, rotated at 5 MB × 5 |
| `~/Library/Logs/homeport.{out,err}.log` | daemon output |
| `/Library/Keychains/System.keychain` | the code-signing identity, installed by `deploy/install-signing-identity.sh`. It lives in the **system** keychain on purpose: an SSH session's default keychain is the system one, it cannot unlock `login.keychain`, and a user search list set with `security list-keychains` is ignored — so an identity in a user keychain is invisible to `codesign` over SSH and it silently ad-hoc signs instead. |

`ContactsStore.allContacts()` is the one way to enumerate the address book: cached until Contacts posts a change from elsewhere or 60 s pass. This server's own create/update/delete calls `recordLocalWrite` to patch the cache (and ignores the echo notification for two seconds); a merge still invalidates. Use it rather than a fresh `CNContactFetchRequest`. `MessageTools.contactNames` resolves handles to names from the same cache and never prompts for Contacts.

`PolicyFile` is the only code that writes policy.json (the `policy` subcommand and `/admin` both use it); it keeps keys it does not know, writes atomically at 0600, and `Auth.parsePolicy` stays the only reader. `localModel` (`endpoint`, `headerName`, `headerValue`) and the two `local` flags are saved and reported, never acted on.

`FilesPolicy` is the boundary for `files_*` and `voicememos_export`: resolve every path through `FilesPolicy.resolve` (tilde, `..`, symlinks, non-existent destinations via their nearest existing ancestor) and never touch the filesystem from a path a caller supplied directly. `resolve` and `FilesPolicy.mayShow` (for Spotlight hits) also keep Messages' and Notes' own folders closed (`withheldApp`) unless `messagesRead` is `full` and no Notes folder is hidden, respectively. A picture also has to pass `FilesTools.isWithheldPicture`: a root that reaches into `~/Library` is no way around `messagesRead` or `hiddenNoteFolders`. Picture files are decoded only by `Pictures.result`, which drops their metadata.

Environment: `HOMEPORT_HTTP_SOCKET` (+ `HOMEPORT_PEER_UIDS`), `HOMEPORT_HTTP_PORT` (only with `HOMEPORT_ALLOW_INSECURE_TCP=1`), `HOMEPORT_RAW` (suppress the untrusted envelope for scripted callers), `HOMEPORT_NO_DISCLAIM`, `HOMEPORT_PRETTY_JSON=1` (indented results; compact is the default), `HOMEPORT_STRUCTURED_CONTENT=1` (also return `structuredContent`; off because it doubles payloads and the fence only guards the text block, so an untrusted result is wrapped as `{untrusted, data}`).

## Host-specific paths

The repo root is not fixed — derive paths from it rather than copying them out of the docs. `deploy/install-bridge.sh`
generates the LaunchAgent from the current checkout.

## Getting a GUI-only thing done over SSH

TCC prompts need an Aqua session, and `open` from SSH fails with `error -600` — LaunchServices cannot cross into it. A launchd
agent bootstrapped into the `gui/<uid>` domain *does* run inside that session, so `--grant` can be driven remotely by writing a
one-shot agent, `launchctl bootstrap gui/$(id -u)` it, reading `~/Library/Logs/homeport-grant.log`, and booting it out.
Full Disk Access is the exception: there is no API for granting it, only `tccutil reset`, so it is added by hand once.

## Pre-publication sweep

Anything that could carry details of a real deployment must clear **three**
sweeps, not one. The third is the one that gets missed, which is why it is
written down.

`scripts/privacy-sweep.sh` automates all three, and runs in CI on every push
and pull request (the `privacy sweep` job in `.github/workflows/ci.yml`). Install it locally as a
pre-push hook, because CI runs *after* the push — on a public repo that is
already too late:

```bash
ln -s ../../scripts/privacy-sweep.sh .git/hooks/pre-push
```

The vocabulary list is private by nature, so it is never committed: the
script reads `~/.config/homeport/sweep-denylist.txt` locally and the
`SWEEP_DENYLIST` Actions secret in CI (one term per line, whole-word,
case-insensitive), and prints findings as `file:line` only. The script is a
floor, not the whole check: a denylist only knows words someone thought to
add, so still *read* anything ported in, as below.

### 1. Identifiers

```bash
grep -rIaniE "yourname|yourhost|yourtailnet|/Users/[a-z]+|@[a-z]+\.(com|net)|100\.[0-9]+\.[0-9]+\.[0-9]+" --exclude-dir=.git .
```

Hostnames, tailnet domains, usernames, absolute home paths, real addresses,
tailnet IPs, bundle identifiers containing an org name.

### 2. Git metadata

Content is not the only thing a commit carries.

```bash
git log --format='%an <%ae> | %cn <%ce>' --all | sort -u
git for-each-ref --format='%(refname:short) %(taggername) %(taggeremail)' refs/tags
```

With no `user.email` configured, git fabricates one from the hostname — which on
a Mac can embed the **machine UUID and the ISP's domain**. That is a stable
device identifier, in every commit and every tag, invisible in any file. Set
`user.email` to a GitHub noreply address before the first commit.

Note that rewriting history does **not** remove the old objects from GitHub:
force-pushing moves the refs, but the commits stay fetchable by SHA until
GitHub garbage-collects. If a bad commit was ever pushed, deleting and
recreating the repository is the only reliable fix.

### 3. Vocabulary — the one that gets missed

Grepping for identifiers finds nothing wrong with a word list. But **vocabulary
is disclosive**: a keyword list reveals what its author records, works on,
believes and worries about. A lexicon detailed enough to characterise its
operator's employer, routine and private life would pass any identifier sweep,
because not one of those words is an identifier.

Before publishing, read every **word list, prompt, example value, default
folder name, test fixture and code comment** and ask: *what does this tell a
stranger about the person who wrote it?*

```bash
# Adapt per domain -- the point is to grep for MEANING, not identifiers.
grep -rIaniE "<religious terms>|<employer tools>|<health or relationship terms>" --exclude-dir=.git .
```

Specific things to check, because they are easy to overlook:

- **Classifier lexicons and any keyword list** — the highest-risk artefact.
- **Prompt templates** — an extraction prompt that asks for domain-specific
  fields discloses the domain as surely as the word list does.
- **Tool descriptions and schema `enumValues`** — these are user-facing, and
  are easy to miss when the code behind them is cleaned.
- **Default folder names**, example config, and the `e.g.` in a schema string.
- **Time-window rules** — a recurring weekday-and-clock rule discloses a routine.
- **Code comments**, including ones explaining what was removed.

Configuration and fixtures must remain neutral; never embed operator-specific defaults.

Notes reads support account-scoped database snapshots and known schema variants. Unsupported
bodies fall back to the app. Title-only searches use stored snippets; attachment-bearing body
searches decode surrounding text. Full reads ask Notes for embedded content. Deep links appear
when a synchronized note identifier is available, sometimes after a later database flush.
