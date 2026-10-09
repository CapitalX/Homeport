#!/bin/bash
# Install (or re-install) the bridge LaunchAgent on THIS Mac.
#
# Generates the LaunchAgent from the current checkout, so the service can be
# reproduced on any host. This script is the other half of build.sh: build.sh produces the signed .app, this points launchd at
# it with the right environment.
#
# Usage:
#   ./deploy/install-bridge.sh                       # model runs on this Mac
#   LLM_URL=http://other-host:1234/v1/chat/completions ./deploy/install-bridge.sh
#   SERVE=1 ./deploy/install-bridge.sh               # also expose it on the tailnet via `tailscale serve`
#
# The bridge listens on a Unix socket only this user can open, and serves only
# connections from root (tailscaled), so no other local process can forge the
# identity headers `tailscale serve` adds. Exposing it is opt-in: with SERVE=1
# this script points serve's https:443 at the socket, but never replaces a 443
# handler that already points somewhere else (it prints the commands instead).
# Loopback TCP is only for a host whose Tailscale can't proxy to a socket:
#   INSECURE_TCP=1 HTTP_PORT=8765 ./deploy/install-bridge.sh
#
# Safe to re-run; it replaces the agent in place.
set -euo pipefail

LABEL="dev.homeport.bridge"
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
EXEC="$REPO/bin/Homeport.app/Contents/MacOS/Homeport"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
PORT="${HTTP_PORT:-8765}"
SOCK_DIR="$HOME/.homeport"
SOCK="$SOCK_DIR/bridge.sock"

[[ -x "$EXEC" ]] || { echo "No built app at $EXEC — run ./build.sh first." >&2; exit 1; }

# LLM_URL is written only when set. Unset means "the model is on this Mac",
# which is LocalLLM.swift's default.
# Find the model server rather than assuming loopback.
#
# LocalLLM defaults to localhost:1234, but some setups bind the model server to
# the TAILNET address only -- where that default is refused and every
# summarize/route call fails with a connection error. Probe for it and write
# whatever actually answers into the agent's environment.
if [[ -z "${LLM_URL:-}" ]]; then
    for host in 127.0.0.1 "$(/opt/homebrew/bin/tailscale ip -4 2>/dev/null | head -1)"; do
        [[ -n "$host" ]] || continue
        if curl -s -m 3 "http://$host:1234/v1/models" >/dev/null 2>&1; then
            LLM_URL="http://$host:1234/v1/chat/completions"
            echo "==> Found the local model at $host:1234"
            break
        fi
    done
fi
LLM_ENTRY=""
if [[ -n "${LLM_URL:-}" ]]; then
    LLM_ENTRY="        <key>HOMEPORT_LLM_URL</key><string>${LLM_URL}</string>"
else
    echo "!! No local model found on :1234 — summarization and auto-routing will fail." >&2
fi

# Live inbox routing. Off unless asked for: a background process that moves a
# person's reminders without being told to is not a default.
ROUTE_ENTRY=""
if [[ -n "${AUTO_ROUTE:-}" ]]; then
    ROUTE_ENTRY="        <key>HOMEPORT_AUTO_ROUTE</key><string>1</string>"
    echo "==> Auto-routing ENABLED (watching Inbox)"
fi

if [[ -n "${INSECURE_TCP:-}" ]]; then
    LISTEN_ENTRY="        <key>HOMEPORT_HTTP_PORT</key><string>${PORT}</string>
        <key>HOMEPORT_ALLOW_INSECURE_TCP</key><string>1</string>"
    TARGET="http://127.0.0.1:$PORT"
    echo "!! INSECURE_TCP: any local user on this Mac can forge a tailnet device's identity on 127.0.0.1:$PORT" >&2
else
    # The bridge checks these too and refuses to start otherwise; made right here
    # so a first install just works.
    mkdir -p "$SOCK_DIR"; chmod 700 "$SOCK_DIR"
    LISTEN_ENTRY="        <key>HOMEPORT_HTTP_SOCKET</key><string>${SOCK}</string>"
    TARGET="unix:$SOCK"
fi

