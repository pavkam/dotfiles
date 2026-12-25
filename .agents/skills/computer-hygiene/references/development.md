# Development tools and project artifacts

## Rebuildable downloads

After the shared checks, consider idle entries in `~/.npm/_cacache`, `~/.npm/_npx`, `~/.nuget/packages`, `~/.local/share/NuGet/http-cache`, `~/.gradle/caches`, `~/go/pkg/mod`, `~/.cargo/registry` and `~/.terraform.d/plugin-cache`. Check custom cache locations and linked files. Use tool-supported cleanup when possible. A running npx service can execute directly from a hash-named cache folder. Map processes to those folders and preserve live copies.

- For npx, measure each `_npx/<hash>` installation. Identify the package from its manifest and check the process command, executable, working directory and open files. Hard links can span installations. Count only blocks whose last link belongs to the removal set.
- For NuGet, separate the HTTP download cache from the installed package tree. An older patch is a candidate when a newer patch of the same package and major/minor series is installed. Check resolved versions in `obj/project.assets.json` and `packages.lock.json`, plus explicit pins and private-feed availability. Record exact package/version directories.
- For Go, locate the module cache via `go env GOMODCACHE`. Its `cache/download` subtree contains downloaded archives and metadata. The extracted modules and VCS checkouts have separate consumers. Yarn Berry also keeps archives and registry metadata separately.

## Installed tools

For `~/.local/share/*/versions`, `~/.nvm/versions/node`, `~/.dotnet/sdk`, `~/.rubies` and Python site-packages, check command links, active executables, package dependents, project pins and rollback requirements. Older Node versions can hold the only installation of a global CLI. Check virtual environment interpreter links, including when a Homebrew Python version appears absent. Prefer uninstalling through the owning version manager. Ask before removing optional software or extensions.

- **Pinned services.** Services and agents (systemd units and drop-ins, launchd plists, wrappers) often hard-code a runtime version path. Repoint every reference to the kept version, reload the service manager and restart those services. Then check that they are active and that no process still runs the old version, and only then uninstall it. Changes inside a managed repository stay uncommitted for its owner.
- **Hardware-specific packages.** Large accelerator wheels (CUDA, ROCm, Metal builds of ML frameworks) can sit in user site-packages on hardware that cannot use them. Check `pip show <pkg>` `Required-by` and the projects that import them. Remove with the package manager, then clear empty namespace folders it leaves.
- **Agent CLI releases.** Self-updating agent CLIs keep full previous releases beside a `current` link or selector. Keep the selected and running releases and remove the others.

Claude Code and Cursor Agent can leave complete releases in `~/.local/share/{claude,cursor-agent}/versions`. Codex keeps them under `~/.codex/packages/{standalone,app-server-daemon}/releases`, with a `current` selector beside each. Resolve `~/.local/bin/claude`, `agent` and `cursor-agent`, and inspect the `cursor` wrapper if present. On macOS, GitKraken CLI has its own selector at `~/Library/Application Support/GitKrakenCLI/gk` alongside `versions/`, settings and sessions. Verify the selected executable still resolves after retiring an old release.

## Duplicate agent skills

Skill installers can create dozens of hidden tool directories in one run. Look under `~/.<tool>/skills/`, `~/.config/<tool>/skills/` and nested paths such as `~/.pi/agent/skills/`. A cluster of matching timestamps is a quick way to find candidates.

For an apparently unused agent, inspect the *whole* tool directory, including hidden files and symlinks. For physical copies, compare the entire skill tree with its installed source (often `~/.agents/skills/<name>`) using `diff -qr "$shared_skill" "$candidate_skill"` after checking both trees for links. Verify that installed agents still discover their skills. A directory containing only a confirmed duplicate can be retired as a unit. A sibling such as `mcp.json`, a plugin folder or a modified reference changes that decision. Count the folders cleared separately from bytes reclaimed.

## Worktrees and tests

Find the relevant project roots and inspect `git -C "$repo" worktree list`. For each candidate, check `git -C "$wt" status -sb`, `git -C "$wt" log -1 --format=%cr`, recent filesystem changes and running processes. Never discard worktrees or repositories for space.

- Narrow searches for .NET `bin` and `obj` to identified projects. Verify generated outputs before considering `dist`, `build`, `.next` or `target`. A generic bin directory may hold scripts.
- Measure inactive dependencies with `find "$project" -name node_modules -type d -prune -exec du -sk {} + | sort -rn`. Check lockfiles and reinstall cost.
- Treat screenshots, recordings, logs, test output and shared test binaries as potential evidence or inputs to another run. Confirm the owner is done.
- Preserve agent conversations under `~/.claude/projects`, `~/.cursor/chats` and `~/.codex/sessions`. Only consider old sessions with specific authorization. Exclude current work, agent memory and indexes. Age alone never authorizes deleting conversations.

### A second pass through large test directories

| Where to look | What to verify |
| --- | --- |
| A custom pytest base directory containing `popen-gw*/test_*<number>` | pytest-xdist can leave thousands of numbered fixture directories from a single run. Identify completed runs and check each physical fixture for recent activity, nested repos, hard links and unique test evidence. Keep an exact membership list. Recheck `*current` symlinks before removing a generated alias whose target was cleared. |
| Type-check runs with custom `--cache-dir` paths | Look for `CACHEDIR.TAG`, Python-version subdirectories and generated mypy state. Names such as `mypy-ci` or `mypy-baseline` can hide substantial caches. A plain `mypy` directory can also be installed tooling or source. |
| Git handoff bundles among run artifacts | Inspect advertised heads with `git bundle list-heads`. A commit object can exist locally with no durable branch or tag reaching it. Verify reachability and the intended backup or handoff before retiring a bundle. |

When a deeper pass finds test trees containing already-counted bytecode or caches, subtract those bytes from the additional savings. Keep whole-folder size and incremental savings in separate columns.
