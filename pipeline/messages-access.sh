#!/usr/bin/env bash
#
# The switch for how much of Messages a model may read. Edits `messagesRead`
# in policy.json; the bridge notices the file change within two seconds, so
# nothing needs a restart.
#
#   ./messages-access.sh                      show the current mode and the enrolled handles
#   ./messages-access.sh mode full            message text is returned, and pictures can be opened
#   ./messages-access.sh mode heartbeat       the default: a model learns THAT someone wrote, when, from which
#                                             number or address (and which contact, when Contacts
#                                             knows it), and whether there was an attachment --
#                                             never what was said or shown
#   ./messages-access.sh mode off             messages_query, messages_chats and messages_picture refuse
#   ./messages-access.sh allow <handle>       in heartbeat mode, this one person's messages come
#                                             back in full (phone in E.164 form, or an email)
#   ./messages-access.sh revoke <handle>      back to heartbeat for that person
#
# Handles, not names, on purpose: a contact's number can be edited by a tool,
# a literal handle in this file cannot. Sending is a separate list
# (`allowedRecipients`) and is not touched here.
set -euo pipefail

POLICY="$HOME/Library/Application Support/homeport/policy.json"
mkdir -p "$(dirname "$POLICY")"
[[ -f "$POLICY" ]] || echo '{"allowedUsers":[],"nodes":{}}' > "$POLICY"

python3 - "$POLICY" "$@" <<'PY'
import json, pathlib, re, sys

path = pathlib.Path(sys.argv[1])
args = sys.argv[2:]
doc = json.loads(path.read_text())
section = doc.setdefault("messagesRead", {"mode": "heartbeat", "fullReadHandles": []})
section.setdefault("mode", "heartbeat")
section.setdefault("fullReadHandles", [])

def normalize(handle):
    handle = handle.strip().lower()
    if "@" in handle:
        return handle
    kept = "".join(ch for ch in handle if ch.isdigit() or ch == "+")
    return kept or handle

def show():
    mode = section["mode"]
    meaning = {
        "full": "message text is returned, and pictures can be opened",
        "heartbeat": "who wrote and when; text and pictures withheld except for enrolled handles",
        "off": "messages_query, messages_chats and messages_picture refuse",
    }.get(mode, "UNKNOWN MODE: the bridge treats this as off")
    print(f"mode: {mode}  ({meaning})")
    handles = section["fullReadHandles"]
    if handles:
        print("full read for:")
        for h in handles:
            print(f"  {h}")
    else:
        print("full read for: nobody" + ("" if mode != "heartbeat" else "  (allow <handle> to enroll one)"))

def save():
    path.write_text(json.dumps(doc, indent=2) + "\n")

if not args:
    show()
    sys.exit(0)

verb = args[0]
if verb == "mode":
    if len(args) != 2 or args[1] not in ("full", "heartbeat", "off"):
        sys.exit("usage: messages-access.sh mode full|heartbeat|off")
    section["mode"] = args[1]
    save()
    print(f"mode set to {args[1]}.")
    show()
elif verb in ("allow", "revoke"):
    if len(args) != 2:
        sys.exit(f"usage: messages-access.sh {verb} <handle>")
    handle = normalize(args[1])
    if not ("@" in handle or re.fullmatch(r"\+?\d{3,15}", handle)):
        sys.exit(f"'{args[1]}' does not look like a phone number or an email address")
    current = [normalize(h) for h in section["fullReadHandles"]]
    if verb == "allow":
        if handle not in current:
            current.append(handle)
        section["fullReadHandles"] = current
        save()
        print(f"{handle} enrolled for full read" + ("" if section["mode"] == "heartbeat" else
              f" (mode is {section['mode']}; this matters once mode is heartbeat)") + ".")
    else:
        if handle not in current:
            sys.exit(f"{handle} is not enrolled")
        section["fullReadHandles"] = [h for h in current if h != handle]
        save()
        print(f"{handle} revoked; back to heartbeat for that handle.")
    show()
else:
    sys.exit("usage: messages-access.sh [mode full|heartbeat|off | allow <handle> | revoke <handle>]")
PY
