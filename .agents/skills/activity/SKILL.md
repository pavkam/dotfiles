---
name: activity
description: Inspect processes and listening ports on the machine a Rex pane is on, local or over ssh, and signal your own processes with explicit confirmation. Use to find what a pane is running, which process holds a port, or to stop a runaway job.
---

# Activity in Rex

Rex's Activity actions read the machine your pane is on, including inside a
plain ssh session. Results are JSON. Target your own verified block
(`$REX_BLOCK`); Rex otherwise acts on the focused pane.

```sh
activity() { rex do -b "$REX_BLOCK" "activity_$1" --json "${@:2}"; }
activity processes                 # the pane's process tree (local panes)
activity processes scope=all limit=20   # busiest processes on that machine
activity ports port=3000           # who listens on 3000
activity signal pid=4242 signal=TERM confirm=true
```

- Each process has pid, ppid, state, cpu, rss_kib, elapsed and command; a
  pane tree adds depth. A remote pane lists the busiest processes on its
  machine instead of a tree and says so in `note`.
- Listener owners can be missing without privileges to see them.
- Signals need `confirm=true` and reach only your own processes. Prefer TERM,
  then KILL; confirm with the user before stopping anything they started.
