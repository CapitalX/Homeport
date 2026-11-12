# Changelog

## 1.15.0 (2026-11-12)

### Features

- Reminders: read and change list groups, sections, tags and subtasks, see when each reminder was created and last changed, and filter by tag, section or last change.
- Bring back arrival and departure alarms on reminders, with saved-place lookup and explicit handling of ambiguous places.
- Bring back Shortcuts tools with allowlisted execution and a separate device permission to run shortcuts.
- Authorize shortcut runs per caller with node-bound tokens and a separate shortcuts.json allowlist; show runnable shortcuts and provide a caller setup helper. Missing, unreadable or invalid allowlists refuse every HTTP and stdio run with setup guidance. Legacy policy.json allowedShortcuts never authorizes execution and produces a names-only migration hint when the new file is unavailable.

### Fixes

- Dependabot's weekly schedule is set in UTC, so the repo no longer names a home time zone.
- Pull requests now target the next branch and one CI ok check sums up every CI job; the README installs from main, the released code.

## 1.14.1 (2026-11-03)

### Fixes

- Release PRs from Securio's current GitHub app pass the change-note check again, so automatic releases go through.

## 1.14.0 (2026-11-02)

### Features

- Homeport.app now has its own icon (a white home on the dark XTech slate tile), so it is easy to find in Privacy & Security.
- A read that outlives its deadline keeps running as a background job and the reply names it; bridge_job reports progress, can wait for completion (waitSeconds), can cancel a running bulk tool or batch at its next item, and keeps finished results across a service restart; stdio callers with a progressToken get progress notifications; a caller may wait for the Notes lane once instead of being told BUSY.
- bridge_batch runs up to 25 tool calls in one request and bridge_job runs a tool in the background with status, result, list and cancel; bridge_ping answers while the bridge is busy and reports the call in flight; Notes, EventKit and Contacts are kept warm at start and every ten minutes; a call stuck past 20 minutes restarts the bridge; contacts reads are cached between changes.
- Homeport is now just the MCP for your Apple data: the AI summarizer, voice memo watcher and transcription, reminder routing and scheduling, Circle Back, Shortcuts, Notes organizer and location alarms are removed.
- hiddenNoteFolders in policy.json hides Notes folders from a model entirely: they are left out of listings and searches, and every read or write into them answers not found, with no error text naming them. It replaces readBlockedNoteFolders (write-only folders), which is still read and now means hidden. Messages default to heartbeat mode (who wrote and when, never what) until messagesRead says otherwise. Both policies accept a reserved local flag for a future local model; it has no effect yet.
- Every tool family runs on its own lane (Calendar, Reminders, Contacts, Messages, Voice Memos, Maps, Files, Notes), so a slow call in one no longer delays the others; reminder due-date filters run inside EventKit, contact edits patch the cache instead of re-reading the address book, results are compact JSON, and every list tool takes `fields`.
- Add reply follow-ups, configurable model settings, reminder date extraction, and richer Notes organization and compatibility. Keep private content out of diagnostics, check live folder ancestry before moving Notes, and refuse database snapshots when folder visibility cannot be established.
- New tool families: maps_search, maps_geocode and maps_directions through MapKit; files_list, files_search, files_recent and files_read inside directories named in policy.json (filesRoots).
- messagesRead in policy.json sets how much of Messages a model may read: full, heartbeat (who wrote and when, never what, with a per-person full-read list) or off, switched with pipeline/messages-access.sh and picked up without a restart; messages_chats lists conversations with unread counts and who spoke last; messages_query gains text search, since, chatId, attachment paths and contact names.
- calendar_freebusy (busy blocks, free gaps, conflict check), contacts_me, contacts_vcard, contact group create/rename/membership/delete, postal address writes, notes_update (move, rename, replace), notes_attachments, Notes folder create/rename, voicememos_export; Notes title search is case-insensitive; tools/list carries MCP annotations and bridge_ping reports limits and the server time zone.
- Notes reads use a cached read-only database snapshot; writes target resolved ids, with safe note moves and folder creation or renaming.
- A settings page at /admin, for devices enrolled with the new admin scope, to hide Notes folders, set the Messages read mode and the people read in full (contacts grouped, searchable by name or number), and record a local model endpoint, header and keychain-held token; the same edits are available as the Homeport policy subcommand.
- Voice Memos without a transcript can now get one, made on the Mac and offline, with the new voicememos_transcribe tool.

### Fixes

- Contacts lookups stay fast after a quiet minute; the address book is re-read only when it changes.
- bridge_job returns a finished job immediately instead of up to 0.2 s later.
- The Messages chat list loads several times faster.
- Messages searches answer several times faster; the total is counted without the extra table joins.
- When Notes.app stops answering, Notes tools say so at once instead of waiting 15 seconds.
- Notes calls no longer hold up other tools. Reads time out after 15 seconds and writes after 45 seconds; health checks return immediately and report Notes activity.
- Notes reads use the fast database path again on macOS 27
- Notes searches and reads stay fast even while Notes.app is busy or stuck.
- bridge_ping now reports how long the bridge has really been running.
- The handshake answers with a protocol version the server supports instead of echoing whatever the client sent.
- The app and its signing identity are named Homeport everywhere, including the macOS permission prompts.

## 1.13.2 (2026-10-14)

### Fixes

- change-notes b20d936a: same tool, minus a private PR reference in a comment (privacy sweep)

## 1.13.1 (2026-10-10)

### Fixes

- Each release now lists what changed for users in CHANGELOG.md.

