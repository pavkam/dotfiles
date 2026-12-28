# macOS inventory and leftover apps

Use [storage_review.py](../../scripts/macos/storage_review.py) from the skill folder. It needs Python 3.9+ and uses only the standard library. The default prints one JSON document without writing a report: `date`, `warnings`, and `sections` of `entries` with `path`, `status`, `size_bytes`, `newest_write`, `latest_change`, `files`, `links`, `errors` and `evidence`, plus `report_directory` with `--report`. Add `--human` for the readable summary, colored on a terminal; `--json` is accepted and ignored. It runs from the dotfiles checkout, which holds the shared output module. Use an existing local directory for optional output. Each run creates a fresh private subdirectory.

```sh
python3 -B scripts/macos/storage_review.py
python3 -B scripts/macos/storage_review.py --human
python3 -B scripts/macos/storage_review.py --days 90 --limit 20 --report "$HOME/Downloads"
python3 -B scripts/macos/storage_review.py --check "$HOME/.local/share" "$HOME/.cache"
```

- **Default scope.** Hidden home entries, selected Library storage, per-app caches, command links, selected runtime versions and editor extensions. The scan uses filesystem metadata and an open-file snapshot. It skips nested symlinks and other filesystems. It does not scan every project, system folder or external disk.
- **Focused checks.** Pass separate exact paths. Use physical parent paths, especially for `/private/tmp`. A final symlink is inspected as a link. Use this mode to drill into specific components or recheck candidates before acting. Avoid printing private paths unnecessarily.
- **Report.** `Review.md` (always plain Markdown) lists the largest items by section. `Inventory.csv` includes the paths, bytes, newest file write, latest change including metadata, open-file status or other classification, scan errors and installation hints. Keep both local. Allocated bytes are estimates. Hard links count once per scan. Do not combine separate runs as totals.
- **Signals.** The default age threshold is 90 days. Recent changes within two hours and open paths take priority. Missing `lsof`, permission errors or partial results require manual checks. A quiet folder can still be required. Confirm the top findings before estimating savings.

## Establish ownership

1. Compare names with apps under `/Applications` and `~/Applications`. Check Spotlight, renamed bundles, current processes, package-manager records, `command -v` and command links. The script's exact-name and PATH hints can miss aliases, embedded tools and apps elsewhere. A missing desktop app can coexist with a working CLI.
2. Check `~/.local/bin` targets against `~/.local/share`. Preserve selected and running tool versions, virtual environments, indexes and model caches. Review `~/.local/state` separately. Inspect shell startup references and dotfiles installer links before treating old `.config` paths as leftovers.
3. Separate disposable subfolders from personal state. Electron apps may retain `Cache`, `Code Cache`, `GPUCache`, old logs and update archives. Keep `IndexedDB`, `Local Storage`, browser profiles, sessions, keybindings, plugins, credentials, backups and app databases separate. A cache-named folder alone proves nothing.
4. Check for broken links in user and package-manager bin directories. A numbered `.zcompdump` fragment can be stale. Preserve the active dump, compiled copy, locks and shell settings. Distinguish small clutter from real savings.
5. Check associated LaunchAgents, LaunchDaemons and privileged helpers before retiring apps. Prefer the owning uninstaller. Never remove a helper or credential store solely because a matching app was not found.

Report likely rebuildable files, software requiring a usage decision, personal data and active items separately. Do not count unreviewed candidates as safe savings.

## Places worth a second look

- **Cursor.** Measure `CachedData` and GPU caches under `~/Library/Application Support/Cursor` separately from `User/globalStorage/state.vscdb`, `User/History` and `User/workspaceStorage`. The database can outweigh all the caches combined. Measure its [unused SQLite pages](../sqlite.md) before estimating savings.
- **Retired desktop apps.** Check `~/Library/Caches/<bundle-id>` and adjacent `<bundle-id>.ShipIt` updater directories. Match the bundle ID to the app, using the updater metadata or known installation records. Stream Deck’s QtWebEngine cache can outlive the app. The directory `~/Library/Application Support/com.elgato.StreamDeck` can still hold custom profiles, plugins and backups. A browser directory containing only `NativeMessagingHosts` may belong to another installed app.
- **Shell and test debris.** Look for interrupted Powerlevel10k writes matching `~/.cache/p10k-dump-*.zsh.tmp.<pid>` or the corresponding `.zwc`, and pytest results from an accidental home-directory run in `~/.pytest_cache`. Check age, contents and open files. Preserve the active prompt dump and its compiled copy.
- **Reversible cleanup.** For many small leftovers, group verified items in a private folder preserving their home-relative paths, record the original locations, then move that folder to Trash. Report the staged size separately from free space. The user can permanently remove that batch on its own.

Updater downloads can survive successful installs. Compare the package version against the installed bundle and check for an update in progress. For duplicated `update.zip` and `pending/*.zip` archives, compare hashes and file identities. A running app may still be loading its previous framework version even after its `Current` symlink moves. Check loaded executables before retiring a framework.

Electron profiles can hold substantial HTTP and code caches one level deeper under `Partitions/<partition>/{Cache,Code Cache}` or `Cache.noindex/Cache_Data`. Measure these exact subtrees. Keep cookies, IndexedDB, session storage and other partition data with the profile.
