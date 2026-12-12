# macOS storage

## Triage

```sh
df -k / "$HOME" /System/Volumes/Data
du -x -k -d 1 "$HOME/Library" 2>/dev/null | sort -rn | head -20
du -x -k -d 1 "$HOME/Library/Caches" 2>/dev/null | sort -rn | head -20
diskutil apfs list
tmutil listlocalsnapshots /
```

APFS volumes can share free space. Compare the Data volume with reachable files. Exclude mounted devices, disk images and simulator runtime volumes from host totals. A mounted device under CoreDevice can make a developer folder look much larger. If necessary, inspect `diskutil apfs listSnapshots /System/Volumes/Data` and explain access gaps. Only suggest `sudo du -xkd1 /System/Volumes/Data` when a privileged measurement is warranted.

## Rebuildable downloads

Apply the shared storage checks first. Under `~/Library/Caches`, look for CocoaPods, ReactNative, pip, node-gyp, Homebrew, org.swift.swiftpm, Yarn, pnpm and dotslash. Prefer individual idle downloads. Check the developer's current builds and dependency installers. Keep project Pods and Swift package checkouts intact.

- Inspect `brew cleanup -n` before `brew cleanup`. Even a preview can fetch metadata. Do not run package managers just to inventory a machine.
- Some dotslash downloads are read-only. Limit permission changes to a confirmed, unused download and leave macOS-protected bundles alone.
- Check for obsolete installers such as `~/Library/Application Support/com.docker.install`. Keep Docker's VM storage separate.
- Keep `/System`, `/private/var/vm` and `/private/var/db` untouched. Do not purge `/private/tmp` or `$TMPDIR` wholesale. Temporary folders can contain active worktrees, builds or deferred system deletions.
- Treat staged OS updates, system snapshots and vendor files under `/Library/Application Support` as managed data. For example, a Logi Options+ depot may contain an installed release. Verify ownership and prefer vendor cleanup or completing the pending update.

For an old-app audit use [macOS inventory](inventory.md). For development devices see [Apple development](apple-development.md).
