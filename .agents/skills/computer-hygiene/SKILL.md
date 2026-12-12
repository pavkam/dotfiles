---
name: computer-hygiene
description: Audit and maintain computers. Use for low disk space, ENOSPC, storage reviews, large SQLite app databases, old dotfiles and app leftovers, broken command links, caches, unused development tools, build output, Docker storage and simulators. Includes macOS and Linux workflows.
---

# Computer hygiene

Identify the machine, platform, affected volume and requested outcome. An inventory request stays read-only. For cleanup, use existing authorization and distinguish disposable files from installed software and personal data.

## Which references to load

Read only the rows that apply. Combine a platform guide with a topic guide when needed. Paths are relative to this skill.

| When | Load | Why |
| --- | --- | --- |
| Disk pressure, failed writes or any storage cleanup | [Storage](references/storage.md) | Establish the baseline, check active use, choose a cleanup tier and verify actual gains. |
| OpenCode, Cursor or another app has a large SQLite database | [SQLite storage](references/sqlite.md) | Measure unused pages before estimating savings. Preserve sessions, messages and editor state. |
| Mac disk pressure, developer caches or unexplained disk usage | [macOS storage](references/macos/storage.md) | Identify the APFS volume, caches, snapshots and deferred deletions. |
| Mac maintenance, old apps, hidden files, `.local` or broken commands | [macOS inventory](references/macos/inventory.md) | Run the read-only scanner, interpret reports and distinguish stale files from managed settings. |
| Xcode, iOS simulators or a large CoreSimulator folder | [Apple development](references/macos/apple-development.md) | Separate rebuildable outputs from device data and coordinate simulator use. |
| Linux disk pressure, caches or log growth | [Linux storage](references/linux/storage.md) | Check inodes, mounts, XDG caches, journals and distro package caches. |
| Linux maintenance, leftover units, broken links, orphaned runtimes or general garbage | [Linux inventory](references/linux/inventory.md) | Run the read-only scanner and check ownership of systemd units, versions, packages, temp files and update staging. |
| Old SDKs, language packages, worktrees, test output or agent tools | [Development tools](references/development.md) | Find selected versions, project pins, active jobs and recoverable artifacts. |
| Docker uses significant space | [Docker](references/docker.md) | Separate reclaimable builds and images from persistent volumes and check the daemon target. |

## Guardrails

- Treat age, missing app names and scan results as evidence for review. Never feed an inventory directly into a deletion command.
- Protect live processes, other agents' work, source, repositories, credentials, personal data and managed links. Resolve ownership before making changes.
- For a larger cleanup, show the user the path, size and consequence of each choice. Keep reports local. Stop promptly on cancellation and account for completed changes.

## Extending this skill

Keep shared procedures in `references/<topic>.md`, platform details in `references/<platform>/<topic>.md`, and helpers under `scripts/<platform>/`. Add a routing row explaining when and why to load each reference. Keep local reports, identifiers and project-specific conventions outside the skill.
