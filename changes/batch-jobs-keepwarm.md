---
kind: feature
---
bridge_batch runs up to 25 tool calls in one request and bridge_job runs a tool in the background with status, result, list and cancel; bridge_ping answers while the bridge is busy and reports the call in flight; Notes, EventKit and Contacts are kept warm at start and every ten minutes; a call stuck past 20 minutes restarts the bridge; contacts reads are cached between changes.
