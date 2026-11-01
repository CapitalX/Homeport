---
kind: feature
---
hiddenNoteFolders in policy.json hides Notes folders from a model entirely: they are left out of listings and searches, and every read or write into them answers not found, with no error text naming them. It replaces readBlockedNoteFolders (write-only folders), which is still read and now means hidden. Messages default to heartbeat mode (who wrote and when, never what) until messagesRead says otherwise. Both policies accept a reserved local flag for a future local model; it has no effect yet.
