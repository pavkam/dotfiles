# macOS inventory and leftover apps

Use [storage_review.py](../../scripts/macos/storage_review.py) from the skill folder. It needs Python 3.9+ and uses only the standard library. The default prints a summary without writing a report. Use an existing local directory for optional output. Each run creates a fresh private subdirectory.

```sh
python3 -B scripts/macos/storage_review.py
python3 -B scripts/macos/storage_review.py --days 90 --limit 20 --report "$HOME/Downloads"
python3 -B scripts/macos/storage_review.py --check "$HOME/.local/share" "$HOME/.cache"
```

- **Default scope.** Hidden home entries, selected Library storage, per-app caches, command links, selected runtime versions and editor extensions. The scan uses filesystem metadata and an open-file snapshot. It skips nested symlinks and other filesystems. It does not scan every project, system folder or external disk.
- **Focused checks.** Pass separate exact paths. Use physical parent paths, especially for `/private/tmp`. A final symlink is inspected as a link. Use this mode to drill into specific components or recheck candidates before acting. Avoid printing private paths unnecessarily.
- **Report.** `Review.md` lists the largest items by section. `Inventory.csv` includes the paths, bytes, newest file write, latest change including metadata, open-file status or other classification, scan errors and installation hints. Keep both local. Allocated bytes are estimates. Hard links count once per scan. Do not combine separate runs as totals.
- **Signals.** The default age threshold is 90 days. Recent changes within two hours and open paths take priority. Missing `lsof`, permission errors or partial results require manual checks. A quiet folder can still be required. Confirm the top findings before estimating savings.

## Establish ownership

1. Compare names with apps under `/Applications` and `~/Applications`. Check Spotlight, renamed bundles, current processes, package-manager records, `command -v` and command links. The script's exact-name and PATH hints can miss aliases, embedded tools and apps elsewhere. A missing desktop app can coexist with a working CLI.
2. Check `~/.local/bin` targets against `~/.local/share`. Preserve selected and running tool versions, virtual environments, indexes and model caches. Review `~/.local/state` separately. Inspect shell startup references and dotfiles installer links before treating old `.config` paths as leftovers.
3. Separate disposable subfolders from personal state. Electron apps may retain `Cache`, `Code Cache`, `GPUCache`, old logs and update archives. Keep `IndexedDB`, `Local Storage`, browser profiles, sessions, keybindings, plugins, credentials, backups and app databases separate. A cache-named folder alone proves nothing.
4. Check for broken links in user and package-manager bin directories. A numbered `.zcompdump` fragment can be stale. Preserve the active dump, compiled copy, locks and shell settings. Distinguish small clutter from real savings.
5. Check associated LaunchAgents, LaunchDaemons and privileged helpers before retiring apps. Prefer the owning uninstaller. Never remove a helper or credential store solely because a matching app was not found.

Report likely rebuildable files, software requiring a usage decision, personal data and active items separately. Do not count unreviewed candidates as safe savings.
