# Linux storage

```sh
df -h "$HOME" / /tmp
df -i "$HOME" / /tmp
du -x -k -d 1 "${XDG_CACHE_HOME:-$HOME/.cache}" | sort -rn | head -20
```

Identify the affected mount with `findmnt -T "$path"` when available. Check quotas, inode exhaustion and container overlays. For deleted files held open use `lsof +L1`. Coordinate with the process owner before restarting a service.

- Inspect XDG cache, config, data and state separately. Treat user programs and environments in `~/.local` as installed software. Check active package managers, pinned toolchains and linked executables.
- On systemd hosts, use `journalctl --disk-usage`. Determine retention needs before an authorized vacuum of archived journals, for example `journalctl --vacuum-size=200M`. Preserve incident evidence.
- Inspect distro package caches. For approved cleanup, Debian-based systems can use `apt clean`, Fedora-based systems `dnf clean all`, and Arch-based systems `paccache -d` for a preview if installed. Keep required offline packages. Check disabled revisions with `snap list --all` before deciding on removal.
- For leftovers beyond disk pressure (units, links, versions, package residue), use the [Linux inventory](inventory.md).
- For large `/var/lib/docker` or other daemon-managed data, use the [Docker guide](../docker.md). Do not remove files from live service storage by hand.
