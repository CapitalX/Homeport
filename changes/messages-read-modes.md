---
kind: feature
---
messagesRead in policy.json sets how much of Messages a model may read: full, heartbeat (who wrote and when, never what, with a per-person full-read list) or off, switched with pipeline/messages-access.sh and picked up without a restart; messages_chats lists conversations with unread counts and who spoke last; messages_query gains text search, since, chatId, attachment paths and contact names.
