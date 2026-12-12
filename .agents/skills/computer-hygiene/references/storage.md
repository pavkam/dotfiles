# Storage triage and verification

## Measure the affected filesystem

Check the failing path or its nearest existing parent, the home volume and the temporary directory. They can differ. Record the available KiB from `df -k` before and after each round. Check inodes, quotas and container limits if writes still fail with space available.

```sh
df -k "$HOME" "${TMPDIR:-/tmp}"
du -x -k -d 1 "$HOME" 2>/dev/null | sort -rn | head -25
```

This first pass includes hidden entries and stays on one filesystem. Scan independent locations concurrently if useful. On a busy build host, avoid several simultaneous walks of the same tree. Investigate permission failures for relevant paths. Keep original units or convert KiB to decimal GB with `KiB * 1024 / 1e9`.

## Check actual use just before removal

- Inspect the exact path and its ancestors. Identify symlinks, mounts and hard links. Check regular files modified in the last two hours with `find "$candidate" -type f -mmin -120 -print -quit`. Recent activity needs confirmation before deletion. A failed check is inconclusive.
- Inspect running builds, package installs, dev servers, editors, tests and background agents. Use `pgrep -fl 'dotnet|MSBuild|npm|gradle|xcodebuild|maestro|playwright'` as a starting point, then `lsof -a -d cwd -p "$pid"` and check open files. Avoid exposing command arguments or environment secrets. A running tool may load files later.
- In Rex, inspect sessions, tabs and blocks. Coordinate overlapping work with the owners. Preserve active checkouts, shared caches and temporary worktrees even when names look disposable.

## Choose a proportionate action

1. **Urgent, authorized cleanup.** Reclaim inactive, reproducible caches first. Confirm the affected tool can fetch or rebuild them. Skip recent, busy, offline-only or ambiguous material. Log the exact targets and results.
2. **Larger savings.** Quantify builds, installed runtimes, extensions, old versions, logs, images and simulator data separately. Give the user a choice before removing them. Recheck ownership and use after any wait. Prefer the owning tool's cleanup command.
3. **Sensitive or privileged changes.** Get specific authorization for personal history, app state, databases, snapshots, system changes or elevated operations. If privileges are missing, explain the blocker and provide the narrow command only when verified.

Never delete source, repositories, worktrees, uncommitted changes, live files or active toolchains. Keep model files and search indexes unless requested. Avoid blanket cache wipes, recursive permission changes over mixed trees and emptying unrelated Trash.

## Updater backups and staging

Self-updating tools leave pre-update captures, database backups, superseded package activations and temporary runtimes, often in hidden folders beside the install. Read the tool's latest update status first. Artifacts from older, finished runs are removable. Keep anything the updater reports as pending, retained for reconciliation or needed for rollback, and let its own cleanup or repair command clear them. Remove links and references that point at pruned backups.

## Build removal lists safely

Build removal lists from machine-readable output (`find -print`, `ls --color=never`, JSON). Colour escapes or column formatting in a path make removals fail, or hit the wrong target. Log each target with its size and exit status.

## Verify

Repeat `df -k` on the same path. Report the actual change and remaining free space, what was removed, what stayed and why. Do not add a directory to its own children. Snapshots, clones, shared blocks, open deleted files, concurrent writes and asynchronous cleanup can all change the result. If space is still falling, identify the writer before repeating a cleanup.
