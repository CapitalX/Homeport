---
kind: feature
---
Authorize shortcut runs per caller with node-bound tokens and a separate shortcuts.json allowlist; show runnable shortcuts and provide a caller setup helper. Missing, unreadable or invalid allowlists refuse every HTTP and stdio run with setup guidance. Legacy policy.json allowedShortcuts never authorizes execution and produces a names-only migration hint when the new file is unavailable.
