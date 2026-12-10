---
name: low-disk-space
description: Use when the machine is low on disk space, a build or install fails with "No space left on device" / ENOSPC, or the user asks to free up space, clean up, or find what is eating the disk. Covers how to measure, what is safe to delete, what to check before deleting, and what to leave alone. macOS-first, with Linux notes.
---

# Low disk space

Goal: get space back fast without breaking anything the user, or another agent, is using right now.

## 1. Measure before touching anything

```sh
df -h /                                            # free space now; repeat after each round
du -sh ~/* ~/.[!.]* 2>/dev/null | sort -rh | head -25
du -sh ~/Library/* 2>/dev/null | sort -rh | head -12
du -sh ~/Library/Caches/* 2>/dev/null | sort -rh | head -15
du -sh ~/Library/Application\ Support/* ~/Library/Containers/* 2>/dev/null | sort -rh | head -15
du -sh ~/Library/Developer/* ~/Library/Developer/CoreSimulator/* 2>/dev/null | sort -rh
docker system df 2>/dev/null
```

Run the scans in parallel; `du` over the home folder takes a minute or two. Drill into whatever is biggest instead of guessing.

## 2. Check what is in use (do not skip)

Other agents may be working on the same machine. Before you delete a folder, check:

- **Recent writes:** `find <dir> -type f -mmin -120 | wc -l`. If files changed in the last couple of hours, ask before deleting.
- **Running processes:** `pgrep -fl 'dotnet (build|test|run)|MSBuild|npm run|gradle|xcodebuild|maestro|playwright'`, then `lsof -a -d cwd -p <pid>` to see which directory each one works in. Skip those directories.
- **Git worktrees:** `git -C <wt> status -sb` and `git -C <wt> log -1 --format=%cr`. A worktree touched in the last few hours belongs to active work: never delete the worktree itself. Its build output is only safe once nothing is building there.
- **Simulators and emulators:** `xcrun simctl list devices`. A **Booted** device is in use. Deleting a simulator wipes its installed apps and data.
- **Rex:** if you run inside Rex, look at the other blocks/agents on the server before deleting shared things (Docker, simulators, caches a test run depends on).

## 3. Tier 1: safe and fast (caches that rebuild themselves)

These only cost a slower next build or a re-download. You can delete them without asking once the user has asked for cleanup, as long as step 2 passes:

| Path | Notes |
|---|---|
| `~/.npm/_cacache`, `~/.npm/_npx` | npm cache; npx tools download again on next start |
| `~/Library/Caches/CocoaPods`, `ReactNative`, `pip`, `node-gyp`, `Homebrew`, `org.swift.swiftpm`, `Yarn`, `pnpm` | package-manager caches |
| `~/Library/Caches/dotslash` | files are read-only: `chmod -R u+w` first. Some app bundles in it may still refuse deletion (macOS app protection); leave them |
| `~/.nuget/packages`, `~/.gradle/caches`, `~/go/pkg/mod`, `~/.cargo/registry` | language package caches |
| `~/.terraform.d/plugin-cache` | terraform providers |
| `brew cleanup` | old formula versions |
| `~/Library/Developer/Xcode/DerivedData` | Xcode build output |
| `~/Library/Application Support/com.docker.install` | leftover Docker installer files |

## 4. Tier 2: big wins, check first

- **Build output:** .NET `bin/` and `obj/`, `dist/`, `build/`, `.next/`, `target/`. Usually the single biggest item for developers (often 10–20 GB).
  ```sh
  find ~/Development -type d \( -name bin -o -name obj \) -path '*<ProjectPrefix>.*' -not -path '*/node_modules/*' -prune
  ```
  Narrow the `find` so it cannot match unrelated `bin` folders (scripts, vendored tools). Exclude folders where a build or test is running (step 2).
- **`node_modules`** in projects or worktrees that are not active: `find ~/Development -name node_modules -type d -prune | xargs du -sh | sort -rh`. Reinstall costs time and network.
- **Docker:**
  ```sh
  docker builder prune -af   # build cache, safe
  docker image prune -af     # images not used by a container
  docker volume prune -af    # ONLY with user OK: volumes can hold database data
  ```
  On macOS the freed space sits inside `Docker.raw` and does not return to the host right away. Expect a smaller `df` gain than `docker system df` promised; restarting Docker helps.
- **Test and run output** (`test-output/`, screenshots, videos, logs) is usually safe, but a running test suite may be writing to it. Check `-mmin` first.
- **Old tool versions:** `~/.local/share/claude/versions`, `~/.local/share/cursor-agent/versions`, old `~/.nvm/versions/node/*`, old `~/.dotnet/sdk/*`. Keep the version the symlink in `~/.local/bin` points to, and any version a running process uses (`pgrep -fl <tool>`).
- **Agent session history:** `~/.claude/projects`, `~/.cursor/chats`, `~/.codex/sessions`. These are the user's conversation history. Only delete old files, for example `find <dir> -type f -mtime +30 -delete`, and only with the user's OK.
- **Simulators:** `xcrun simctl delete <udid>` for shut-down devices the user does not need; `xcrun simctl delete unavailable` is always safe. Never delete a Booted one.

## 5. Tier 3: ask the user, or they run it

- **Apps and app data** (games, browsers, IDE extensions for languages they do not use): the user's call.
- **Needs `sudo`:** `/Library/Updates` (downloaded but not installed macOS updates), `/Library/Application Support/<vendor>` caches (Logitech `Logi` often holds GBs of firmware), local snapshots (`tmutil listlocalsnapshots /`). Agents usually cannot `sudo`. Hand the user the exact command and suggest they type `! <command>` so the output lands in the session.
- **Unseen space:** compare `diskutil apfs list` (Data volume consumed) with what `du` can see. A gap of tens of GB usually means a staged OS update, local snapshots, or folders that need Full Disk Access or root. Suggest `sudo du -xhd1 /System/Volumes/Data | sort -rh | head -20`, and that installing a pending macOS update frees the staged space.

## 6. Never delete

- Source code, uncommitted work, git repos and worktrees themselves.
- Anything a running process, a booted simulator, or another agent is using.
- Search indexes and model files the user's tools depend on (for example `~/.cache/qmd`, model `.gguf` files) unless the user asks.
- Xcode, Command Line Tools, or simulator runtimes while simulators are in use.
- `/System`, `/private/var/vm` (swap and sleep image), `/private/var/db`.

## 7. How to work with the user

1. If the user asks for space **quickly**, do Tier 1 straight away, report the `df` before and after, and list what you skipped and why.
2. For a **bigger pass**, measure first, then show a table: item, size, consequence of deleting. Do not delete yet. Let the user pick.
3. After deleting, report the real `df` gain, not the sum of `du` estimates, and explain any gap (Docker.raw, skipped in-use folders).
4. If the user says **stop**, stop immediately and say exactly what was and was not deleted.

## Linux notes

Caches live in `~/.cache`; also check `journalctl --vacuum-size=200M` (sudo), `apt clean`/`dnf clean all` (sudo), `snap list --all` disabled revisions, and `/var/lib/docker` instead of `Docker.raw`.
