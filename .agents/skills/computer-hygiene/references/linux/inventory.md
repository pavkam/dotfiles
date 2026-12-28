# Linux inventory and leftovers

Use [leftover_scan.py](../../scripts/linux/leftover_scan.py) from the skill folder. It needs Python 3.8+, uses only the standard library, needs no root and only prints. It prints one JSON document (`host`, `generated`, `warnings` and `sections` with `id`, `title`, `count` and `rows`); add `--human` for readable text, colored on a terminal. `--json` is accepted and ignored. It runs from the dotfiles checkout, which holds the shared output module. Use `--only` to rerun one section and `--days` to set the temp age threshold.

```sh
python3 -B scripts/linux/leftover_scan.py
python3 -B scripts/linux/leftover_scan.py --human
python3 -B scripts/linux/leftover_scan.py --only systemd links packages
python3 -B scripts/linux/leftover_scan.py --only temp --days 3 --limit 40
```

- **Sections.** systemd units, broken symlinks and missing interpreters, runtime versions and large pip `--user` packages, system packages, crash dumps and journals, temp entries (largest and grouped by name prefix), install/update staging dirs, backup copies, XDG cache with newest write.
- **"referenced".** A version counts as referenced when its path appears in a running process, a unit file, a bin link or a `current`/alias selector. A substring match can give false positives. An UNREFERENCED version can still be a project pin or a rollback. Confirm before removing.
- **Limits.** Without root it cannot size `/var/lib/docker`, `/var/spool/cron` or other users' files. Sizes are allocated bytes from `du -x`. Always read hidden entries: tool staging dirs are dot-prefixed.

## Where leftovers hide on Linux

| Area | What to check | Before removing |
| --- | --- | --- |
| systemd units | Links in `/etc/systemd/system` and `~/.config/systemd/user` whose target is gone (often from a purged package), `Exec*=` paths that no longer exist (`%h` expands to home), `.bak`/`.reconcile-*` copies next to live units, disabled units for retired services, failed units, repeated transient units under `/run/user/$UID/systemd/transient` | Check `is-enabled`/`is-active` and the owner. Purge the package rather than unlinking by hand when one owns the link. Run `daemon-reload` after changes. Fix whatever spawns pile-ups (`RemainAfterExit`, `CollectMode`), not just the units. Keep failed units that are evidence for an unresolved incident. |
| Broken links | Home dotdirs, `~/.local/{bin,state}`, `/usr/local`, `/etc`, plus scripts whose shebang interpreter is gone | Chromium `Singleton*` links are normal when the browser is closed. A dangling link to a pruned backup may point to a missing backup, not just litter. |
| Runtime versions | nvm, fnm, volta, mise, asdf, pyenv, uv Python, rustup, sdkman, goenv, rbenv, and agent CLIs keeping full releases (`~/.local/share/claude/versions`, `~/.codex/packages/*/releases` with a `current` selector) | Check running processes, unit `PATH=`/`ExecStart=` pins, the default alias and bin links. Repoint units before uninstalling a pinned version. Prefer the manager's uninstall. A manager with no versions left is itself removable software. |
| pip `--user` | `~/.local/lib/python3*/site-packages`. Large ML wheels (`nvidia`, `torch`, `triton`) on a host without a GPU | Find the dependent tool first. Prefer moving it into a venv with CPU wheels over uninstalling blind. |
| Debian packages | `dpkg -l` `rc` entries (removed kernels, retired apps), `apt-get -s autoremove`, `/lib/modules` dirs without a kernel, `/boot` vs `uname -r` | A newer installed kernel means a reboot is pending. Never remove the running or newest kernel. Purging an `rc` package also drops its `/etc` config. Read it first if it held firewall or service settings. |
| Snap, Flatpak | Disabled revisions in `snap list --all`, `snap set system refresh.retain`, `flatpak uninstall --unused` (it asks first) | Snapd keeps one revision for rollback by design. Leave snap mount units to snapd. |
| Logs and crashes | `journalctl --disk-usage` (system and `--user`), journal dirs whose name is not `/etc/machine-id`, rsyslog growth in `/var/log/syslog*`, `/var/crash`, `/var/lib/systemd/coredump` | Fix the noisy writer before vacuuming. Preserve logs for open incidents. |
| Temp | Own entries in `/tmp` and `/var/tmp` past the age threshold, grouped by prefix. Thousands of small logs or test dirs can outweigh the big ones. | Check open files, process cwd and command lines (`/proc/*/{fd,cwd,cmdline}`). Find and fix the writer's retention. `systemd-tmpfiles` may already age `/tmp`; check its config before adding cleanup. |
| Update staging | Hidden `.<pkg>.*` siblings in global `node_modules`, `*.superseded-*`/`*backup*` dirs, update capture and runtime dirs left by self-updating tools | Map them to update runs. Keep anything from the latest or a failed update until it is resolved. Prefer the tool's own prune or backup command. |
| Backup copies | `*.bak`, `*.orig`, `*.dpkg-old`, `*.ucf-dist`, `*.rpmnew` in `/etc`, `~/.config` and app dirs | Diff against the live file. A `.dpkg-old`/`.ucf-dist` can hold local changes that were never merged. |
| Stale locks and sockets | `*.pid`, `*.lock`, `*.sock` older than a few days under `/tmp`, `/run/user/$UID` and app dirs | Remove only when `fuser` shows no holder and the owning tool is stopped. |
| Retired apps | `~/.config/*` and home dotdirs untouched for months. Check `command -v` and `dpkg -l`. Also Homebrew caches without `brew`, empty `.pyenv`, stray `Pipfile`/`.python_history`. | Check dotfiles-installer links and shell startup references first. Small clutter is not real savings; report it separately. |
| Docker | Dangling volumes (`docker volume ls -f dangling=true`) from removed compose projects, beyond the [Docker guide](../docker.md) | Volumes can hold the only copy of data. |

Report reclaimable caches, software that needs a usage decision, system changes that need root, and evidence to keep as separate groups, each with path, size and consequence.
