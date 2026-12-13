---
name: notes
description: Save, find and read the user's Rex Notes, the shared quick-capture list shown in the Notes pane. Use to keep a snippet, command or finding for the user, or to look one up.
---

# Notes in Rex

Notes are short texts whose first line is the title; the Notes pane lists them
newest first. Every Rex host sees the same list when a Tasks master is set up.
Results are JSON. Target your own verified block (`$REX_BLOCK`).

```sh
notes() { rex do -b "$REX_BLOCK" "notes_$1" --json "${@:2}"; }
notes add title="Deploy steps" text="1. build
2. ship"
notes list query="deploy ship" limit=10   # every word must match
notes read id=<id from list>
```

- Save only what the user asked to keep, or a result they will want later;
  say that you saved it and under which title.
- Notes are plain text the user can edit in the pane. Don't delete or rewrite
  their notes from an agent.
