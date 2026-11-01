---
kind: feature
---
A read that outlives its deadline keeps running as a background job and the reply names it; bridge_job reports progress, can wait for completion (waitSeconds), can cancel a running bulk tool or batch at its next item, and keeps finished results across a service restart; stdio callers with a progressToken get progress notifications; a caller may wait for the Notes lane once instead of being told BUSY.