mkdir -p "$(dirname "$PLIST")"
cat > "$PLIST" <<PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>${LABEL}</string>

    <!-- Executed from inside the .app bundle so TCC resolves the grants by
         CFBundleIdentifier. launchd agents cannot READ files under TCC-protected
         folders such as ~/Desktop, but they can EXECUTE one there. -->
    <key>ProgramArguments</key>
    <array>
        <string>${EXEC}</string>
    </array>

    <!-- The socket (or port) variable is what selects the HTTP transport over
         stdio. It survives the disclaim re-exec because Disclaim propagates the
         environment explicitly. -->
    <key>EnvironmentVariables</key>
    <dict>
${LISTEN_ENTRY}
${LLM_ENTRY}
${ROUTE_ENTRY}
    </dict>

    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
    <!-- Adaptive, not Background. ProcessType Background subjects the job to
         CPU and I/O throttling, which is the wrong trade for a service whose
         slowest operation is driving another app over Apple Events. -->
    <key>ProcessType</key><string>Adaptive</string>
    <!-- 077: logs, the audit log and anything else the bridge writes are
         readable by this user only (63 = octal 077). -->
    <key>Umask</key><integer>63</integer>
    <key>StandardOutPath</key><string>${HOME}/Library/Logs/homeport.out.log</string>
    <key>StandardErrorPath</key><string>${HOME}/Library/Logs/homeport.err.log</string>
</dict>
</plist>
PLIST_EOF

plutil -lint "$PLIST" >/dev/null || { echo "generated plist is malformed" >&2; exit 1; }

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST"

# Nobody else may change what launchd runs, or read what the bridge logs.
chmod 600 "$PLIST"
for f in homeport.out.log homeport.err.log homeport-audit.log homeport-grant.log; do
    [[ -f "$HOME/Library/Logs/$f" ]] && chmod 600 "$HOME/Library/Logs/$f"
done

echo "Installed $LABEL"
echo "  exec: $EXEC"
echo "  listen: $TARGET"
echo "  llm:  ${LLM_URL:-NONE FOUND}"
echo "  auto: $([[ -n "${AUTO_ROUTE:-}" ]] && echo enabled || echo disabled)"
echo
TS=""
for c in "${TAILSCALE:-}" /opt/homebrew/bin/tailscale /usr/local/bin/tailscale "$(command -v tailscale 2>/dev/null || true)"; do
    [[ -n "$c" && -x "$c" ]] && { TS="$c"; break; }
done
# What serve's https:443 points at today, one target per line ("" when nothing).
serve_443() {
    "$TS" serve status --json 2>/dev/null | python3 -c '
import json, sys
try: doc = json.load(sys.stdin) or {}
except Exception: sys.exit(0)
for host, web in (doc.get("Web") or {}).items():
    if host.endswith(":443"):
        for h in (web.get("Handlers") or {}).values():
            print(h.get("Proxy") or h.get("Path") or h.get("Text") or "?")'
}
if [[ -z "${SERVE:-}" ]]; then
    echo "Not exposed on the tailnet (opt-in). To expose it:"
    echo "  SERVE=1 ./deploy/install-bridge.sh     # or: tailscale serve --bg --https=443 $TARGET"
elif [[ -z "$TS" ]]; then
    echo "!! SERVE=1 but no tailscale CLI found (set TAILSCALE=/path/to/tailscale)." >&2
else
    CURRENT="$(serve_443)"
    if [[ -n "$CURRENT" && "$CURRENT" != "$TARGET" ]]; then
        echo "!! tailscale serve's https:443 already points at:" >&2
        printf '%s\n' "$CURRENT" | sed 's/^/     /' >&2
        echo "   Not replacing it. If that is an older Homeport, re-point it yourself:" >&2
        echo "     $TS serve --https=443 off && $TS serve --bg --https=443 $TARGET" >&2
    elif [[ "$CURRENT" == "$TARGET" ]]; then
        echo "==> tailscale serve already proxies https:443 to $TARGET"
    elif "$TS" serve --bg --https=443 "$TARGET" >/dev/null 2>&1; then
        echo "==> tailscale serve now proxies https:443 to $TARGET"
    else
        echo "!! tailscale serve failed. Run: $TS serve --bg --https=443 $TARGET" >&2
    fi
fi
