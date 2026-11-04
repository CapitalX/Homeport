#!/usr/bin/env bash
# Run on the bridge host as the owner. stdout contains only the new token, once.
set -euo pipefail
if [[ $# -lt 1 || $# -gt 2 || -z "$1" ]]; then
    echo "usage: $0 <caller> [node] (use stdio for a local caller)" >&2
    exit 64
fi
exec python3 - "$1" "${2:-}" <<'PY'
import hashlib
import json
import os
from pathlib import Path
import secrets
import stat
import sys
import tempfile

os.umask(0o077)
path = Path(os.environ.get("HOMEPORT_SHORTCUTS_FILE", str(Path.home() / "Library/Application Support/homeport/shortcuts.json"))).expanduser()
caller, node = sys.argv[1:]
try:
    # Refuse symlinks, including dangling ones, rather than replacing the wrong file.
    if path.is_symlink():
        raise ValueError()
    if path.exists():
        if not stat.S_ISREG(path.stat().st_mode):
            raise ValueError()
        doc = json.loads(path.read_text())
    else:
        doc = {"version": 1, "callers": {}, "shortcuts": []}
    if (set(doc) != {"version", "callers", "shortcuts"}
            or type(doc["version"]) is not int or doc["version"] != 1
            or not isinstance(doc["callers"], dict) or not isinstance(doc["shortcuts"], list)):
        raise ValueError()
    for key, entry in doc["callers"].items():
        if (not key.strip() or not isinstance(entry, dict) or set(entry) != {"node", "tokenSha256"}
                or not isinstance(entry["node"], str) or not entry["node"].strip()
                or entry["node"] != entry["node"].strip()
                or not isinstance(entry["tokenSha256"], str) or len(entry["tokenSha256"]) != 64
                or any(c not in "0123456789abcdefABCDEF" for c in entry["tokenSha256"])):
            raise ValueError()
    names = set()
    for entry in doc["shortcuts"]:
        if (not isinstance(entry, dict) or set(entry) != {"name", "callers"}
                or not isinstance(entry["name"], str) or not entry["name"].strip()
                or entry["name"] != entry["name"].strip() or entry["name"] in names
                or not isinstance(entry["callers"], list)
                or any(not isinstance(c, str) or c not in doc["callers"] for c in entry["callers"])):
            raise ValueError()
        names.add(entry["name"])
    node = node or doc["callers"].get(caller, {}).get("node", "")
    if not caller.strip() or not node.strip() or node != node.strip():
        sys.exit("Supply the enrolled node name when adding a caller (or stdio for local use).")
    token = secrets.token_hex(32)
    doc["callers"][caller] = {"node": node, "tokenSha256": hashlib.sha256(token.encode()).hexdigest()}
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    scratch = None
    try:
        fd, scratch = tempfile.mkstemp(prefix=".shortcuts-", dir=path.parent)
        with os.fdopen(fd, "w") as stream:
            json.dump(doc, stream, indent=2)
            stream.write("\n")
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(scratch, path)
    finally:
        if scratch and os.path.exists(scratch):
            os.unlink(scratch)
except (OSError, ValueError, TypeError, KeyError):
    sys.exit("Caller setup refused: shortcuts.json is unreadable or invalid; no token was printed.")
print("Caller hash saved at mode 600. Paste the token into that caller's MCP config; keep it private.", file=sys.stderr)
print(token)
PY
